# Changes for CPU-Only Deployment

Changes made to run the VSS application in `--all` mode on a CPU-only node (no `/dev/dri` or GPU).

---

## 1. `docker/compose.search.yaml`

**Problem:** The `vdms-dataprep` and `multimodal-embedding-serving` services had hardcoded `/dev/dri:/dev/dri` device mounts, which fail on nodes without a GPU.

**Fix:** Replaced with parameterized `${DRI_MOUNT_PATH:-/dev/null}:/dev/dri` so `setup.sh` can substitute `/dev/null` when no GPU is present.

- **Line 165** (`vdms-dataprep` devices): `/dev/dri:/dev/dri` → `${DRI_MOUNT_PATH:-/dev/null}:/dev/dri`
- **Line 193** (`multimodal-embedding-serving` devices): `/dev/dri:/dev/dri` → `${DRI_MOUNT_PATH:-/dev/null}:/dev/dri`

---

## 2. `docker/compose.summary.yaml`

**Problem:** The `video-ingestion` service had hardcoded `/dev:/dev` in both `volumes` and `devices` sections. Combined with `read_only: true`, `security_opt: no-new-privileges`, and `privileged: false`, mounting all of `/dev` caused `exec ./run.sh: operation not permitted` on startup.

**Fix:** Removed the broad `/dev:/dev` mounts and replaced the device mount with `${DRI_MOUNT_PATH:-/dev/null}:/dev/dri`.

### Volumes section (line ~148)

**Before:**
```yaml
    volumes:
      - "/run/udev:/run/udev:ro"
      - "/dev:/dev"
      - "/tmp:/tmp"
```

**After:**
```yaml
    volumes:
      - "/run/udev:/run/udev:ro"
      - "/tmp:/tmp"
```

### Devices section (line ~172)

**Before:**
```yaml
    devices:
      - "/dev:/dev"
```

**After:**
```yaml
    devices:
      - "${DRI_MOUNT_PATH:-/dev/null}:/dev/dri"
```

### Security options

**Problem:** Even after fixing the `/dev` mounts, `video-ingestion` still failed with `exec ./run.sh: operation not permitted`. Root cause: the `security_opt: no-new-privileges` setting combined with the Docker snap's seccomp profile blocks the container entrypoint exec.

**Before:**
```yaml
  video-ingestion:
    read_only: true
    security_opt:
      - no-new-privileges
```

**After:**
```yaml
  video-ingestion:
    read_only: false
    # security_opt: no-new-privileges removed
```

---

## 3. Docker Storage Migration

**Problem:** Root volume (`/dev/vda1`, 97G) was at 100% capacity. Docker snap stores data at `/var/snap/docker/common/var-lib-docker` on root.

**Fix:** Replaced the directory with a symlink to NVMe storage:

```
/var/snap/docker/common/var-lib-docker → /mnt/nvme/docker-data
```

**Note:** The Docker snap hardcodes `--data-root` as a CLI flag, so `daemon.json` cannot be used to change the data directory. A symlink is the only supported approach for the Docker snap.

---

## 4. `video-ingestion/src/publish.py` — Object Detection Fix

**Problem:** The object detection pipeline (YOLO) was finding objects in video frames but the results were silently dropped. The `process()` method called `frame.messages()` to read detection results, but the detection element writes results as region-of-interest (ROI) metadata, only accessible via `frame.regions()`. Without a converter element in the pipeline, `frame.messages()` always returns an empty list, so all frames were saved with zero detections.

**Fix:** Added a `get_detection_regions()` method that reads `frame.regions()` and formats each detection in the nested structure the pipeline-manager expects:

```python
{
  "detection": { "label": "person", "confidence": 0.83, "label_id": 0,
                 "bounding_box": { "x_min": 0.56, "y_min": 0.19, "x_max": 0.70, "y_max": 0.81 }},
  "h": 168, "w": 66, "x": 269, "y": 51, "region_id": 1, "roi_type": "person"
}
```

Modified `process()` to call `get_detection_regions(frame)` and attach the results as `metadata["objects"]`.

### Volume mount (`docker/compose.summary.yaml` line ~154)

Added a bind mount so the fixed source file is used directly in the container:

```yaml
- ../video-ingestion/src/publish.py:/home/pipeline-server/gvapython/publisher/publish.py:ro
```

---

## 5. `pipeline-manager/` — Model-Proc Configuration

**Problem:** The YOLO model requires a model-proc file that tells the inference engine how to interpret the model's raw output (post-processing, label mapping, input preprocessing). Without it, the detection element cannot parse YOLO's `[1,84,8400]` output tensor into bounding boxes and labels.

**Fix (3 files):**

- **`src/config/configuration.ts`** — Added `modelProcPath` under the `evam` config section, defaulting to the DL Streamer built-in YOLO v8 model-proc file:
  ```typescript
  modelProcPath: process.env.EVAM_MODEL_PROC_PATH
    ?? '/opt/intel/dlstreamer/samples/model_proc/public/yolo-v8.json'
  ```

