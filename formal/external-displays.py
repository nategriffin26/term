#!/usr/bin/env python3
"""Pinned TLC over the Built-in only / All displays model, after checking the Swift it describes is unchanged since review."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import time

import tlc

ROOT = Path(__file__).resolve().parents[1]
FORMAL = ROOT / "formal"
CACHE = ROOT / "local" / "formal" / "external-displays"
COVERAGE = {
    "mac/ScreenHost/Sources/ScreenHost/ExternalDisplays.swift": [
        "disconnectable", "dark", "match", "ambiguous", "slot", "request", "disconnect", "connect",
        "displaysChanged", "woke", "write", "settle", "numbering",
    ],
    "mac/ScreenHost/Sources/ScreenHost/Host.swift": ["start", "reconfigure"],
}
# Expected TLC exit per configuration: 0 holds, 12 is the documented finding.
EXPECTED = {"safe": 0, "twins": 0, "no-identity": 0, "no-identity-alone": 0, "no-identity-renumbered": 12, "mid-run": 12}
DEFAULT = ("safe", "twins", "no-identity", "no-identity-alone")


def function(text, name):
    bodies = []
    for match in re.finditer(r"\bfunc\s+" + re.escape(name) + r"\s*(?:<|\()", text):
        opening = text.index("{", match.start())
        depth = 1
        end = opening + 1
        while depth:
            depth += {"{": 1, "}": -1}.get(text[end], 0)
            end += 1
        bodies.append(text[match.start():end])
    if not bodies:
        raise ValueError(f"no implementation of {name}")
    return "\n\n".join(bodies)


def fingerprints():
    result = {}
    for filename, names in COVERAGE.items():
        text = (ROOT / filename).read_text()
        for name in names:
            result[f"{filename}:{name}"] = hashlib.sha256(function(text, name).encode()).hexdigest()
    return result


def check(scenario, jar):
    start = time.monotonic()
    metadata = CACHE / f"states-{os.getpid()}"
    log = CACHE / f"{scenario}.log"
    command = ["java", "-Xmx4g", "-XX:+UseParallelGC", "-cp", str(jar), "tlc2.TLC", "-workers", "4",
               "-noGenerateSpecTE", "-fp", "0", "-seed", "1", "-metadir", str(metadata),
               "-config", str(FORMAL / f"displays-{scenario}.cfg"), str(FORMAL / "ExternalDisplays.tla")]
    try:
        with log.open("w") as output:
            result = subprocess.run(command, cwd=CACHE, stdout=output, stderr=subprocess.STDOUT)
        text = log.read_text()
        expected = EXPECTED[scenario]
        if result.returncode != expected or expected:
            print(text)
        else:
            for line in text.splitlines():
                if any(marker in line for marker in ("TLC2 Version", "No error", "states generated,", "depth of", "Finished in")):
                    print(line)
        verdict = "as expected" if result.returncode == expected else f"expected exit {expected}"
        print(f"Scenario {scenario}: exit {result.returncode} ({verdict}); {time.monotonic() - start:.2f}s; log {log.relative_to(ROOT)}", flush=True)
        return result.returncode == expected
    finally:
        shutil.rmtree(metadata, ignore_errors=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--scenario", choices=sorted(EXPECTED), help="one configuration; the default runs " + ", ".join(DEFAULT))
    parser.add_argument("--record-reviewed-code", action="store_true", help="only after following the project skill's code/model review")
    args = parser.parse_args()
    CACHE.mkdir(parents=True, exist_ok=True)
    manifest = FORMAL / "external-displays-code.json"
    observed = fingerprints()
    if args.record_reviewed_code:
        manifest.write_text(json.dumps(observed, indent=2, sort_keys=True) + "\n")
        print("Recorded reviewed function bodies; advance the skill's sync commit only after the checks pass.")
        return 0
    recorded = json.loads(manifest.read_text())
    changed = [name for name in observed.keys() | recorded.keys() if observed.get(name) != recorded.get(name)]
    if changed:
        raise RuntimeError("Code/model correspondence needs review (.omp/skills/external-displays-formal/SKILL.md):\n  " + "\n  ".join(sorted(changed)))
    start = time.monotonic()
    jar = tlc.jar(ROOT / "local" / "formal")
    passed = all([check(scenario, jar) for scenario in ((args.scenario,) if args.scenario else DEFAULT)])
    print(f"Verification: {'passed' if passed else 'FAILED'}; {time.monotonic() - start:.2f}s", flush=True)
    return 0 if passed else 1


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (OSError, ValueError, RuntimeError) as error:
        print(error, file=sys.stderr)
        sys.exit(1)
