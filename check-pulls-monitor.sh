#!/bin/bash
set -e

# Check Container Pulls via Azure Container Registry Metrics
# Queries ACR metrics to see actual image pull operations

# Color codes
GREEN='\033[0;32m'
RED='\033[0;31m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m'

log() {
    echo -e "${GREEN}[INFO]${NC} $1"
}

error() {
    echo -e "${RED}[ERROR]${NC} $1"
    exit 1
}

warn() {
    echo -e "${YELLOW}[WARN]${NC} $1"
}

info() {
    echo -e "${BLUE}[INFO]${NC} $1"
}

# Check if environment is sourced
if [[ -z "$BATCH_ACCOUNT_NAME" ]] || [[ -z "$ACR_NAME" ]]; then
    error "Environment not configured. Run: source batch-env.sh"
fi

# Default values
POOL_ID="htc-pool"
LOOKBACK_MINUTES=60

usage() {
    cat << EOF
Usage: $0 [options]

Options:
    -p, --pool-id       Pool ID to analyze (default: htc-pool)
    -t, --time-range    Lookback minutes (default: 60)
    -h, --help          Show this help message

This script queries Azure Container Registry metrics to:
- Count total pull operations from ACR
- Show pull rate over time
- Detect pull spikes (concurrent pulls)
- Compare bandwidth usage
- No SSH required!

Example:
    $0 -p multi-pull-test -t 30

EOF
    exit 1
}

# Parse arguments
while [[ $# -gt 0 ]]; do
    case $1 in
        -p|--pool-id)
            POOL_ID="$2"
            shift 2
            ;;
        -t|--time-range)
            LOOKBACK_MINUTES="$2"
            shift 2
            ;;
        -h|--help)
            usage
            ;;
        *)
            error "Unknown option: $1"
            ;;
    esac
done

log "Analyzing Azure Container Registry pull metrics"
log "ACR: $ACR_NAME"
log "Pool: $POOL_ID"
log "Time range: Last $LOOKBACK_MINUTES minute(s)"
echo

# Get ACR resource ID
log "Getting ACR resource information..."
ACR_ID=$(az acr show --name "$ACR_NAME" --query id -o tsv) || error "Failed to get ACR resource ID"
log "ACR Resource ID: $ACR_ID"
echo

# Calculate time range
END_TIME=$(date -u +"%Y-%m-%dT%H:%M:%SZ")
START_TIME=$(date -u -d "$LOOKBACK_MINUTES minutes ago" +"%Y-%m-%dT%H:%M:%SZ" 2>/dev/null || date -u -v-${LOOKBACK_MINUTES}M +"%Y-%m-%dT%H:%M:%SZ")

log "Time window: $START_TIME to $END_TIME"
echo

# Query 1: Total Pull Count
log "Querying pull count metrics..."
PULL_COUNT=$(az monitor metrics list \
    --resource "$ACR_ID" \
    --metric "TotalPullCount" \
    --start-time "$START_TIME" \
    --end-time "$END_TIME" \
    --interval PT1M \
    --aggregation Total \
    --query "value[0].timeseries[0].data[].total" \
    -o tsv 2>/dev/null | awk '{s+=$1} END {print s+0}')

log "Total Pulls: $PULL_COUNT"
echo

# Query 2: Pull Count by Time (to see spikes)
log "Pull activity over time (1-minute intervals):"
PULL_TIMESERIES=$(az monitor metrics list \
    --resource "$ACR_ID" \
    --metric "TotalPullCount" \
    --start-time "$START_TIME" \
    --end-time "$END_TIME" \
    --interval PT1M \
    --aggregation Total \
    --query "value[0].timeseries[0].data[]" \
    -o json)

# Display pull activity
echo "$PULL_TIMESERIES" | jq -r '.[] | select(.total > 0) | "  \(.timeStamp) - \(.total) pulls"'
echo

