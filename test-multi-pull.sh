#!/bin/bash
set -e

# Test Multiple Container Pulls Per Node
# Reproduces the scenario where tasks on same node trigger multiple image pulls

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

usage() {
    cat << EOF
Usage: $0 [OPTIONS]

Test multiple container pulls per node scenario.

Options:
    -n, --nodes         Number of nodes (default: 2)
    -s, --slots         Task slots per node (default: 8)
    -v, --vm-size       VM size (default: Standard_D8s_v3)
    -t, --tasks-per-slot Tasks per slot (default: 1)
    -h, --help          Show this help message

Example:
    $0 -n 2 -s 8 -v Standard_D8s_v3 -t 1
    $0 --nodes 4 --slots 4 --vm-size Standard_D4s_v3

EOF
    exit 0
}

# Default configuration
POOL_ID="multi-pull-test-2"
JOB_ID="multi-pull-2-$(date +%s)"
NODE_COUNT=2
TASK_SLOTS=8
VM_SIZE="Standard_D8s_v3"  # 8 vCPUs to support 8 task slots
TASKS_PER_SLOT=1
LOOKBACK_MINUTES=10  # Time window for ACR metrics

# Parse command line arguments
while [[ $# -gt 0 ]]; do
    case "$1" in
        -n|--nodes)
            NODE_COUNT="$2"
            shift 2
            ;;
        -s|--slots)
            TASK_SLOTS="$2"
            shift 2
            ;;
        -v|--vm-size)
            VM_SIZE="$2"
            shift 2
            ;;
        -t|--tasks-per-slot)
            TASKS_PER_SLOT="$2"
            shift 2
            ;;
        -h|--help)
            usage
            ;;
        *)
            error "Unknown option: $1. Use -h for help."
            ;;
    esac
done

# Calculate total tasks
TOTAL_TASKS=$((NODE_COUNT * TASK_SLOTS * TASKS_PER_SLOT))

# Check if environment is sourced
if [[ -z "$BATCH_ACCOUNT_NAME" ]]; then
    error "Environment not configured. Run: source batch-env.sh"
fi

cat << EOF
================================================================================
TESTING MULTIPLE PULLS PER NODE SCENARIO
================================================================================

Customer Scenario:
- Pool with task slots per node (no image in pool config)
- Tasks launched concurrently, all specifying the same container image
- Each task slot triggers a separate docker pull
- Result: Multiple concurrent pulls of the same image per node

This test will:
1. Create a pool with ${TASK_SLOTS} slots per node, WITHOUT pre-pulling the image
2. Submit ${TOTAL_TASKS} tasks (${TASKS_PER_SLOT} task(s) per slot) that start simultaneously
3. Monitor Docker pull behavior on the nodes
4. Measure impact on task startup time

EOF

read -p "Press Enter to continue or Ctrl+C to cancel..."

log "Test Configuration:"
log "  Pool ID: $POOL_ID"
log "  Job ID: $JOB_ID"
log "  Nodes: $NODE_COUNT"
log "  Task Slots per Node: $TASK_SLOTS"
log "  VM Size: $VM_SIZE"
log "  Total Tasks: $TOTAL_TASKS"
echo

# Step 1: Create pool WITHOUT image pre-pull
log "Step 1: Creating pool without image pre-pull..."
log "  This simulates customer's scenario where image is not in pool config"

./create-pool.sh \
    -p "$POOL_ID" \
    -n "$NODE_COUNT" \
    -s "$TASK_SLOTS" \
    -v "$VM_SIZE" \
    --skip-pool-image

if [[ $? -ne 0 ]]; then
    error "Failed to create pool"
fi

log "Pool created successfully!"
echo

# Step 2: Wait for nodes to be ready
log "Step 2: Waiting for all nodes to be ready..."
MAX_WAIT=600
ELAPSED=0
while [[ $ELAPSED -lt $MAX_WAIT ]]; do
    IDLE_NODES=$(az batch node list --pool-id "$POOL_ID" --query "[?state=='idle'] | length(@)" -o tsv 2>/dev/null || echo "0")
    
    if [[ $IDLE_NODES -eq $NODE_COUNT ]]; then
        log "All $NODE_COUNT nodes are idle and ready!"
        break
    fi
    
    echo -ne "\r  Idle nodes: $IDLE_NODES/$NODE_COUNT"
    sleep 10
    ELAPSED=$((ELAPSED + 10))
done
echo

if [[ $IDLE_NODES -ne $NODE_COUNT ]]; then
    error "Timeout waiting for nodes to be ready"
fi

# Step 3: Check that image is NOT cached on nodes
log "Step 3: Checking baseline ACR metrics (before test)..."
BASELINE_TIME=$(date -u +"%Y-%m-%dT%H:%M:%SZ")
log "Baseline timestamp: $BASELINE_TIME"
echo

