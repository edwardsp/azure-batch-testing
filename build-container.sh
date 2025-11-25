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
DATA_SIZE_MB=0  # 0 means no data files

usage() {
    cat << EOF
Usage: $0 [options]

Options:
    -i, --image-name    Image name (default: batch-task)
    -t, --tag           Image tag (default: latest)
    -d, --directory     Build directory (default: .)
    -s, --size          Data size in MB to add to image (default: 0 = no data)
    -h, --help          Show this help message

Data Size Examples:
    -s 100     Add 100 MB of random data to image
    -s 500     Add 500 MB of random data to image
    -s 1000    Add 1 GB of random data to image

Example:
    $0 -i batch-task -t v1.0 -s 500

Note: Running with same image:tag will overwrite the existing image in ACR.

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
        -s|--size)
            DATA_SIZE_MB="$2"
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
if [[ $DATA_SIZE_MB -gt 0 ]]; then
    log "  Data size: ${DATA_SIZE_MB} MB"
fi
echo

# Generate random data files if requested
if [[ $DATA_SIZE_MB -gt 0 ]]; then
    DATA_DIR="$BUILD_DIR/data"
    log "Generating ${DATA_SIZE_MB} MB of random data..."
    
    # Remove old data directory if it exists
    rm -rf "$DATA_DIR"
    mkdir -p "$DATA_DIR"
    
    # Create random binary files (split into 10MB chunks for efficiency)
    CHUNK_SIZE=10  # MB per file
    NUM_CHUNKS=$((DATA_SIZE_MB / CHUNK_SIZE))
    REMAINDER=$((DATA_SIZE_MB % CHUNK_SIZE))
    
    for i in $(seq 1 $NUM_CHUNKS); do
        dd if=/dev/urandom of="$DATA_DIR/data_$(printf "%03d" $i).bin" bs=1M count=$CHUNK_SIZE 2>/dev/null
    done
    
    # Create remainder file if needed
    if [[ $REMAINDER -gt 0 ]]; then
        dd if=/dev/urandom of="$DATA_DIR/data_remainder.bin" bs=1M count=$REMAINDER 2>/dev/null
    fi
    
    ACTUAL_SIZE=$(du -sm "$DATA_DIR" | cut -f1)
    log "Created ${ACTUAL_SIZE} MB of data in $DATA_DIR"
    
    # Update Dockerfile to include data
    DOCKERFILE_WITH_DATA=$(mktemp)
    trap "rm -f $DOCKERFILE_WITH_DATA" EXIT
    
    cat "$BUILD_DIR/Dockerfile" > "$DOCKERFILE_WITH_DATA"
    cat >> "$DOCKERFILE_WITH_DATA" << 'EOF'

# Add random data files to increase image size
COPY data/ /app/data/
EOF
    
    log "Updated Dockerfile to include data files"
    DOCKERFILE_PATH="$DOCKERFILE_WITH_DATA"
else
    DOCKERFILE_PATH="$BUILD_DIR/Dockerfile"
fi

# Build and push using ACR build
log "Starting ACR build task..."
az acr build \
    --registry "$ACR_NAME" \
    --image "${IMAGE_NAME}:${IMAGE_TAG}" \
    --file "$DOCKERFILE_PATH" \
    "$BUILD_DIR" || error "ACR build failed"

# Clean up data directory if it was created
if [[ $DATA_SIZE_MB -gt 0 ]] && [[ -d "$DATA_DIR" ]]; then
    log "Cleaning up temporary data files..."
    rm -rf "$DATA_DIR"
fi

echo
log "Container build completed successfully!"
log "Image: $FULL_IMAGE_NAME"
echo
log "To create a Batch pool with this image, run:"
log "  ./create-pool.sh -i $FULL_IMAGE_NAME"
