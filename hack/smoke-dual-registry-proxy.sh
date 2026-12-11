#!/usr/bin/env bash
# Build a local npm-builder image with the factory dual-registry proxy and curl
# prefer-Lightwell (validated) vs npmjs fallback.
#
# Usage:
#   export SERVICE_ACCOUNT_USERNAME=...
#   export SERVICE_ACCOUNT_PASSWORD=...
#   ./hack/smoke-dual-registry-proxy.sh
#
# Optional:
#   IMAGE=npm-builder:dual-proxy-smoke BASE=npm-builder:permfix
#   LIGHTWELL_PKG=cors  NPMJS_ONLY_PKG=left-pad   # left-pad may still be on Lightwell
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BASE="${BASE:-npm-builder:permfix}"
IMAGE="${IMAGE:-npm-builder:dual-proxy-smoke}"
LIGHTWELL_PKG="${LIGHTWELL_PKG:-cors}"
# Something very unlikely on validated; override if needed.
NPMJS_ONLY_PKG="${NPMJS_ONLY_PKG:-is-number}"
PLATFORM="${PLATFORM:-linux/amd64}"

: "${SERVICE_ACCOUNT_USERNAME:?Set SERVICE_ACCOUNT_USERNAME (Pulp read SA)}"
: "${SERVICE_ACCOUNT_PASSWORD:?Set SERVICE_ACCOUNT_PASSWORD (Pulp read SA)}"

echo "[smoke] building ${IMAGE} FROM ${BASE} (platform=${PLATFORM})"
docker build --platform "${PLATFORM}" -t "${IMAGE}" -f - "${ROOT}" <<EOF
FROM ${BASE}
COPY scripts/lib/dual-registry-proxy.js scripts/lib/dual-registry-proxy.sh /usr/local/lib/npm-builder/
EOF

MISS_LOG="/tmp/npm-proxy-resolves-smoke.jsonl"
CID=""
cleanup() {
  if [[ -n "${CID}" ]]; then
    docker rm -f "${CID}" >/dev/null 2>&1 || true
  fi
}
trap cleanup EXIT

echo "[smoke] starting proxy container"
CID="$(docker run -d --platform "${PLATFORM}" \
  -e SERVICE_ACCOUNT_USERNAME \
  -e SERVICE_ACCOUNT_PASSWORD \
  -e LIGHTWELL_AUTH_PROXY_BIND=0.0.0.0 \
  -e LIGHTWELL_AUTH_PROXY_PORT=4874 \
  -e PROXY_PUBLIC_URL=http://127.0.0.1:4874 \
  -e PROXY_MISS_LOG="${MISS_LOG}" \
  -e LIGHTWELL_REGISTRY_URL="${LIGHTWELL_REGISTRY_URL:-https://packages.redhat.com/api/pulp-content/lightwell/javascript/validated}" \
  -e UPSTREAM_REGISTRY_URL="${UPSTREAM_REGISTRY_URL:-https://registry.npmjs.org}" \
  -p 4874:4874 \
  "${IMAGE}" \
  node /usr/local/lib/npm-builder/dual-registry-proxy.js)"

echo "[smoke] waiting for /-/ping (cid=${CID})"
ready=0
for _ in $(seq 1 50); do
  if curl -sf "http://127.0.0.1:4874/-/ping" >/dev/null 2>&1; then
    ready=1
    break
  fi
  sleep 0.2
done
if [[ "${ready}" -ne 1 ]]; then
  echo "[smoke] FAIL - proxy did not become ready on :4874" >&2
  docker logs "${CID}" >&2 || true
  exit 1
fi

check_source() {
  local path="$1"
  local expect="$2"
  local hdr
  hdr="$(curl -sI "http://127.0.0.1:4874${path}" | tr -d '\r' | awk -F': ' 'tolower($1)=="x-npm-proxy-source"{print $2}')"
  echo "[smoke] GET ${path} -> x-npm-proxy-source=${hdr} (expect ${expect})"
  [[ "${hdr}" == "${expect}" ]]
}

echo "[smoke] prefer-validated checks"
check_source "/${LIGHTWELL_PKG}" "lightwell"
# Versioned tarball for a known validated parent if packument alone is ambiguous:
# cors@2.8.6 is in npm-install-test inventory.
if curl -sI "http://127.0.0.1:4874/cors/-/cors-2.8.6.tgz" | grep -qi 'x-npm-proxy-source: lightwell'; then
  echo "[smoke] ok - cors@2.8.6.tgz from lightwell"
else
  echo "[smoke] FAIL - cors@2.8.6.tgz not from lightwell" >&2
  curl -sI "http://127.0.0.1:4874/cors/-/cors-2.8.6.tgz" | head -20 >&2
  exit 1
fi

echo "[smoke] npmjs fallback (expect npmjs if not on validated): /${NPMJS_ONLY_PKG}"
src="$(curl -sI "http://127.0.0.1:4874/${NPMJS_ONLY_PKG}" | tr -d '\r' | awk -F': ' 'tolower($1)=="x-npm-proxy-source"{print $2}')"
echo "[smoke] GET /${NPMJS_ONLY_PKG} -> x-npm-proxy-source=${src}"
if [[ "${src}" != "lightwell" && "${src}" != "npmjs" ]]; then
  echo "[smoke] FAIL - unexpected source '${src}'" >&2
  exit 1
fi

echo "[smoke] resolve log from container:"
docker exec "${CID}" sh -c "test -f '${MISS_LOG}' && cat '${MISS_LOG}'" || true

echo "[smoke] PASS"