# Find peak pull rate
PEAK_PULLS=$(echo "$PULL_TIMESERIES" | jq '[.[] | select(.total != null) | .total] | max')
if [[ "$PEAK_PULLS" != "null" ]] && [[ $PEAK_PULLS -gt 0 ]]; then
    log "Peak pull rate: $PEAK_PULLS pulls/minute"
    echo
fi

# Query 3: Total Data Transfer (egress)
log "Querying data transfer metrics..."
TOTAL_EGRESS=$(az monitor metrics list \
    --resource "$ACR_ID" \
    --metric "TotalPullSizeBytes" \
    --start-time "$START_TIME" \
    --end-time "$END_TIME" \
    --interval PT1M \
    --aggregation Total \
    --query "value[0].timeseries[0].data[].total" \
    -o tsv 2>/dev/null | awk '{s+=$1} END {print s+0}')

if [[ $TOTAL_EGRESS -gt 0 ]]; then
    EGRESS_MB=$(echo "scale=2; $TOTAL_EGRESS / 1024 / 1024" | bc)
    log "Total data transferred: ${EGRESS_MB} MB"
    echo
fi

# Query 4: Successful vs Failed Pulls
log "Checking pull success rate..."
SUCCESS_COUNT=$(az monitor metrics list \
    --resource "$ACR_ID" \
    --metric "SuccessfulPullCount" \
    --start-time "$START_TIME" \
    --end-time "$END_TIME" \
    --interval PT1M \
    --aggregation Total \
    --query "value[0].timeseries[0].data[].total" \
    -o tsv 2>/dev/null | awk '{s+=$1} END {print s+0}')

log "Successful pulls: $SUCCESS_COUNT"

if [[ $PULL_COUNT -gt 0 ]] && [[ $SUCCESS_COUNT -gt 0 ]]; then
    FAILED_COUNT=$((PULL_COUNT - SUCCESS_COUNT))
    if [[ $FAILED_COUNT -gt 0 ]]; then
        warn "Failed pulls: $FAILED_COUNT"
    else
        log "Failed pulls: 0"
    fi
fi
echo

# Get pool information
log "Retrieving pool information..."
POOL_INFO=$(az batch pool show --pool-id "$POOL_ID" -o json 2>/dev/null)

if [[ -n "$POOL_INFO" ]]; then
    NODE_COUNT=$(echo "$POOL_INFO" | jq -r '.currentDedicatedNodes // 0')
    TASK_SLOTS=$(echo "$POOL_INFO" | jq -r '.taskSlotsPerNode // 1')
    TOTAL_SLOTS=$((NODE_COUNT * TASK_SLOTS))

    log "Pool Configuration:"
    log "  Nodes: $NODE_COUNT"
    log "  Task Slots per Node: $TASK_SLOTS"
    log "  Total Slots: $TOTAL_SLOTS"
    echo
else
    warn "Pool '$POOL_ID' not found (metrics still available)"
    NODE_COUNT=0
    TASK_SLOTS=0
    TOTAL_SLOTS=0
    echo
fi

# Analysis
echo "=================================================="
log "ANALYSIS"
echo "=================================================="
echo

if [[ $PULL_COUNT -eq 0 ]]; then
    warn "No pulls detected in the time window"
    info "Possible reasons:"
    info "  1. No tasks ran during this period"
    info "  2. Images were already cached"
    info "  3. Time window too narrow (try: $0 -p $POOL_ID -t $((LOOKBACK_MINUTES * 2)))"
    echo
    exit 0
fi

log "Pull Statistics:"
log "  Total pulls: $PULL_COUNT"

