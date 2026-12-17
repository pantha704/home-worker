#!/usr/bin/env bash
# Rebuild and redeploy the API container on the VPS when main changes.
# Run by homeworker-api-deploy.service every 5 minutes. Pull-based, so it needs
# no inbound SSH and no GitHub runner. Only services/api, the API Dockerfile and
# the bundled fonts trigger a rebuild; anything else just advances the marker.
set -euo pipefail

REPO_SRC="${HOMEWORKER_SRC:-/home/ubuntu/homeworker-api-src}"
STATE_DIR="$HOME/.homeworker"
ENV_FILE="$STATE_DIR/api.env"
STATE="$STATE_DIR/api-deployed-sha"
LOG="$STATE_DIR/deploy.log"
CONTAINER="homeworker-api"
IMAGE="homeworker-api:local"
PORT="${HOMEWORKER_API_PORT:-8787}"
PUBLIC_URL="${HOMEWORKER_API_URL:-https://vps-6f81eb95-1.tail45082f.ts.net:8443/homeworker-api}"
RELEVANT='^(services/api/|infra/docker/Dockerfile.api|assets/fonts/)'

log() { printf '%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*" >> "$LOG"; }

exec 9>"$STATE_DIR/deploy.lock"
if ! flock -n 9; then
  exit 0
fi

git -C "$REPO_SRC" fetch -q origin main
SHA=$(git -C "$REPO_SRC" rev-parse origin/main)
DEPLOYED=$(cat "$STATE" 2>/dev/null || echo "")
if [ "$DEPLOYED" = "$SHA" ]; then
  exit 0
fi

if [ -n "$DEPLOYED" ] && git -C "$REPO_SRC" cat-file -e "$DEPLOYED^{commit}" 2>/dev/null; then
  CHANGED=$(git -C "$REPO_SRC" diff --name-only "$DEPLOYED" "$SHA" | grep -E "$RELEVANT" || true)
else
  CHANGED="initial"
fi
if [ -z "$CHANGED" ]; then
  printf '%s\n' "$SHA" > "$STATE"
  exit 0
fi

log "deploying ${SHA:0:8} (changed: $(printf '%s' "$CHANGED" | tr '\n' ' ' | cut -c1-160))"
git -C "$REPO_SRC" checkout -q --detach "$SHA"

# Keep the last good image so a bad build or a failed readiness check can be
# rolled back without a rebuild.
if docker image inspect "$IMAGE" >/dev/null 2>&1; then
  docker tag "$IMAGE" "$IMAGE-previous"
fi

if ! DOCKER_BUILDKIT=1 docker buildx build --load \
  -f "$REPO_SRC/infra/docker/Dockerfile.api" -t "$IMAGE" "$REPO_SRC" >>"$LOG" 2>&1; then
  log "BUILD FAILED for ${SHA:0:8}; keeping the running container"
  exit 1
fi

start_container() {
  docker rm -f "$CONTAINER" >/dev/null 2>&1 || true
  docker run -d --name "$CONTAINER" --restart unless-stopped \
    --env-file "$ENV_FILE" -p "127.0.0.1:${PORT}:8000" \
    --log-opt max-size=10m --log-opt max-file=3 "$1" >/dev/null
}

verify() {
  for _ in $(seq 1 40); do
    if curl -fsS -m 3 "http://127.0.0.1:${PORT}/health" >/dev/null 2>&1 \
      && curl -fsS -m 10 "http://127.0.0.1:${PORT}/ready" 2>/dev/null | grep -q '"status":"ready"'; then
      return 0
    fi
    sleep 2
  done
  return 1
}

start_container "$IMAGE"
if verify; then
  printf '%s\n' "$SHA" > "$STATE"
  if curl -fsS -m 20 "$PUBLIC_URL/ready" 2>/dev/null | grep -q '"status":"ready"'; then
    log "deployed ${SHA:0:8}; local + public readiness ok"
  else
    log "deployed ${SHA:0:8}; local readiness ok but the public URL did not answer"
  fi
  exit 0
fi

log "readiness FAILED for ${SHA:0:8}; rolling back"
if docker image inspect "$IMAGE-previous" >/dev/null 2>&1; then
  start_container "$IMAGE-previous"
  if verify; then
    log "rolled back to the previous image; marker left at ${DEPLOYED:0:8}"
  else
    log "rollback also failed readiness; manual attention needed"
  fi
else
  log "no previous image to roll back to"
fi
exit 1
