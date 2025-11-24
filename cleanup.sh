#!/bin/bash
set -e

# Cleanup Script
# Removes Azure resources and local files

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
if [[ -z "$AZURE_RESOURCE_GROUP" ]]; then
    error "Environment not configured. Run: source batch-env.sh"
fi

echo -e "${RED}WARNING: This will delete the entire resource group and all resources!${NC}"
echo "Resource Group: $AZURE_RESOURCE_GROUP"
echo
read -p "Are you sure you want to continue? Type 'yes' to confirm: " -r
echo

if [[ ! $REPLY == "yes" ]]; then
    log "Cleanup cancelled"
    exit 0
fi

log "Deleting resource group: $AZURE_RESOURCE_GROUP"
az group delete \
    --name "$AZURE_RESOURCE_GROUP" \
    --yes \
    --no-wait || error "Failed to delete resource group"

log "Resource group deletion initiated (running in background)"
log "This may take several minutes to complete"
echo

read -p "Do you want to delete local result files? (y/N): " -n 1 -r
echo
if [[ $REPLY =~ ^[Yy]$ ]]; then
    if [[ -d "./results" ]]; then
        log "Deleting local results directory..."
        rm -rf ./results
        log "Local results deleted"
    fi
fi

log "Cleanup complete!"
log "To check deletion status: az group show --name $AZURE_RESOURCE_GROUP"
