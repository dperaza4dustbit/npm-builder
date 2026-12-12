#!/usr/bin/env bash
# enqueue-npm-priority-dead-letter: release enqueue / scratch dry-run.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="${ROOT}/../scripts/enqueue-npm-priority-dead-letter"
PASS=0
FAIL=0

ok() { echo "ok - $*"; PASS=$((PASS + 1)); }
bad() { echo "not ok - $*"; FAIL=$((FAIL + 1)); }

tmp="$(mktemp -d)"
trap 'rm -rf "${tmp}"' EXIT

mkdir -p "${tmp}/packages/left-pad/1.2.3" "${tmp}/hack"
cat > "${tmp}/packages/left-pad/1.2.3/manifest.json" <<'EOF'
{"name": "left-pad", "version": "1.2.3", "stream": "validated"}
EOF

# Scratch without token soft-fails (dry-run still needs CLI).
if LIGHTWELL_BUILD_INTENT=scratch SOURCE_ROOT="${tmp}" \
    bash "${SCRIPT}" --manifest "${tmp}/packages/left-pad/1.2.3/manifest.json" >/dev/null; then
    ok "scratch soft-fails without GITLAB_TOKEN"
else
    bad "scratch should soft-fail without token"
fi

LIGHTWELL_BUILD_INTENT=release DEAD_LETTER_ON_FAILURE=false GITLAB_TOKEN=dummy \
    SOURCE_ROOT="${tmp}" \
    bash "${SCRIPT}" --manifest "${tmp}/packages/left-pad/1.2.3/manifest.json" >/dev/null
ok "skips non-final attempt"

if LIGHTWELL_BUILD_INTENT=release DEAD_LETTER_ON_FAILURE=true SOURCE_ROOT="${tmp}" \
    bash "${SCRIPT}" --manifest "${tmp}/packages/left-pad/1.2.3/manifest.json" >/dev/null; then
    ok "soft-fails without GITLAB_TOKEN"
else
    bad "should soft-fail without token"
fi

cat > "${tmp}/hack/npm_priority.py" <<'PY'
#!/usr/bin/env python3
import sys
from pathlib import Path
Path(__file__).resolve().parent.parent.joinpath("dead.args").write_text(
    "\n".join(sys.argv[1:]), encoding="utf-8"
)
print("stub-dead-letter")
PY
chmod +x "${tmp}/hack/npm_priority.py"

if SOURCE_ROOT="${tmp}" LIGHTWELL_BUILD_INTENT=release DEAD_LETTER_ON_FAILURE=true \
    GITLAB_TOKEN=dummy \
    PIPELINERUN_NAME=pr-js-123 COMMIT_SHA=abc \
    DEAD_LETTER_NOTE="https://example.test/pr/9" \
    bash "${SCRIPT}" \
        --manifest "${tmp}/packages/left-pad/1.2.3/manifest.json" \
        --pkg-dir packages/left-pad/1.2.3 >/dev/null \
    && grep -q 'dead-letter' "${tmp}/dead.args" \
    && grep -q 'pkg:npm/left-pad@1.2.3' "${tmp}/dead.args" \
    && grep -q 'factory-release-failed' "${tmp}/dead.args" \
    && grep -q 'pipelinerun=pr-js-123' "${tmp}/dead.args" \
    && grep -q 'https://example.test/pr/9' "${tmp}/dead.args" \
    && ! grep -q -- '--dry-run' "${tmp}/dead.args"; then
    ok "final-attempt release failure enqueues dead-letter via npm_priority.py"
else
    bad "dead-letter enqueue wiring"
    cat "${tmp}/dead.args" 2>/dev/null || true
fi

rm -f "${tmp}/dead.args"
if SOURCE_ROOT="${tmp}" LIGHTWELL_BUILD_INTENT=scratch GITLAB_TOKEN=dummy \
    bash "${SCRIPT}" \
        --manifest "${tmp}/packages/left-pad/1.2.3/manifest.json" \
        --pkg-dir packages/left-pad/1.2.3 >/dev/null \
    && grep -q 'dead-letter' "${tmp}/dead.args" \
    && grep -q 'pkg:npm/left-pad@1.2.3' "${tmp}/dead.args" \
    && grep -q -- '--dry-run' "${tmp}/dead.args" \
    && grep -q 'factory-scratch-dry-run' "${tmp}/dead.args"; then
    ok "scratch dead-letter dry-runs without DEAD_LETTER_ON_FAILURE"
else
    bad "scratch dead-letter should dry-run"
    cat "${tmp}/dead.args" 2>/dev/null || true
fi

echo "enqueue-dead-letter: ${PASS} passed, ${FAIL} failed"
[[ "${FAIL}" -eq 0 ]]
