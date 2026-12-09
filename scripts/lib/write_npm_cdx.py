#!/usr/bin/env python3
"""Write one CycloneDX SBOM for a packed npm package.

Identity comes from the caller (the SPDX purl base and the packed name/version).
This module adds the repository_url qualifier, pedigree, tarball hashes, and
license. Validated builds pass no vulnerability ids. Remediated builds must
name at least one CVE. Novel builds must name at least one CVE or LW id; only
CVE ids become patches.

The subject is written as components[0] (Maven/VEX / PNC shape). There is no
metadata.component: that would repeat the subject and say the package contains
itself. Ancestor entries omit bom-ref so validated builds (same version as
upstream) do not violate CycloneDX bom-ref uniqueness.

No VEX block is written. Python 3.6 compatible (UBI8 python3).
"""

from __future__ import print_function

import hashlib
import json
import os
import re
import sys
import tarfile
import uuid
import urllib.parse
from datetime import datetime, timezone

_SUPPLIER_NAME = "Red Hat Lightwell"
# Match Java and Python Lightwell SBOMs (PNC / fromager).
_SUPPLIER_URL = "https://www.redhat.com"

_SCHEMA = "http://cyclonedx.org/schema/bom-1.7.schema.json"

_GENERATOR = {
    "type": "application",
    "name": "write_npm_cdx",
    "version": "0.1.0",
    "publisher": _SUPPLIER_NAME,
}

_STREAM_NOTES = {
    "validated": "Lightwell validated build of {name} {upstream}.",
    "remediated": (
        "Lightwell remediation: backported security fixes to {name} {upstream}."
    ),
    "novel": "Lightwell novel fix: security fixes to {name} {upstream}.",
}

# Phrases commonly found in LICENSE files → SPDX ids. Keep small; unknown
# text falls open to license.name (see _license_entry).
_LICENSE_PHRASES = (
    ("Elastic License 2.0", "Elastic-2.0"),
    ("Apache License, Version 2.0", "Apache-2.0"),
    ("Apache License Version 2.0", "Apache-2.0"),
    ("MIT License", "MIT"),
    ("ISC License", "ISC"),
    ("Mozilla Public License Version 2.0", "MPL-2.0"),
    ("Mozilla Public License, Version 2.0", "MPL-2.0"),
    ("BSD 3-Clause", "BSD-3-Clause"),
    ("BSD 2-Clause", "BSD-2-Clause"),
)

# Full SPDX license-id enum from CycloneDX spdx.schema.json. Loaded once from
# the sibling JSON so a valid id outside a hand-maintained shortlist (e.g.
# BSD-4-Clause) still lands in license.id.
_SPDX_IDS_PATH = os.path.join(
    os.path.dirname(os.path.abspath(__file__)), "spdx_license_ids.json"
)


def _load_spdx_canonical():
    """Return {lowercase_id: canonical_id} from the CycloneDX SPDX enum."""
    with open(_SPDX_IDS_PATH) as handle:
        ids = json.load(handle)
    if not isinstance(ids, list) or not ids:
        raise SystemExit("write_npm_cdx: empty SPDX id list at {0}".format(
            _SPDX_IDS_PATH
        ))
    return dict((spdx_id.lower(), spdx_id) for spdx_id in ids)


_SPDX_CANONICAL = _load_spdx_canonical()

# SPDX license expression operators / grouping -> CycloneDX "expression".
_SPDX_EXPRESSION = re.compile(r"(?i)\s(?:OR|AND|WITH)\s|^\s*\(")

_SEE_LICENSE_IN = re.compile(r"(?i)^\s*SEE\s+LICENSE\s+IN\s+(.+?)\s*$")
_SPDX_LICENSE_IDENTIFIER = re.compile(
    r"(?im)^\s*SPDX-License-Identifier:\s*(\S+)\s*$"
)

_NOASSERTION = {"license": {"name": "NOASSERTION"}}


def _env(name):
    value = os.environ.get(name, "")
    if not value:
        raise SystemExit("write_npm_cdx: missing {0}".format(name))
    return value


def _vuln_ids():
    raw = os.environ.get("CDX_VULN_IDS", "")
    ids = []
    seen = set()
    for item in raw.splitlines():
        item = item.strip()
        if not item or item in seen:
            continue
        seen.add(item)
        ids.append(item)
    return ids


