#!/usr/bin/env bash
# Reject pipes into quiet grep in tracked shell scripts.
# With pipefail, quiet grep exits on the first match and the writer can die
# with SIGPIPE, so a present string is reported as missing. Use a bash
# substring match (`[[ "$text" == *"$needle"* ]]`) instead.
set -euo pipefail

root="$(git rev-parse --show-toplevel)"
cd "$root"

python3 - "$root" <<'PY'
import re
import subprocess
import sys
from pathlib import Path

root = Path(sys.argv[1])

QUIET_LONG = {"--quiet", "--silent"}


def is_quiet_grep(command: str) -> bool:
    tokens = command.split()
    if not tokens:
        return False
    # Allow env assignments before grep.
    i = 0
    while i < len(tokens) and re.match(r"^[A-Za-z_][A-Za-z0-9_]*=", tokens[i]):
        i += 1
    if i >= len(tokens) or Path(tokens[i]).name != "grep":
        return False
    i += 1
    while i < len(tokens):
        tok = tokens[i]
        if tok == "--":
            break
        if tok in QUIET_LONG:
            return True
        if tok.startswith("--"):
            i += 1
            continue
        if tok.startswith("-") and tok != "-":
            if "q" in tok[1:]:
                return True
            i += 1
            continue
        break
    return False


def logical_lines(text: str):
    buf = ""
    start = 1
    for lineno, raw in enumerate(text.splitlines(), 1):
        stripped = raw.rstrip()
        if not buf:
            start = lineno
        if stripped.endswith("\\"):
            buf += stripped[:-1] + " "
            continue
        buf += stripped
        if buf.rstrip().endswith("|"):
            buf += " "
            continue
        yield start, buf
        buf = ""
    if buf:
        yield start, buf


def scan_text(text: str):
    hits = []
    for start, line in logical_lines(text):
        stripped = line.strip()
        if not stripped or stripped.startswith("#"):
            continue
        parts = re.split(r"(?<!\|)\|(?!\|)", stripped)
        if len(parts) < 2:
            continue
        for part in parts[1:]:
            if is_quiet_grep(part.strip()):
                hits.append(start)
                break
    return hits


def self_test() -> None:
    should_fail = [
        'echo "$out" | grep -q needle\n',
        'echo "$out" | grep -qF needle\n',
        'echo "$out" | grep -F -q needle\n',
        'echo "$out" | grep --silent needle\n',
        'echo "$out" | grep --quiet needle\n',
        'printf \'%s\\n\' "$out" |\n  grep -q needle\n',
        'printf \'%s\\n\' "$cmd" | grep -Eq -- "port"\n',
    ]
    should_pass = [
        'echo "$out" | grep -F needle\n',
        'echo "$out" | grep -E "port"\n',
        '[[ "$out" == *needle* ]]\n',
        '# echo "$out" | grep -q needle\n',
        'pgrep -qf llama-server\n',
    ]
    for sample in should_fail:
        if not scan_text(sample):
            raise SystemExit(f"self-test missed quiet grep pipe:\n{sample}")
    for sample in should_pass:
        if scan_text(sample):
            raise SystemExit(f"self-test false positive:\n{sample}")


self_test()

files = subprocess.check_output(["git", "ls-files", "*.sh"], cwd=root, text=True).splitlines()
status = 0
for rel in files:
    if rel == "scripts/check-no-grep-q-pipe.sh":
        continue
    path = root / rel
    hits = scan_text(path.read_text())
    if hits:
        for lineno in hits:
            print(f"{rel}:{lineno}: pipes into quiet grep", file=sys.stderr)
        print(
            f'error: {rel} pipes into quiet grep; match with [[ "$text" == *"$needle"* ]] instead',
            file=sys.stderr,
        )
        status = 1
sys.exit(status)
PY
