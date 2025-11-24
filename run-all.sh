#!/bin/bash
set -e

# Complete Azure Batch HTC Workflow
# This script runs the entire process from deployment to job execution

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

section() {
    echo
    echo -e "${BLUE}========================================${NC}"
    echo -e "${BLUE}$1${NC}"
    echo -e "${BLUE}========================================${NC}"
    echo
}

# Default values
RESOURCE_GROUP=""
LOCATION="eastus"
VM_SIZE="Standard_D2s_v3"
NODE_COUNT=3
JOB_ID=""
TASK_COUNT=10
FILE_SIZE_MB=1024
POOL_ID="htc-pool"
SKIP_DEPLOY=false
SKIP_BUILD=false
SKIP_DATA=false
SKIP_POOL=false
WATCH_JOB=false

usage() {
    cat << EOF
Usage: $0 -g <resource-group> -j <job-id> [options]

Required:
    -g, --resource-group    Resource group name
    -j, --job-id            Job ID (must be unique)

Optional:
    -l, --location          Azure region (default: eastus)
    -v, --vm-size           VM size (default: Standard_D2s_v3)
    -n, --node-count        Number of nodes (default: 3)
    -t, --task-count        Number of tasks (default: 10)
    -s, --file-size         Test file size in MB (default: 1024)
    -p, --pool-id           Pool ID (default: htc-pool)
    
Skip Options (for rerunning):
    --skip-deploy           Skip infrastructure deployment
    --skip-build            Skip container build
    --skip-data             Skip test data creation
    --skip-pool             Skip pool creation
    
Monitoring:
    -w, --watch             Watch job execution after submission
    
    -h, --help              Show this help message

Example (Full run):
    $0 -g my-batch-rg -j myjob1 -l eastus -v Standard_F4s_v2 -n 5 -t 100

Example (Rerun with existing infrastructure):
    $0 -g my-batch-rg -j myjob2 --skip-deploy --skip-build --skip-data --skip-pool -t 50

EOF
    exit 1
}

# Parse arguments
while [[ $# -gt 0 ]]; do
    case $1 in
        -g|--resource-group)
            RESOURCE_GROUP="$2"
            shift 2
            ;;
        -j|--job-id)
            JOB_ID="$2"
            shift 2
            ;;
        -l|--location)
            LOCATION="$2"
            shift 2
            ;;
        -v|--vm-size)
            VM_SIZE="$2"
            shift 2
            ;;
        -n|--node-count)
            NODE_COUNT="$2"
            shift 2
            ;;
        -t|--task-count)
            TASK_COUNT="$2"
            shift 2
            ;;
        -s|--file-size)
            FILE_SIZE_MB="$2"
            shift 2
            ;;
        -p|--pool-id)
            POOL_ID="$2"
            shift 2
            ;;
        --skip-deploy)
            SKIP_DEPLOY=true
            shift
            ;;
        --skip-build)
            SKIP_BUILD=true
            shift
            ;;
        --skip-data)
            SKIP_DATA=true
            shift
            ;;
        --skip-pool)
            SKIP_POOL=true
            shift
            ;;
        -w|--watch)
            WATCH_JOB=true
            shift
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
[[ -z "$RESOURCE_GROUP" ]] && error "Resource group is required (-g)"
[[ -z "$JOB_ID" ]] && error "Job ID is required (-j)"

# Display configuration
log "Azure Batch HTC Complete Workflow"
log "=================================="
log "Resource Group: $RESOURCE_GROUP"
log "Location: $LOCATION"
log "VM Size: $VM_SIZE"
log "Node Count: $NODE_COUNT"
log "Job ID: $JOB_ID"
log "Task Count: $TASK_COUNT"
log "Pool ID: $POOL_ID"
log "Test File Size: ${FILE_SIZE_MB} MB"
echo

# Confirm execution
if [[ "$SKIP_DEPLOY" == false ]]; then
    warn "This will deploy Azure resources which may incur costs."