def _patches(ids, diff_url):
    patches = []
    for vuln_id in ids:
        if not vuln_id.startswith("CVE-"):
            continue
        if not diff_url:
            raise SystemExit(
                "write_npm_cdx: CVE patch missing diff url for {0}".format(vuln_id)
            )
        patches.append(
            {
                "type": "backport",
                "diff": {"url": diff_url},
                "resolves": [
                    {
                        "type": "security",
                        "id": vuln_id,
                        "source": {
                            "name": "NVD",
                            "url": "https://nvd.nist.gov/vuln/detail/{0}".format(
                                vuln_id
                            ),
                        },
                    }
                ],
            }
        )
    return patches


def _check_stream(stream, ids):
    cve_ids = [item for item in ids if item.startswith("CVE-")]
    if stream == "validated":
        return
    if stream == "remediated" and not cve_ids:
        raise SystemExit(
            "write_npm_cdx: remediated SBOM requires at least one CVE id"
        )
    if stream == "novel" and not ids:
        raise SystemExit(
            "write_npm_cdx: novel SBOM requires a Lightwell-Fix id"
        )
    if stream not in _STREAM_NOTES:
        raise SystemExit("write_npm_cdx: unsupported stream {0}".format(stream))


def _supplier():
    return {
        "name": _SUPPLIER_NAME,
        "url": [_SUPPLIER_URL],
    }


def _hashes(tgz_path):
    """Return SHA-1 / SHA-256 / SHA-512 of the published tarball bytes."""
    with open(tgz_path, "rb") as handle:
        data = handle.read()
    return [
        {"alg": "SHA-1", "content": hashlib.sha1(data).hexdigest()},
        {"alg": "SHA-256", "content": hashlib.sha256(data).hexdigest()},
        {"alg": "SHA-512", "content": hashlib.sha512(data).hexdigest()},
    ]


def _read_tar_text(tgz_path, member):
    """Return text of package/<member> from the tarball, or None."""
    member = member.lstrip("./")
    if member.startswith("package/"):
        names = [member]
    else:
        names = ["package/{0}".format(member)]
    try:
        with tarfile.open(tgz_path, "r:gz") as archive:
            for name in names:
                try:
                    handle = archive.extractfile(name)
                except KeyError:
                    continue
                if handle is None:
                    continue
                raw = handle.read()
                try:
                    return raw.decode("utf-8")
                except UnicodeDecodeError:
                    return raw.decode("utf-8", "replace")
    except (tarfile.TarError, OSError):
        return None
    return None


def _package_json(tgz_path):
    text = _read_tar_text(tgz_path, "package.json")
    if not text:
        return {}
    try:
        data = json.loads(text)
    except ValueError:
        return {}
    return data if isinstance(data, dict) else {}


def _license_field(package):
    """Return the raw license string from package.json, if any."""
    license_value = package.get("license")
    if isinstance(license_value, str):
        return license_value.strip()
    if isinstance(license_value, dict):
        license_type = license_value.get("type")
        if isinstance(license_type, str) and license_type.strip():
            return license_type.strip()
    licenses = package.get("licenses")
    if isinstance(licenses, list) and licenses:
        first = licenses[0]
        if isinstance(first, dict):
            license_type = first.get("type")
            if isinstance(license_type, str) and license_type.strip():
                return license_type.strip()
        if isinstance(first, str) and first.strip():
            return first.strip()
    return ""


def _canonical_spdx_id(value):
    """Return the canonical SPDX id for a known id, else empty string."""
    return _SPDX_CANONICAL.get((value or "").strip().lower(), "")


def _spdx_id_from_text(text):
    """Return an SPDX id detected in LICENSE text, or empty string."""
    if not text:
        return ""
    match = _SPDX_LICENSE_IDENTIFIER.search(text)
    if match and _canonical_spdx_id(match.group(1)):
        return _canonical_spdx_id(match.group(1))
    for phrase, spdx_id in _LICENSE_PHRASES:
        if phrase.lower() in text.lower():
            return spdx_id
    return ""


def _with_declared_ack(entry):
    """Mark a licenses[] entry as CycloneDX acknowledgement=declared."""
    if "expression" in entry:
        out = dict(entry)
        out["acknowledgement"] = "declared"
        return out
    license_obj = entry.get("license")
    if isinstance(license_obj, dict):
        out_license = dict(license_obj)
        out_license["acknowledgement"] = "declared"
        return {"license": out_license}
    return entry


