#!/usr/bin/env bash
# Start/stop the factory dual-registry proxy and point npm/yarn/pnpm at it.
# Intended to be sourced (caller owns set -euo pipefail).
# shellcheck shell=bash

DUAL_REGISTRY_PROXY_PID_FILE="${DUAL_REGISTRY_PROXY_PID_FILE:-/tmp/dual-registry-proxy.pid}"
DUAL_REGISTRY_PROXY_NPMRC="${DUAL_REGISTRY_PROXY_NPMRC:-/tmp/dual-registry-proxy.npmrc}"
# Prefer shared workdir so later Task steps (collect) can read the log.
if [[ -z "${PROXY_MISS_LOG:-}" ]]; then
    if [[ -n "${WORKDIR_ROOT:-}" ]]; then
        PROXY_MISS_LOG="${WORKDIR_ROOT}/npm-proxy-resolves.jsonl"
    else
        PROXY_MISS_LOG="/tmp/npm-proxy-misses.jsonl"
    fi
fi
LIGHTWELL_AUTH_PROXY_PORT="${LIGHTWELL_AUTH_PROXY_PORT:-4874}"
LIGHTWELL_AUTH_PROXY_BIND="${LIGHTWELL_AUTH_PROXY_BIND:-127.0.0.1}"
PROXY_PUBLIC_URL="${PROXY_PUBLIC_URL:-http://127.0.0.1:${LIGHTWELL_AUTH_PROXY_PORT}}"

_dual_registry_proxy_js() {
    local here
    here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
    if [[ -f "${here}/dual-registry-proxy.js" ]]; then
        echo "${here}/dual-registry-proxy.js"
    elif [[ -f "${NPM_BUILDER_LIB:-/usr/local/lib/npm-builder}/dual-registry-proxy.js" ]]; then
        echo "${NPM_BUILDER_LIB:-/usr/local/lib/npm-builder}/dual-registry-proxy.js"
    else
        echo "dual-registry-proxy.js not found" >&2
        return 1
    fi
}

dual_registry_proxy_enabled() {
    # Default off (task/LKO pass "0"). Set DUAL_REGISTRY_PROXY=1 to prefer Lightwell.
    [[ "${DUAL_REGISTRY_PROXY:-0}" == "1" ]]
}

dual_registry_proxy_should_start() {
    dual_registry_proxy_enabled || return 1
    [[ -n "${SERVICE_ACCOUNT_USERNAME:-}" && -n "${SERVICE_ACCOUNT_PASSWORD:-}" ]] || {
        echo "[dual-registry-proxy] DUAL_REGISTRY_PROXY=1 but Pulp creds missing; skipping" >&2
        return 1
    }
    return 0
}

start_dual_registry_proxy() {
    if ! dual_registry_proxy_should_start; then
        return 0
    fi
    if [[ -f "${DUAL_REGISTRY_PROXY_PID_FILE}" ]]; then
        local old
        old="$(cat "${DUAL_REGISTRY_PROXY_PID_FILE}")"
        if kill -0 "${old}" 2>/dev/null; then
            echo "[dual-registry-proxy] already running pid=${old}" >&2
            _export_npm_registry
            return 0
        fi
        rm -f "${DUAL_REGISTRY_PROXY_PID_FILE}"
    fi

    export PROXY_MISS_LOG LIGHTWELL_AUTH_PROXY_PORT LIGHTWELL_AUTH_PROXY_BIND PROXY_PUBLIC_URL
    export LIGHTWELL_REGISTRY_URL="${LIGHTWELL_REGISTRY_URL:-${TL_NPM_REGISTRY_URL:-}}"
    export UPSTREAM_REGISTRY_URL="${UPSTREAM_REGISTRY_URL:-https://registry.npmjs.org}"

    local js
    js="$(_dual_registry_proxy_js)"
    : > "${PROXY_MISS_LOG}"
    node "${js}" >&2 &
    echo $! > "${DUAL_REGISTRY_PROXY_PID_FILE}"
    echo "[dual-registry-proxy] started pid=$(cat "${DUAL_REGISTRY_PROXY_PID_FILE}") log=${PROXY_MISS_LOG}" >&2

    local i
    for i in $(seq 1 50); do
        if curl -fsS "${PROXY_PUBLIC_URL}/-/ping" >/dev/null 2>&1; then
            _export_npm_registry
            return 0
        fi
        sleep 0.1
    done
    echo "[dual-registry-proxy] ERROR: proxy did not become ready on ${PROXY_PUBLIC_URL}" >&2
    stop_dual_registry_proxy || true
    return 1
}

_export_npm_registry() {
    # Point every common client at the local proxy. Env vars beat project .npmrc
    # for npm; Berry/pnpm need their own keys; userconfig covers tools that only
    # read npmrc. Do not reuse the publish npmrc path.
    # Note: YARN_RC_FILENAME only renames the rc basename Yarn searches for — do
    # not point it at this temp file or Berry projects lose their .yarnrc.yml.
    local reg="${PROXY_PUBLIC_URL%/}/"
    local reg_no_slash="${PROXY_PUBLIC_URL%/}"

    cat > "${DUAL_REGISTRY_PROXY_NPMRC}" <<EOF
registry=${reg}
always-auth=false
fetch-retries=2
EOF

    # npm (env beats project npmrc; userconfig for subprocesses that only load rc)
    export NPM_CONFIG_USERCONFIG="${DUAL_REGISTRY_PROXY_NPMRC}"
    export npm_config_userconfig="${DUAL_REGISTRY_PROXY_NPMRC}"
    export npm_config_registry="${reg}"
    export NPM_CONFIG_REGISTRY="${reg}"
    export npm_config_always_auth="false"
    export npm_config_fetch_retries="${npm_config_fetch_retries:-2}"

    # Yarn Classic (v1)
    export YARN_REGISTRY="${reg}"

    # Yarn Berry (v2+) — maps to npmRegistryServer (overrides project yarnrc)
    export YARN_NPM_REGISTRY_SERVER="${reg_no_slash}"

    # pnpm (no longer honors npm_config_registry for registry selection)
    export pnpm_config_registry="${reg}"
    export PNPM_CONFIG_REGISTRY="${reg}"

    # Bun (npm-compatible installs)
    export BUN_CONFIG_REGISTRY="${reg_no_slash}"

    echo "[dual-registry-proxy] clients -> ${reg} (npm/yarn1/yarn-berry/pnpm/bun)" >&2
}

_clear_npm_registry_exports() {
    rm -f "${DUAL_REGISTRY_PROXY_NPMRC}"
    unset NPM_CONFIG_USERCONFIG npm_config_userconfig \
        npm_config_registry NPM_CONFIG_REGISTRY \
        npm_config_always_auth \
        YARN_REGISTRY YARN_NPM_REGISTRY_SERVER \
        pnpm_config_registry PNPM_CONFIG_REGISTRY \
        BUN_CONFIG_REGISTRY || true
}

stop_dual_registry_proxy() {
    if [[ -f "${DUAL_REGISTRY_PROXY_PID_FILE}" ]]; then
        local pid
        pid="$(cat "${DUAL_REGISTRY_PROXY_PID_FILE}")"
        if kill -0 "${pid}" 2>/dev/null; then
            kill "${pid}" 2>/dev/null || true
            wait "${pid}" 2>/dev/null || true
            echo "[dual-registry-proxy] stopped pid=${pid}" >&2
        fi
        rm -f "${DUAL_REGISTRY_PROXY_PID_FILE}"
    fi
    _clear_npm_registry_exports
}
