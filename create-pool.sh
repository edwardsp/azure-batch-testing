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
ENABLE_LOGGING=true

usage() {
    cat << EOF
Usage: $0 [options]

Options:
    -p, --pool-id       Pool ID (default: htc-pool)
    -i, --image         Container image (default: \${ACR_LOGIN_SERVER}/batch-task:latest)
    -v, --vm-size       VM size (default: $VM_SIZE)
    -n, --node-count    Number of nodes (default: $NODE_COUNT)
    --no-logging        Disable Log Analytics logging (default: enabled)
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
        --no-logging)
            ENABLE_LOGGING=false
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

log "Creating Azure Batch Pool"
log "  Pool ID: $POOL_ID"
log "  Container Image: $IMAGE_NAME"
log "  VM Size: $VM_SIZE"
log "  Node Count: $NODE_COUNT"
log "  Logging Enabled: $ENABLE_LOGGING"
echo

# Set Batch account context
az batch account login \
    --name "$BATCH_ACCOUNT_NAME" \
    --resource-group "$AZURE_RESOURCE_GROUP" || error "Failed to login to Batch account"

# Upload logging scripts to blob storage if logging is enabled
if [[ "$ENABLE_LOGGING" == true ]]; then
    log "Uploading logging scripts to blob storage..."
    
    # Generate start-fluent-bit.sh script
    log "Generating logging scripts..."
    cat > start-fluent-bit.sh << 'SCRIPT_EOF'
#!/bin/bash
set -e

echo "[start-fluent-bit] Starting Fluent Bit setup..."

# Wait for apt locks to be released
echo "[start-fluent-bit] Waiting for package manager locks..."
max_wait=300
elapsed=0
while [ $elapsed -lt $max_wait ]; do
    if ! sudo fuser /var/lib/dpkg/lock-frontend >/dev/null 2>&1 && \
       ! sudo fuser /var/lib/apt/lists/lock >/dev/null 2>&1 && \
       ! sudo fuser /var/lib/dpkg/lock >/dev/null 2>&1; then
        echo "[start-fluent-bit] Package manager is available"
        break
    fi
    echo "[start-fluent-bit] Waiting for other software managers to finish... ($elapsed/$max_wait seconds)"
    sleep 10
    elapsed=$((elapsed + 10))
done

if [ $elapsed -ge $max_wait ]; then
    echo "[start-fluent-bit] ERROR: Timeout waiting for package manager locks"
    exit 1
fi

# Detect Ubuntu codename
UBUNTU_CODENAME=$(lsb_release -cs)
echo "[start-fluent-bit] Detected Ubuntu codename: $UBUNTU_CODENAME"

# Install Fluent Bit
echo "[start-fluent-bit] Installing Fluent Bit..."
curl https://packages.fluentbit.io/fluentbit.key | sudo gpg --dearmor -o /usr/share/keyrings/fluentbit-keyring.gpg
echo "deb [signed-by=/usr/share/keyrings/fluentbit-keyring.gpg] https://packages.fluentbit.io/ubuntu/${UBUNTU_CODENAME} ${UBUNTU_CODENAME} main" | sudo tee /etc/apt/sources.list.d/fluent-bit.list

sudo apt-get update
sudo apt-get install -y fluent-bit

# Create Fluent Bit configuration
echo "[start-fluent-bit] Creating Fluent Bit configuration..."
sudo mkdir -p /etc/fluent-bit

# Create the configuration file with proper formatting
sudo tee /etc/fluent-bit/fluent-bit.conf > /dev/null << 'EOF'
[SERVICE]
    Flush        5
    Daemon       Off
    Log_Level    info

[INPUT]
    Name         forward
    Listen       0.0.0.0
    Port         24224
    Tag          docker.*

[FILTER]
    Name         nest
    Match        docker.*
    Operation    lift
    Nested_under attrs
    Add_prefix   attrs_

[FILTER]
    Name      modify
    Match     docker.*
    Rename    attrs_batch_job_id   batch_job_id
    Rename    attrs_batch_task_id  batch_task_id
    Rename    attrs_batch_pool_id  batch_pool_id
    Add       source                batch_container

[OUTPUT]
    Name              azure
    Match             docker.*
    Customer_ID       ${LA_WORKSPACE_ID}
    Shared_Key        ${LA_SHARED_KEY}
    Log_Type          BatchContainerLogs
    Time_Key          TimeGenerated
    Time_Generated    On
EOF

echo "[start-fluent-bit] Configuration created"

# Create systemd service for Fluent Bit
echo "[start-fluent-bit] Creating systemd service..."
sudo tee /etc/systemd/system/fluent-bit.service > /dev/null << EOF
[Unit]
Description=Fluent Bit
After=network.target