fi
read -p "Continue? (y/N): " -n 1 -r
echo
if [[ ! $REPLY =~ ^[Yy]$ ]]; then
    log "Aborted by user"
    exit 0
fi

# ==============================
# Step 1: Deploy Infrastructure
# ==============================
if [[ "$SKIP_DEPLOY" == false ]]; then
    section "Step 1: Deploying Infrastructure"
    log "Running: ./deploy.sh -g $RESOURCE_GROUP -l $LOCATION -v $VM_SIZE -n $NODE_COUNT"
    ./deploy.sh -g "$RESOURCE_GROUP" -l "$LOCATION" -v "$VM_SIZE" -n "$NODE_COUNT" || error "Deployment failed"
    log "Infrastructure deployed successfully"
else
    section "Step 1: Skipping Infrastructure Deployment"
fi

# ==============================
# Step 2: Load Environment
# ==============================
section "Step 2: Loading Environment Variables"
if [[ ! -f "batch-env.sh" ]]; then
    error "batch-env.sh not found. Deploy infrastructure first."
fi
log "Sourcing batch-env.sh"
source batch-env.sh || error "Failed to source environment file"
log "Environment loaded successfully"

# ==============================
# Step 3: Build Container
# ==============================
if [[ "$SKIP_BUILD" == false ]]; then
    section "Step 3: Building Container Image"
    log "Running: ./build-container.sh"
    ./build-container.sh || error "Container build failed"
    log "Container built and pushed successfully"
else
    section "Step 3: Skipping Container Build"
fi

# ==============================
# Step 4: Create Test Data
# ==============================
if [[ "$SKIP_DATA" == false ]]; then
    section "Step 4: Creating Test Data"
    log "Running: ./setup-blob.sh -s $FILE_SIZE_MB"
    ./setup-blob.sh -s "$FILE_SIZE_MB" || error "Test data creation failed"
    log "Test data created and uploaded successfully"
else
    section "Step 4: Skipping Test Data Creation"
fi

# ==============================
# Step 5: Create Batch Pool
# ==============================
if [[ "$SKIP_POOL" == false ]]; then
    section "Step 5: Creating Batch Pool"
    log "Running: ./create-pool.sh -p $POOL_ID -v $VM_SIZE -n $NODE_COUNT --enable-logging"
    ./create-pool.sh -p "$POOL_ID" -v "$VM_SIZE" -n "$NODE_COUNT" --enable-logging || error "Pool creation failed"
    log "Batch pool created successfully"
else
    section "Step 5: Skipping Pool Creation"
fi

# ==============================
# Step 6: Create and Submit Job
# ==============================
section "Step 6: Creating and Submitting Job"
log "Running: ./create-job.sh -j $JOB_ID -p $POOL_ID -t $TASK_COUNT"
./create-job.sh -j "$JOB_ID" -p "$POOL_ID" -t "$TASK_COUNT" || error "Job creation failed"
log "Job created and tasks submitted successfully"

# ==============================
# Step 7: Monitor Job (Optional)
# ==============================
if [[ "$WATCH_JOB" == true ]]; then
    section "Step 7: Monitoring Job Execution"
    log "Starting job monitor in watch mode"
    log "Press Ctrl+C to exit monitoring"
    sleep 2
    ./monitor-job.sh -j "$JOB_ID" -w
else
    section "Workflow Complete!"
    echo
    log "Job '$JOB_ID' has been submitted with $TASK_COUNT tasks"
    log "Pool '$POOL_ID' is running with $NODE_COUNT nodes"
    echo
    log "Next steps:"
    log "  Monitor progress:    ./monitor-job.sh -j $JOB_ID -w"
    log "  Check task status:   az batch task list --job-id $JOB_ID --output table"
    log "  Download results:    ./download-results.sh -j $JOB_ID"
    echo
    log "To run another job using the same infrastructure:"
    log "  $0 -g $RESOURCE_GROUP -j <new-job-id> --skip-deploy --skip-build --skip-data --skip-pool -t $TASK_COUNT"
    echo
fi