if [[ $NODE_COUNT -gt 0 ]]; then
    log "  Total slots: $TOTAL_SLOTS"

    if [[ $PULL_COUNT -eq $NODE_COUNT ]]; then
        log "  ✓ OPTIMAL: 1 pull per node (image cached per node)"
        log "  This is the best case scenario"
    elif [[ $PULL_COUNT -eq $TOTAL_SLOTS ]]; then
        warn "  ✗ ISSUE: 1 pull per task slot ($PULL_COUNT pulls)"
        warn "  Expected: $NODE_COUNT pulls (1 per node)"
        warn "  Actual: $PULL_COUNT pulls (1 per slot)"
        warn "  Overhead: $((PULL_COUNT - NODE_COUNT)) extra pulls"
        echo
        warn "ROOT CAUSE: Image NOT in pool containerImageNames"
        warn "Each task slot triggered a separate pull"
    elif [[ $PULL_COUNT -gt $TOTAL_SLOTS ]]; then
        error "  Pull count ($PULL_COUNT) exceeds total slots ($TOTAL_SLOTS)"
        error "  This suggests pull retries or multiple jobs"
    elif [[ $PULL_COUNT -gt $NODE_COUNT ]] && [[ $PULL_COUNT -lt $TOTAL_SLOTS ]]; then
        warn "  Pull count between $NODE_COUNT and $TOTAL_SLOTS"
        info "  Some slots may have shared cached images"
        info "  Or not all slots were used simultaneously"
    else
        info "  Pull count: $PULL_COUNT (check if matches your expectation)"
    fi
else
    info "  (Pool info not available - showing ACR metrics only)"
fi

echo

if [[ -n "$PEAK_PULLS" ]] && [[ "$PEAK_PULLS" != "null" ]] && [[ $PEAK_PULLS -gt 0 ]]; then
    log "Concurrency:"
    log "  Peak: $PEAK_PULLS pulls/minute"
    
    if [[ $PEAK_PULLS -ge $TASK_SLOTS ]]; then
        warn "  High concurrency detected!"
        warn "  Multiple tasks pulling simultaneously"
        warn "  Impact: Increased network/disk contention"
    fi
fi

echo

if [[ $TOTAL_EGRESS -gt 0 ]]; then
    log "Network Impact:"
    log "  Total transferred: ${EGRESS_MB} MB"
    
    # Estimate image size
    if [[ $PULL_COUNT -gt 0 ]]; then
        AVG_SIZE=$(echo "scale=2; $EGRESS_MB / $PULL_COUNT" | bc)
        log "  Average per pull: ${AVG_SIZE} MB"
        
        # Calculate wasted bandwidth
        if [[ $PULL_COUNT -gt $NODE_COUNT ]]; then
            WASTED_PULLS=$((PULL_COUNT - NODE_COUNT))
            WASTED_MB=$(echo "scale=2; $AVG_SIZE * $WASTED_PULLS" | bc)
            warn "  Wasted bandwidth: ${WASTED_MB} MB ($WASTED_PULLS unnecessary pulls)"
        fi
    fi
fi

echo
echo "=================================================="
log "RECOMMENDATIONS"
echo "=================================================="
echo

if [[ $PULL_COUNT -gt $NODE_COUNT ]]; then
    warn "Multiple pulls per node detected!"
    echo
    log "Solution: Add image to pool configuration"
    log ""
    log "  containerConfiguration:"
    log "    containerImageNames:"
    log "      - ${ACR_LOGIN_SERVER}/batch-task:latest"
    echo
    log "This will:"
    log "  • Pre-pull image once per node during pool creation"
    log "  • Reduce pulls from $PULL_COUNT to $NODE_COUNT"
    log "  • Eliminate task startup delays"
    log "  • Save ~$((PULL_COUNT - NODE_COUNT))x bandwidth"
    echo
    log "To recreate pool WITH image caching:"
    log "  ./create-pool.sh -p $POOL_ID -n $NODE_COUNT -s $TASK_SLOTS"
    log "  (without --skip-pool-image flag)"
else
    log "✓ Pull behavior looks optimal!"
    log "  Image appears to be properly cached"
fi

echo
log "To see timeline details, check Azure Portal:"
log "  Container Registry → Metrics → TotalPullCount"