- **`src/evam/models/evam.model.ts`** — Added `'model-proc'?: string` to the `DetectionProps` interface.

- **`src/evam/services/evam.service.ts`** — Added `'model-proc': modelProcPath` to the detection-properties object sent to the video-ingestion pipeline.

**Note:** After changing these files, the pipeline-manager image must be rebuilt:
```bash
cd pipeline-manager && docker build -t intel/pipeline-manager:1.3.1 .
```
Alternatively, `build.sh` rebuilds it automatically as part of the standard build process.

---

## Reproduction Steps (Clean Deployment)

To reproduce the working deployment from scratch on a CPU-only node:

```bash
# 1. Set required environment variables
export OD_MODEL_NAME="yolov8l-worldv2"
# (plus all other env vars from setup.sh — MINIO, RABBITMQ, VLM, etc.)

# 2. Run setup (converts YOLO model, creates volumes, sets env)
source setup.sh --all

# 3. Build images (includes pipeline-manager with model-proc fix)
bash build.sh

# 4. Start all services
docker compose -f docker/compose.base.yaml \
  -f docker/compose.summary.yaml \
  -f docker/compose.search.yaml up -d
```

All fixes in this file are committed to the source tree and will be picked up by `build.sh` and the compose volume mounts — no manual container patching needed.

---

## 6. OVMS YOLO Proof-of-Concept (Benchmark Only)

**Date**: 2026-02-10  
**Status**: Validated — not integrated into pipeline yet  
**Impact**: Would eliminate 50 s model-reload overhead per request

### Problem

Every summarization request creates an ephemeral GStreamer pipeline that loads
the YOLO model from disk (~50 s on CPU). The model is discarded when the
pipeline completes. OpenVINO cache (`OPENVINO_CACHE_DIR`) does not help because
`gvadetect` creates its own `ov::Core` without checking the env var.

### Proof of Concept

Stood up a standalone OVMS container serving YOLO:

```bash
sudo docker run -d --name ovms-yolo \
  -v .../ov_models/yoloworld/v2/FP32:/models/yolov8l-worldv2/1 \
  openvino/model_server:2025.3 \
  --model_name yolov8l-worldv2 --model_path /models/yolov8l-worldv2 \
  --target_device CPU
```

### Results

| Metric | Current (EVAM) | OVMS gRPC |
|--------|---------------|-----------|
| Model load | 50 s per request | 1.4 s once at startup |
| Per-frame inference | ~100 ms | ~111 ms avg |
| 7-frame total (load + infer) | 50.7 s | 0.8 s |
| **Speedup** | — | **63×** |

### Integration Path (Not Yet Done)

To use OVMS for YOLO in the actual pipeline, would need to:
1. Add OVMS YOLO service to `compose.summary.yaml` (alongside existing LLM OVMS)
2. Modify `video-ingestion` to call OVMS gRPC instead of using `gvadetect`
3. Add YOLO post-processing (NMS, box decoding) since OVMS returns raw tensors
4. Update `publish.py` to format OVMS results as detection regions

---

## 7. No-YOLO E2E Pipeline Fix (publish.py + AMQP auth)

### Problem

When switching to `video_ingestion` pipeline (no YOLO), the E2E pipeline appeared to work (GStreamer pipeline ran in ~1s) but produced 0 frames and 0 chunks. Three bugs were stacked:

1. **MQTT Race Condition**: `Publisher.__init__` checked `is_connected()` immediately after `connect()` (async), always got `False`, logged error and returned early
2. **Logger Not Visible**: `PUBLISHER` logger had no `StreamHandler` — all debug/info/error messages went to void, making debugging impossible
3. **AMQP Auth Failure**: Pipeline-manager's `RABBITMQ_PASSWORD=password` didn't match RabbitMQ server's `RABBITMQ_DEFAULT_PASS=pass`

### Files Changed

- **`video-ingestion/src/publish.py`** (volume-mounted):
  - Added `import time`
  - Added `StreamHandler` with formatter to `PUBLISHER` logger
  - Replaced immediate `is_connected()` check + `return` with retry loop (30×100ms wait)
  - Added `Logger.info(f"process() called for frame_id=...")` in `process()` for debugging
  
- **`redeploy-pm.sh`** (new helper script):
  - Fixed `RABBITMQ_PASSWORD=pass` (was `password`) to match RabbitMQ server
  - Kept `MINIO_ROOT_PASSWORD=password` and `POSTGRES_PASSWORD=password` to match those servers

- **`cli/config/generic.yaml`**:
  - Changed `ingestionPipelineOverride` from `"object_detection"` to `"video_ingestion"`

### Result

