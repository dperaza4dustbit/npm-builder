#!/usr/bin/env bash
# reattach-npm-cdx: copy CycloneDX referrers from build digest to assess digest.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT="${ROOT}/scripts/reattach-npm-cdx"
fail=0

pass() { echo "PASS: $*"; }
die() { echo "FAIL: $*" >&2; fail=1; }

work="$(mktemp -d)"
trap 'rm -rf "${work}"' EXIT

AUTHFILE="${work}/auth.json"
echo '{}' > "${AUTHFILE}"

# Fake oras: record argv; discover returns one digest; pull writes a file; attach ok.
oras_log="${work}/oras.log"
cat > "${work}/oras" <<EOF
#!/usr/bin/env bash
set -euo pipefail
echo "\$*" >> "${oras_log}"
cmd="\$1"
shift
case "\${cmd}" in
  discover)
    echo "sha256:cdxdeadbeef"
    ;;
  pull)
    out="."
    while [[ \$# -gt 0 ]]; do
      if [[ "\$1" == "-o" ]]; then
        out="\$2"
        shift 2
        continue
      fi
      shift
    done
    echo '{"bomFormat":"CycloneDX"}' > "\${out}/pkg.bom.json"
    ;;
  attach)
    ;;
  *)
    echo "unexpected oras \${cmd}" >&2
    exit 1
    ;;
esac
EOF
chmod +x "${work}/oras"
export PATH="${work}:${PATH}"

# --- happy path (all = fetch then attach) ---
SOURCE_IMAGE="quay.io/ex/npm@sha256:buildaaa" \
TARGET_IMAGE="quay.io/ex/npm@sha256:assessbbb" \
AUTHFILE="${AUTHFILE}" \
IMAGE_EXPIRES_AFTER="7d" \
  "${SCRIPT}" || die "happy path exited non-zero"

if grep -q 'discover' "${oras_log}" \
  && grep -q 'pull' "${oras_log}" \
  && grep -q 'attach' "${oras_log}" \
  && grep -q 'quay.io/ex/npm@sha256:assessbbb' "${oras_log}" \
  && grep -q 'quay.expires-after=7d' "${oras_log}"
then
  pass "happy path discover/pull/attach with expiry"
else
  die "happy path missing expected oras calls: $(cat "${oras_log}")"
fi

# --- fetch then attach (assess ordering) ---
: > "${oras_log}"
staging="${work}/cdx-stage"
rm -rf "${staging}"
SOURCE_IMAGE="quay.io/ex/npm@sha256:buildaaa" \
AUTHFILE="${AUTHFILE}" \
CDX_STAGING_DIR="${staging}" \
  "${SCRIPT}" fetch || die "fetch exited non-zero"

if ! grep -q 'discover' "${oras_log}" || ! grep -q 'pull' "${oras_log}" \
  || grep -q 'attach' "${oras_log}"
then
  die "fetch should discover+pull only: $(cat "${oras_log}")"
fi
if [[ ! -f "${staging}/sha256_cdxdeadbeef/pkg.bom.json" ]]; then
  die "fetch did not stage pkg.bom.json"
fi
pass "fetch stages CDX before attach"

: > "${oras_log}"
TARGET_IMAGE="quay.io/ex/npm@sha256:assessbbb" \
AUTHFILE="${AUTHFILE}" \
CDX_STAGING_DIR="${staging}" \
IMAGE_EXPIRES_AFTER="7d" \
  "${SCRIPT}" attach || die "attach exited non-zero"

if grep -q 'discover' "${oras_log}" || grep -q 'pull' "${oras_log}" \
  || ! grep -q 'attach' "${oras_log}" \
  || ! grep -q 'quay.io/ex/npm@sha256:assessbbb' "${oras_log}"
then
  die "attach should attach only: $(cat "${oras_log}")"
fi
pass "attach uses staged CDX without rediscover"

