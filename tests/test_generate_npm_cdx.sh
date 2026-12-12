#!/usr/bin/env bash
# generate-npm-cdx: CycloneDX SBOM next to the SPDX identity, with stream pedigree.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
GEN="${ROOT}/scripts/generate-npm-cdx"
REPO_URL="https://example.test/npm/validated"
fail=0

pass() { echo "PASS: $*"; }
die() { echo "FAIL: $*" >&2; fail=1; }

make_tarball() {
    local dest="$1" name="$2" version="$3" purl="$4"
    local license_json="${5:-}" license_file_name="${6:-}" license_file_body="${7:-}"
    local dir
    dir="$(mktemp -d)"
    mkdir -p "${dir}/package/sboms"
    if [[ -n "${license_json}" ]]; then
        jq -n --arg name "${name}" --arg version "${version}" --argjson license "${license_json}" \
            '{name: $name, version: $version, license: $license}' > "${dir}/package/package.json"
    else
        jq -n --arg name "${name}" --arg version "${version}" \
            '{name: $name, version: $version}' > "${dir}/package/package.json"
    fi
    if [[ -n "${license_file_name}" ]]; then
        printf '%s\n' "${license_file_body}" > "${dir}/package/${license_file_name}"
    fi
    jq -n --arg name "${name}" --arg version "${version}" --arg purl "${purl}" \
        '{
          spdxVersion: "SPDX-2.3",
          name: ($name + "@" + $version),
          packages: [{
            SPDXID: "SPDXRef-Package",
            name: $name,
            versionInfo: $version,
            externalRefs: [{referenceType: "purl", referenceLocator: $purl}]
          }]
        }' > "${dir}/package/sboms/redhat.spdx.json"
    tar -czf "${dest}" -C "${dir}" package
    rm -rf "${dir}"
}

git_tip() {
    local repo="$1" branch="$2" message="$3"
    git init -q "${repo}"
    git -C "${repo}" checkout -q -b "${branch}"
    echo tip > "${repo}/README"
    git -C "${repo}" add README
    git -C "${repo}" \
        -c user.email="cdx@example.com" \
        -c user.name="cdx" \
        -c commit.gpgsign=false \
        commit -q -m "${message}"
}

run_case() {
    local work="$1"
    SBOM_REPOSITORY_URL="${REPO_URL}" \
    ARTIFACT_ROOT="${work}/artifact" \
    SOURCE_ROOT="${work}/source" \
    BUILT_LIST="${work}/built.txt" \
    CDX_ROOT="${work}/cdx" \
    WORKDIR_ROOT="${work}" \
        "${GEN}"
}

assert_subject_shape() {
    local doc="$1"
    local comps meta_comp components_bom ancestor_bom tools tools_ver supplier_url schema
    comps="$(jq -c '.components' "${doc}")"
    meta_comp="$(jq -r '.metadata.component // empty' "${doc}")"
    components_bom="$(jq -r '.components[0]["bom-ref"]' "${doc}")"
    ancestor_bom="$(jq -r '.components[0].pedigree.ancestors[0]["bom-ref"] // empty' "${doc}")"
    tools="$(jq -r '.metadata.tools.components[0].name' "${doc}")"
    tools_ver="$(jq -r '.metadata.tools.components[0].version // empty' "${doc}")"
    supplier_url="$(jq -r '.metadata.supplier.url[0]' "${doc}")"
    schema="$(jq -r '.["$schema"] // empty' "${doc}")"
    [[ "$(jq -r '.components | length' "${doc}")" == "1" ]] || die "expected components[0] ${comps}"
    # Subject is components[0] only (PNC shape); no metadata.component.
    [[ -n "${components_bom}" && "${components_bom}" != "null" ]] \
        || die "components[0] must carry bom-ref"
    [[ -z "${meta_comp}" || "${meta_comp}" == "null" ]] \
        || die "metadata.component must be absent (${meta_comp})"
    [[ "$(jq '[.. | objects | .["bom-ref"]? // empty] | length' "${doc}")" \
        == "$(jq '[.. | objects | .["bom-ref"]? // empty] | unique | length' "${doc}")" ]] \
        || die "duplicate bom-ref in document"
    [[ -z "${ancestor_bom}" ]] || die "ancestor must not carry bom-ref (${ancestor_bom})"
    [[ "${tools}" == "write_npm_cdx" ]] || die "tools ${tools}"
    [[ -n "${tools_ver}" ]] || die "tools version missing"
    [[ "${supplier_url}" == "https://www.redhat.com" ]] \
        || die "supplier url ${supplier_url}"
    [[ "$(jq -r '.components[0].supplier.name' "${doc}")" == "Red Hat Lightwell" ]] \
        || die "component supplier missing"
    [[ "${schema}" == "http://cyclonedx.org/schema/bom-1.7.schema.json" ]] \
        || die "\$schema ${schema}"
}