Full E2E pipeline works with `video_ingestion` (no YOLO):
- **EVAM**: 0.97s (vs ~50s with YOLO) — 51× faster
- **4 chunks, 17 frames** published via MQTT → AMQP → pipeline-manager
- **VLM captioning**: 67s for 4 batches (3 workers parallel)
- **LLM summary**: 4s
- **Total E2E**: ~85s (vs ~125s with YOLO) — 32% faster overall

---

## 8. Gaudi Summary Pipeline Hardening (Current Work)

**Date**: 2026-02-18  
**Branch**: `release-2025.2.0`  
**Commit**: `627889c1`

### Problem

During Gaudi-based UI runs, summary generation intermittently degraded or fell back due to transient VLM service failures and unstable model outputs.

Observed symptoms:
- UI stuck or delayed at "Video Chunks Summary in progress"
- Repeated `ECONNREFUSED` from pipeline-manager to `vlm-gaudi:8000`
- Caption/summary text artifacts (e.g., `addCriterion`, corrupted unicode fragments)
- Occasional one-word summaries when stop-token handling was too aggressive

### Changes Implemented

#### A) Output sanitization in language-model services

**Files:**
- `pipeline-manager/src/language-model/services/vlm.service.ts`
- `pipeline-manager/src/language-model/services/llm.service.ts`

**What changed:**
- Added sanitization for known bad tokens/artifacts in model responses
- Removed over-aggressive default stop-token behavior that caused premature truncation
- Kept cleanup focused on artifact removal and safer text normalization

#### B) Queue resiliency for frame captioning

**File:**
- `pipeline-manager/src/state-manager/queues/chunking.service.ts`

**What changed:**
- Added retry + backoff wrapper around image inference calls
- Added terminal fallback handling so failed caption tasks are forced to complete (prevents permanent in-progress state)
- Fixed queue matching bug in `frameCaptionComplete` logic (`el.queueKey === queueKey`)

#### C) Summary stage resiliency/finalization guard

**File:**
- `pipeline-manager/src/state-manager/queues/summary-queue.service.ts`

**What changed:**
- Added guarded finalization to avoid indefinite summarizing state
- Added retry/timeout behavior around summary generation
- Added sanitization for streamed summary chunks before append/emit

#### D) Completion params model update

**File:**
- `pipeline-manager/src/language-model/models/completion.model.ts`

**What changed:**
- Updated completion query params model in support of iterative tuning done during Gaudi stabilization work

### Runtime/Infra Settings Applied During Validation

- Set `VLLM_SKIP_WARMUP=true` to reduce startup latency for testing and shorten service warm-up delays

### Key Investigation Outcome

Synchronized PM + Gaudi traces for a UI-triggered run confirmed a backend failure path:

- Gaudi VLM returned HTTP 500 with:
  - `AssertionError: needs 64 aligned resolution`
- The model server then restarted
- During restart window, PM logged repeated `ECONNREFUSED` to `vlm-gaudi:8000`

Conclusion: UI payload path is not the primary defect; failure is dominated by backend input-shape/runtime constraints on Gaudi.

---

## 9. Proposed Changes (Application Logic)

To fully resolve the Gaudi instability, add deterministic frame preprocessing/validation in application logic before VLM inference.

### 9.1 Enforce 64-aligned frame dimensions before VLM calls

**Goal:** Ensure every frame sent to Gaudi satisfies model/runtime alignment constraints.

**Required behavior:**
- Before `imageInference(...)`, validate frame width/height alignment requirements
- If dimensions are not valid, apply one deterministic transform:
  1. Resize to nearest valid dimensions, or
  2. Pad to nearest multiple-of-64 dimensions (preferred when preserving aspect ratio)
- Keep transform policy consistent across all frames in a chunk

### 9.2 Add explicit input validation guard + structured error reporting

**Goal:** Fail fast with actionable diagnostics rather than backend crashes.

**Required behavior:**
- Add a preflight validator in PM for all frame URIs/metadata used for VLM requests
- Log a structured warning when correction is applied (old vs new dimensions)
- If preprocessing fails, mark frame summary with explicit reason and continue pipeline progression

### 9.3 Strengthen retry policy based on error class

**Goal:** Avoid wasting retries on deterministic invalid-input failures.

**Required behavior:**
- Retry only on transient transport/service errors (`ECONNREFUSED`, timeout, 5xx transient)
- Do not retry input-shape validation failures after preprocessing step already attempted

### 9.4 Add test coverage for Gaudi-specific constraints

**Required tests:**
- Unit tests for dimension validator/transform policy
- Queue tests for: corrected frame path, non-retryable invalid-input path, retryable connectivity path
- Regression tests to ensure summary reaches terminal state (no infinite "in progress")

### 9.5 Optional hardening

- Add a lightweight PM-side health gate before dispatching new caption batches (short-circuit while Gaudi is restarting)
- Expose counters/metrics:
  - corrected-frame count
  - non-retryable invalid-frame count
  - transient retry count

These changes should make Gaudi behavior predictable under UI load and eliminate crashes caused by invalid frame geometry.
