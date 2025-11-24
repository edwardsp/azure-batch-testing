#!/bin/bash
set -e

# Azure Batch HTC Deployment Script
# This script deploys Azure Batch, Storage Account, Container Registry, and Log Analytics

# Default values
RESOURCE_GROUP_NAME=""
LOCATION="eastus"
BATCH_ACCOUNT_NAME=""
STORAGE_ACCOUNT_NAME=""
ACR_NAME=""
LOG_ANALYTICS_NAME=""
BATCH_POOL_VM_SIZE="Standard_D2s_v3"
BATCH_POOL_NODE_COUNT=3
ENV_FILE="batch-env.sh"

# Color codes for output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m' # No Color

usage() {
    cat << EOF
Usage: $0 -g <resource-group> -l <location> [options]

Required:
    -g, --resource-group    Resource group name
    -l, --location          Azure region (default: eastus)

Optional:
    -b, --batch-account     Batch account name (default: batch<random>)
    -s, --storage-account   Storage account name (default: storage<random>)
    -a, --acr-name          Container registry name (default: acr<random>)
    -w, --log-analytics     Log Analytics workspace name (default: logs<random>)
    -v, --vm-size           VM size for Batch pool (default: Standard_D2s_v3)
    -n, --node-count        Number of nodes in pool (default: 3)
    -e, --env-file          Environment file to create (default: batch-env.sh)
    -h, --help              Show this help message

Example:
    $0 -g my-batch-rg -l eastus2 -v Standard_F4s_v2 -n 5

EOF
    exit 1
}

log() {
    echo -e "${GREEN}[INFO]${NC} $1"
}

warn() {
    echo -e "${YELLOW}[WARN]${NC} $1"
}

error() {
    echo -e "${RED}[ERROR]${NC} $1"
    exit 1
}

# Parse arguments
while [[ $# -gt 0 ]]; do
    case $1 in
        -g|--resource-group)
            RESOURCE_GROUP_NAME="$2"
            shift 2
            ;;
        -l|--location)
            LOCATION="$2"
            shift 2
            ;;
        -b|--batch-account)
            BATCH_ACCOUNT_NAME="$2"
            shift 2
            ;;
        -s|--storage-account)
            STORAGE_ACCOUNT_NAME="$2"
            shift 2
            ;;
        -a|--acr-name)
            ACR_NAME="$2"
            shift 2
            ;;
        -w|--log-analytics)
            LOG_ANALYTICS_NAME="$2"
            shift 2
            ;;
        -v|--vm-size)
            BATCH_POOL_VM_SIZE="$2"
            shift 2
            ;;
        -n|--node-count)
            BATCH_POOL_NODE_COUNT="$2"
            shift 2
            ;;
        -e|--env-file)
            ENV_FILE="$2"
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
[[ -z "$RESOURCE_GROUP_NAME" ]] && error "Resource group name is required (-g)"
[[ -z "$LOCATION" ]] && error "Location is required (-l)"

# Generate random suffix for unique names
RANDOM_SUFFIX=$(LC_ALL=C tr -dc 'a-z0-9' < /dev/urandom | head -c 8)

# Set default names with random suffix if not provided
[[ -z "$BATCH_ACCOUNT_NAME" ]] && BATCH_ACCOUNT_NAME="batch${RANDOM_SUFFIX}"
[[ -z "$STORAGE_ACCOUNT_NAME" ]] && STORAGE_ACCOUNT_NAME="storage${RANDOM_SUFFIX}"
[[ -z "$ACR_NAME" ]] && ACR_NAME="acr${RANDOM_SUFFIX}"
[[ -z "$LOG_ANALYTICS_NAME" ]] && LOG_ANALYTICS_NAME="logs${RANDOM_SUFFIX}"

log "Deployment Configuration:"
log "  Resource Group: $RESOURCE_GROUP_NAME"
log "  Location: $LOCATION"
log "  Batch Account: $BATCH_ACCOUNT_NAME"
log "  Storage Account: $STORAGE_ACCOUNT_NAME"
log "  Container Registry: $ACR_NAME"
log "  Log Analytics: $LOG_ANALYTICS_NAME"
log "  VM Size: $BATCH_POOL_VM_SIZE"
log "  Node Count: $BATCH_POOL_NODE_COUNT"
echo

# Check if logged in to Azure
log "Checking Azure CLI login status..."
az account show &> /dev/null || error "Not logged in to Azure. Run 'az login' first."

# Create resource group
log "Creating resource group: $RESOURCE_GROUP_NAME"
az group create \
    --name "$RESOURCE_GROUP_NAME" \
    --location "$LOCATION" \
    --output none || error "Failed to create resource group"

# Create Log Analytics workspace
log "Creating Log Analytics workspace: $LOG_ANALYTICS_NAME"
az monitor log-analytics workspace create \
    --resource-group "$RESOURCE_GROUP_NAME" \
    --workspace-name "$LOG_ANALYTICS_NAME" \
    --location "$LOCATION" \
    --output none || error "Failed to create Log Analytics workspace"

LOG_ANALYTICS_ID=$(az monitor log-analytics workspace show \
    --resource-group "$RESOURCE_GROUP_NAME" \
    --workspace-name "$LOG_ANALYTICS_NAME" \
    --query id -o tsv)

# Create Storage Account
log "Creating Storage Account: $STORAGE_ACCOUNT_NAME"
az storage account create \
    --name "$STORAGE_ACCOUNT_NAME" \
    --resource-group "$RESOURCE_GROUP_NAME" \
    --location "$LOCATION" \
    --sku Standard_LRS \
    --kind StorageV2 \
    --allow-blob-public-access false \
    --min-tls-version TLS1_2 \
    --output none || error "Failed to create Storage Account"

