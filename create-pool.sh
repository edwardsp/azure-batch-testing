#!/bin/bash
set -e

# Create Batch Pool Script
# Creates a pool of compute nodes for running containers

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
if [[ -z "$BATCH_ACCOUNT_NAME" ]] || [[ -z "$ACR_LOGIN_SERVER" ]]; then
    error "Environment not configured. Run: source batch-env.sh"
fi

# Default values
POOL_ID="htc-pool"
IMAGE_NAME="${ACR_LOGIN_SERVER}/batch-task:latest"
VM_SIZE="${BATCH_POOL_VM_SIZE:-Standard_D2s_v3}"
NODE_COUNT="${BATCH_POOL_NODE_COUNT:-3}"

usage() {
    cat << EOF
Usage: $0 [options]

Options:
    -p, --pool-id       Pool ID (default: htc-pool)
    -i, --image         Container image (default: \${ACR_LOGIN_SERVER}/batch-task:latest)
    -v, --vm-size       VM size (default: $VM_SIZE)
    -n, --node-count    Number of nodes (default: $NODE_COUNT)
    -h, --help          Show this help message

Example:
    $0 -p mypool -n 5 -v Standard_F4s_v2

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
        -i|--image)
            IMAGE_NAME="$2"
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
        -h|--help)
            usage
            ;;
        *)
            error "Unknown option: $1"
            ;;
    esac
done

log "Creating Azure Batch Pool"
log "  Pool ID: $POOL_ID"
log "  Container Image: $IMAGE_NAME"
log "  VM Size: $VM_SIZE"
log "  Node Count: $NODE_COUNT"
echo

# Set Batch account context
az batch account login \
    --name "$BATCH_ACCOUNT_NAME" \
    --resource-group "$AZURE_RESOURCE_GROUP" || error "Failed to login to Batch account"

# Check if pool already exists
if az batch pool show --pool-id "$POOL_ID" &>/dev/null; then
    warn "Pool '$POOL_ID' already exists"
    read -p "Do you want to delete and recreate it? (y/N): " -n 1 -r
    echo
    if [[ $REPLY =~ ^[Yy]$ ]]; then
        log "Deleting existing pool..."
        az batch pool delete --pool-id "$POOL_ID" --yes || error "Failed to delete pool"
        log "Waiting for pool deletion to complete..."
        sleep 10
    else
        log "Using existing pool"
        exit 0
    fi
fi

# Create pool configuration JSON
POOL_CONFIG=$(cat << EOF
{
  "id": "$POOL_ID",
  "vmSize": "$VM_SIZE",
  "virtualMachineConfiguration": {
    "imageReference": {
      "publisher": "microsoft-azure-batch",
      "offer": "ubuntu-server-container",
      "sku": "20-04-lts",
      "version": "latest"
    },
    "containerConfiguration": {
      "type": "dockerCompatible",
      "containerImageNames": [
        "$IMAGE_NAME"
      ],
      "containerRegistries": [
        {
          "registryServer": "$ACR_LOGIN_SERVER",
          "username": "$ACR_USERNAME",
          "password": "$ACR_PASSWORD"
        }
      ]
    },
    "nodeAgentSKUId": "batch.node.ubuntu 20.04"
  },
  "targetDedicatedNodes": $NODE_COUNT,
  "targetLowPriorityNodes": 0,
  "enableAutoScale": false,
  "enableInterNodeCommunication": false,
  "taskSlotsPerNode": 1,
  "taskSchedulingPolicy": {
    "nodeFillType": "spread"
  }
}
EOF
)

# Save pool configuration to temporary file
POOL_CONFIG_FILE=$(mktemp)
trap "rm -f $POOL_CONFIG_FILE" EXIT
echo "$POOL_CONFIG" > "$POOL_CONFIG_FILE"

log "Creating pool (this may take several minutes)..."
az batch pool create \
    --json-file "$POOL_CONFIG_FILE" || error "Failed to create pool"

log "Pool creation initiated successfully!"
echo

log "Waiting for nodes to be ready..."
MAX_WAIT=300  # 5 minutes
ELAPSED=0
while [[ $ELAPSED -lt $MAX_WAIT ]]; do
    READY_NODES=$(az batch pool show --pool-id "$POOL_ID" --query "currentDedicatedNodes" -o tsv 2>/dev/null || echo "0")
    IDLE_NODES=$(az batch node list --pool-id "$POOL_ID" --query "[?state=='idle'] | length(@)" -o tsv 2>/dev/null || echo "0")
    
    echo -ne "\r  Nodes: $READY_NODES/$NODE_COUNT allocated, $IDLE_NODES idle"
    
    if [[ "$IDLE_NODES" -ge "$NODE_COUNT" ]]; then
        echo
        log "All nodes are ready!"
        break
    fi
    
    sleep 10
    ELAPSED=$((ELAPSED + 10))
done

echo
if [[ $ELAPSED -ge $MAX_WAIT ]]; then
    warn "Timeout waiting for all nodes to be ready"
    warn "Pool is still initializing. You can check status with: az batch pool show --pool-id $POOL_ID"
else
    log "Pool '$POOL_ID' is ready for jobs!"
fi

echo
log "To submit a job to this pool, run:"
log "  ./create-job.sh -j myjob -p $POOL_ID -t 10"
