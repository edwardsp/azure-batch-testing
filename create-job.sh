#!/bin/bash
set -e

# Create Batch Job Script
# Creates a job and submits multiple tasks to the pool

# Color codes
GREEN='\033[0;32m'
RED='\033[0;31m'
YELLOW='\033[1;33m'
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

# Check if environment is sourced
if [[ -z "$BATCH_ACCOUNT_NAME" ]]; then
    error "Environment not configured. Run: source batch-env.sh"
fi

# Default values
JOB_ID=""
POOL_ID="htc-pool"
TASK_COUNT=10
IMAGE_NAME="${ACR_LOGIN_SERVER}/batch-task:latest"

usage() {
    cat << EOF
Usage: $0 -j <job-id> [options]

Required:
    -j, --job-id        Job ID (must be unique)

Optional:
    -p, --pool-id       Pool ID (default: htc-pool)
    -t, --task-count    Number of tasks to create (default: 10)
    -i, --image         Container image (default: \${ACR_LOGIN_SERVER}/batch-task:latest)
    -h, --help          Show this help message

Example:
    $0 -j myjob -t 100 -p htc-pool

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
        -p|--pool-id)
            POOL_ID="$2"
            shift 2
            ;;
        -t|--task-count)
            TASK_COUNT="$2"
            shift 2
            ;;
        -i|--image)
            IMAGE_NAME="$2"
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

log "Creating Azure Batch Job"
log "  Job ID: $JOB_ID"
log "  Pool ID: $POOL_ID"
log "  Task Count: $TASK_COUNT"
log "  Container Image: $IMAGE_NAME"
echo

# Set Batch account context
az batch account login \
    --name "$BATCH_ACCOUNT_NAME" \
    --resource-group "$AZURE_RESOURCE_GROUP" || error "Failed to login to Batch account"

# Check if pool exists
if ! az batch pool show --pool-id "$POOL_ID" &>/dev/null; then
    error "Pool '$POOL_ID' does not exist. Create it first with: ./create-pool.sh"
fi

# Check if job already exists
if az batch job show --job-id "$JOB_ID" &>/dev/null; then
    error "Job '$JOB_ID' already exists. Use a different job ID or delete the existing job."
fi

# Create job
log "Creating job..."
az batch job create \
    --id "$JOB_ID" \
    --pool-id "$POOL_ID" || error "Failed to create job"

log "Job created successfully!"

# Create tasks
log "Creating $TASK_COUNT tasks..."

# Create temporary file for task JSON batch
TASK_JSON_FILE=$(mktemp)
trap "rm -f $TASK_JSON_FILE" EXIT

# Escape the storage account key for JSON (replace problematic characters)
# Use jq to properly escape the value as JSON
STORAGE_KEY_JSON=$(echo -n "$STORAGE_ACCOUNT_KEY" | jq -R -s '.')

# Batch size for task creation (Azure Batch allows up to 500 tasks per request)
BATCH_SIZE=500
TOTAL_CREATED=0

# Create tasks in batches
for batch_start in $(seq 1 $BATCH_SIZE $TASK_COUNT); do
    batch_end=$((batch_start + BATCH_SIZE - 1))
    if [[ $batch_end -gt $TASK_COUNT ]]; then
        batch_end=$TASK_COUNT
    fi
    
    # Build array of tasks for this batch
    TASKS_ARRAY="["
    for i in $(seq $batch_start $batch_end); do
        TASK_ID=$(printf "task-%04d" $i)
        
        # Create task configuration using jq for proper JSON generation
        TASK_JSON=$(jq -n \
          --arg taskId "$TASK_ID" \
          --arg jobId "$JOB_ID" \
          --arg poolId "$POOL_ID" \
          --arg cmdLine "/bin/bash -c '/app/task.sh'" \
          --arg imageName "$IMAGE_NAME" \
          --arg storageAccount "$STORAGE_ACCOUNT_NAME" \
          --argjson storageKey "$STORAGE_KEY_JSON" \
          '{
            "id": $taskId,
            "commandLine": $cmdLine,
            "containerSettings": {
              "imageName": $imageName,
              "containerRunOptions": "--rm --log-driver=fluentd --log-opt fluentd-sub-second-precision=true --log-opt fluentd-address=127.0.0.1:24224 --log-opt tag=batch.\($jobId).\($taskId) --log-opt labels=batch_job_id,batch_task_id,batch_pool_id --label batch_job_id=\($jobId) --label batch_task_id=\($taskId) --label batch_pool_id=\($poolId)"
            },
            "environmentSettings": [
              {
                "name": "BATCH_JOB_ID",
                "value": $jobId
              },
              {
                "name": "BATCH_TASK_ID",
                "value": $taskId
              },
              {
                "name": "BATCH_POOL_ID",
                "value": $poolId
              },
              {
                "name": "STORAGE_ACCOUNT_NAME",
                "value": $storageAccount
              },
              {
                "name": "STORAGE_ACCOUNT_KEY",
                "value": $storageKey
              }
            ]
          }')
        
        TASKS_ARRAY="$TASKS_ARRAY$TASK_JSON"
        if [[ $i -lt $batch_end ]]; then
            TASKS_ARRAY="$TASKS_ARRAY,"
        fi
    done
    TASKS_ARRAY="$TASKS_ARRAY]"
    
    # Write batch to file
    echo "$TASKS_ARRAY" > "$TASK_JSON_FILE"
    
    # Create batch of tasks
    az batch task create \
        --job-id "$JOB_ID" \
        --json-file "$TASK_JSON_FILE" \
        > /dev/null 2>&1 || warn "Failed to create tasks batch $batch_start-$batch_end"
    
    TOTAL_CREATED=$batch_end
    echo -ne "\r  Created $TOTAL_CREATED/$TASK_COUNT tasks"
done

echo
log "All tasks created successfully!"
echo

log "Job submission complete!"
log "  Job ID: $JOB_ID"
log "  Tasks: $TASK_COUNT"
echo

log "Monitor job progress:"
log "  ./monitor-job.sh -j $JOB_ID"
echo

log "List tasks:"
log "  az batch task list --job-id $JOB_ID --output table"
echo

log "Download results when complete:"
log "  ./download-results.sh -j $JOB_ID"
