#!/bin/bash
set -e

# Setup Blob Storage Script
# Creates a test file and uploads it to Azure Storage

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

# Check if environment is sourced
if [[ -z "$STORAGE_ACCOUNT_NAME" ]] || [[ -z "$STORAGE_ACCOUNT_KEY" ]]; then
    error "Environment not configured. Run: source batch-env.sh"
fi

# Default values
FILE_SIZE_MB=1024
OUTPUT_FILE="test-data.bin"
CONTAINER_NAME="input-data"

usage() {
    cat << EOF
Usage: $0 [options]

Options:
    -s, --size          File size in MB (default: 1024 = 1GB)
    -f, --file          Output filename (default: test-data.bin)
    -c, --container     Container name (default: input-data)
    -h, --help          Show this help message

Example:
    $0 -s 2048 -f large-test.bin

EOF
    exit 1
}

# Parse arguments
while [[ $# -gt 0 ]]; do
    case $1 in
        -s|--size)
            FILE_SIZE_MB="$2"
            shift 2
            ;;
        -f|--file)
            OUTPUT_FILE="$2"
            shift 2
            ;;
        -c|--container)
            CONTAINER_NAME="$2"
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

log "Creating test data file: $OUTPUT_FILE"
log "  Size: ${FILE_SIZE_MB} MB"
log "  Container: $CONTAINER_NAME"
echo

# Create temporary file
TEMP_FILE=$(mktemp)
trap "rm -f $TEMP_FILE" EXIT

# Generate random data
log "Generating random data (this may take a few minutes)..."
dd if=/dev/urandom of="$TEMP_FILE" bs=1M count="$FILE_SIZE_MB" status=progress 2>&1 || error "Failed to generate random data"

echo
log "File generated successfully"
FILE_SIZE=$(stat -f%z "$TEMP_FILE" 2>/dev/null || stat -c%s "$TEMP_FILE" 2>/dev/null)
FILE_SIZE_GB=$(echo "scale=2; $FILE_SIZE / 1073741824" | bc)
log "  Actual size: $FILE_SIZE bytes (${FILE_SIZE_GB} GB)"

# Calculate MD5 checksum
log "Calculating checksum..."
if command -v md5sum &> /dev/null; then
    CHECKSUM=$(md5sum "$TEMP_FILE" | awk '{print $1}')
elif command -v md5 &> /dev/null; then
    CHECKSUM=$(md5 -q "$TEMP_FILE")
else
    CHECKSUM="unknown"
fi
log "  MD5: $CHECKSUM"

# Upload to Azure Storage
log "Uploading to Azure Storage..."
az storage blob upload \
    --account-name "$STORAGE_ACCOUNT_NAME" \
    --account-key "$STORAGE_ACCOUNT_KEY" \
    --container-name "$CONTAINER_NAME" \
    --name "$OUTPUT_FILE" \
    --file "$TEMP_FILE" \
    --overwrite \
    --output none || error "Failed to upload file"

echo
log "Upload completed successfully!"
log "  Storage Account: $STORAGE_ACCOUNT_NAME"
log "  Container: $CONTAINER_NAME"
log "  Blob: $OUTPUT_FILE"
echo

# Verify upload
log "Verifying upload..."
BLOB_SIZE=$(az storage blob show \
    --account-name "$STORAGE_ACCOUNT_NAME" \
    --account-key "$STORAGE_ACCOUNT_KEY" \
    --container-name "$CONTAINER_NAME" \
    --name "$OUTPUT_FILE" \
    --query properties.contentLength -o tsv)

if [[ "$BLOB_SIZE" -eq "$FILE_SIZE" ]]; then
    log "Verification successful! Blob size matches: $BLOB_SIZE bytes"
else
    error "Verification failed! Size mismatch: Local=$FILE_SIZE, Blob=$BLOB_SIZE"
fi

echo
log "Setup complete! The test data is ready for batch processing."
