# Quick Start Guide

Get your Azure Batch HTC system running in minutes!

## Prerequisites

- Azure CLI installed: `az --version`
- Logged into Azure: `az login`
- Active subscription: `az account show`

## Step-by-Step Setup

### 1. Deploy Infrastructure (5-10 minutes)

```bash
# Make the deploy script executable
chmod +x deploy.sh

# Deploy with default settings
./deploy.sh -g my-batch-rg -l eastus

# Or customize VM size and node count
./deploy.sh -g my-batch-rg -l eastus2 -v Standard_F4s_v2 -n 5
```

### 2. Load Environment

```bash
source batch-env.sh
```

### 3. Build Container (2-3 minutes)

```bash
chmod +x build-container.sh
./build-container.sh
```

### 4. Create Test Data (2-5 minutes)

```bash
chmod +x setup-blob.sh
./setup-blob.sh
```

### 5. Create Pool (3-5 minutes)

```bash
chmod +x create-pool.sh
./create-pool.sh
```

### 6. Submit Job

```bash
chmod +x create-job.sh
./create-job.sh -j test-job -t 10
```

### 7. Monitor Progress

```bash
chmod +x monitor-job.sh
./monitor-job.sh -j test-job -w
```

### 8. Download Results

```bash
chmod +x download-results.sh
./download-results.sh -j test-job
```

### 9. View Results

```bash
cat results/result-*.json | jq .
```

## Cleanup

```bash
chmod +x cleanup.sh
./cleanup.sh
```

## One-Line Setup

Make all scripts executable at once:

```bash
chmod +x *.sh
```

## Troubleshooting

**Error: "az: command not found"**
- Install Azure CLI: https://docs.microsoft.com/cli/azure/install-azure-cli

**Error: "Please run 'az login'"**
- Login to Azure: `az login`

**Error: "The subscription must be registered to use namespace"**
- Register provider: `az provider register --namespace Microsoft.Batch`

**Slow file generation:**
- Normal for 1GB file, reduce size: `./setup-blob.sh -s 512` (512MB)

## Tips

- **Save time**: Keep the pool running between jobs
- **Save money**: Use low-priority nodes (cheaper but can be preempted)
- **Scale up**: Increase node count or VM size for more throughput
- **Multiple jobs**: Submit many jobs to the same pool

## Next Steps

See [README.md](README.md) for:
- Detailed script options
- Performance tuning
- Customization guide
- Troubleshooting tips
