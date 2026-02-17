#!/bin/bash
cd /mnt/nvme/pramod/edge-ai-libraries/sample-applications/video-search-and-summarization

export REGISTRY_URL=intel
export TAG=1.3.1
export MINIO_ROOT_USER=user
export MINIO_ROOT_PASSWORD=password
export POSTGRES_USER=user
export POSTGRES_PASSWORD=password
export RABBITMQ_USER=user
export RABBITMQ_PASSWORD=pass
export VLM_MODEL_NAME="Qwen/Qwen2.5-VL-3B-Instruct"
export OD_MODEL_NAME="yolov8l-worldv2"
export ENABLED_WHISPER_MODELS="tiny.en"
export EMBEDDING_MODEL_NAME="CLIP/clip-vit-b-32"

source setup.sh --setenv

# --- Gaudi toggle ---
ENABLE_GAUDI=${ENABLE_GAUDI:-false}

if [ "$ENABLE_GAUDI" = true ]; then
    export VLM_HOST=vlm-gaudi
    export VLM_MODEL_NAME=${VLM_MODEL_NAME:-Qwen/Qwen2.5-VL-7B-Instruct}
    export HF_TOKEN=${HF_TOKEN:-}
    GAUDI_COMPOSE="-f docker/compose.gaudi.yaml"
    echo "[gaudi] VLM_HOST=vlm-gaudi, model=$VLM_MODEL_NAME"
else
    GAUDI_COMPOSE=""
fi

# These are normally set by setup.sh --summary but not --setenv
export VLM_ENDPOINT=http://$VLM_HOST:8000/v1
export LLM_SUMMARIZATION_API=http://$VLM_HOST:8000/v1
export APP_FEATURE_MUX=SUMMARY_SEARCH
export SUMMARY_FEATURE=FEATURE_ON

# Search env vars (needed for --all mode)
export SEARCH_FEATURE=FEATURE_ON
export SEARCH_ENDPOINT=http://video-search:8000
export SEARCH_DATAPREP_ENDPOINT=http://vdms-dataprep:8000

echo "=== Key env vars ==="
echo "RABBITMQ_HOST=$RABBITMQ_HOST"
echo "EVAM_HOST=$EVAM_HOST"
echo "VLM_HOST=$VLM_HOST"
echo "LLM_SUMMARIZATION_API=$LLM_SUMMARIZATION_API"
echo "SEARCH_ENDPOINT=$SEARCH_ENDPOINT"
echo "SEARCH_DATAPREP_ENDPOINT=$SEARCH_DATAPREP_ENDPOINT"
echo "SEARCH_FEATURE=$SEARCH_FEATURE"
echo "SUMMARY_FEATURE=$SUMMARY_FEATURE"
echo "ENABLE_GAUDI=$ENABLE_GAUDI"

# Rebuild PM image from source and tag for compose
docker build -t intel/video-summary-pipeline-manager:1.3.1 -f pipeline-manager/Dockerfile pipeline-manager/
docker tag intel/video-summary-pipeline-manager:1.3.1 intel/pipeline-manager:1.3.1

docker compose -f docker/compose.base.yaml -f docker/compose.summary.yaml -f docker/compose.search.yaml $GAUDI_COMPOSE up -d --no-deps --force-recreate pipeline-manager
