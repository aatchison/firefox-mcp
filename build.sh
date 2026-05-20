#!/usr/bin/env bash
# Build and push the firefox-devtools-mcp image to the Forgejo OCI registry.
#
# DEPRECATED FOR ROUTINE USE: image builds now happen automatically via
# Forgejo Actions.  See .forgejo/workflows/build.yml.
# That workflow clones upstream, injects our Dockerfile, builds for linux/amd64,
# pushes to the in-cluster registry, and cosign-signs keyless via sigstore.
#
# Keep this script for emergency / local rebuilds only (e.g. cluster Actions
# runners are down and you need to push a hotfix image from a developer
# workstation).
#
# Usage:
#   REGISTRY=forgejo-http.forgejo.svc:3000 ORG=aatchison ./build.sh
#   # (or, from outside the cluster)
#   REGISTRY=forgejo.atchison.io ORG=aatchison ./build.sh
#
# Defaults (override via env):
REGISTRY="${REGISTRY:-forgejo.atchison.io}"
ORG="${ORG:-aatchison}"
IMAGE_NAME="${IMAGE_NAME:-firefox-mcp}"
TAG="${TAG:-latest}"
IMAGE="${REGISTRY}/${ORG}/${IMAGE_NAME}:${TAG}"

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

echo "==> Cloning firefox-devtools-mcp source…"
TMPDIR=$(mktemp -d)
trap 'rm -rf "$TMPDIR"' EXIT
git clone --depth 1 https://github.com/mozilla/firefox-devtools-mcp "${TMPDIR}/src"

echo "==> Copying custom Dockerfile into build context…"
cp "${SCRIPT_DIR}/Dockerfile" "${TMPDIR}/src/Dockerfile.k8s"

echo "==> Building ${IMAGE}…"
docker buildx build \
  --platform linux/amd64 \
  --file "${TMPDIR}/src/Dockerfile.k8s" \
  --tag "${IMAGE}" \
  --push \
  "${TMPDIR}/src"

echo "==> Done. Image pushed: ${IMAGE}"
echo "    Update k8s/deployment.yaml to use this image."
