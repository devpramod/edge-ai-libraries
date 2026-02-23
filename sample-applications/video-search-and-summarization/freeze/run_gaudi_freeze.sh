#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ENV_FILE_DEFAULT="$ROOT_DIR/freeze/gaudi_repro.env"
PATCH_FILE="$ROOT_DIR/freeze/vllm-fork-dockerfile.patch"
VENDOR_DIR="$ROOT_DIR/.freeze/vendor"
REPORT_ROOT="$ROOT_DIR/.freeze/reports"
COMPOSE_FILES=(
  -f "$ROOT_DIR/docker/compose.base.yaml"
  -f "$ROOT_DIR/docker/compose.summary.yaml"
  -f "$ROOT_DIR/docker/compose.gaudi.yaml"
)

ENV_FILE="$ENV_FILE_DEFAULT"
SKIP_BUILD=0
SKIP_SMOKE=0
SKIP_CLEAN=0

usage() {
  cat <<'USAGE'
Usage:
  bash freeze/run_gaudi_freeze.sh [options]

Options:
  --env-file PATH    Environment file to source (default: freeze/gaudi_repro.env)
  --skip-build       Skip docker image builds
  --skip-smoke       Skip API smoke test (health checks still run)
  --skip-clean       Skip docker down/volume prune phase
  --help             Show this help
USAGE
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --env-file)
      ENV_FILE="$2"
      shift 2
      ;;
    --skip-build)
      SKIP_BUILD=1
      shift
      ;;
    --skip-smoke)
      SKIP_SMOKE=1
      shift
      ;;
    --skip-clean)
      SKIP_CLEAN=1
      shift
      ;;
    --help)
      usage
      exit 0
      ;;
    *)
      echo "Unknown option: $1"
      usage
      exit 1
      ;;
  esac
done

if [[ ! -f "$ENV_FILE" ]]; then
  echo "ERROR: Env file not found: $ENV_FILE"
  echo "Create it from freeze/gaudi_repro.env.example"
  exit 1
fi

# shellcheck disable=SC1090
source "$ENV_FILE"

require_cmd() {
  if ! command -v "$1" >/dev/null 2>&1; then
    echo "ERROR: Required command missing: $1"
    exit 1
  fi
}

for cmd in docker git curl python3; do
  require_cmd "$cmd"
done

if ! command -v hl-smi >/dev/null 2>&1; then
  echo "ERROR: Gaudi preflight failed: hl-smi not found. This script hard-fails without Gaudi hardware/tooling."
  exit 1
fi

required_env=(
  MINIO_ROOT_USER
  MINIO_ROOT_PASSWORD
  POSTGRES_USER
  POSTGRES_PASSWORD
  RABBITMQ_USER
  RABBITMQ_PASSWORD
  VLM_MODEL_NAME
  OVMS_LLM_MODEL_NAME
)
for var in "${required_env[@]}"; do
  if [[ -z "${!var:-}" ]]; then
    echo "ERROR: Required env var not set: $var"
    exit 1
  fi
done

ENABLE_GAUDI=true
VLLM_SKIP_WARMUP="${VLLM_SKIP_WARMUP:-true}"
GAUDI_VLLM_IMAGE="${GAUDI_VLLM_IMAGE:-local/vllm-gaudi:freeze-2026-02-23}"
VLLM_FORK_URL="${VLLM_FORK_URL:-https://github.com/HabanaAI/vllm-fork.git}"
VLLM_FORK_REF="${VLLM_FORK_REF:-781a33891497000d031a6b30cdf82c1c548440b3}"
SMOKE_VIDEO_PATH="${SMOKE_VIDEO_PATH:-cli/resources/ceramic_store.mp4}"