assert_hashes() {
    local doc="$1" tgz="$2"
    local got_sha1 got_sha256 got_sha512 exp_sha1 exp_sha256 exp_sha512
    got_sha1="$(jq -r '.components[0].hashes[] | select(.alg=="SHA-1") | .content' "${doc}")"
    got_sha256="$(jq -r '.components[0].hashes[] | select(.alg=="SHA-256") | .content' "${doc}")"
    got_sha512="$(jq -r '.components[0].hashes[] | select(.alg=="SHA-512") | .content' "${doc}")"
    exp_sha1="$(sha1sum "${tgz}" | awk '{print $1}')"
    exp_sha256="$(sha256sum "${tgz}" | awk '{print $1}')"
    exp_sha512="$(sha512sum "${tgz}" | awk '{print $1}')"
    [[ "${got_sha1}" == "${exp_sha1}" ]] || die "SHA-1 ${got_sha1} != ${exp_sha1}"
    [[ "${got_sha256}" == "${exp_sha256}" ]] || die "SHA-256 mismatch"
    [[ "${got_sha512}" == "${exp_sha512}" ]] || die "SHA-512 mismatch"
}

# --- validated: ancestor, empty patches, no git read ---
work="$(mktemp -d)"
mkdir -p "${work}/source/packages/left-pad/1.2.3" "${work}/artifact"
jq -n --arg url "https://invalid.example/does-not-exist.git" '{
  name: "left-pad",
  version: "1.2.3",
  stream: "validated",
  upstream: {version: "1.2.3", source: {url: "https://example.test/left-pad.git", ref: "1.2.3"}},
  source: {url: $url, ref: "1.2.3"}
}' > "${work}/source/packages/left-pad/1.2.3/manifest.json"
make_tarball "${work}/artifact/left-pad-1.2.3.tgz" left-pad 1.2.3 "pkg:npm/left-pad@1.2.3" \
    '"MIT"'
printf '%s\n' "packages/left-pad/1.2.3" > "${work}/built.txt"
if run_case "${work}"; then
    doc="$(find "${work}/cdx" -name '*.bom.json' | head -1)"
    name="$(jq -r '.components[0].name' "${doc}")"
    version="$(jq -r '.components[0].version' "${doc}")"
    purl="$(jq -r '.components[0].purl' "${doc}")"
    patches="$(jq -c '.components[0].pedigree.patches // empty' "${doc}")"
    ancestor="$(jq -r '.components[0].pedigree.ancestors[0].version' "${doc}")"
    notes="$(jq -r '.components[0].pedigree.notes' "${doc}")"
    license_id="$(jq -r '.components[0].licenses[0].license.id' "${doc}")"
    license_ack="$(jq -r '.components[0].licenses[0].license.acknowledgement // empty' "${doc}")"
    vulns="$(jq '.vulnerabilities // empty' "${doc}")"
    [[ "${name}" == "left-pad" && "${version}" == "1.2.3" ]] || die "validated identity ${name}@${version}"
    [[ "${purl}" == "pkg:npm/left-pad@1.2.3?repository_url=https%3A%2F%2Fexample.test%2Fnpm%2Fvalidated" ]] \
        || die "validated purl ${purl}"
    [[ -z "${patches}" && "${ancestor}" == "1.2.3" ]] || die "validated pedigree patches=${patches} ancestor=${ancestor}"
    [[ "${notes}" == "Lightwell validated build of left-pad 1.2.3." ]] || die "validated notes ${notes}"
    [[ "${notes}" != *"Build "* ]] || die "notes still contain redundant Build clause"
    [[ "${license_id}" == "MIT" && -z "${vulns}" ]] || die "validated license/vex ${license_id}"
    [[ "${license_ack}" == "declared" ]] || die "validated license acknowledgement ${license_ack}"
    assert_subject_shape "${doc}"
    assert_hashes "${doc}" "${work}/artifact/left-pad-1.2.3.tgz"
    pass "validated SBOM has ancestor, hashes, license, and no empty patches"