# --- discover registry error fails closed (not empty-referrers) ---
: > "${oras_log}"
cat > "${work}/oras" <<EOF
#!/usr/bin/env bash
set -euo pipefail
echo "\$*" >> "${oras_log}"
if [[ "\$1" == "discover" ]]; then
  echo "Error response from registry: manifest invalid" >&2
  exit 1
fi
echo "unexpected \$*" >&2
exit 1
EOF
chmod +x "${work}/oras"

if SOURCE_IMAGE="quay.io/ex/npm@sha256:buildaaa" \
  AUTHFILE="${AUTHFILE}" \
  CDX_STAGING_DIR="${work}/cdx-err" \
  "${SCRIPT}" fetch 2>/dev/null
then
  die "discover failure should fail"
else
  pass "discover failure fails closed"
fi

# Restore working fake oras for remaining cases.
cat > "${work}/oras" <<EOF
#!/usr/bin/env bash
set -euo pipefail
echo "\$*" >> "${oras_log}"
cmd="\$1"
shift
case "\${cmd}" in
  discover)
    echo "sha256:cdxdeadbeef"
    ;;
  pull)
    out="."
    while [[ \$# -gt 0 ]]; do
      if [[ "\$1" == "-o" ]]; then
        out="\$2"
        shift 2
        continue
      fi
      shift
    done
    echo '{"bomFormat":"CycloneDX"}' > "\${out}/pkg.bom.json"
    ;;
  attach)
    ;;
  *)
    echo "unexpected oras \${cmd}" >&2
    exit 1
    ;;
esac
EOF
chmod +x "${work}/oras"

# --- no referrers fails closed ---
: > "${oras_log}"
cat > "${work}/oras" <<EOF
#!/usr/bin/env bash
set -euo pipefail
echo "\$*" >> "${oras_log}"
if [[ "\$1" == "discover" ]]; then
  exit 0
fi
echo "unexpected \$*" >&2
exit 1
EOF
chmod +x "${work}/oras"

if SOURCE_IMAGE="quay.io/ex/npm@sha256:buildaaa" \
  TARGET_IMAGE="quay.io/ex/npm@sha256:assessbbb" \
  AUTHFILE="${AUTHFILE}" \
  "${SCRIPT}" 2>/dev/null
then
  die "empty discover should fail"
else
  pass "empty discover fails closed"
fi

# Restore fake oras again.
cat > "${work}/oras" <<EOF
#!/usr/bin/env bash
set -euo pipefail
echo "\$*" >> "${oras_log}"
cmd="\$1"
shift
case "\${cmd}" in
  discover) echo "sha256:cdxdeadbeef" ;;
  pull)
    out="."
    while [[ \$# -gt 0 ]]; do
      if [[ "\$1" == "-o" ]]; then out="\$2"; shift 2; continue; fi
      shift
    done
    echo '{"bomFormat":"CycloneDX"}' > "\${out}/pkg.bom.json"
    ;;
  attach) ;;
  *) echo "unexpected oras \${cmd}" >&2; exit 1 ;;
esac
EOF
chmod +x "${work}/oras"

# --- rejects unpinned SOURCE ---
if SOURCE_IMAGE="quay.io/ex/npm:tag" \
  TARGET_IMAGE="quay.io/ex/npm@sha256:assessbbb" \
  AUTHFILE="${AUTHFILE}" \
  "${SCRIPT}" 2>/dev/null
then
  die "unpinned SOURCE_IMAGE should fail"
else
  pass "rejects unpinned SOURCE_IMAGE"
fi

# --- rejects missing AUTHFILE ---
if SOURCE_IMAGE="quay.io/ex/npm@sha256:buildaaa" \
  TARGET_IMAGE="quay.io/ex/npm@sha256:assessbbb" \
  AUTHFILE="${work}/missing.json" \
  "${SCRIPT}" 2>/dev/null
then
  die "missing AUTHFILE should fail"
else
  pass "rejects missing AUTHFILE"
fi

if [[ "${fail}" -ne 0 ]]; then
  exit 1
fi
echo "All reattach-npm-cdx tests passed."