if [[ "$SMOKE_VIDEO_PATH" != /* ]]; then
  SMOKE_VIDEO_PATH="$ROOT_DIR/$SMOKE_VIDEO_PATH"
fi

if [[ ! -f "$SMOKE_VIDEO_PATH" ]]; then
  echo "ERROR: Smoke test video not found: $SMOKE_VIDEO_PATH"
  exit 1
fi

mkdir -p "$VENDOR_DIR" "$REPORT_ROOT"
REPORT_DIR="$REPORT_ROOT/$(date -u +%Y%m%dT%H%M%SZ)"
mkdir -p "$REPORT_DIR"

log() {
  echo "[$(date -u +%Y-%m-%dT%H:%M:%SZ)] $*"
}

compose_cmd() {
  docker compose "${COMPOSE_FILES[@]}" "$@"
}

wait_http_ok() {
  local url="$1"
  local timeout_sec="$2"
  local start
  start=$(date +%s)
  while true; do
    if curl -fsS "$url" >/dev/null 2>&1; then
      return 0
    fi
    if (( $(date +%s) - start > timeout_sec )); then
      return 1
    fi
    sleep 3
  done
}

wait_container_healthy() {
  local name="$1"
  local timeout_sec="$2"
  local start
  start=$(date +%s)
  while true; do
    local status
    status=$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' "$name" 2>/dev/null || true)
    if [[ "$status" == "healthy" || "$status" == "running" ]]; then
      return 0
    fi
    if (( $(date +%s) - start > timeout_sec )); then
      return 1
    fi
    sleep 5
  done
}

run_smoke_test() {
  local app_port="${APP_HOST_PORT:-12345}"
  local base="http://localhost:${app_port}/manager"

  log "Running API smoke test (upload -> summary -> completion)"

  local upload_json
  upload_json=$(curl -fsS -X POST -F "video=@${SMOKE_VIDEO_PATH}" "$base/videos")
  echo "$upload_json" > "$REPORT_DIR/upload_response.json"

  local video_id
  video_id=$(python3 - <<'PY' "$upload_json"
import json,sys
print(json.loads(sys.argv[1])["videoId"])
PY
)

  local payload_file="$REPORT_DIR/summary_request.json"
  cat > "$payload_file" <<JSON
{
  "videoId": "$video_id",
  "title": "freeze-smoke-$(date -u +%Y%m%dT%H%M%SZ)",
  "sampling": {
    "chunkDuration": 20,
    "samplingFrame": 5,
    "frameOverlap": 0,
    "multiFrame": 5
  },
  "evam": {
    "evamPipeline": "video_ingestion"
  },
  "audio": {
    "audioModel": "base.en"
  }
}
JSON

  local summary_start_json
  summary_start_json=$(curl -fsS -X POST "$base/summary" -H 'Content-Type: application/json' --data-binary "@$payload_file")
  echo "$summary_start_json" > "$REPORT_DIR/summary_start_response.json"

  local state_id
  state_id=$(python3 - <<'PY' "$summary_start_json"
import json,sys
print(json.loads(sys.argv[1])["summaryPipelineId"])
PY
)

  local timeout_sec=1200
  local start
  start=$(date +%s)

  while true; do
    local raw_json
    raw_json=$(curl -fsS "$base/summary/${state_id}/raw")
    echo "$raw_json" > "$REPORT_DIR/summary_raw_latest.json"

    local status summary_len
    status=$(python3 - <<'PY' "$raw_json"
import json,sys
obj=json.loads(sys.argv[1])
status=(obj.get('status') or {}).get('summarizing','')
print(status)
PY
)
    summary_len=$(python3 - <<'PY' "$raw_json"
import json,sys
obj=json.loads(sys.argv[1])
print(len(obj.get('summary') or ''))
PY
)

    if [[ "$status" == "complete" && "$summary_len" -gt 20 ]]; then
      log "Smoke test passed: state=$state_id summary_len=$summary_len"
      echo "$state_id" > "$REPORT_DIR/state_id.txt"
      return 0
    fi

    if (( $(date +%s) - start > timeout_sec )); then
      log "Smoke test timeout reached for state=$state_id"
      return 1
    fi

    sleep 10
  done
}

log "Freeze run started"
log "Root: $ROOT_DIR"
log "Env file: $ENV_FILE"

if [[ "$SKIP_CLEAN" -eq 0 ]]; then
  log "Stopping existing services and removing volumes for clean reproducible run"
  compose_cmd down -v --remove-orphans || true
fi

if [[ "$SKIP_BUILD" -eq 0 ]]; then
  log "Preparing vllm-fork source at pinned ref"
  if [[ ! -d "$VENDOR_DIR/vllm-fork/.git" ]]; then
    git clone "$VLLM_FORK_URL" "$VENDOR_DIR/vllm-fork"
  fi

  git -C "$VENDOR_DIR/vllm-fork" fetch --all --tags
  git -C "$VENDOR_DIR/vllm-fork" checkout "$VLLM_FORK_REF"
  git -C "$VENDOR_DIR/vllm-fork" reset --hard "$VLLM_FORK_REF"

  if git -C "$VENDOR_DIR/vllm-fork" apply --check "$PATCH_FILE" >/dev/null 2>&1; then
    git -C "$VENDOR_DIR/vllm-fork" apply "$PATCH_FILE"
  else
    log "vllm patch already applied or not needed; continuing"
  fi

  log "Building Gaudi vLLM image with no cache: $GAUDI_VLLM_IMAGE"
  docker build --no-cache -f "$VENDOR_DIR/vllm-fork/docker/Dockerfile.hpu" -t "$GAUDI_VLLM_IMAGE" "$VENDOR_DIR/vllm-fork"

  log "Building application images with no cache"
  compose_cmd build --no-cache vss-ui pipeline-manager video-ingestion audio-analyzer
fi

export ENABLE_GAUDI
export VLLM_SKIP_WARMUP
export GAUDI_VLLM_IMAGE

log "Running setup for summary+gaudi deployment"
(
  cd "$ROOT_DIR"
  source ./setup.sh --summary
)

log "Waiting for core health endpoints"
wait_http_ok "http://localhost:12345/manager/health" 900 || { echo "ERROR: manager health failed"; exit 1; }
wait_container_healthy "docker-vlm-gaudi-1" 900 || { echo "ERROR: vlm-gaudi container not healthy"; exit 1; }
wait_container_healthy "docker-pipeline-manager-1" 300 || { echo "ERROR: pipeline-manager not healthy"; exit 1; }

if [[ "$SKIP_SMOKE" -eq 0 ]]; then
  run_smoke_test
fi

log "Writing freeze evidence report"
{
  echo "repo_head=$(git -C "$ROOT_DIR" rev-parse HEAD)"
  echo "repo_branch=$(git -C "$ROOT_DIR" branch --show-current)"
  echo "vllm_ref=$VLLM_FORK_REF"
  echo "gaudi_image=$GAUDI_VLLM_IMAGE"
  echo "timestamp=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
} > "$REPORT_DIR/freeze_report.txt"

docker images --digests > "$REPORT_DIR/docker_images_digests.txt"
compose_cmd ps > "$REPORT_DIR/compose_ps.txt"

log "Freeze run completed successfully"
log "Report directory: $REPORT_DIR"
