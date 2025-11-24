# Azure Batch Container Logging Architecture

## Overview

This solution implements **transparent container logging** for Azure Batch workloads, streaming logs to Azure Monitor Log Analytics with managed identity authentication. Container applications require no code changes - logs written to stdout/stderr are automatically captured, enriched with Batch metadata, and ingested to Log Analytics for centralized querying and analysis.

## Architecture Components

```
┌─────────────────────────────────────────────────────────────────┐
│                      Azure Batch Pool Node                      │
├─────────────────────────────────────────────────────────────────┤
│                                                                 │
│  ┌──────────────────────────────────────────────────────────┐  │
│  │ Container Task (User Code)                               │  │
│  │ - Writes to stdout/stderr normally                       │  │
│  │ - No logging configuration required                      │  │
│  └────────────────┬─────────────────────────────────────────┘  │
│                   │ stdout/stderr                               │
│                   ▼                                             │
│  ┌──────────────────────────────────────────────────────────┐  │
│  │ Docker Fluentd Log Driver                                │  │
│  │ - Configured via --log-driver=fluentd in task options   │  │
│  │ - Injects metadata labels:                               │  │
│  │   * batch_job_id                                         │  │
│  │   * batch_task_id                                        │  │
│  │   * batch_pool_id                                        │  │
│  │ - Target: localhost:24224                                │  │
│  └────────────────┬─────────────────────────────────────────┘  │
│                   │ Forward protocol                            │
│                   ▼                                             │
│  ┌──────────────────────────────────────────────────────────┐  │
│  │ Fluent Bit 4.0.0                                         │  │
│  │ [INPUT]                                                  │  │
│  │   Name: forward                                          │  │
│  │   Listen: 0.0.0.0:24224                                  │  │
│  │                                                          │  │
│  │ [FILTER] nest - Extract nested attributes               │  │
│  │ [FILTER] modify - Rename fields, add 'source'           │  │
│  │                                                          │  │
│  │ [OUTPUT]                                                 │  │
│  │   Name: http                                             │  │
│  │   Host: {DCE_HOST}                                       │  │
│  │   URI: /dataCollectionRules/{DCR_ID}/streams/...        │  │
│  │   Authorization: Bearer {managed_identity_token}        │  │
│  └────────────────┬─────────────────────────────────────────┘  │
│                   │                                             │
│  ┌──────────────────────────────────────────────────────────┐  │
│  │ Token Refresh Service (systemd)                         │  │
│  │ - Python script: refresh-token.py                       │  │
│  │ - Calls Azure IMDS every 45 minutes                     │  │
│  │ - Resource: https://monitor.azure.com/                  │  │
│  │ - Writes: /var/run/fluent-bit-token                     │  │
│  └──────────────────────────────────────────────────────────┘  │
│                                                                 │
└─────────────────────────────────────────────────────────────────┘
                    │ HTTPS (TLS 1.2+)
                    │ Bearer Token Authentication
                    ▼
┌─────────────────────────────────────────────────────────────────┐
│                  Azure Monitor (Control Plane)                  │
├─────────────────────────────────────────────────────────────────┤
│                                                                 │
│  ┌──────────────────────────────────────────────────────────┐  │
│  │ Data Collection Endpoint (DCE)                           │  │
│  │ - Regional ingestion endpoint                            │  │
│  │ - HTTPS only, validates bearer tokens                    │  │
│  │ - Location: swedencentral-1.ingest.monitor.azure.com    │  │
│  └────────────────┬─────────────────────────────────────────┘  │
│                   │                                             │
│                   ▼                                             │
│  ┌──────────────────────────────────────────────────────────┐  │
│  │ Data Collection Rule (DCR)                               │  │
│  │ - Schema validation                                      │  │
│  │ - Stream: Custom-BatchContainerLogs_CL                   │  │
│  │ - Destination: Log Analytics Workspace                   │  │
│  │ - Access control via RBAC                                │  │
│  └────────────────┬─────────────────────────────────────────┘  │
│                   │                                             │
│                   ▼                                             │
│  ┌──────────────────────────────────────────────────────────┐  │
│  │ Log Analytics Workspace                                  │  │
│  │ - Custom Table: BatchContainerLogs_CL                    │  │
│  │ - Schema (8 columns):                                    │  │
│  │   * TimeGenerated (datetime)                             │  │
│  │   * batch_job_id (string)                                │  │
│  │   * batch_task_id (string)                               │  │
│  │   * batch_pool_id (string)                               │  │
│  │   * log (string) - actual log message                    │  │
│  │   * source (string) - "batch_container"                  │  │
│  │   * Computer (string) - node hostname                    │  │
│  │   * _ResourceId (string) - Azure resource ID             │  │
│  │                                                          │  │
│  │ Query Example:                                           │  │
│  │   BatchContainerLogs_CL                                  │  │
│  │   | where batch_job_id == "my-job"                       │  │
│  │   | order by TimeGenerated desc                          │  │
│  └──────────────────────────────────────────────────────────┘  │
│                                                                 │
└─────────────────────────────────────────────────────────────────┘

┌─────────────────────────────────────────────────────────────────┐
│                   Identity & Access Management                  │
├─────────────────────────────────────────────────────────────────┤
│                                                                 │
│  ┌──────────────────────────────────────────────────────────┐  │
│  │ User-Assigned Managed Identity                           │  │
│  │ - Assigned to Batch pool at creation time                │  │
│  │ - Used by all nodes in the pool                          │  │
│  │ - No secrets or keys stored on nodes                     │  │
│  │ - Tokens obtained via Azure IMDS                         │  │
│  └────────────────┬─────────────────────────────────────────┘  │
│                   │                                             │
│                   ▼                                             │
│  ┌──────────────────────────────────────────────────────────┐  │
│  │ RBAC Role Assignment                                     │  │
│  │ - Role: "Monitoring Metrics Publisher"                   │  │
│  │ - Scope: Data Collection Rule (DCR)                      │  │
│  │ - Assigned to: Managed Identity Principal ID             │  │
│  │ - Allows: Ingestion to DCR's configured streams          │  │
│  └──────────────────────────────────────────────────────────┘  │
│                                                                 │
└─────────────────────────────────────────────────────────────────┘
```

