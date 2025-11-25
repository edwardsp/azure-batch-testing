# Testing Multiple Container Pulls Per Node

## Problem Statement

Customer scenario:
- Pool configured with **8 task slots per node**
- Container image **NOT specified in pool configuration** (no `containerImageNames`)
- Image only specified at **task level**
- When launching tasks: all **8 slots fill simultaneously**
- Each task triggers a **separate Docker pull** of the same image
- Result: **8 concurrent pulls** of identical image on same node

## Scripts

### 1. test-multi-pull.sh (Automated Test)
Creates pool with configurable slots, no image pre-pull, runs tasks, measures timing, queries ACR metrics to prove the issue.

**Usage:**
```bash
# Use defaults (2 nodes, 8 slots, 1 task per slot = 16 total tasks)
./test-multi-pull.sh

# Custom configuration
./test-multi-pull.sh -n <nodes> -s <slots> -v <vm-size> -t <tasks-per-slot>

# Examples:
./test-multi-pull.sh -n 4 -s 4                           # 4 nodes, 4 slots = 16 tasks
./test-multi-pull.sh -n 2 -s 8 -t 2                      # 2 nodes, 8 slots, 2 tasks/slot = 32 tasks
./test-multi-pull.sh -n 2 -s 4 -v Standard_D4s_v3        # Smaller VM
./test-multi-pull.sh --help                              # Show all options
```

**Parameters:**
- `-n, --nodes` - Number of nodes (default: 2)
- `-s, --slots` - Task slots per node (default: 8)
- `-v, --vm-size` - VM size (default: Standard_D8s_v3)
- `-t, --tasks-per-slot` - Tasks per slot (default: 1)

### 2. check-pulls-monitor.sh (Verify Pulls)
Queries Azure Container Registry metrics to count actual image pulls. No SSH required.

**Usage:**
```bash
./check-pulls-monitor.sh -p <pool-id> -t <minutes>
```

### 3. build-container.sh (Build with Custom Size)
Build container images with random data to test pull behavior with different image sizes.

**Usage:**
```bash
# Build default small image (~50MB)
./build-container.sh

# Build with 100MB of data
./build-container.sh -s 100

# Build with 500MB of data
./build-container.sh -s 500

# Build with 1GB of data
./build-container.sh -s 1000
```

**Parameters:**
- `-s, --size-mb` - Size of random data to add in MB (default: 0, no extra data)

Use this to test how image size impacts pull timing and network bandwidth.

## Quick Test

```bash
source batch-env.sh

# Default test (2 nodes, 8 slots, 16 tasks)
./test-multi-pull.sh

# Or customize:
./test-multi-pull.sh -n 4 -s 4  # 4 nodes, 4 slots = 16 tasks
```

This will:
1. Create pool with configurable nodes/slots, NO image in pool config
2. Submit tasks to fill all slots simultaneously
3. Monitor timing
4. Query ACR metrics → Should show **NODE_COUNT × TASK_SLOTS** pulls

## Testing with Different Image Sizes

To test how container size impacts pull timing:

```bash
# Test with small image (default ~50MB)
./test-multi-pull.sh

# Rebuild with 100MB and test
./build-container.sh -s 100
./test-multi-pull.sh

# Rebuild with 500MB and test
./build-container.sh -s 500
./test-multi-pull.sh

# Rebuild with 1GB and test
./build-container.sh -s 1000
./test-multi-pull.sh
```

Compare ACR metrics (TotalPullSizeBytes) and task timing across different sizes.

## Manual Test

## Manual Test

**Step-by-step if you want more control:**

1. **Create test pool:**
```bash
./create-pool.sh -p test-pool -n 2 -s 8 -v Standard_D8s_v3 --skip-pool-image
```

2. **Submit job with 16 tasks:**
```bash
./create-job.sh -j test-job-1 -p test-pool -t 16
```

3. **Monitor execution:**
```bash
./monitor-job.sh -j test-job-1
```

4. **Check ACR pull count** (wait 1-2 min after job completes):
```bash
./check-pulls-monitor.sh -p test-pool -t 30
```
Should show: **16 pulls** (8 per node × 2 nodes)

5. **Run second job** (should be fast - cached):
```bash
./create-job.sh -j test-job-2 -p test-pool -t 16
./monitor-job.sh -j test-job-2
./check-pulls-monitor.sh -p test-pool -t 5
```
Should show: **0 new pulls** (image cached)

## Expected Results

### First Job (Cold Start - Image NOT Cached)
- **ACR Metrics**: 16 pull operations (8 per node × 2 nodes)
- **Task timing**: First task ~30-60s, all tasks running ~60-90s
- **Network**: 16× image size transferred
- **Cause**: Each task slot triggered separate pull

### Second Job (Warm Start - Image Cached)
- **ACR Metrics**: 0 new pulls
- **Task timing**: All tasks start in <5 seconds
- **Network**: 0 (cache hit)
- **Cause**: Image already on nodes

## Solution

**Add image to pool configuration:**

```bash
./create-pool.sh -p optimized-pool -n 2 -s 8 -v Standard_D8s_v3
# (WITHOUT --skip-pool-image flag)
```

This pre-pulls the image **once per node** during pool creation, eliminating the 8-pulls-per-node problem.

**Result:**
- Only **2 pulls total** (1 per node)
- Tasks start immediately
- Save 14 unnecessary pulls and bandwidth