def _license_entry(raw, tgz_path):
    """Build a CycloneDX licenses[] entry from package.json + LICENSE file.

    Known SPDX ids use license.id. Anything else fail-opens to license.name
    so the build continues. No declared license → NOASSERTION (license.name),
    matching fromager's SPDX licenseDeclared: NOASSERTION.

    package.json-sourced entries carry acknowledgement=declared (CycloneDX
    1.6+ counterpart of fromager's declared vs concluded split).
    """
    declared = bool(raw)

    if not raw:
        for candidate in ("LICENSE", "LICENSE.md", "LICENSE.txt", "LICENCE"):
            text = _read_tar_text(tgz_path, candidate)
            spdx_id = _spdx_id_from_text(text or "")
            if spdx_id:
                return {"license": {"id": spdx_id}}
        return dict(_NOASSERTION)

    see = _SEE_LICENSE_IN.match(raw)
    if see:
        path = see.group(1).strip().strip("\"'")
        text = _read_tar_text(tgz_path, path)
        spdx_id = _spdx_id_from_text(text or "")
        if spdx_id:
            entry = {"license": {"id": spdx_id}}
        else:
            # Fail-open: package.json SEE LICENSE IN value as name when the
            # file does not map to a known SPDX id.
            name = raw
            if text:
                first = text.strip().splitlines()[0].strip()
                if first:
                    name = first[:200]
            entry = {"license": {"name": name}}
        return _with_declared_ack(entry) if declared else entry

    # SPDX expressions ("MIT OR Apache-2.0", "(MIT AND Zlib)") use the
    # CycloneDX expression form, which must be the only licenses[] entry.
    if _SPDX_EXPRESSION.search(raw):
        entry = {"expression": raw.strip()}
        return _with_declared_ack(entry)

    spdx_id = _canonical_spdx_id(raw)
    if spdx_id:
        entry = {"license": {"id": spdx_id}}
        return _with_declared_ack(entry)

    # Fail-open for non-SPDX package.json license strings (e.g. npm's
    # "UNLICENSED") — license.name keeps the SBOM schema-valid; a license.id
    # here would not be (id must be on the SPDX list).
    entry = {"license": {"name": raw}}
    return _with_declared_ack(entry)


def build_document():
    """Return the CycloneDX document for the current environment."""
    name = _env("CDX_NAME")
    version = _env("CDX_VERSION")
    upstream = _env("CDX_UPSTREAM_VERSION")
    base_purl = _env("CDX_BASE_PURL")
    ancestor_purl = _env("CDX_ANCESTOR_PURL")
    repository_url = _env("CDX_REPOSITORY_URL")
    stream = _env("CDX_STREAM")
    tgz_path = _env("CDX_TGZ")
    diff_url = os.environ.get("CDX_DIFF_URL", "")
    if "?" in base_purl or "?" in ancestor_purl:
        raise SystemExit("write_npm_cdx: purl base must not carry qualifiers")
    if not repository_url.startswith("https://"):
        raise SystemExit("write_npm_cdx: repository_url must be an https URL")
    if not os.path.isfile(tgz_path):
        raise SystemExit("write_npm_cdx: tarball not found: {0}".format(tgz_path))
    ids = _vuln_ids()
    _check_stream(stream, ids)
    if stream == "validated":
        ids = []
        diff_url = ""
    patches = _patches(ids, diff_url)
    qualified = "{0}?repository_url={1}".format(
        base_purl,
        urllib.parse.quote(repository_url, safe=""),
    )
    notes = _STREAM_NOTES[stream].format(name=name, upstream=upstream)
    # No bom-ref on the ancestor: validated builds reuse the subject version,
    # and CycloneDX requires bom-ref uniqueness across the whole document.
    ancestor = {
        "type": "library",
        "name": name,
        "version": upstream,
        "purl": ancestor_purl,
    }
    package = _package_json(tgz_path)
    license_entry = _license_entry(_license_field(package), tgz_path)
    supplier = _supplier()
    pedigree = {
        "ancestors": [ancestor],
        "notes": notes,
    }
    # PNC omits patches when empty; do the same.
    if patches:
        pedigree["patches"] = patches
    component = {
        "type": "library",
        "bom-ref": base_purl,
        "name": name,
        "version": version,
        "purl": qualified,
        "supplier": supplier,
        "hashes": _hashes(tgz_path),
        "licenses": [license_entry],
        "pedigree": pedigree,
    }
    timestamp = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    return {
        "$schema": _SCHEMA,
        "bomFormat": "CycloneDX",
        "specVersion": "1.7",
        "serialNumber": "urn:uuid:{0}".format(uuid.uuid4()),
        "version": 1,
        "metadata": {
            "timestamp": timestamp,
            "supplier": supplier,
            "tools": {"components": [_GENERATOR]},
        },
        "components": [component],
    }


def main(argv):
    """Write the document to the path in argv[1]."""
    if len(argv) != 2:
        raise SystemExit("usage: write_npm_cdx.py <output>")
    document = build_document()
    with open(argv[1], "w") as handle:
        json.dump(document, handle, indent=2)
        handle.write("\n")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
