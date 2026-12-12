#!/usr/bin/env python3
"""Every workflow step that mirrors an image to the fleet registry hands the step the admission secret.

The platform's mirror-image-to-registry.sh asks control to ADMIT each write to a lease-governed
registry (registry-publish-admission.sh, MeshWeaver#7530), signing the call with
$CONTROL_WEBHOOK_SECRET. A `run:` step does not inherit another step's `env:`, so a step that calls
the mirror without declaring the secret fails at the write, on `main`, after the merge — measured on
Deploy#541 (whisper) and Deploy#640 (build-host, every build-latest run from 2026-12-10 red).

This check reads the workflows as plain text (the runner's bare python3 has no PyYAML): for every
non-comment line that calls mirror-image-to-registry.sh, the enclosing step must carry
`CONTROL_WEBHOOK_SECRET: ${{ secrets.CONTROL_WEBHOOK_SECRET }}`.

Usage: check-mirror-admission.py [workflow.yml ...]   (default: every .github/workflows/*.yml)
       check-mirror-admission.py --self-test
"""
from __future__ import annotations

import glob
import re
import sys

CALL = re.compile(r"mirror-image-to-registry\.sh")
STEP_START = re.compile(r"^(\s*)-\s+[\"']?(name|uses|run|id|if|env|with|shell|working-directory|continue-on-error|timeout-minutes)[\"']?:")
SECRET = re.compile(r"""^\s*CONTROL_WEBHOOK_SECRET:\s*["']?\$\{\{\s*secrets\.CONTROL_WEBHOOK_SECRET\s*\}\}["']?\s*(#.*)?$""")


def _indent(line: str) -> int:
    return len(line) - len(line.lstrip(" "))


def check(text: str) -> tuple[int, list[str]]:
    """(number of mirror calls seen, problems)."""
    lines = text.splitlines()
    calls = 0
    problems: list[str] = []
    for i, line in enumerate(lines):
        if line.strip().startswith("#") or not CALL.search(line):
            continue
        calls += 1
        start = i
        while start >= 0 and not STEP_START.match(lines[start]):
            start -= 1
        if start < 0:
            problems.append(f"line {i + 1}: a mirror-image-to-registry.sh call outside any step")
            continue
        dash = _indent(lines[start])
        end = start + 1
        while end < len(lines) and (not lines[end].strip() or _indent(lines[end]) > dash):
            end += 1
        if not any(SECRET.match(x) for x in lines[start:end]):
            problems.append(
                f"the step at line {start + 1} calls mirror-image-to-registry.sh (line {i + 1}) but does not declare "
                "`CONTROL_WEBHOOK_SECRET: ${{ secrets.CONTROL_WEBHOOK_SECRET }}` — the fleet registry's publish "
                "admission refuses the write without it")
    return calls, problems


GOOD = """jobs:
  image:
    steps:
      - name: Mirror
        env:
          VERSION: x
          CONTROL_WEBHOOK_SECRET: ${{ secrets.CONTROL_WEBHOOK_SECRET }}
        run: |
          bash platform/.github/scripts/mirror-image-to-registry.sh "$A" "$B"
"""

BAD = """jobs:
  image:
    steps:
      - name: Login
        env:
          CONTROL_WEBHOOK_SECRET: ${{ secrets.CONTROL_WEBHOOK_SECRET }}
        run: echo login
      - name: Mirror
        env:
          VERSION: x
        run: |
          # mirror-image-to-registry.sh is named in a comment, which does not count
          bash platform/.github/scripts/mirror-image-to-registry.sh "$A" "$B"
"""

COMMENT_ONLY = """jobs:
  image:
    steps:
      # mirror-image-to-registry.sh reads the registry record
      - run: echo nothing
"""


def self_test() -> int:
    failures = []
    n, p = check(GOOD)
    if (n, p) != (1, []):
        failures.append(f"GOOD: expected one call and no problem, got {n}, {p}")
    n, p = check(BAD)
    if n != 1 or len(p) != 1 or "line 8" not in p[0]:
        failures.append(f"BAD: expected the Mirror step (line 8) refused — the secret on ANOTHER step must not count; got {n}, {p}")
    n, p = check(COMMENT_ONLY)
    if (n, p) != (0, []):
        failures.append(f"COMMENT_ONLY: a comment is no call; got {n}, {p}")
    for f in failures:
        print(f"::error::check-mirror-admission self-test: {f}")
    if not failures:
        print("check-mirror-admission self-test: 3 cases hold")
    return 1 if failures else 0


def main(argv: list[str]) -> int:
    if argv[1:] == ["--self-test"]:
        return self_test()
    files = argv[1:] or sorted(glob.glob(".github/workflows/*.yml") + glob.glob(".github/workflows/*.yaml"))
    if not files:
        print("::error::check-mirror-admission: no workflow files to read — run from the repository root")
        return 1
    total = 0
    bad = 0
    for f in files:
        with open(f, encoding="utf-8") as fh:
            n, problems = check(fh.read())
        total += n
        for p in problems:
            bad += 1
            print(f"::error file={f}::{p}")
    if total == 0:
        print("::error::check-mirror-admission: no mirror-image-to-registry.sh call found in any workflow — the check has nothing to hold (moved?)")
        return 1
    print(f"check-mirror-admission: {total} mirror call(s) across {len(files)} workflow(s), {bad} without the admission secret")
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
