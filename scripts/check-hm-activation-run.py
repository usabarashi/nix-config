#!/usr/bin/env python3
"""Fail when a Home Manager activation script mutates without `run`.

Home Manager dry-run skips commands prefixed with `run`. Bare mkdir/rm/ln
and the older `$DRY_RUN_CMD` form still change the filesystem, or split the
repo across two dry-run conventions. Activation scripts must use `run`.
"""

from __future__ import annotations

import re
import sys
from pathlib import Path

MUTATING = re.compile(
    r"^(mkdir|rm|ln|mv|cp|install|chmod|chown|touch|defaults)\b"
)
ACTIVATION_START = re.compile(r"\b(?:home\.)?activation(?:Scripts)?\b")


def nix_files(root: Path) -> list[Path]:
    return sorted(p for p in root.rglob("*.nix") if ".git" not in p.parts)


def activation_chunks(text: str) -> list[tuple[int, str]]:
    lines = text.splitlines()
    chunks: list[tuple[int, str]] = []
    i = 0
    while i < len(lines):
        if ACTIVATION_START.search(lines[i]) and "activation" in lines[i]:
            start = i
            block = [lines[i]]
            i += 1
            # Capture until a line that looks like the next top-level attr
            # at indent <= the activation line, excluding blanks/comments.
            indent = len(lines[start]) - len(lines[start].lstrip(" "))
            while i < len(lines):
                line = lines[i]
                stripped = line.strip()
                cur_indent = len(line) - len(line.lstrip(" ")) if stripped else indent + 1
                if stripped and not stripped.startswith("#") and cur_indent <= indent and i > start:
                    break
                block.append(line)
                i += 1
            chunks.append((start + 1, "\n".join(block)))
            continue
        i += 1
    return chunks


def check_chunk(path: Path, start_line: int, chunk: str) -> list[str]:
    errors: list[str] = []
    for offset, raw in enumerate(chunk.splitlines()):
        line_no = start_line + offset
        stripped = raw.strip()
        if not stripped or stripped.startswith("#"):
            continue
        if "$DRY_RUN_CMD" in stripped:
            errors.append(
                f"{path}:{line_no}: use `run` instead of `$DRY_RUN_CMD` in Home Manager activation"
            )
            continue
        # Generated activation lines are Nix strings such as "run mkdir -p ..."
        candidate = stripped
        if candidate.startswith('"') or candidate.startswith("'"):
            candidate = candidate[1:]
        candidate = candidate.lstrip()
        if candidate.startswith("run "):
            continue
        # Strip a leading `run` inside map expressions: (d: "run mkdir
        if "run mkdir" in stripped or "run rm" in stripped or "run ln" in stripped:
            continue
        token_src = candidate
        # Shell lines inside '' strings
        first = token_src.split(None, 1)[0] if token_src.split() else ""
        first = first.strip("\"';")
        if MUTATING.match(first):
            errors.append(
                f"{path}:{line_no}: prefix Home Manager activation mutations with `run` so dry-run stays dry"
            )
    return errors


def main() -> int:
    root = Path(__file__).resolve().parent.parent
    errors: list[str] = []
    for path in nix_files(root):
        text = path.read_text()
        if "activation" not in text:
            continue
        rel = path.relative_to(root)
        for start, chunk in activation_chunks(text):
            # Darwin activationScripts are a different mechanism.
            if "activationScripts" in chunk.splitlines()[0]:
                continue
            if "home.activation" not in chunk and not re.search(
                r"^\s*activation\.", chunk, re.M
            ):
                continue
            errors.extend(check_chunk(rel, start, chunk))
    if errors:
        print("\n".join(errors), file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