else
    die "validated generate-npm-cdx failed"
fi
rm -rf "${work}"

# --- SEE LICENSE IN ./LICENSE → SPDX id from file ---
work="$(mktemp -d)"
mkdir -p "${work}/source/packages/gateway/2.5.6" "${work}/artifact"
jq -n '{
  name: "@apollo/gateway", version: "2.5.6", stream: "validated",
  upstream: {version: "2.5.6"}, source: {url: "https://example.test/x.git", ref: "2.5.6"}
}' > "${work}/source/packages/gateway/2.5.6/manifest.json"
make_tarball "${work}/artifact/gateway-2.5.6.tgz" "@apollo/gateway" "2.5.6" \
    "pkg:npm/%40apollo/gateway@2.5.6" \
    '"SEE LICENSE IN ./LICENSE"' \
    "LICENSE" \
    $'Elastic License 2.0\n\nURL: https://www.elastic.co/licensing/elastic-license\n'
printf '%s\n' "packages/gateway/2.5.6" > "${work}/built.txt"
if run_case "${work}"; then
    doc="$(find "${work}/cdx" -name '*.bom.json' | head -1)"
    license_id="$(jq -r '.components[0].licenses[0].license.id' "${doc}")"
    ancestor_bom="$(jq -r '.components[0].pedigree.ancestors[0]["bom-ref"] // empty' "${doc}")"
    [[ "${license_id}" == "Elastic-2.0" ]] || die "SEE LICENSE IN id ${license_id}"
    [[ -z "${ancestor_bom}" ]] || die "validated same-version ancestor bom-ref ${ancestor_bom}"
    pass "SEE LICENSE IN LICENSE maps to Elastic-2.0 without ancestor bom-ref"
else
    die "SEE LICENSE IN generate-npm-cdx failed"
fi
rm -rf "${work}"

# --- unknown license text fail-opens to license.name ---
work="$(mktemp -d)"
mkdir -p "${work}/source/packages/left-pad/1.2.3" "${work}/artifact"
jq -n '{
  name: "left-pad", version: "1.2.3", stream: "validated",
  upstream: {version: "1.2.3"}, source: {url: "https://example.test/x.git", ref: "1.2.3"}
}' > "${work}/source/packages/left-pad/1.2.3/manifest.json"
make_tarball "${work}/artifact/left-pad-1.2.3.tgz" left-pad 1.2.3 "pkg:npm/left-pad@1.2.3" \
    '"Custom Company License v3"'
printf '%s\n' "packages/left-pad/1.2.3" > "${work}/built.txt"
if run_case "${work}"; then
    doc="$(find "${work}/cdx" -name '*.bom.json' | head -1)"
    license_name="$(jq -r '.components[0].licenses[0].license.name' "${doc}")"
    license_id="$(jq -r '.components[0].licenses[0].license.id // empty' "${doc}")"
    [[ "${license_name}" == "Custom Company License v3" && -z "${license_id}" ]] \
        || die "fail-open license name=${license_name} id=${license_id}"
    pass "unknown license fail-opens to license.name"
