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
Creates pool with 8 slots, no image pre-pull, runs 16 tasks, measures timing, queries ACR metrics to prove the issue.

**Usage:**
```bash
./test-multi-pull.sh
```

### 2. check-pulls-monitor.sh (Verify Pulls)
Queries Azure Container Registry metrics to count actual image pulls. No SSH required.

**Usage:**
```bash
./check-pulls-monitor.sh -p <pool-id> -t <minutes>
```

## Quick Test

```bash
source batch-env.sh
./test-multi-pull.sh
```

This will:
1. Create pool with 2 nodes, 8 slots each, NO image in pool config
2. Submit 16 tasks (fills all slots simultaneously)
3. Monitor timing
4. Query ACR metrics → Should show **16 pulls** (8 per node)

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
