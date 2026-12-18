#!/usr/bin/env bash
set -euo pipefail

: "${OPENAI_API_KEY:?missing OPENAI_API_KEY from the agenix EnvironmentFile}"

exec /var/lib/nemo/ninfer/ninfer-serve \
  --config /var/lib/nemo/config/nemochonk-nano-host.ini \
  --host 0.0.0.0 \
  --port 8082 \
  --model-id nemochonk-nano \
  --expert-residency host \
  --max-context 65536 \
  --api-key "$OPENAI_API_KEY"