else
    die "unknown license generate-npm-cdx failed"
fi
rm -rf "${work}"

# --- no declared license → NOASSERTION ---
work="$(mktemp -d)"
mkdir -p "${work}/source/packages/left-pad/1.2.3" "${work}/artifact"
jq -n '{
  name: "left-pad", version: "1.2.3", stream: "validated",
  upstream: {version: "1.2.3"}, source: {url: "https://example.test/x.git", ref: "1.2.3"}
}' > "${work}/source/packages/left-pad/1.2.3/manifest.json"
make_tarball "${work}/artifact/left-pad-1.2.3.tgz" left-pad 1.2.3 "pkg:npm/left-pad@1.2.3"
printf '%s\n' "packages/left-pad/1.2.3" > "${work}/built.txt"
if run_case "${work}"; then
    doc="$(find "${work}/cdx" -name '*.bom.json' | head -1)"
    license_name="$(jq -r '.components[0].licenses[0].license.name' "${doc}")"
    license_id="$(jq -r '.components[0].licenses[0].license.id // empty' "${doc}")"
    license_ack="$(jq -r '.components[0].licenses[0].license.acknowledgement // empty' "${doc}")"
    [[ "${license_name}" == "NOASSERTION" && -z "${license_id}" && -z "${license_ack}" ]] \
        || die "NOASSERTION name=${license_name} id=${license_id} ack=${license_ack}"
    pass "undeclared license writes NOASSERTION"
else
    die "undeclared license generate-npm-cdx failed"
fi
rm -rf "${work}"

# --- non-SPDX tokens never land in license.id (schema-invalid); expressions;
#     full SPDX enum covers ids outside the old shortlist (BSD-4-Clause) ---
# "<package.json license JSON>|<jq path that must equal the value>"
for case in \
    '"UNLICENSED"|.components[0].licenses[0].license.name' \
    '"BSD"|.components[0].licenses[0].license.name' \
    '"MIT OR Apache-2.0"|.components[0].licenses[0].expression' \
    '"(MIT AND Zlib)"|.components[0].licenses[0].expression' \
    '"mit"|.components[0].licenses[0].license.id' \
    '"BSD-4-Clause"|.components[0].licenses[0].license.id'
do
    license_json="${case%%|*}"
    path="${case#*|}"
    work="$(mktemp -d)"
    mkdir -p "${work}/source/packages/left-pad/1.2.3" "${work}/artifact"
    jq -n '{
      name: "left-pad", version: "1.2.3", stream: "validated",
      upstream: {version: "1.2.3"}, source: {url: "https://example.test/x.git", ref: "1.2.3"}
    }' > "${work}/source/packages/left-pad/1.2.3/manifest.json"
    make_tarball "${work}/artifact/left-pad-1.2.3.tgz" left-pad 1.2.3 "pkg:npm/left-pad@1.2.3" \
        "${license_json}"
    printf '%s\n' "packages/left-pad/1.2.3" > "${work}/built.txt"
    if run_case "${work}"; then
        doc="$(find "${work}/cdx" -name '*.bom.json' | head -1)"
        want="$(jq -r . <<<"${license_json}")"
        [[ "${want}" == "mit" ]] && want="MIT"   # known ids are canonicalized
        got="$(jq -r "${path} // empty" "${doc}")"
        id="$(jq -r '.components[0].licenses[0].license.id // empty' "${doc}")"
        if [[ "${got}" == "${want}" ]] && { [[ "${path}" == *".id" ]] || [[ -z "${id}" ]]; }; then
            pass "license ${license_json} -> ${path}"
        else
            die "license ${license_json}: ${path}=${got} id=${id}"
        fi
    else
        die "license ${license_json} generate-npm-cdx failed"
    fi
    rm -rf "${work}"
done