# Step 4: Submit job with tasks equal to total slots
log "Step 4: Submitting $TOTAL_TASKS tasks (will fill all slots simultaneously)..."
./create-job.sh -j "$JOB_ID" -p "$POOL_ID" -t "$TOTAL_TASKS"

if [[ $? -ne 0 ]]; then
    error "Failed to create job"
fi

log "Job submitted!"
log "Tasks will now attempt to start on all $TASK_SLOTS slots per node simultaneously"
echo

# Step 5: Monitor task execution
log "Step 5: Monitoring task execution..."
log "  Watching for tasks to transition from 'active' to 'running' state"
log "  Initial delay indicates image pull time"
echo

START_TIME=$(date +%s)
FIRST_RUNNING=""
ALL_RUNNING=""

for i in $(seq 1 120); do
    # Get task states
    TASK_STATES=$(az batch task list --job-id "$JOB_ID" --query "[].{id:id,state:state}" -o json 2>/dev/null)
    
    ACTIVE=$(echo "$TASK_STATES" | jq '[.[] | select(.state=="active")] | length')
    RUNNING=$(echo "$TASK_STATES" | jq '[.[] | select(.state=="running")] | length')
    COMPLETED=$(echo "$TASK_STATES" | jq '[.[] | select(.state=="completed")] | length')
    
    CURRENT_TIME=$(date +%s)
    ELAPSED=$((CURRENT_TIME - START_TIME))
    
    echo -ne "\r  [${ELAPSED}s] Active: $ACTIVE, Running: $RUNNING, Completed: $COMPLETED / $TOTAL_TASKS"
    
    # Record first task to start running (indicates first pull completed)
    if [[ -z "$FIRST_RUNNING" ]] && [[ $RUNNING -gt 0 ]]; then
        FIRST_RUNNING=$ELAPSED
        echo
        log "First task started running after ${FIRST_RUNNING}s (first pull completed)"
    fi
    
    # Record when all tasks are running (indicates all pulls completed)
    if [[ -z "$ALL_RUNNING" ]] && [[ $RUNNING -eq $TOTAL_TASKS ]]; then
        ALL_RUNNING=$ELAPSED
        echo
        log "All $TOTAL_TASKS tasks running after ${ALL_RUNNING}s (all pulls completed)"
    fi
    
    # Exit when all complete
    if [[ $COMPLETED -eq $TOTAL_TASKS ]]; then
        echo
        log "All tasks completed!"
        break
    fi
    
    sleep 5
done

echo
echo "================================================================================"
log "TEST RESULTS"
echo "================================================================================"
echo

# Step 6: Analyze results
log "Step 6: Checking ACR pull metrics..."
log "Waiting 60 seconds for metrics to be available..."
sleep 60
echo

./check-pulls-monitor.sh -p "$POOL_ID" -t $((LOOKBACK_MINUTES + 5))

echo

# Get task timing information
log "Task execution timing:"
az batch task list --job-id "$JOB_ID" \
    --query "[].{id:id, state:state, start:executionInfo.startTime, end:executionInfo.endTime, exitCode:executionInfo.exitCode}" \
    -o table

echo

# Summary
if [[ -n "$FIRST_RUNNING" ]] && [[ -n "$ALL_RUNNING" ]]; then
    PULL_OVERHEAD=$((ALL_RUNNING - FIRST_RUNNING))
    
    log "Timing Analysis:"
    log "  Time to first task running: ${FIRST_RUNNING}s (includes first pull)"
    log "  Time to all tasks running: ${ALL_RUNNING}s"
    log "  Additional overhead for concurrent pulls: ${PULL_OVERHEAD}s"
    echo
    
    if [[ $PULL_OVERHEAD -gt 10 ]]; then
        warn "Significant delay observed due to concurrent image pulls!"
        warn "Expected: If image was cached, all tasks would start within ~${FIRST_RUNNING}s"
        warn "Actual: Took ${ALL_RUNNING}s total, ${PULL_OVERHEAD}s extra overhead"
    else
        info "Concurrent pulls completed relatively quickly"
    fi
fi

echo
log "Next Steps:"
log "  1. Check detailed ACR metrics in Azure Portal:"
log "     Container Registry → $ACR_NAME → Metrics → PullCount"
echo
log "  2. Run a second job on the same pool to verify caching:"
log "     JOB2=\"multi-pull-cached-\$(date +%s)\""
log "     ./create-job.sh -j \$JOB2 -p $POOL_ID -t $TOTAL_TASKS"
log "     ./monitor-job.sh -j \$JOB2"
log "     # Wait 1 minute then:"
log "     ./check-pulls-monitor.sh -p $POOL_ID -t 5"
echo
log "  3. Compare ACR pull counts between first job (with pulls) and second job (cached)"
echo

info "Test complete! Pool '$POOL_ID' still running for further testing."
info "To clean up: az batch pool delete --pool-id $POOL_ID --yes"
