#!/usr/bin/env bash
# build-npm-packages fails closed when SCRATCH override is set but manifests
# under SOURCE_ROOT are not writable (Trusted Artifact extract ownership).
#
# Containerfile's test stage runs as root; root can write mode-0444 files, so
# the unwritable check must execute as a non-root uid (builder / 1001).
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BUILD="${ROOT}/scripts/build-npm-packages"
PASS=0
FAIL=0

assert_fails() {
    local name="$1"
    shift
    if "$@" >/tmp/bnp-out.txt 2>/tmp/bnp-err.txt; then
        echo "FAIL: ${name} (expected non-zero)"
        cat /tmp/bnp-err.txt >&2 || true
        FAIL=$((FAIL + 1))
    else
        if grep -q 'is not writable' /tmp/bnp-err.txt; then
            echo "PASS: ${name}"
            PASS=$((PASS + 1))
        else
            echo "FAIL: ${name} (missing 'is not writable' in stderr)"
            cat /tmp/bnp-err.txt >&2 || true
            FAIL=$((FAIL + 1))
        fi
    fi
}

tmp="$(mktemp -d)"
trap 'rm -rf "${tmp}"' EXIT

mkdir -p "${tmp}/packages/left-pad/1.2.3"
cat > "${tmp}/packages/left-pad/1.2.3/manifest.json" <<'EOF'
{
  "name": "left-pad",
  "version": "1.2.3",
  "stream": "validated"
}
EOF

chmod a-w "${tmp}/packages/left-pad/1.2.3/manifest.json"

export PATH="${ROOT}/scripts:${PATH}"
export WORKDIR_ROOT="${tmp}/workdir"
export SOURCE_ROOT="${tmp}"
export LIGHTWELL_SCRATCH_PUBLISH_VERSION="1.2.3-lwci.0"
export LIGHTWELL_BUILD_INTENT="scratch"
export PUBLISH_TO_PULP=false
mkdir -p "${WORKDIR_ROOT}"/{work,output,built}

run_as_builder() {
    if [[ "$(id -u)" -ne 0 ]]; then
        bash "${BUILD}" packages/left-pad/1.2.3
        return
    fi
    if ! id -u builder >/dev/null 2>&1; then
        echo "SKIP: need builder user when running as root" >&2
        exit 0
    fi
    # Root can write mode-0444; drop to builder for a real EACCES/non-writable check.
    chmod -R a+rX "${tmp}"
    chmod a-w "${tmp}/packages/left-pad/1.2.3/manifest.json"
    chown -R builder:builder "${WORKDIR_ROOT}"
    cat > "${tmp}/run-as-builder.sh" <<EOF
#!/bin/bash
set -euo pipefail
export PATH="${PATH}"
export WORKDIR_ROOT="${WORKDIR_ROOT}"
export SOURCE_ROOT="${SOURCE_ROOT}"
export LIGHTWELL_SCRATCH_PUBLISH_VERSION="${LIGHTWELL_SCRATCH_PUBLISH_VERSION}"
export LIGHTWELL_BUILD_INTENT="${LIGHTWELL_BUILD_INTENT}"
export PUBLISH_TO_PULP="${PUBLISH_TO_PULP}"
exec bash "${BUILD}" packages/left-pad/1.2.3
EOF
    chmod +x "${tmp}/run-as-builder.sh"
    su -s /bin/bash builder -c "${tmp}/run-as-builder.sh"
}

assert_fails "unwritable SOURCE_ROOT blocks SCRATCH rewrite" run_as_builder

echo "build-npm-packages source writable: ${PASS} passed, ${FAIL} failed"
[[ "${FAIL}" -eq 0 ]]