# --- missing repository url ---
work="$(mktemp -d)"
if SBOM_REPOSITORY_URL="" ARTIFACT_ROOT="${work}" BUILT_LIST="${work}/built.txt" \
    SOURCE_ROOT="${work}" CDX_ROOT="${work}/cdx" "${GEN}" >/dev/null 2>&1
then
    die "empty repository url should fail"
else
    pass "empty repository url fails"
fi
rm -rf "${work}"

# --- SPDX mismatch ---
work="$(mktemp -d)"
mkdir -p "${work}/source/packages/left-pad/1.2.3" "${work}/artifact"
jq -n '{name:"left-pad",version:"1.2.3",stream:"validated",upstream:{version:"1.2.3"},source:{url:"https://example.test/x.git",ref:"1.2.3"}}' \
    > "${work}/source/packages/left-pad/1.2.3/manifest.json"
make_tarball "${work}/artifact/left-pad-1.2.3.tgz" left-pad 1.2.3 "pkg:npm/left-pad@9.9.9"
printf '%s\n' "packages/left-pad/1.2.3" > "${work}/built.txt"
if run_case "${work}" >/dev/null 2>&1; then
    die "SPDX mismatch should fail"
else
    pass "SPDX identity mismatch fails"
fi
rm -rf "${work}"

# --- SPDX package with name/version but no purl ---
work="$(mktemp -d)"
mkdir -p "${work}/source/packages/left-pad/1.2.3" "${work}/artifact"
jq -n '{name:"left-pad",version:"1.2.3",stream:"validated",upstream:{version:"1.2.3"},source:{url:"https://example.test/x.git",ref:"1.2.3"}}' \
    > "${work}/source/packages/left-pad/1.2.3/manifest.json"
dir="$(mktemp -d)"
mkdir -p "${dir}/package/sboms"
jq -n '{name:"left-pad",version:"1.2.3"}' > "${dir}/package/package.json"
jq -n '{
  spdxVersion: "SPDX-2.3",
  name: "left-pad@1.2.3",
  packages: [{SPDXID: "SPDXRef-Package", name: "left-pad", versionInfo: "1.2.3", externalRefs: []}]
}' > "${dir}/package/sboms/redhat.spdx.json"
tar -czf "${work}/artifact/left-pad-1.2.3.tgz" -C "${dir}" package
rm -rf "${dir}"
printf '%s\n' "packages/left-pad/1.2.3" > "${work}/built.txt"
if run_case "${work}" >/dev/null 2>&1; then
    die "SPDX without purl should fail"
else
    pass "SPDX without purl fails"
fi
rm -rf "${work}"

# --- remediated: trailers only, not the branch name or the subject ---
work="$(mktemp -d)"
repo="${work}/upstream"
mkdir -p "${work}/source/packages/left-pad/1.2.4-rhlw.1" "${work}/artifact"
git_tip "${repo}" "1.2.3-rhlw.1-cve-CVE-2020-1111" "$(cat <<'EOF'
fix: backport onto left-pad, subject mentions CVE-2019-0001

Lightwell-Fix: fix=LW-2026-6255, cve=CVE-2024-1234, jira=LTWL-201, status=applied_clean, source=CVE-2024-1234/1.2.3/pipeline-1
Lightwell-Fix: fix=LW-2026-6301, cve=CVE-2024-9999, jira=LTWL-202, status=applied_clean, source=CVE-2024-9999/1.2.3/pipeline-2
EOF
)"
sha="$(git -C "${repo}" rev-parse HEAD)"
jq -n --arg url "${repo}" '{
  name: "left-pad",
  version: "1.2.4-rhlw.1",
  stream: "remediated",
  upstream: {version: "1.2.3"},
  source: {url: $url, ref: "1.2.3-rhlw.1-cve-CVE-2020-1111"}
}' > "${work}/source/packages/left-pad/1.2.4-rhlw.1/manifest.json"
make_tarball "${work}/artifact/left-pad-1.2.4-rhlw.1.tgz" left-pad "1.2.4-rhlw.1" \
    "pkg:npm/left-pad@1.2.4-rhlw.1" '"Apache-2.0"'