[Service]
Type=simple
Environment="LA_WORKSPACE_ID=${LA_WORKSPACE_ID}"
Environment="LA_SHARED_KEY=${LA_SHARED_KEY}"
ExecStart=/opt/fluent-bit/bin/fluent-bit -c /etc/fluent-bit/fluent-bit.conf
Restart=always
RestartSec=10

[Install]
WantedBy=multi-user.target
EOF

# Enable and start Fluent Bit
echo "[start-fluent-bit] Starting Fluent Bit service..."
sudo systemctl daemon-reload
sudo systemctl enable fluent-bit
sudo systemctl restart fluent-bit

# Check status
if sudo systemctl is-active --quiet fluent-bit; then
    echo "[start-fluent-bit] Fluent Bit is running successfully"
else
    echo "[start-fluent-bit] ERROR: Fluent Bit failed to start"
    sudo systemctl status fluent-bit
    exit 1
fi

echo "[start-fluent-bit] Setup complete!"
SCRIPT_EOF

    chmod +x start-fluent-bit.sh
    log "Scripts generated successfully"
    
    # Check if scripts exist
    if [[ ! -f "start-fluent-bit.sh" ]]; then
        error "start-fluent-bit.sh not found"
    fi
    
    # Get Log Analytics workspace details
    if [[ -z "$LOG_ANALYTICS_WORKSPACE" ]]; then
        error "LOG_ANALYTICS_WORKSPACE not set in environment"
    fi
    
    log "Retrieving Log Analytics credentials..."
    LA_WORKSPACE_ID=$(az monitor log-analytics workspace show \
        --resource-group "$AZURE_RESOURCE_GROUP" \
        --workspace-name "$LOG_ANALYTICS_WORKSPACE" \
        --query "customerId" -o tsv) || error "Failed to get workspace ID"
    
    LA_SHARED_KEY=$(az monitor log-analytics workspace get-shared-keys \
        --resource-group "$AZURE_RESOURCE_GROUP" \
        --workspace-name "$LOG_ANALYTICS_WORKSPACE" \
        --query "primarySharedKey" -o tsv) || error "Failed to get shared key"
    
    # Create scripts container if it doesn't exist
    az storage container create \
        --name "scripts" \
        --account-name "$STORAGE_ACCOUNT_NAME" \
        --account-key "$STORAGE_ACCOUNT_KEY" \
        --output none 2>/dev/null || true
    
    # Upload scripts
    az storage blob upload \
        --container-name "scripts" \
        --name "start-fluent-bit.sh" \
        --file "start-fluent-bit.sh" \
        --account-name "$STORAGE_ACCOUNT_NAME" \
        --account-key "$STORAGE_ACCOUNT_KEY" \
        --overwrite \
        --output none || error "Failed to upload start-fluent-bit.sh"
    
    # Generate SAS URL for the script (valid for 1 year)
    EXPIRY_DATE=$(date -u -d "1 year" '+%Y-%m-%dT%H:%MZ' 2>/dev/null || date -u -v+1y '+%Y-%m-%dT%H:%MZ' 2>/dev/null)
    SCRIPT_SAS_URL=$(az storage blob generate-sas \
        --container-name "scripts" \
        --name "start-fluent-bit.sh" \
        --account-name "$STORAGE_ACCOUNT_NAME" \
        --account-key "$STORAGE_ACCOUNT_KEY" \
        --permissions r \
        --expiry "$EXPIRY_DATE" \
        --full-uri \
        -o tsv) || error "Failed to generate SAS URL"
    
    log "Scripts uploaded successfully"
fi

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

# Build start task JSON if logging is enabled
START_TASK_JSON=""
if [[ "$ENABLE_LOGGING" == true ]]; then
    START_TASK_JSON=$(cat << EOF
  "startTask": {
    "commandLine": "/bin/bash -c 'chmod +x start-fluent-bit.sh && ./start-fluent-bit.sh'",
    "resourceFiles": [
      {
        "httpUrl": "$SCRIPT_SAS_URL",
        "filePath": "start-fluent-bit.sh"
      }
    ],
    "waitForSuccess": true,
    "userIdentity": {
      "autoUser": {
        "scope": "pool",
        "elevationLevel": "admin"
      }
    },
    "environmentSettings": [
      {
        "name": "LA_WORKSPACE_ID",
        "value": "$LA_WORKSPACE_ID"
      },
      {
        "name": "LA_SHARED_KEY",
        "value": "$LA_SHARED_KEY"
      }
    ]
  },
EOF
)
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
  $START_TASK_JSON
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
