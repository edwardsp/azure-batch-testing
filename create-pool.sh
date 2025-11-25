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
TASK_SLOTS_PER_NODE=1
ENABLE_LOGGING=true
SKIP_POOL_IMAGE=false

usage() {
    cat << EOF
Usage: $0 [options]

Options:
    -p, --pool-id       Pool ID (default: htc-pool)
    -i, --image         Container image (default: \${ACR_LOGIN_SERVER}/batch-task:latest)
    -v, --vm-size       VM size (default: $VM_SIZE)
    -n, --node-count    Number of nodes (default: $NODE_COUNT)
    -s, --slots         Task slots per node (default: 1)
    --no-logging        Disable Log Analytics logging (default: enabled)
    --skip-pool-image   Don't specify image in pool config (default: false)
    -h, --help          Show this help message

Example:
    $0 -p mypool -n 5 -v Standard_F4s_v2
    
Example (reproduce 8 pulls per node):
    $0 -p test-pool -n 2 -s 8 -v Standard_D8s_v3 --skip-pool-image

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
        -s|--slots)
            TASK_SLOTS_PER_NODE="$2"
            shift 2
            ;;
        --no-logging)
            ENABLE_LOGGING=false
            shift
            ;;
        --skip-pool-image)
            SKIP_POOL_IMAGE=true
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
log "  Task Slots Per Node: $TASK_SLOTS_PER_NODE"
log "  Logging Enabled: $ENABLE_LOGGING"
log "  Skip Pool Image: $SKIP_POOL_IMAGE"
echo

# Set Batch account context
az batch account login \
    --name "$BATCH_ACCOUNT_NAME" \
    --resource-group "$AZURE_RESOURCE_GROUP" || error "Failed to login to Batch account"

# Upload logging scripts to blob storage if logging is enabled
if [[ "$ENABLE_LOGGING" == true ]]; then
    log "Uploading logging scripts to blob storage..."
    
    # Generate start-fluent-bit.sh script
    log "Generating logging scripts with managed identity support..."
    
    # Get managed identity client ID from environment
    if [[ -z "$MANAGED_IDENTITY_CLIENT_ID" ]]; then
        error "MANAGED_IDENTITY_CLIENT_ID not set in environment"
    fi
    
    # Create token refresh Python script
    cat > refresh-token.py << PYTHON_EOF
#!/usr/bin/env python3
import urllib.request
import json
import time
import sys
from datetime import datetime

# Ensure unbuffered output
sys.stdout = open(sys.stdout.fileno(), 'w', buffering=1)
sys.stderr = open(sys.stderr.fileno(), 'w', buffering=1)

# Azure Instance Metadata Service endpoint for managed identity
IMDS_ENDPOINT = "http://169.254.169.254/metadata/identity/oauth2/token"
TOKEN_FILE = "/var/run/fluent-bit-token"
RESOURCE = "https://monitor.azure.com/"
CLIENT_ID = "${MANAGED_IDENTITY_CLIENT_ID}"  # User-assigned identity client ID

def get_token():
    """Get managed identity token from IMDS"""
    params = f"api-version=2018-02-01&resource={RESOURCE}&client_id={CLIENT_ID}"
    url = f"{IMDS_ENDPOINT}?{params}"
    
    print(f"[{datetime.now()}] Requesting token from IMDS...", flush=True)
    req = urllib.request.Request(url)
    req.add_header("Metadata", "true")
    
    try:
        with urllib.request.urlopen(req, timeout=10) as response:
            data = json.loads(response.read().decode())
            print(f"[{datetime.now()}] Token received successfully", flush=True)
            return data["access_token"]
    except Exception as e:
        print(f"[{datetime.now()}] Error getting token: {e}", file=sys.stderr, flush=True)
        return None

def write_token(token):
    """Write token to file that Fluent Bit can read"""
    try:
        with open(TOKEN_FILE, 'w') as f:
            f.write(f"Bearer {token}")
        print(f"[{datetime.now()}] Token written to {TOKEN_FILE}", flush=True)
        return True
    except Exception as e:
        print(f"[{datetime.now()}] Error writing token: {e}", file=sys.stderr, flush=True)
        return False