printf '%s\n' "packages/left-pad/1.2.4-rhlw.1" > "${work}/built.txt"
if run_case "${work}"; then
    doc="$(find "${work}/cdx" -name '*.bom.json')"
    ids="$(jq -r '.components[0].pedigree.patches[].resolves[0].id' "${doc}" | LC_ALL=C sort | paste -sd, -)"
    diff="$(jq -r '.components[0].pedigree.patches[0].diff.url' "${doc}")"
    ancestor="$(jq -r '.components[0].pedigree.ancestors[0].version' "${doc}")"
    notes="$(jq -r '.components[0].pedigree.notes' "${doc}")"
    [[ "${ids}" == "CVE-2024-1234,CVE-2024-9999" ]] || die "remediated patch ids ${ids}"
    [[ "${diff}" == "${repo}/commit/${sha}" ]] || die "remediated diff url ${diff}"
    [[ "${ancestor}" == "1.2.3" ]] || die "remediated ancestor ${ancestor}"
    [[ "${notes}" == *"backported security fixes"* ]] || die "remediated notes ${notes}"
    [[ "${notes}" != *"Build "* ]] || die "remediated notes still contain Build"
    assert_subject_shape "${doc}"
    assert_hashes "${doc}" "${work}/artifact/left-pad-1.2.4-rhlw.1.tgz"
    pass "remediated SBOM patches come from Lightwell-Fix trailers"
else
    die "remediated generate-npm-cdx failed"
fi
rm -rf "${work}"

# --- remediated without a CVE trailer ---
work="$(mktemp -d)"
repo="${work}/upstream"
mkdir -p "${work}/source/packages/left-pad/1.2.4-rhlw.1" "${work}/artifact"
git_tip "${repo}" "fix-branch" "$(cat <<'EOF'
fix: subject mentions CVE-2024-1234 but has no trailer
EOF
)"
jq -n --arg url "${repo}" '{
  name: "left-pad", version: "1.2.4-rhlw.1", stream: "remediated",
  upstream: {version: "1.2.3"},
  source: {url: $url, ref: "fix-branch"}
}' > "${work}/source/packages/left-pad/1.2.4-rhlw.1/manifest.json"
make_tarball "${work}/artifact/left-pad.tgz" left-pad "1.2.4-rhlw.1" "pkg:npm/left-pad@1.2.4-rhlw.1"
printf '%s\n' "packages/left-pad/1.2.4-rhlw.1" > "${work}/built.txt"
if run_case "${work}" >/dev/null 2>&1; then
    die "remediated without Lightwell-Fix CVE should fail"
else
    pass "remediated without a CVE trailer fails"
fi
rm -rf "${work}"

# --- novel LW id: required, and it does not become a backport patch ---
work="$(mktemp -d)"
repo="${work}/upstream"
mkdir -p "${work}/source/packages/left-pad/1.2.4-rhlw.1.n.1" "${work}/artifact"
git_tip "${repo}" "novel" "$(cat <<'EOF'
fix: novel

Lightwell-Fix: fix=LW-2026-7001, cve=none, jira=LTWL-9, status=applied_clean, source=novel
EOF
)"
jq -n --arg url "${repo}" '{
  name: "left-pad", version: "1.2.4-rhlw.1.n.1", stream: "novel",
  upstream: {version: "1.2.3"},
  source: {url: $url, ref: "novel"}
}' > "${work}/source/packages/left-pad/1.2.4-rhlw.1.n.1/manifest.json"
make_tarball "${work}/artifact/left-pad.tgz" left-pad "1.2.4-rhlw.1.n.1" \
    "pkg:npm/left-pad@1.2.4-rhlw.1.n.1"
