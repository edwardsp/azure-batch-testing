#!/bin/bash
set -e

# Azure Batch Task Script
# This script runs inside the container for each task

START_TIME=$(date +%s)
echo "Task started at $(date)"

# Validate required environment variables
if [[ -z "$STORAGE_ACCOUNT_NAME" ]] || [[ -z "$STORAGE_ACCOUNT_KEY" ]]; then
    echo "ERROR: STORAGE_ACCOUNT_NAME and STORAGE_ACCOUNT_KEY must be set"
    exit 1
fi

if [[ -z "$AZ_BATCH_JOB_ID" ]] || [[ -z "$AZ_BATCH_TASK_ID" ]]; then
    echo "ERROR: AZ_BATCH_JOB_ID and AZ_BATCH_TASK_ID must be set"
    exit 1
fi

# Create rclone configuration for Azure Blob Storage
echo "Configuring rclone for Azure Blob Storage"
RCLONE_CONFIG_DIR="/tmp/rclone-config"
mkdir -p "$RCLONE_CONFIG_DIR"
cat > "$RCLONE_CONFIG_DIR/rclone.conf" << EOF
[azureblob]
type = azureblob
account = ${STORAGE_ACCOUNT_NAME}
key = ${STORAGE_ACCOUNT_KEY}
EOF

# Set rclone config path
export RCLONE_CONFIG="$RCLONE_CONFIG_DIR/rclone.conf"

# Create working directories
WORK_DIR="/tmp/batch-work"
mkdir -p "$WORK_DIR"
cd "$WORK_DIR"

# Download input file
INPUT_FILE="test-data.bin"
DOWNLOAD_START=$(date +%s)
echo "Downloading input file: $INPUT_FILE"

rclone copy "azureblob:input-data/$INPUT_FILE" . --progress

DOWNLOAD_END=$(date +%s)
DOWNLOAD_DURATION=$((DOWNLOAD_END - DOWNLOAD_START))
echo "Download completed in ${DOWNLOAD_DURATION} seconds"

# Verify file size
if [[ -f "$INPUT_FILE" ]]; then
    FILE_SIZE=$(stat -f%z "$INPUT_FILE" 2>/dev/null || stat -c%s "$INPUT_FILE" 2>/dev/null)
    echo "Downloaded file size: $FILE_SIZE bytes"
else
    echo "ERROR: Input file not found after download"
    exit 1
fi

# Simulate processing (compute work)
COMPUTE_START=$(date +%s)
echo "Processing data..."

# Simulate some computation time (e.g., checksum calculation)
if command -v md5sum &> /dev/null; then
    CHECKSUM=$(md5sum "$INPUT_FILE" | awk '{print $1}')
elif command -v md5 &> /dev/null; then
    CHECKSUM=$(md5 -q "$INPUT_FILE")
else
    CHECKSUM="unknown"
fi

COMPUTE_END=$(date +%s)
COMPUTE_DURATION=$((COMPUTE_END - COMPUTE_START))
echo "Processing completed in ${COMPUTE_DURATION} seconds"
echo "File checksum: $CHECKSUM"

# Create output file with task metadata and timings
OUTPUT_FILE="result-${AZ_BATCH_JOB_ID}-${AZ_BATCH_TASK_ID}.json"
END_TIME=$(date +%s)
TOTAL_DURATION=$((END_TIME - START_TIME))

cat > "$OUTPUT_FILE" << EOF
{
  "job_id": "${AZ_BATCH_JOB_ID}",
  "task_id": "${AZ_BATCH_TASK_ID}",
  "hostname": "$(hostname)",
  "start_time": "${START_TIME}",
  "end_time": "${END_TIME}",
  "total_duration_seconds": ${TOTAL_DURATION},
  "timings": {
    "download_seconds": ${DOWNLOAD_DURATION},
    "compute_seconds": ${COMPUTE_DURATION}
  },
  "input_file": {
    "name": "${INPUT_FILE}",
    "size_bytes": ${FILE_SIZE},
    "checksum_md5": "${CHECKSUM}"
  },
  "status": "completed",
  "timestamp": "$(date -u +"%Y-%m-%dT%H:%M:%SZ")"
}
EOF

echo "Created output file: $OUTPUT_FILE"
cat "$OUTPUT_FILE"

# Upload output file
UPLOAD_START=$(date +%s)
echo "Uploading results to output-data container"

rclone copy "$OUTPUT_FILE" "azureblob:output-data/" --progress

UPLOAD_END=$(date +%s)
UPLOAD_DURATION=$((UPLOAD_END - UPLOAD_START))
echo "Upload completed in ${UPLOAD_DURATION} seconds"

# Clean up
cd /
rm -rf "$WORK_DIR"

echo "Task completed successfully at $(date)"
echo "Total execution time: ${TOTAL_DURATION} seconds"
