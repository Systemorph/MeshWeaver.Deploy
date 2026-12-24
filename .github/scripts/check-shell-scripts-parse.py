#!/usr/bin/env python3
"""Every tracked shell script parses in the shell that runs it.

A script nothing executes in CI can be unparseable and look fine: `deploy/aks/scripts/tls.sh` held an
apostrophe inside `"${VAR:?...}"`, which bash reads as an opening quote, so it ended at its own guard line
before it reached helm or kubectl. The lanes that own a folder shellcheck what they ship; this covers the rest,
by file and not by a list.

A shell script is a tracked file whose first line names sh or bash, or a `*.sh` without a first-line
interpreter (a sourced library, read as bash).

  check-shell-scripts-parse.py [--root DIR]    exit 1 and one ::error:: per script that does not parse
  check-shell-scripts-parse.py --self-test     the check can fail
"""
import argparse
import re
import subprocess
import sys
import tempfile
from pathlib import Path

SHEBANG = re.compile(rb"^#!\s*(?:/usr/bin/env\s+(?:-S\s+)?)?(?:\S*/)?(bash|sh)\b")


def shell_of(name: str, first: bytes) -> str | None:
    m = SHEBANG.match(first)
    if m:
        return m.group(1).decode()
    return "bash" if name.endswith(".sh") and not first.startswith(b"#!") else None


def check(root: Path) -> tuple[int, list[str]]:
    tracked = subprocess.run(["git", "-C", str(root), "ls-files", "-z"], capture_output=True, check=True).stdout
    seen, problems = 0, []
    for name in filter(None, tracked.decode().split("\0")):
        path = root / name
        if path.is_symlink() or not path.is_file():
            continue
        with path.open("rb") as f:
            shell = shell_of(name, f.readline(200))
        if shell is None:
            continue
        seen += 1
        r = subprocess.run([shell, "-n", str(path)], capture_output=True, text=True)
        if r.returncode:
            problems.append(f"::error file={name}::{shell} cannot parse this script: {r.stderr.strip()}")
    return seen, problems


def self_test() -> int:
    cases = {  # name -> (content, shell script?, parses?)
        "quote.sh": ("#!/usr/bin/env bash\n: \"${X:?set X for the owner's account}\"\n", True, False),
        "noext": ("#!/bin/sh\nif true; then\n", True, False),
        "lib.sh": ("f() {\n", True, False),
        "good.sh": ("#!/usr/bin/env bash\n: \"${X:?set X for the account}\"\n", True, True),
        "tool.py": ("#!/usr/bin/env python3\nif (\n", False, True),
        "zsh.sh": ("#!/bin/zsh\nif (\n", False, True),
        "notes.md": ("it's text\n", False, True),
    }
    with tempfile.TemporaryDirectory() as d:
        root = Path(d)
        for name, (text, _, _) in cases.items():
            (root / name).write_text(text)
        subprocess.run(["git", "-C", d, "init", "-q"], check=True)
        subprocess.run(["git", "-C", d, "add", "-A"], check=True)
        seen, problems = check(root)
    named = {re.search(r"file=([^:]+)::", p).group(1) for p in problems}
    want = {n for n, (_, _, ok) in cases.items() if not ok}
    scripts = sum(is_shell for _, is_shell, _ in cases.values())
    if named != want or seen != scripts:
        print(f"::error::self-test: named {sorted(named)} of {seen} script(s), expected {sorted(want)} of {scripts}")
        return 1
    print(f"self-test ok: {len(want)} broken scripts named, {seen} scripts read")
    return 0


def main() -> int:
    p = argparse.ArgumentParser()
    p.add_argument("--root", type=Path, default=Path("."))
    p.add_argument("--self-test", action="store_true")
    a = p.parse_args()
    if a.self_test:
        return self_test()
    seen, problems = check(a.root)
    if not seen:
        problems.append("::error::no shell script was found, so nothing was checked")
    print("\n".join(problems) if problems else f"{seen} shell scripts parse")
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main())
