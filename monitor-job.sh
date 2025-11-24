#!/bin/bash
set -e

# Monitor Batch Job Script
# Monitors the progress and status of a Batch job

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

# Check if environment is sourced
if [[ -z "$BATCH_ACCOUNT_NAME" ]]; then
    error "Environment not configured. Run: source batch-env.sh"
fi

# Default values
JOB_ID=""
WATCH_MODE=false
REFRESH_INTERVAL=10

usage() {
    cat << EOF
Usage: $0 -j <job-id> [options]

Required:
    -j, --job-id        Job ID to monitor

Optional:
    -w, --watch         Watch mode (continuously refresh)
    -r, --refresh       Refresh interval in seconds (default: 10)
    -h, --help          Show this help message

Example:
    $0 -j myjob -w

EOF
    exit 1
}

# Parse arguments
while [[ $# -gt 0 ]]; do
    case $1 in
        -j|--job-id)
            JOB_ID="$2"
            shift 2
            ;;
        -w|--watch)
            WATCH_MODE=true
            shift
            ;;
        -r|--refresh)
            REFRESH_INTERVAL="$2"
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

# Validate required parameters
[[ -z "$JOB_ID" ]] && error "Job ID is required (-j)"

# Set Batch account context
az batch account login \
    --name "$BATCH_ACCOUNT_NAME" \
    --resource-group "$AZURE_RESOURCE_GROUP" > /dev/null || error "Failed to login to Batch account"

# Check if job exists
if ! az batch job show --job-id "$JOB_ID" &>/dev/null; then
    error "Job '$JOB_ID' does not exist"
fi

show_status() {
    clear
    echo -e "${BLUE}=== Azure Batch Job Monitor ===${NC}"
    echo -e "${BLUE}Job ID: $JOB_ID${NC}"
    echo -e "${BLUE}Time: $(date)${NC}"
    echo

    # Get job status
    JOB_STATE=$(az batch job show --job-id "$JOB_ID" --query "state" -o tsv)
    echo -e "Job State: ${GREEN}$JOB_STATE${NC}"
    echo

    # Get task statistics
    TOTAL=$(az batch task list --job-id "$JOB_ID" --query "length(@)" -o tsv)
    ACTIVE=$(az batch task list --job-id "$JOB_ID" --query "[?state=='active'] | length(@)" -o tsv)
    RUNNING=$(az batch task list --job-id "$JOB_ID" --query "[?state=='running'] | length(@)" -o tsv)
    COMPLETED=$(az batch task list --job-id "$JOB_ID" --query "[?state=='completed'] | length(@)" -o tsv)
    
    echo "Task Status:"
    echo "  Total:     $TOTAL"
    echo -e "  Active:    ${YELLOW}$ACTIVE${NC}"
    echo -e "  Running:   ${BLUE}$RUNNING${NC}"
    echo -e "  Completed: ${GREEN}$COMPLETED${NC}"
    echo

    # Calculate progress percentage
    if [[ $TOTAL -gt 0 ]]; then
        PROGRESS=$((COMPLETED * 100 / TOTAL))
        echo -ne "Progress: ["
        for i in $(seq 1 50); do
            if [[ $i -le $((PROGRESS / 2)) ]]; then
                echo -ne "${GREEN}█${NC}"
            else
                echo -ne "░"
            fi
        done
        echo -e "] ${PROGRESS}%"
        echo
    fi

    # Show task execution results
    SUCCESS=$(az batch task list --job-id "$JOB_ID" --query "[?executionInfo.exitCode==\`0\`] | length(@)" -o tsv)
    FAILED=$(az batch task list --job-id "$JOB_ID" --query "[?executionInfo.exitCode!=\`0\` && executionInfo.exitCode!=null] | length(@)" -o tsv)
    
    echo "Execution Results:"
    echo -e "  Succeeded: ${GREEN}$SUCCESS${NC}"
    echo -e "  Failed:    ${RED}$FAILED${NC}"
    echo

    # Show recent task updates
    echo "Recent Task Updates:"
    az batch task list --job-id "$JOB_ID" \
        --query "[].{Task:id,State:state,ExitCode:executionInfo.exitCode}" \
        --output table | tail -n 10
    
    if [[ "$WATCH_MODE" == false ]]; then
        echo
        echo "Run with -w flag for continuous monitoring"
    fi
}

if [[ "$WATCH_MODE" == true ]]; then
    log "Monitoring job '$JOB_ID' (Press Ctrl+C to exit)"
    while true; do
        show_status
        sleep "$REFRESH_INTERVAL"
    done
else
    show_status
fi
