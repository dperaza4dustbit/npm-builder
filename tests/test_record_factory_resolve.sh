#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="${ROOT}/../scripts/record-npm-factory-resolve"
PASS=0
FAIL=0
ok() { echo "ok - $*"; PASS=$((PASS + 1)); }
bad() { echo "not ok - $*"; FAIL=$((FAIL + 1)); }

tmp="$(mktemp -d)"
trap 'rm -rf "${tmp}"' EXIT
mkdir -p "${tmp}/artifact"
touch "${tmp}/artifact/left-pad-1.2.3.tgz"

cat > "${tmp}/resolve.jsonl" <<'JSONL'
{"ts":"t","source":"lightwell","url":"https://lw.example/typescript/-/typescript-5.0.0.tgz","kind":"tarball","name":"typescript","version":"5.0.0","path":"/typescript/-/typescript-5.0.0.tgz"}
{"ts":"t","source":"npmjs","url":"https://registry.npmjs.org/rollup/-/rollup-4.0.0.tgz","kind":"tarball","name":"rollup","version":"4.0.0","path":"/rollup/-/rollup-4.0.0.tgz"}
{"ts":"t","source":"npmjs","url":"https://registry.npmjs.org/rollup/-/rollup-4.0.0.tgz","kind":"tarball","name":"rollup","version":"4.0.0","path":"/rollup/-/rollup-4.0.0.tgz"}
JSONL

export WORKDIR_ROOT="${tmp}"
export ARTIFACT_ROOT="${tmp}/artifact"
export PROXY_MISS_LOG="${tmp}/resolve.jsonl"
export BUILDER_IMAGE="quay.io/light-factory/npm-builder@sha256:deadbeef"
export TASK_BUILD_NPM_PACKAGE_BUNDLE="quay.io/light-factory/npm-builder-task-bundle@sha256:buildbundle"
export TASK_ASSESS_NPM_COMPLIANCE_BUNDLE="quay.io/light-factory/npm-builder-task-bundle@sha256:assessbundle"
export TL_NPM_REGISTRY_URL="https://packages.redhat.com/api/pulp-content/lightwell/javascript/validated"

bash "${SCRIPT}"

sidecar="${ARTIFACT_ROOT}/left-pad-1.2.3.factory-resolve.json"
if [[ -f "${sidecar}" ]] \
    && jq -e '.kind == "lightwell.npm.factory-resolve"' "${sidecar}" >/dev/null \
    && jq -e '.builder_image | startswith("quay.io/light-factory/npm-builder")' "${sidecar}" >/dev/null \
    && jq -e '.task_bundles.build_npm_package | endswith("buildbundle")' "${sidecar}" >/dev/null \
    && jq -e '.task_bundles.assess_npm_compliance | endswith("assessbundle")' "${sidecar}" >/dev/null \
    && jq -e '[.resolutions[].source] | index("lightwell") and index("npmjs")' "${sidecar}" >/dev/null \
    && [[ "$(jq '.resolutions | length' "${sidecar}")" -eq 2 ]]; then
    ok "writes factory-resolve sidecar with builder, task bundles, and deduped resolutions"
else
    bad "factory-resolve sidecar missing or wrong"
    cat "${sidecar}" 2>/dev/null || true
fi

# Bundles omitted → task_bundles null
rm -f "${sidecar}"
unset TASK_BUILD_NPM_PACKAGE_BUNDLE TASK_ASSESS_NPM_COMPLIANCE_BUNDLE
bash "${SCRIPT}"
if jq -e '.task_bundles == null' "${sidecar}" >/dev/null; then
    ok "omits task_bundles when bundle env unset"
else
    bad "expected task_bundles null when unset"
    cat "${sidecar}" 2>/dev/null || true
fi

echo "record-factory-resolve: ${PASS} passed, ${FAIL} failed"
[[ "${FAIL}" -eq 0 ]]
