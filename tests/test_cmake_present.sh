#!/usr/bin/env bash
# Require cmake in the built image (mimalloc / libmimalloc-sys NAPI builds).
# Host runs of run_tests.sh skip when the Node 22 side install is absent.
set -euo pipefail

if [[ ! -x /opt/nodejs/22/bin/node ]]; then
    echo "[test] skip cmake present (image Node 22 side install not present on host)"
    exit 0
fi

command -v cmake >/dev/null
cmake --version
echo "[test] cmake present: $(command -v cmake)"
