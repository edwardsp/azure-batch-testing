#!/bin/bash
set -e

# Download Results Script
# Downloads output files from Azure Storage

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
if [[ -z "$STORAGE_ACCOUNT_NAME" ]]; then
    error "Environment not configured. Run: source batch-env.sh"
fi

# Default values
JOB_ID=""
OUTPUT_DIR="./results"
CONTAINER_NAME="output-data"

usage() {
    cat << EOF
Usage: $0 [options]

Optional:
    -j, --job-id        Job ID (filters results by job, optional)
    -o, --output-dir    Output directory (default: ./results)
    -c, --container     Container name (default: output-data)
    -h, --help          Show this help message

Example:
    $0 -j myjob -o ./my-results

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
        -o|--output-dir)
            OUTPUT_DIR="$2"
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

log "Downloading results from Azure Storage"
log "  Container: $CONTAINER_NAME"
log "  Output directory: $OUTPUT_DIR"
if [[ -n "$JOB_ID" ]]; then
    log "  Filter by job: $JOB_ID"
fi
echo

# Create output directory
mkdir -p "$OUTPUT_DIR"

# Download blobs
if [[ -n "$JOB_ID" ]]; then
    # Download only files for specific job
    log "Downloading results for job: $JOB_ID"
    az storage blob download-batch \
        --account-name "$STORAGE_ACCOUNT_NAME" \
        --account-key "$STORAGE_ACCOUNT_KEY" \
        --source "$CONTAINER_NAME" \
        --destination "$OUTPUT_DIR" \
        --pattern "result-${JOB_ID}-*.json" || error "Failed to download results"
else
    # Download all files
    log "Downloading all results..."
    az storage blob download-batch \
        --account-name "$STORAGE_ACCOUNT_NAME" \
        --account-key "$STORAGE_ACCOUNT_KEY" \
        --source "$CONTAINER_NAME" \
        --destination "$OUTPUT_DIR" || error "Failed to download results"
fi

echo
log "Download completed successfully!"

# Count files
FILE_COUNT=$(find "$OUTPUT_DIR" -type f -name "*.json" | wc -l)
log "Downloaded $FILE_COUNT result files to: $OUTPUT_DIR"

# Show summary statistics if jq is available
if command -v jq &> /dev/null && [[ $FILE_COUNT -gt 0 ]]; then
    echo
    log "Summary Statistics:"
    
    TOTAL_DURATION=0
    MIN_DURATION=999999
    MAX_DURATION=0
    COUNT=0
    
    for file in "$OUTPUT_DIR"/result-*.json; do
        if [[ -f "$file" ]]; then
            DURATION=$(jq -r '.total_duration_seconds' "$file" 2>/dev/null || echo "0")
            TOTAL_DURATION=$((TOTAL_DURATION + DURATION))
            COUNT=$((COUNT + 1))
            
            if [[ $DURATION -lt $MIN_DURATION ]]; then
                MIN_DURATION=$DURATION
            fi
            if [[ $DURATION -gt $MAX_DURATION ]]; then
                MAX_DURATION=$DURATION
            fi
        fi
    done
    
    if [[ $COUNT -gt 0 ]]; then
        AVG_DURATION=$((TOTAL_DURATION / COUNT))
        echo "  Total tasks: $COUNT"
        echo "  Average duration: ${AVG_DURATION}s"
        echo "  Min duration: ${MIN_DURATION}s"
        echo "  Max duration: ${MAX_DURATION}s"
        echo "  Total compute time: ${TOTAL_DURATION}s"
    fi
fi

echo
log "View individual results:"
log "  cat $OUTPUT_DIR/result-*.json | jq ."