def main():
    print(f"[{datetime.now()}] Starting token refresh service with CLIENT_ID={CLIENT_ID}", flush=True)
    
    while True:
        token = get_token()
        if token:
            write_token(token)
            # Refresh every 45 minutes (tokens valid for 1 hour)
            print(f"[{datetime.now()}] Sleeping for 45 minutes...", flush=True)
            time.sleep(2700)
        else:
            print(f"[{datetime.now()}] Failed to get token, retrying in 60s...", flush=True)
            time.sleep(60)

if __name__ == "__main__":
    main()
PYTHON_EOF
    
    chmod +x refresh-token.py
    
    # Create main start script
    cat > start-fluent-bit.sh << 'SCRIPT_EOF'
#!/bin/bash
set -e

echo "[start-fluent-bit] Starting Fluent Bit setup with managed identity..."

# Function to wait for apt locks with aggressive retry
wait_for_apt() {
    local max_wait=600  # Increase timeout to 10 minutes
    local elapsed=0
    local kill_attempted=false
    
    while [ $elapsed -lt $max_wait ]; do
        if ! sudo fuser /var/lib/dpkg/lock-frontend >/dev/null 2>&1 && \
           ! sudo fuser /var/lib/apt/lists/lock >/dev/null 2>&1 && \
           ! sudo fuser /var/lib/dpkg/lock >/dev/null 2>&1; then
            echo "[start-fluent-bit] Package manager is available"
            return 0
        fi
        
        # After 5 minutes, try to kill unattended-upgrade processes
        if [ $elapsed -eq 300 ] && [ "$kill_attempted" = false ]; then
            echo "[start-fluent-bit] Attempting to stop unattended-upgrade..."
            sudo killall -9 unattended-upgrade apt apt-get 2>/dev/null || true
            sudo rm -f /var/lib/dpkg/lock-frontend /var/lib/dpkg/lock /var/lib/apt/lists/lock 2>/dev/null || true
            sudo dpkg --configure -a 2>/dev/null || true
            kill_attempted=true
            sleep 5
            continue
        fi
        
        echo "[start-fluent-bit] Waiting for package manager... ($elapsed/$max_wait seconds)"
        sleep 10
        elapsed=$((elapsed + 10))
    done
    
    if [ $elapsed -ge $max_wait ]; then
        echo "[start-fluent-bit] ERROR: Timeout waiting for package manager locks"
        return 1
    fi
    
    return 0
}

# Wait for apt to be available
echo "[start-fluent-bit] Waiting for package manager locks..."
wait_for_apt || exit 1

# Detect Ubuntu codename
UBUNTU_CODENAME=$(lsb_release -cs)
echo "[start-fluent-bit] Detected Ubuntu codename: $UBUNTU_CODENAME"

# Install Fluent Bit
echo "[start-fluent-bit] Installing Fluent Bit..."
curl https://packages.fluentbit.io/fluentbit.key | sudo gpg --dearmor -o /usr/share/keyrings/fluentbit-keyring.gpg
echo "deb [signed-by=/usr/share/keyrings/fluentbit-keyring.gpg] https://packages.fluentbit.io/ubuntu/${UBUNTU_CODENAME} ${UBUNTU_CODENAME} main" | sudo tee /etc/apt/sources.list.d/fluent-bit.list

# Retry apt-get commands with wait between attempts
retry_apt() {
    local max_retries=5
    local retry=0
    while [ $retry -lt $max_retries ]; do
        if "$@"; then
            return 0
        fi
        retry=$((retry + 1))
        if [ $retry -lt $max_retries ]; then
            echo "[start-fluent-bit] Command failed, waiting 30s before retry $retry/$max_retries..."
            sleep 30
            # Try to clear locks again
            sudo killall -9 unattended-upgrade apt apt-get dpkg 2>/dev/null || true
            sudo rm -f /var/lib/dpkg/lock-frontend /var/lib/dpkg/lock /var/lib/apt/lists/lock 2>/dev/null || true
            sudo dpkg --configure -a 2>/dev/null || true
            sleep 10
        fi
    done
    echo "[start-fluent-bit] ERROR: Command failed after $max_retries attempts"
    return 1
}

