# Gaudi Freeze Reproducibility

This directory contains the reproducible freeze workflow for Gaudi summarization.

## What this guarantees

- Hard-fails if Gaudi tooling/hardware is not available.
- Uses pinned `vllm-fork` reference + local patch for Dockerfile behavior.
- Builds Gaudi and app images with `--no-cache`.
- Deploys using `setup.sh --summary` with `ENABLE_GAUDI=true`.
- Runs automated verification:
  - Service health checks
  - API smoke test (upload video -> start summary -> wait for completion)
- Produces evidence artifacts under `.freeze/reports/<timestamp>/`.

## Quick start

1. Copy env template:

```bash
cp freeze/gaudi_repro.env.example freeze/gaudi_repro.env
```

2. Edit `freeze/gaudi_repro.env` with your credentials and model values.

3. Run:

```bash
bash freeze/run_gaudi_freeze.sh
```

## Optional flags

```bash
bash freeze/run_gaudi_freeze.sh --skip-clean
bash freeze/run_gaudi_freeze.sh --skip-build
bash freeze/run_gaudi_freeze.sh --skip-smoke
bash freeze/run_gaudi_freeze.sh --env-file /path/to/custom.env
```

## Notes

- Default smoke input video: `cli/resources/ceramic_store.mp4`
- For strict reproducibility, keep `--skip-build` disabled.
- The script supports pinned-online reproducibility and still fetches remote dependencies when needed.