## Key Design Decisions

### 1. **Transparent Logging (No Container Modifications)**
- **Requirement**: Container applications must work without code changes
- **Solution**: Docker fluentd log driver captures stdout/stderr automatically
- **Result**: Existing containers work as-is, no SDK integration needed

### 2. **Managed Identity Authentication (No Secrets)**
- **Requirement**: Security compliance - no workspace keys or secrets
- **Solution**: User-assigned managed identity + RBAC on Data Collection Rule
- **Implementation**:
  - Managed identity assigned to Batch pool via ARM template
  - Token acquired from Azure Instance Metadata Service (IMDS)
  - Token refreshed every 45 minutes before expiration
  - Bearer token sent with each HTTP request to DCE

### 3. **Data Collection Endpoint/Rule (Modern Ingestion)**
- **Why not direct Log Analytics API?**: Requires workspace keys (secrets)
- **Why DCE/DCR?**:
  - Supports managed identity authentication
  - Schema validation at ingestion time
  - Centralized access control via RBAC
  - Future-proof (Microsoft's recommended approach)

### 4. **Metadata Injection**
- **Challenge**: Associate logs with Batch job/task/pool context
- **Solution**: Docker labels + Fluent Bit filters
- **Flow**:
  1. `create-job.sh` adds `--label batch_job_id=xyz` to containerRunOptions
  2. Docker fluentd driver captures labels with log events
  3. Fluent Bit nest/modify filters extract and rename fields
  4. Log Analytics receives structured data with full context

### 5. **Systemd Service Management**
- **Token Refresh Service**: `fluent-bit-token-refresh.service`
  - Runs Python script to acquire tokens from IMDS
  - Writes to `/var/run/fluent-bit-token` (in-memory tmpfs)
  - Restarts automatically on failure
  
- **Fluent Bit Service**: `fluent-bit.service`
  - Depends on token refresh service
  - Wrapper script reads token file and generates config
  - Injects Authorization header dynamically

### 6. **ARM Template Deployment**
- **Why not Azure CLI?**: `az batch pool create` doesn't support identity property
- **Solution**: ARM template deployment via `az deployment group create`
- **Benefits**:
  - Full resource schema support including identity
  - Declarative infrastructure as code
  - Consistent deployments

## Infrastructure Components Created by deploy.sh

1. **Data Collection Endpoint (DCE)**
   - Regional ingestion endpoint
   - Public network access enabled
   - Unique hostname per deployment

2. **Custom Log Table**
   - Created via Log Analytics REST API
   - 8-column schema with datetime + string types
   - Suffix: `_CL` (custom log)

3. **Data Collection Rule (DCR)**
   - Links DCE to Log Analytics workspace
   - Defines stream name: `Custom-BatchContainerLogs_CL`
   - Specifies destination workspace
   - Returns immutable ID for API calls

4. **User-Assigned Managed Identity**
   - Created in same resource group as Batch account
   - Unique name per deployment (with random suffix)
   - Principal ID used for RBAC assignment

5. **RBAC Role Assignment**
   - Role: "Monitoring Metrics Publisher"
   - Scope: Data Collection Rule resource
   - Assignee: Managed identity principal ID
   - Grants permission to ingest data to DCR streams

## Pool Setup Process (create-pool.sh)

1. **Generate Scripts**:
   - `refresh-token.py`: Token acquisition from IMDS
   - `start-fluent-bit.sh`: Start task orchestration script
   - `fluent-bit-with-auth.sh`: Dynamic config generation wrapper

2. **Upload to Blob Storage**:
   - Scripts uploaded to `scripts` container
   - SAS URLs generated for start task download

3. **ARM Template Deployment**:
   - Pool resource with container configuration
   - User-assigned identity attached to pool
   - Environment variables (DCE_HOST, DCR_IMMUTABLE_ID, etc.)
   - Start task downloads and executes setup scripts

4. **Start Task Execution**:
   - Install Fluent Bit and Python dependencies
   - Copy scripts to `/usr/local/bin/`
   - Create systemd service files
   - Start services with dependency ordering
   - Verify token file exists and Fluent Bit listening

## Log Flow

1. **Container Execution**:
   ```bash
   docker run --log-driver=fluentd \
     --log-opt fluentd-address=127.0.0.1:24224 \
     --log-opt labels=batch_job_id,batch_task_id,batch_pool_id \
     --label batch_job_id=myjob \
     --label batch_task_id=task-0001 \
     --label batch_pool_id=mypool \
     myimage:latest
   ```

2. **Docker Fluentd Driver**:
   - Captures stdout/stderr in real-time
   - Formats as Forward protocol messages
   - Attaches labels as nested attributes
   - Sends to localhost:24224

3. **Fluent Bit Processing**:
   ```
   [INPUT] forward -> raw event with attrs.batch_job_id
   [FILTER] nest   -> lift nested attrs to top level
   [FILTER] modify -> rename attrs_* to final field names
   [OUTPUT] http   -> POST to DCE with Bearer token
   ```

4. **Azure Monitor Ingestion**:
   - DCE validates bearer token (checks managed identity)
   - DCR validates schema (8 fields match table)
   - Log Analytics writes to BatchContainerLogs_CL
   - Data available for queries within 1-5 minutes

## Security Features

1. **No Secrets in Configuration**:
   - No workspace keys stored anywhere
   - Tokens obtained dynamically via IMDS
   - Tokens stored in tmpfs (RAM, not disk)
   - Tokens expire after 1 hour

2. **Least Privilege Access**:
   - Managed identity has single role: "Monitoring Metrics Publisher"
   - Role scoped only to specific DCR resource
   - Cannot access other Log Analytics operations
   - No subscription or resource group permissions

3. **TLS Encryption**:
   - All HTTP traffic uses HTTPS (TLS 1.2+)
   - Certificate validation enabled (`tls.verify On`)
   - Azure-managed certificates

4. **Audit Trail**:
   - All ingestion attempts logged by Azure Monitor
   - Token acquisition logged by IMDS
   - Fluent Bit logs show HTTP responses

## Query Examples

### View recent logs for a specific job:
```kql
BatchContainerLogs_CL
| where batch_job_id == "myjob"
| where TimeGenerated > ago(1h)
| project TimeGenerated, batch_task_id, log
| order by TimeGenerated asc
```

### Error detection across all jobs:
```kql
BatchContainerLogs_CL
| where log contains "ERROR" or log contains "Exception"
| project TimeGenerated, batch_job_id, batch_task_id, log
| order by TimeGenerated desc
```

### Task duration analysis:
```kql
BatchContainerLogs_CL
| where log contains "Task started" or log contains "Task completed"
| project TimeGenerated, batch_job_id, batch_task_id, log
| order by batch_task_id, TimeGenerated asc
```

### Log volume by pool:
```kql
BatchContainerLogs_CL
| where TimeGenerated > ago(24h)
| summarize LogCount = count(), LogSize = sum(strlen(log)) by batch_pool_id
| order by LogCount desc
```

## Limitations & Considerations

### 1. **Azure Batch Still Captures stdout/stderr**
- **Behavior**: Batch writes stdout.txt and stderr.txt files on compute nodes
- **Why**: Batch captures logs at OS level, before Docker logging
- **Impact**: Logs exist in two places (node disk + Log Analytics)
- **Mitigation**: 
  - Batch files are temporary, deleted after task retention period
  - Primary log repository is Log Analytics
  - Ensure nodes have sufficient disk space for temporary files

### 2. **Azure AD Token Propagation Delay**
- **Issue**: Role assignments can take 5-30 minutes to propagate to tokens
- **Symptom**: HTTP 403 errors from DCE immediately after deployment
- **Solution**: Wait 30 minutes after `deploy.sh`, or create new pool to get fresh token
- **Fixed**: Deploy script now waits 30 seconds and has better retry logic

### 3. **Log Ingestion Latency**
- **Expected**: 1-5 minutes from log emission to query availability
- **Factors**: Fluent Bit batching, DCE processing, Log Analytics indexing
- **Not real-time**: Use Fluent Bit logs on node for immediate debugging

### 4. **Docker Log Driver vs. Daemon Config**
- **Current**: Per-container log driver via containerRunOptions
- **Not used**: Docker daemon default log driver
- **Reason**: Batch system containers need default json-file driver
- **Result**: Only task containers send logs to Fluent Bit

### 5. **Cost Considerations**
- **Ingestion**: Charged per GB ingested to Log Analytics
- **Storage**: Charged per GB stored (configurable retention)
- **Queries**: Free for most query types
- **Estimate**: ~1-10 MB per task depending on application verbosity

## Troubleshooting

### Check Fluent Bit is running:
```bash
ssh user@node -p 50000
sudo systemctl status fluent-bit
sudo ss -tlnp | grep 24224  # Should show fluent-bit listening
```

### Check token acquisition:
```bash
sudo systemctl status fluent-bit-token-refresh
sudo journalctl -u fluent-bit-token-refresh -n 50
sudo cat /var/run/fluent-bit-token  # Should show "Bearer eyJ..."
```

### Check for HTTP errors:
```bash
sudo tail -100 /var/log/fluent-bit.log | grep -E 'HTTP status|error'
# Expected: "HTTP status=204" (success)
# Failure: "HTTP status=403" (token/permission issue)
# Failure: "HTTP status=400" (schema validation issue)
```

### Verify role assignment:
```bash
az role assignment list \
  --scope $(az monitor data-collection rule show \
    --name dcr-batch-logs-{SUFFIX} \
    --resource-group {RG} \
    --query id -o tsv) \
  -o table
# Should show "Monitoring Metrics Publisher" role
```

### Test Log Analytics query:
```bash
az monitor log-analytics query \
  --workspace {WORKSPACE_ID} \
  --analytics-query "BatchContainerLogs_CL | take 10" \
  --output table
```

## Maintenance

### Token Refresh
- **Automatic**: Handled by systemd service
- **Frequency**: Every 45 minutes
- **Monitoring**: Check `journalctl -u fluent-bit-token-refresh`

### Log Retention
- **Default**: 30 days in Log Analytics
- **Configurable**: Via workspace settings (up to 730 days)
- **Cost**: Increases with longer retention

### Schema Changes
- **Adding fields**: Requires DCR and table schema update
- **Removing fields**: Not recommended (breaks queries)
- **Process**: Update deploy.sh REST API call, redeploy DCR

### Scaling
- **Horizontal**: Each pool node runs independent Fluent Bit
- **Vertical**: Fluent Bit is lightweight (< 50 MB RAM)
- **No shared state**: Nodes operate independently

## Future Enhancements

1. **Structured Logging**: Parse JSON logs with Fluent Bit filters
2. **Multi-workspace**: Send logs to multiple destinations
3. **Alerting**: Configure Azure Monitor alerts on log patterns
4. **Dashboards**: Azure Workbooks for job/task visualization
5. **Compression**: Enable gzip compression for HTTP output
6. **Buffering**: Add disk-based buffering for reliability

## References

- [Azure Monitor Logs Ingestion API](https://learn.microsoft.com/en-us/azure/azure-monitor/logs/logs-ingestion-api-overview)
- [Data Collection Rules](https://learn.microsoft.com/en-us/azure/azure-monitor/essentials/data-collection-rule-overview)
- [Fluent Bit Documentation](https://docs.fluentbit.io/)
- [Docker Fluentd Logging Driver](https://docs.docker.com/config/containers/logging/fluentd/)
- [Azure Batch Managed Identity](https://learn.microsoft.com/en-us/azure/batch/managed-identity-pools)