retry_apt sudo apt-get update || exit 1
retry_apt sudo apt-get install -y fluent-bit python3-pip jq || exit 1

# Configure Docker daemon to limit concurrent pulls
echo "[start-fluent-bit] Configuring Docker daemon to limit concurrent downloads..."
DOCKER_DAEMON_JSON="/etc/docker/daemon.json"

# Read existing config or create empty object
if [ -f "$DOCKER_DAEMON_JSON" ]; then
    EXISTING_CONFIG=$(sudo cat "$DOCKER_DAEMON_JSON")
else
    EXISTING_CONFIG="{}"
fi

# Add max-concurrent-downloads setting (default is 3, set to 1 to serialize pulls)
NEW_CONFIG=$(echo "$EXISTING_CONFIG" | jq '. + {"max-concurrent-downloads": 1}')
echo "$NEW_CONFIG" | sudo tee "$DOCKER_DAEMON_JSON" > /dev/null

echo "[start-fluent-bit] Docker daemon configuration updated:"
sudo cat "$DOCKER_DAEMON_JSON"

# Restart Docker to apply changes
echo "[start-fluent-bit] Restarting Docker daemon..."
sudo systemctl restart docker
sleep 5

# Verify Docker is running
if sudo systemctl is-active --quiet docker; then
    echo "[start-fluent-bit] Docker daemon restarted successfully with max-concurrent-downloads=1"
else
    echo "[start-fluent-bit] ERROR: Docker daemon failed to restart"
    sudo systemctl status docker
    exit 1
fi

# Install Python requests for token refresh
echo "[start-fluent-bit] Installing Python dependencies..."
sudo pip3 install --break-system-packages requests 2>/dev/null || sudo pip3 install requests

# Copy refresh token script
sudo cp refresh-token.py /usr/local/bin/refresh-token.py
sudo chmod +x /usr/local/bin/refresh-token.py

# Create directory for Fluent Bit configuration
echo "[start-fluent-bit] Creating Fluent Bit configuration directory..."
sudo mkdir -p /etc/fluent-bit
echo "[start-fluent-bit] Configuration directory created"

# Create Lua script to preserve original event timestamp
sudo tee /etc/fluent-bit/preserve_timestamp.lua > /dev/null << 'LUA_EOF'
function preserve_timestamp(tag, timestamp, record)
    -- Convert Fluent Bit timestamp (seconds since epoch) to ISO8601 format
    -- timestamp is a Lua number (seconds.nanoseconds)
    local sec = math.floor(timestamp)
    local nsec = math.floor((timestamp - sec) * 1000000000)
    local msec = math.floor(nsec / 1000000)
    
    -- Format as ISO8601 with milliseconds: YYYY-MM-DDTHH:MM:SS.sssZ
    record["event_time"] = os.date("!%Y-%m-%dT%H:%M:%S", sec) .. string.format(".%03dZ", msec)
    
    return 2, timestamp, record
end
LUA_EOF

# Create wrapper script for Fluent Bit with dynamic token injection
sudo tee /usr/local/bin/fluent-bit-with-auth.sh > /dev/null << 'WRAPPER_EOF'
#!/bin/bash
TOKEN_FILE="/var/run/fluent-bit-token"
CONFIG_FILE="/etc/fluent-bit/fluent-bit.conf"
LOG_FILE="/var/log/fluent-bit-wrapper.log"

exec >> "$LOG_FILE" 2>&1

echo "[$(date)] Starting Fluent Bit wrapper..."
echo "[$(date)] DCE_HOST: ${DCE_HOST}"
echo "[$(date)] DCR_IMMUTABLE_ID: ${DCR_IMMUTABLE_ID}"

# Wait for token file to exist
echo "[$(date)] Waiting for authentication token..."
timeout=60
elapsed=0
while [ ! -f "$TOKEN_FILE" ]; do
    if [ $elapsed -ge $timeout ]; then
        echo "[$(date)] ERROR: Timeout waiting for token file"
        exit 1
    fi
    sleep 2
    elapsed=$((elapsed + 2))
