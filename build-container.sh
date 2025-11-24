#!/bin/bash
set -e

# Azure Container Build Script
# Uses Azure Container Registry build service to build and push the container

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
if [[ -z "$ACR_NAME" ]] || [[ -z "$ACR_LOGIN_SERVER" ]]; then
    error "Environment not configured. Run: source batch-env.sh"
fi

# Default values
IMAGE_NAME="batch-task"
IMAGE_TAG="latest"
BUILD_DIR="."

usage() {
    cat << EOF
Usage: $0 [options]

Options:
    -i, --image-name    Image name (default: batch-task)
    -t, --tag           Image tag (default: latest)
    -d, --directory     Build directory (default: .)
    -h, --help          Show this help message

Example:
    $0 -i batch-task -t v1.0

EOF
    exit 1
}

# Parse arguments
while [[ $# -gt 0 ]]; do
    case $1 in
        -i|--image-name)
            IMAGE_NAME="$2"
            shift 2
            ;;
        -t|--tag)
            IMAGE_TAG="$2"
            shift 2
            ;;
        -d|--directory)
            BUILD_DIR="$2"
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

# Validate build directory
if [[ ! -d "$BUILD_DIR" ]]; then
    error "Build directory not found: $BUILD_DIR"
fi

if [[ ! -f "$BUILD_DIR/Dockerfile" ]]; then
    error "Dockerfile not found in: $BUILD_DIR"
fi

FULL_IMAGE_NAME="${ACR_LOGIN_SERVER}/${IMAGE_NAME}:${IMAGE_TAG}"

log "Building container image using Azure Container Registry"
log "  ACR: $ACR_NAME"
log "  Image: $FULL_IMAGE_NAME"
log "  Build directory: $BUILD_DIR"
echo

# Build and push using ACR build
log "Starting ACR build task..."
az acr build \
    --registry "$ACR_NAME" \
    --image "${IMAGE_NAME}:${IMAGE_TAG}" \
    --file "$BUILD_DIR/Dockerfile" \
    "$BUILD_DIR" || error "ACR build failed"

echo
log "Container build completed successfully!"
log "Image: $FULL_IMAGE_NAME"
echo
log "To create a Batch pool with this image, run:"
log "  ./create-pool.sh -i $FULL_IMAGE_NAME"
