#!/usr/bin/env python3
"""Security gate: fail when a dependency has a high or critical advisory (CVSS >= 7)
that already has a fixed version, or when a dependency is listed as malware. CI
runs it on every PR; deploy scripts run it before anything goes live.

Malware advisories (IDs starting MAL-) carry no CVSS score and often no fixed
version, so they are checked first and always block.

It fails closed: no scanner, a scanner error or no lockfile at all is a failure,
so a broken gate can never look like a clean one.

Accepting a risk: add it to osv-scanner.toml in the same folder as the lockfile it
covers, with a reason and an expiry, and say so in the PR. osv-scanner reads that
file only from each lockfile's own folder: a file at the repo root does not cover
mobile/pnpm-lock.yaml.

    [[IgnoredVulns]]
    id = "GHSA-xxxx-xxxx-xxxx"
    ignoreUntil = 2027-01-31
    reason = "Windows-only bug; we never run on Windows"

Usage: python3 .github/scripts/osv-gate.py [path]   (default: the repo root)
Env:   OSV_GATE_MIN_CVSS (default 7.0), OSV_SCANNER (path to the binary)
"""
import json
import os
import re
import shutil
import subprocess
import sys

THRESHOLD = float(os.environ.get("OSV_GATE_MIN_CVSS", "7.0"))
root = sys.argv[1] if len(sys.argv) > 1 else "."
scanner = os.environ.get("OSV_SCANNER") or shutil.which("osv-scanner")
if not scanner or not os.path.exists(scanner):
    print("osv-gate: FAIL - osv-scanner is not installed, so nothing was checked.")
    print("  Mac: brew install osv-scanner   CI: see the 'Install OSV-Scanner' step.")
    sys.exit(2)

proc = subprocess.run([scanner, "scan", "source", "-r", root, "--format", "json"],
                      capture_output=True, text=True)
# osv-scanner exit codes: 0 clean, 1 advisories found, 128 no lockfiles, other = error.
if proc.returncode == 128:
    print("osv-gate: FAIL - no lockfile found, so nothing was checked.")
    sys.exit(2)
if proc.returncode not in (0, 1):
    print(f"osv-gate: FAIL - osv-scanner exited {proc.returncode}:")
    print(proc.stderr[-2000:])
    sys.exit(2)
try:
    data = json.loads(proc.stdout or "{}")
except json.JSONDecodeError:
    print("osv-gate: FAIL - could not read osv-scanner output.")
    sys.exit(2)


def norm(name):
    # Case-insensitive, and PyPI-style separators (PEP 503), so "Pillow" and
    # "pillow" or "zope_interface" and "zope.interface" match.
    return re.sub(r"[-_.]+", "-", name or "").lower()


def fixed_versions(vuln, pkg):
    """Fixed versions for this package. osv-scanner has already tied the advisory
    to the package, so if no affected entry matches by name, every fixed version
    the advisory lists counts: an unmatched name must block, never pass."""
    matched, mine, every = False, set(), set()
    for aff in vuln.get("affected", []):
        fixes = {ev["fixed"] for rng in aff.get("ranges", []) for ev in rng.get("events", []) if "fixed" in ev}
        every |= fixes
        if norm(aff.get("package", {}).get("name")) == norm(pkg["name"]):
            matched = True
            mine |= fixes
    return mine if matched else every


blocking, no_fix, unscored, malware = [], [], [], []
for res in data.get("results", []):
    source = os.path.relpath(res["source"]["path"], root)
    for p in res.get("packages", []):
        pkg = p["package"]
        vulns = {v["id"]: v for v in p.get("vulnerabilities", [])}
        for group in p.get("groups", []):
            ids = group.get("ids", [])
            sev = group.get("max_severity") or ""
            label = f'{pkg["name"]}@{pkg["version"]} ({source}) {", ".join(ids)}'
            if any(i.startswith("MAL-") for i in [*ids, *(group.get("aliases") or [])]):
                malware.append(label)
                continue
            if not sev:
                unscored.append(label)
                continue
            if float(sev) < THRESHOLD:
                continue
            fixes = set().union(*(fixed_versions(vulns[i], pkg) for i in ids if i in vulns))
            line = f"CVSS {float(sev):.1f}  {label}"
            if fixes:
                blocking.append(f"{line}  fixed in: {', '.join(sorted(fixes))}")
            else:
                no_fix.append(line)

for title, rows in (("No fix published yet (not blocking, watched by the daily sweep)", no_fix),
                    ("No severity score (not blocking; check by hand)", unscored)):
    if rows:
        print(f"osv-gate: {title}:")
        for r in sorted(set(rows)):
            print("  " + r)
if malware:
    print(f"osv-gate: FAIL - {len(set(malware))} dependencies are listed as malware. Remove them:")
    for r in sorted(set(malware)):
        print("  " + r)
if blocking:
    print(f"osv-gate: FAIL - {len(set(blocking))} high or critical advisories have a fix available:")
    for r in sorted(set(blocking)):
        print("  " + r)
    print("Update those packages (or record an expiring exception in osv-scanner.toml).")
if malware or blocking:
    sys.exit(1)
print(f"osv-gate: PASS - no advisory at CVSS {THRESHOLD} or above has an available fix.")