done

echo "[$(date)] Token file found"
echo "[$(date)] Token content: $(cat "$TOKEN_FILE" | head -c 50)..."

# Function to update config with current token
update_config() {
    echo "[$(date)] Updating Fluent Bit configuration..."
    local auth_token
    auth_token=$(cat "$TOKEN_FILE")
    
    if [ -z "$auth_token" ]; then
        echo "[$(date)] ERROR: Token is empty!"
        return 1
    fi
    
    echo "[$(date)] Creating config with DCE_HOST=${DCE_HOST} and DCR_IMMUTABLE_ID=${DCR_IMMUTABLE_ID}"
    
    cat > "$CONFIG_FILE" <<'FBEOF'
[SERVICE]
    Flush        5
    Daemon       Off
    Log_Level    info
    Log_File     /var/log/fluent-bit.log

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

[FILTER]
    Name              record_modifier
    Match             docker.*
    Allowlist_key     batch_job_id
    Allowlist_key     batch_task_id
    Allowlist_key     batch_pool_id
    Allowlist_key     log
    Allowlist_key     source
    Allowlist_key     container_id
    Allowlist_key     container_name
    Allowlist_key     event_time

[FILTER]
    Name      lua
    Match     docker.*
    script    /etc/fluent-bit/preserve_timestamp.lua
    call      preserve_timestamp

[OUTPUT]
    Name              http
    Match             docker.*
FBEOF
    echo "    Host              ${DCE_HOST}" >> "$CONFIG_FILE"
    echo "    Port              443" >> "$CONFIG_FILE"
    echo "    URI               /dataCollectionRules/${DCR_IMMUTABLE_ID}/streams/Custom-BatchContainerLogs_CL?api-version=2023-01-01" >> "$CONFIG_FILE"
    cat >> "$CONFIG_FILE" <<'FBEOF'
    Format            json
    tls               On
    tls.verify        On
    Header            Content-Type application/json
FBEOF
    echo "    Header            Authorization ${auth_token}" >> "$CONFIG_FILE"
    echo "[$(date)] Configuration written to $CONFIG_FILE"
    return 0
}

# Initial config creation
if ! update_config; then
    echo "[$(date)] ERROR: Failed to create initial configuration"
    exit 1
fi

echo "[$(date)] Starting Fluent Bit..."
# Start Fluent Bit and keep it running
/opt/fluent-bit/bin/fluent-bit -c /etc/fluent-bit/fluent-bit.conf &
FB_PID=$!
echo "[$(date)] Fluent Bit started with PID $FB_PID"

# Wait a moment and check if it's still running
sleep 3
if ! kill -0 $FB_PID 2>/dev/null; then
    echo "[$(date)] ERROR: Fluent Bit exited immediately!"
    echo "[$(date)] Fluent Bit log:"
    tail -20 /var/log/fluent-bit.log 2>/dev/null || echo "No log file"
    exit 1
fi

echo "[$(date)] Fluent Bit is running, monitoring for token changes..."

# Monitor for token changes
while true; do
    if ! kill -0 $FB_PID 2>/dev/null; then
        echo "[$(date)] Fluent Bit process died, restarting..."
        update_config
        /opt/fluent-bit/bin/fluent-bit -c /etc/fluent-bit/fluent-bit.conf &
        FB_PID=$!
        echo "[$(date)] Fluent Bit restarted with PID $FB_PID"
        sleep 3
        continue
    fi
    
    # Wait for token file changes
    inotifywait -e modify -t 2700 "$TOKEN_FILE" 2>/dev/null
    if [ $? -eq 0 ]; then
        echo "[$(date)] Token file modified, restarting Fluent Bit..."
        kill $FB_PID 2>/dev/null || true
        wait $FB_PID 2>/dev/null || true
        update_config
        /opt/fluent-bit/bin/fluent-bit -c /etc/fluent-bit/fluent-bit.conf &
        FB_PID=$!
        echo "[$(date)] Fluent Bit restarted with PID $FB_PID"
        sleep 3
    fi