printf '%s\n' "packages/left-pad/1.2.4-rhlw.1.n.1" > "${work}/built.txt"
if run_case "${work}"; then
    doc="$(find "${work}/cdx" -name '*.bom.json')"
    patches="$(jq -c '.components[0].pedigree.patches // empty' "${doc}")"
    notes="$(jq -r '.components[0].pedigree.notes' "${doc}")"
    [[ -z "${patches}" ]] || die "novel LW patches ${patches}"
    [[ "${notes}" == *"novel fix"* ]] || die "novel notes ${notes}"
    pass "novel LW trailer omits empty patches"
else
    die "novel generate-npm-cdx failed"
fi
rm -rf "${work}"

# --- scoped purl base matches the SPDX helper ---
work="$(mktemp -d)"
mkdir -p "${work}/source/packages/@scope/pkg/1.0.0" "${work}/artifact"
jq -n '{name:"@scope/pkg",version:"1.0.0",stream:"validated",upstream:{version:"1.0.0"},source:{url:"https://example.test/x.git",ref:"1.0.0"}}' \
    > "${work}/source/packages/@scope/pkg/1.0.0/manifest.json"
make_tarball "${work}/artifact/pkg.tgz" "@scope/pkg" "1.0.0" "pkg:npm/%40scope/pkg@1.0.0"
printf '%s\n' "packages/@scope/pkg/1.0.0" > "${work}/built.txt"
if run_case "${work}"; then
    purl="$(jq -r '.components[0].purl' "${work}/cdx/"*.bom.json)"
    [[ "${purl}" == "pkg:npm/%40scope/pkg@1.0.0?repository_url=https%3A%2F%2Fexample.test%2Fnpm%2Fvalidated" ]] \
        || die "scoped purl ${purl}"
    pass "scoped package purl matches SPDX base"
else
    die "scoped generate-npm-cdx failed"
fi
rm -rf "${work}"

# --- Tier B/C: main + @lightwell platform tarball → CDX for main only ---
work="$(mktemp -d)"
mkdir -p "${work}/source/packages/esbuild/0.28.1" "${work}/artifact/@lightwell"
jq -n '{
  name: "esbuild",
  version: "0.28.1",
  stream: "validated",
  native_tier: "B",
  upstream: {version: "0.28.1"},
  source: {url: "https://example.test/esbuild.git", ref: "v0.28.1"}
}' > "${work}/source/packages/esbuild/0.28.1/manifest.json"
make_tarball "${work}/artifact/esbuild-0.28.1-lwci.0.tgz" esbuild "0.28.1-lwci.0" \
    "pkg:npm/esbuild@0.28.1-lwci.0" '"MIT"'
make_tarball "${work}/artifact/@lightwell/esbuild-linux-x64-0.28.1-lwci.0.tgz" \
    "@lightwell/esbuild-linux-x64" "0.28.1-lwci.0" \
    "pkg:npm/%40lightwell/esbuild-linux-x64@0.28.1-lwci.0" '"MIT"'
printf '%s\n' "packages/esbuild/0.28.1" > "${work}/built.txt"
if run_case "${work}"; then
    cdx_count="$(find "${work}/cdx" -name '*.bom.json' | wc -l | tr -d ' ')"
    [[ "${cdx_count}" == "1" ]] || die "expected 1 CDX for main, got ${cdx_count}"
    name="$(jq -r '.components[0].name' "${work}/cdx/"*.bom.json)"
    version="$(jq -r '.components[0].version' "${work}/cdx/"*.bom.json)"
    [[ "${name}" == "esbuild" && "${version}" == "0.28.1-lwci.0" ]] \
        || die "platform sibling stole CDX subject ${name}@${version}"
    pass "Tier B/C platform tarball does not require a CycloneDX document"
else
    die "Tier B/C main+platform generate-npm-cdx failed"
fi
rm -rf "${work}"

if [[ "${fail}" -ne 0 ]]; then
    echo "generate-npm-cdx tests failed" >&2
    exit 1
fi
echo "PASS: generate-npm-cdx"