# Get storage account key
STORAGE_KEY=$(az storage account keys list \
    --resource-group "$RESOURCE_GROUP_NAME" \
    --account-name "$STORAGE_ACCOUNT_NAME" \
    --query "[0].value" -o tsv)

# Create blob container for input data
log "Creating blob container: input-data"
az storage container create \
    --name input-data \
    --account-name "$STORAGE_ACCOUNT_NAME" \
    --account-key "$STORAGE_KEY" \
    --output none

# Create blob container for output data
log "Creating blob container: output-data"
az storage container create \
    --name output-data \
    --account-name "$STORAGE_ACCOUNT_NAME" \
    --account-key "$STORAGE_KEY" \
    --output none

# Create Azure Container Registry
log "Creating Azure Container Registry: $ACR_NAME"
az acr create \
    --name "$ACR_NAME" \
    --resource-group "$RESOURCE_GROUP_NAME" \
    --location "$LOCATION" \
    --sku Standard \
    --admin-enabled true \
    --output none || error "Failed to create Container Registry"

# Get ACR credentials
ACR_USERNAME=$(az acr credential show \
    --name "$ACR_NAME" \
    --query username -o tsv)

ACR_PASSWORD=$(az acr credential show \
    --name "$ACR_NAME" \
    --query "passwords[0].value" -o tsv)

ACR_LOGIN_SERVER=$(az acr show \
    --name "$ACR_NAME" \
    --resource-group "$RESOURCE_GROUP_NAME" \
    --query loginServer -o tsv)

# Create Batch Account
log "Creating Azure Batch Account: $BATCH_ACCOUNT_NAME"
az batch account create \
    --name "$BATCH_ACCOUNT_NAME" \
    --resource-group "$RESOURCE_GROUP_NAME" \
    --location "$LOCATION" \
    --storage-account "$STORAGE_ACCOUNT_NAME" \
    --output none || error "Failed to create Batch Account"

# Configure diagnostic settings for Batch Account
log "Configuring diagnostics for Batch Account"
az monitor diagnostic-settings create \
    --name "batch-diagnostics" \
    --resource $(az batch account show --name "$BATCH_ACCOUNT_NAME" --resource-group "$RESOURCE_GROUP_NAME" --query id -o tsv) \
    --workspace "$LOG_ANALYTICS_ID" \
    --logs '[{"category": "ServiceLog", "enabled": true}]' \
    --metrics '[{"category": "AllMetrics", "enabled": true}]' \
    --output none 2>/dev/null || warn "Failed to configure diagnostics (may not be supported in this region)"

# Get Batch account details
BATCH_ENDPOINT=$(az batch account show \
    --name "$BATCH_ACCOUNT_NAME" \
    --resource-group "$RESOURCE_GROUP_NAME" \
    --query accountEndpoint -o tsv)

BATCH_KEY=$(az batch account keys list \
    --name "$BATCH_ACCOUNT_NAME" \
    --resource-group "$RESOURCE_GROUP_NAME" \
    --query primary -o tsv)

# Create environment file
log "Creating environment file: $ENV_FILE"
cat > "$ENV_FILE" << EOF
#!/bin/bash
# Azure Batch HTC Environment Configuration
# Source this file to set up your environment: source $ENV_FILE

export AZURE_RESOURCE_GROUP="$RESOURCE_GROUP_NAME"
export AZURE_LOCATION="$LOCATION"

# Batch Account
export BATCH_ACCOUNT_NAME="$BATCH_ACCOUNT_NAME"
export BATCH_ACCOUNT_ENDPOINT="$BATCH_ENDPOINT"
export BATCH_ACCOUNT_KEY="$BATCH_KEY"

# Storage Account
export STORAGE_ACCOUNT_NAME="$STORAGE_ACCOUNT_NAME"
export STORAGE_ACCOUNT_KEY="$STORAGE_KEY"

# Container Registry
export ACR_NAME="$ACR_NAME"
export ACR_LOGIN_SERVER="$ACR_LOGIN_SERVER"
export ACR_USERNAME="$ACR_USERNAME"
export ACR_PASSWORD="$ACR_PASSWORD"

# Log Analytics
export LOG_ANALYTICS_WORKSPACE="$LOG_ANALYTICS_NAME"
export LOG_ANALYTICS_ID="$LOG_ANALYTICS_ID"

# Pool Configuration
export BATCH_POOL_VM_SIZE="$BATCH_POOL_VM_SIZE"
export BATCH_POOL_NODE_COUNT="$BATCH_POOL_NODE_COUNT"

echo "Azure Batch HTC environment loaded successfully!"
echo "Resource Group: \$AZURE_RESOURCE_GROUP"
echo "Batch Account: \$BATCH_ACCOUNT_NAME"
echo "Storage Account: \$STORAGE_ACCOUNT_NAME"
echo "Container Registry: \$ACR_LOGIN_SERVER"
EOF

chmod +x "$ENV_FILE"

log "Deployment completed successfully!"
echo
log "Next steps:"
log "  1. Source the environment file: source $ENV_FILE"
log "  2. Build the container: ./build-container.sh"
log "  3. Upload test data: ./setup-blob.sh"
log "  4. Create a job: ./create-job.sh -j myjob -t 10"
echo
log "Environment file created: $ENV_FILE"