done
WRAPPER_EOF

sudo chmod +x /usr/local/bin/fluent-bit-with-auth.sh

# Install inotify-tools for token monitoring
retry_apt sudo apt-get install -y inotify-tools || exit 1

# Create systemd service for token refresh
echo "[start-fluent-bit] Creating token refresh service..."
sudo tee /etc/systemd/system/fluent-bit-token-refresh.service > /dev/null << 'TOKENSERVICE_EOF'
[Unit]
Description=Fluent Bit Token Refresh Service
Before=fluent-bit.service

[Service]
Type=simple
ExecStart=/usr/bin/python3 /usr/local/bin/refresh-token.py
Restart=always
RestartSec=10

[Install]
WantedBy=multi-user.target
TOKENSERVICE_EOF

# Create systemd service for Fluent Bit
echo "[start-fluent-bit] Creating Fluent Bit service..."
sudo tee /etc/systemd/system/fluent-bit.service > /dev/null << FBSERVICE_EOF
[Unit]
Description=Fluent Bit with Managed Identity Auth
After=network.target fluent-bit-token-refresh.service
Requires=fluent-bit-token-refresh.service

[Service]
Type=simple
Environment="DCE_HOST=${DCE_HOST}"
Environment="DCR_IMMUTABLE_ID=${DCR_IMMUTABLE_ID}"
ExecStart=/usr/local/bin/fluent-bit-with-auth.sh
Restart=always
RestartSec=10

[Install]
WantedBy=multi-user.target
FBSERVICE_EOF

# Start services
echo "[start-fluent-bit] Starting services..."
sudo systemctl daemon-reload
sudo systemctl enable fluent-bit-token-refresh
sudo systemctl start fluent-bit-token-refresh

# Wait for first token
echo "[start-fluent-bit] Waiting for initial token..."
sleep 10

sudo systemctl enable fluent-bit
sudo systemctl start fluent-bit

# Check status
sleep 5
if sudo systemctl is-active --quiet fluent-bit-token-refresh && sudo systemctl is-active --quiet fluent-bit; then
    echo "[start-fluent-bit] Services are running successfully"
    
    # Check if token file exists
    if [ -f /var/run/fluent-bit-token ]; then
        echo "[start-fluent-bit] Token file exists"
    else
        echo "[start-fluent-bit] WARNING: Token file does not exist yet!"
        echo "[start-fluent-bit] Token refresh service logs:"
        sudo journalctl -u fluent-bit-token-refresh --no-pager -n 50
        echo "[start-fluent-bit] Checking if IMDS endpoint is accessible..."
        curl -s -H "Metadata:true" "http://169.254.169.254/metadata/instance?api-version=2021-02-01" > /dev/null && echo "IMDS accessible" || echo "IMDS not accessible"
    fi
    
    # Verify Fluent Bit is actually listening on port 24224
    sleep 2
    if sudo ss -tlnp | grep -q ':24224'; then
        echo "[start-fluent-bit] Fluent Bit is listening on port 24224"
    else
        echo "[start-fluent-bit] WARNING: Fluent Bit service is active but not listening on port 24224!"
        echo "[start-fluent-bit] Checking process status..."
        sudo ps aux | grep fluent-bit | grep -v grep || echo "No fluent-bit process found"
        echo "[start-fluent-bit] Checking wrapper log..."
        sudo tail -30 /var/log/fluent-bit-wrapper.log 2>/dev/null || echo "No wrapper log"
        echo "[start-fluent-bit] Checking fluent-bit log..."
        sudo tail -30 /var/log/fluent-bit.log 2>/dev/null || echo "No fluent-bit log"
    fi
else
    echo "[start-fluent-bit] ERROR: Service startup failed"
    sudo systemctl status fluent-bit-token-refresh
    sudo systemctl status fluent-bit
    exit 1
fi

