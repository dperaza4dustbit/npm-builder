#!/usr/bin/env bash
# Dual-registry proxy: dumb prefer-Lightwell (no packument merge) + miss parsing.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROXY_JS="${ROOT}/../scripts/lib/dual-registry-proxy.js"
PROXY_SH="${ROOT}/../scripts/lib/dual-registry-proxy.sh"
FLUSH="${ROOT}/../scripts/flush-npm-priority-queue"
PASS=0
FAIL=0

ok() { echo "ok - $*"; PASS=$((PASS + 1)); }
bad() { echo "not ok - $*"; FAIL=$((FAIL + 1)); }

if [[ ! -f "${PROXY_JS}" ]]; then
    echo "missing ${PROXY_JS}" >&2
    exit 1
fi

if grep -q 'mergeNpmjsPackument\|Merge npmjs' "${PROXY_JS}"; then
    bad "proxy must not merge packuments"
else
    ok "no packument merge helper"
fi

if ! grep -q 'dumb prefer-Lightwell' "${PROXY_JS}"; then
    bad "proxy should advertise dumb prefer-Lightwell mode"
else
    ok "dumb mode banner present"
fi

# Miss-path parsing via a tiny node extract (same regex as the proxy).
node <<'NODE'
const assert = require('assert');
function parseMissPath(pathOnly) {
  const path = (pathOnly || '').split('?')[0];
  const tarball = path.match(
    /^\/((?:@[^/]+\/)?[^/]+)\/-\/([^/]+)-(\d+\.\d+\.\d+[^-]*?(?:-[0-9A-Za-z.-]+)?)\.tgz$/,
  );
  if (tarball) {
    return { path, kind: 'tarball', name: decodeURIComponent(tarball[1]), version: tarball[3] };
  }
  const packument = path.match(/^\/((?:@[^/]+\/)?[^/]+)$/);
  if (packument && !path.startsWith('/-/') && !path.startsWith('/api/')) {
    return { path, kind: 'packument', name: decodeURIComponent(packument[1]) };
  }
  return { path, kind: 'other' };
}
const t = parseMissPath('/typescript/-/typescript-4.9.5.tgz');
assert.strictEqual(t.kind, 'tarball');
assert.strictEqual(t.name, 'typescript');
assert.strictEqual(t.version, '4.9.5');
const s = parseMissPath('/@babel/cli/-/cli-7.29.17.tgz');
assert.strictEqual(s.name, '@babel/cli');
assert.strictEqual(s.version, '7.29.17');
const p = parseMissPath('/rollup');
assert.strictEqual(p.kind, 'packument');
assert.strictEqual(p.name, 'rollup');
console.log('parse ok');
NODE
ok "miss path parsing"

tmp="$(mktemp -d)"
trap 'rm -rf "${tmp}"' EXIT
miss="${tmp}/misses.jsonl"
cat > "${miss}" <<'EOF'
{"ts":"t","kind":"tarball","name":"typescript","version":"4.9.5","path":"/typescript/-/typescript-4.9.5.tgz"}
{"ts":"t","kind":"packument","name":"rollup","path":"/rollup"}
{"ts":"t","kind":"tarball","name":"typescript","version":"4.9.5","path":"/typescript/-/typescript-4.9.5.tgz"}
EOF

# Default: flush off when FLUSH_NPM_PRIORITY_QUEUE_ALLOW unset/0.
flush_out="$(LIGHTWELL_BUILD_INTENT=release bash "${FLUSH}" --miss-log "${miss}" 2>&1)" || true
if echo "${flush_out}" | grep -q 'FLUSH_NPM_PRIORITY_QUEUE_ALLOW=0'; then
    ok "flush skipped by default (FLUSH_NPM_PRIORITY_QUEUE_ALLOW=0)"
else
    bad "flush should skip when ALLOW unset/0"
    echo "${flush_out}" >&2
fi

# With ALLOW: scratch without token soft-fails (dry-run still needs GITLAB_TOKEN).
if FLUSH_NPM_PRIORITY_QUEUE_ALLOW=1 LIGHTWELL_BUILD_INTENT=scratch \
    bash "${FLUSH}" --miss-log "${miss}" >/dev/null; then
    ok "scratch flush soft-fails without GITLAB_TOKEN"
else
    bad "scratch flush should soft-fail without token"
fi

# With ALLOW: release without token soft-fails (exit 0).
if FLUSH_NPM_PRIORITY_QUEUE_ALLOW=1 LIGHTWELL_BUILD_INTENT=release \
    bash "${FLUSH}" --miss-log "${miss}" >/dev/null; then
    ok "flush soft-fails without GITLAB_TOKEN"
else
    bad "flush should soft-fail without token"
fi

sidecar_dir="${tmp}/art"
mkdir -p "${sidecar_dir}"
cat > "${sidecar_dir}/pkg.tl-compliance.json" <<'EOF'
{
  "missing_gaps": [
    {"name": "left-pad", "version": "1.2.3", "requested": "^1.0.0"}
  ]
}
EOF

