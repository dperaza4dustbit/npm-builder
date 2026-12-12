#!/usr/bin/env bash
# Shared helpers for flush-npm-priority-queue / enqueue-npm-priority-dead-letter.
# Callers set NPM_PRIORITY_SCRIPT_TAG before sourcing (log prefix).
# shellcheck shell=bash

npm_priority_soft_fail() {
    echo "[${NPM_PRIORITY_SCRIPT_TAG:-npm-priority}] WARNING: $*" >&2
    if [[ "${FLUSH_PRIORITY_STRICT:-0}" == "1" ]]; then
        exit 1
    fi
    exit 0
}

# Print the python interpreter for npm_priority.py (UBI8 prefers 3.9).
npm_priority_resolve_python() {
    if [[ -n "${NPM_BUILDER_PYTHON:-}" ]]; then
        printf '%s\n' "${NPM_BUILDER_PYTHON}"
    elif [[ -x /usr/bin/python3.9 ]]; then
        printf '%s\n' /usr/bin/python3.9
    else
        printf '%s\n' python3
    fi
}

# Require GITLAB_TOKEN + SOURCE_ROOT; set PRIORITY_PY and PACKAGES_DIR.
npm_priority_require_cli() {
    if [[ -z "${GITLAB_TOKEN:-}" ]]; then
        npm_priority_soft_fail "GITLAB_TOKEN unset; cannot enqueue"
    fi
    if [[ -z "${SOURCE_ROOT:-}" || ! -d "${SOURCE_ROOT}" ]]; then
        npm_priority_soft_fail "SOURCE_ROOT unset or missing; need calunga-javascript checkout"
    fi
    PRIORITY_PY="${SOURCE_ROOT}/hack/npm_priority.py"
    if [[ ! -f "${PRIORITY_PY}" ]]; then
        npm_priority_soft_fail "missing ${PRIORITY_PY}"
    fi
    PACKAGES_DIR="${SOURCE_ROOT}/packages"
    if [[ ! -d "${PACKAGES_DIR}" ]]; then
        npm_priority_soft_fail "missing packages dir ${PACKAGES_DIR}"
    fi
}

# Resolve enqueue mode from LIGHTWELL_BUILD_INTENT.
# Prints: "enqueue" | "dry-run" | "skip"
#   release → real enqueue (push)
#   scratch → dry-run (clone/fetch + would-enqueue logs; no push)
#   other/unset → skip
npm_priority_enqueue_mode() {
    case "${LIGHTWELL_BUILD_INTENT:-}" in
        release) echo enqueue ;;
        scratch) echo dry-run ;;
        *) echo skip ;;
    esac
}