echo "[start-fluent-bit] Setup complete!"
SCRIPT_EOF

    chmod +x start-fluent-bit.sh
    log "Scripts generated successfully"
    
    # Check if scripts exist
    if [[ ! -f "start-fluent-bit.sh" ]] || [[ ! -f "refresh-token.py" ]]; then
        error "Generated scripts not found"
    fi
    
    # Get Log Analytics workspace details
    if [[ -z "$LOG_ANALYTICS_WORKSPACE" ]]; then
        error "LOG_ANALYTICS_WORKSPACE not set in environment"
    fi
    
    log "Using Data Collection Rule for managed identity authentication..."
    if [[ -z "$DCE_HOST" ]] || [[ -z "$DCR_IMMUTABLE_ID" ]]; then
        error "DCE_HOST and DCR_IMMUTABLE_ID must be set in environment (run deploy.sh with latest version)"
    fi
    
    # Create scripts container if it doesn't exist
    az storage container create \
        --name "scripts" \
        --account-name "$STORAGE_ACCOUNT_NAME" \
        --account-key "$STORAGE_ACCOUNT_KEY" \
        --output none 2>/dev/null || true
    
    # Upload both scripts
    az storage blob upload \
        --container-name "scripts" \
        --name "start-fluent-bit.sh" \
        --file "start-fluent-bit.sh" \
        --account-name "$STORAGE_ACCOUNT_NAME" \
        --account-key "$STORAGE_ACCOUNT_KEY" \
        --overwrite \
        --output none || error "Failed to upload start-fluent-bit.sh"
    
    az storage blob upload \
        --container-name "scripts" \
        --name "refresh-token.py" \
        --file "refresh-token.py" \
        --account-name "$STORAGE_ACCOUNT_NAME" \
        --account-key "$STORAGE_ACCOUNT_KEY" \
        --overwrite \
        --output none || error "Failed to upload refresh-token.py"
    
    # Generate SAS URLs for both scripts (valid for 1 year)
    EXPIRY_DATE=$(date -u -d "1 year" '+%Y-%m-%dT%H:%MZ' 2>/dev/null || date -u -v+1y '+%Y-%m-%dT%H:%MZ' 2>/dev/null)
    
    SCRIPT_SAS_URL=$(az storage blob generate-sas \
        --container-name "scripts" \
        --name "start-fluent-bit.sh" \
        --account-name "$STORAGE_ACCOUNT_NAME" \
        --account-key "$STORAGE_ACCOUNT_KEY" \
        --permissions r \
        --expiry "$EXPIRY_DATE" \
        --full-uri \
        -o tsv) || error "Failed to generate SAS URL for start-fluent-bit.sh"
    
    PYTHON_SCRIPT_SAS_URL=$(az storage blob generate-sas \
        --container-name "scripts" \
        --name "refresh-token.py" \
        --account-name "$STORAGE_ACCOUNT_NAME" \
        --account-key "$STORAGE_ACCOUNT_KEY" \
        --permissions r \
        --expiry "$EXPIRY_DATE" \
        --full-uri \
        -o tsv) || error "Failed to generate SAS URL for refresh-token.py"
    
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
      },
      {
        "httpUrl": "$PYTHON_SCRIPT_SAS_URL",
        "filePath": "refresh-token.py"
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
        "name": "DCE_HOST",
        "value": "$DCE_HOST"
      },
      {
        "name": "DCR_IMMUTABLE_ID",
        "value": "$DCR_IMMUTABLE_ID"
      }
    ]
  },
EOF
)
fi

# Create pool configuration JSON
# Note: Managed identity will be assigned after pool creation using az resource update

# Build container image names array
if [[ "$SKIP_POOL_IMAGE" == true ]]; then
    CONTAINER_IMAGE_NAMES=""
    log "Pool will NOT pre-pull container images (testing multiple pulls scenario)"
else
    CONTAINER_IMAGE_NAMES="\"$IMAGE_NAME\""
    log "Pool will pre-pull container image: $IMAGE_NAME"
fi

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
        $CONTAINER_IMAGE_NAMES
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
  "taskSlotsPerNode": $TASK_SLOTS_PER_NODE,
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