# Stub npm_priority.py: release enqueue + scratch dry-run both invoke it.
fake_src="${tmp}/calunga"
mkdir -p "${fake_src}/hack" "${fake_src}/packages"
cat > "${fake_src}/hack/npm_priority.py" <<'PY'
#!/usr/bin/env python3
import sys
from pathlib import Path
Path(sys.argv[0]).resolve().parent.parent.joinpath("enqueue.args").write_text(
    "\n".join(sys.argv[1:]), encoding="utf-8"
)
print("stub-enqueued")
PY
chmod +x "${fake_src}/hack/npm_priority.py"
if FLUSH_NPM_PRIORITY_QUEUE_ALLOW=1 SOURCE_ROOT="${fake_src}" \
    LIGHTWELL_BUILD_INTENT=release GITLAB_TOKEN=dummy \
    bash "${FLUSH}" --miss-log "${miss}" >/dev/null \
    && grep -q 'enqueue' "${fake_src}/enqueue.args" \
    && grep -q 'factory-toolchain' "${fake_src}/enqueue.args" \
    && grep -q 'factory-flush' "${fake_src}/enqueue.args" \
    && ! grep -q -- '--dry-run' "${fake_src}/enqueue.args"; then
    ok "flush delegates to SOURCE_ROOT/hack/npm_priority.py"
else
    bad "flush should call npm_priority.py enqueue"
    cat "${fake_src}/enqueue.args" 2>/dev/null || true
fi

rm -f "${fake_src}/enqueue.args"
if FLUSH_NPM_PRIORITY_QUEUE_ALLOW=1 SOURCE_ROOT="${fake_src}" \
    LIGHTWELL_BUILD_INTENT=scratch GITLAB_TOKEN=dummy \
    bash "${FLUSH}" --miss-log "${miss}" >/dev/null \
    && grep -q 'enqueue' "${fake_src}/enqueue.args" \
    && grep -q 'factory-toolchain' "${fake_src}/enqueue.args" \
    && grep -q -- '--dry-run' "${fake_src}/enqueue.args"; then
    ok "scratch flush dry-runs via npm_priority.py --dry-run"
else
    bad "scratch flush should pass --dry-run"
    cat "${fake_src}/enqueue.args" 2>/dev/null || true
fi

rm -f "${fake_src}/enqueue.args"
if FLUSH_NPM_PRIORITY_QUEUE_ALLOW=1 SOURCE_ROOT="${fake_src}" \
    LIGHTWELL_BUILD_INTENT=scratch GITLAB_TOKEN=dummy \
    bash "${FLUSH}" --artifact-dir "${sidecar_dir}" >/dev/null \
    && grep -q 'dependency-closure' "${fake_src}/enqueue.args" \
    && grep -q -- '--dry-run' "${fake_src}/enqueue.args"; then
    ok "scratch assess flush dry-runs dependency-closure"
else
    bad "scratch assess flush should dry-run dependency-closure"
    cat "${fake_src}/enqueue.args" 2>/dev/null || true
fi

# Client wiring: npm / yarn classic / yarn berry / pnpm / bun + userconfig npmrc
# shellcheck source=../scripts/lib/dual-registry-proxy.sh
source "${PROXY_SH}"
export DUAL_REGISTRY_PROXY=0
if dual_registry_proxy_enabled; then
    bad "proxy should be off when DUAL_REGISTRY_PROXY=0"
else
    ok "proxy off when DUAL_REGISTRY_PROXY=0"
fi
export DUAL_REGISTRY_PROXY=1
if dual_registry_proxy_enabled; then
    ok "proxy on when DUAL_REGISTRY_PROXY=1"
else
    bad "proxy should enable when DUAL_REGISTRY_PROXY=1"
fi
export DUAL_REGISTRY_PROXY_NPMRC="${tmp}/proxy.npmrc"
export PROXY_PUBLIC_URL="http://127.0.0.1:4874"
_export_npm_registry
if [[ "${npm_config_registry}" == "http://127.0.0.1:4874/" \
    && "${NPM_CONFIG_REGISTRY}" == "http://127.0.0.1:4874/" \
    && "${YARN_REGISTRY}" == "http://127.0.0.1:4874/" \
    && "${YARN_NPM_REGISTRY_SERVER}" == "http://127.0.0.1:4874" \
    && "${pnpm_config_registry}" == "http://127.0.0.1:4874/" \
    && "${PNPM_CONFIG_REGISTRY}" == "http://127.0.0.1:4874/" \
    && "${BUN_CONFIG_REGISTRY}" == "http://127.0.0.1:4874" \
    && "${NPM_CONFIG_USERCONFIG}" == "${DUAL_REGISTRY_PROXY_NPMRC}" \
    && -f "${DUAL_REGISTRY_PROXY_NPMRC}" ]] \
    && grep -q '^registry=http://127.0.0.1:4874/$' "${DUAL_REGISTRY_PROXY_NPMRC}"; then
    ok "client env + userconfig npmrc cover npm/yarn/pnpm/bun"
else
    bad "client registry exports incomplete"
    env | grep -E 'registry|REGISTRY|USERCONFIG|YARN_|pnpm_|BUN_' >&2 || true
    cat "${DUAL_REGISTRY_PROXY_NPMRC}" >&2 || true
fi
_clear_npm_registry_exports
if [[ -f "${DUAL_REGISTRY_PROXY_NPMRC}" ]]; then
    bad "npmrc should be removed on clear"
else
    ok "clears proxy npmrc on stop path"
fi

echo "dual-registry-proxy: ${PASS} passed, ${FAIL} failed"
[[ "${FAIL}" -eq 0 ]]