# Create ARM template for pool with managed identity
if [[ "$ENABLE_LOGGING" == true ]] && [[ -n "$MANAGED_IDENTITY_ID" ]]; then
    log "Creating pool using ARM template with managed identity..."
    
    # Build start task section for ARM
    if [[ -n "$START_TASK_JSON" ]]; then
        # Convert the Batch JSON format to ARM format
        START_TASK_ARM=$(cat << EOF
        "startTask": {
          "commandLine": "/bin/bash -c 'chmod +x start-fluent-bit.sh && ./start-fluent-bit.sh'",
          "resourceFiles": [
            {
              "httpUrl": "$SCRIPT_SAS_URL",
              "filePath": "start-fluent-bit.sh"
            },
            {
              "httpUrl": "$PYTHON_SCRIPT_SAS_URL",
              "filePath": "refresh-token.py"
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
              "name": "DCE_HOST",
              "value": "$DCE_HOST"
            },
            {
              "name": "DCR_IMMUTABLE_ID",
              "value": "$DCR_IMMUTABLE_ID"
            }
          ]
        },
EOF
)
    else
        START_TASK_ARM=""
    fi
    
    # Create ARM template
    ARM_TEMPLATE=$(mktemp)
    cat > "$ARM_TEMPLATE" << EOF
{
  "\$schema": "https://schema.management.azure.com/schemas/2019-04-01/deploymentTemplate.json#",
  "contentVersion": "1.0.0.0",
  "parameters": {},
  "resources": [
    {
      "type": "Microsoft.Batch/batchAccounts/pools",
      "apiVersion": "2023-05-01",
      "name": "$BATCH_ACCOUNT_NAME/$POOL_ID",
      "properties": {
        "vmSize": "$VM_SIZE",
        "interNodeCommunication": "Disabled",
        "taskSlotsPerNode": $TASK_SLOTS_PER_NODE,
        "taskSchedulingPolicy": {
          "nodeFillType": "Spread"
        },
        "deploymentConfiguration": {
          "virtualMachineConfiguration": {
            "imageReference": {
              "publisher": "microsoft-azure-batch",
              "offer": "ubuntu-server-container",
              "sku": "20-04-lts",
              "version": "latest"
            },
            "containerConfiguration": {
              "type": "DockerCompatible",
              "containerImageNames": [
                $CONTAINER_IMAGE_NAMES
              ],
              "containerRegistries": [
                {
                  "registryServer": "$ACR_LOGIN_SERVER",
                  "username": "$ACR_USERNAME",
                  "password": "$ACR_PASSWORD"
                }
              ]
            },
            "nodeAgentSkuId": "batch.node.ubuntu 20.04"
          }
        },
        $START_TASK_ARM
        "scaleSettings": {
          "fixedScale": {
            "targetDedicatedNodes": $NODE_COUNT,
            "targetLowPriorityNodes": 0
          }
        }
      },
      "identity": {
        "type": "UserAssigned",
        "userAssignedIdentities": {
          "$MANAGED_IDENTITY_ID": {}
        }
      }
    }
  ]
}
EOF
    
    trap "rm -f $POOL_CONFIG_FILE $ARM_TEMPLATE" EXIT
    
    log "Deploying pool via ARM template..."
    DEPLOYMENT_NAME="pool-${POOL_ID}-$(date +%s)"
    
    az deployment group create \
        --resource-group "$AZURE_RESOURCE_GROUP" \
        --name "$DEPLOYMENT_NAME" \
        --template-file "$ARM_TEMPLATE" \
        --output none || error "Failed to deploy pool via ARM template"
    
    log "Pool created successfully with managed identity!"
    
    # Verify the identity was assigned
    log "Verifying managed identity assignment..."
    POOL_IDENTITY=$(az batch pool show \
        --pool-id "$POOL_ID" \
        --query "identity" -o json 2>/dev/null || echo "{}")
    
    if echo "$POOL_IDENTITY" | grep -q "UserAssigned"; then
        log "User-assigned managed identity verified successfully!"
    else
        warn "Could not verify managed identity assignment"
    fi
else
    # Create pool without managed identity using standard Batch API
    log "Creating pool (this may take several minutes)..."
    az batch pool create \
        --json-file "$POOL_CONFIG_FILE" || error "Failed to create pool"
    
    log "Pool created successfully!"
fi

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
