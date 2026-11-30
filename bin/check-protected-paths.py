#!/usr/bin/env python3
"""Exit 0 when any given path is protected, 1 when none are.

Usage: check-protected-paths.py <project.json> [path...]
Reads paths from argv, or newline-separated from stdin when no paths are given.
The tool-owned floor is always applied; the profile may add more patterns.
"""
import json
import sys
from pathlib import Path

FLOOR = [
    ".github/", ".git/", ".claude/", ".agents/", "AGENTS.md", "CLAUDE.md",
    ".mcp.json", ".env*",
]


def match(rel: str, pattern: str) -> bool:
    rel = rel.replace("\\", "/").strip("/")
    base = rel.rsplit("/", 1)[-1]
    if pattern.endswith("/"):
        p = pattern[:-1]
        return rel == p or rel.startswith(pattern)
    if pattern.startswith("*."):
        return base.endswith(pattern[1:])
    if pattern.endswith("*"):
        return base.startswith(pattern[:-1])
    if "/" in pattern:
        return rel == pattern or rel.startswith(pattern + "/")
    return base == pattern


def main() -> int:
    profile = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))
    patterns = FLOOR + list((profile.get("git") or {}).get("protectedPaths") or [])
    paths = sys.argv[2:]
    if not paths:
        paths = [line.strip() for line in sys.stdin if line.strip()]
    hits = [p for p in paths if any(match(p, pat) for pat in patterns)]
    if hits:
        print("\n".join(hits))
        return 0
    return 1


if __name__ == "__main__":
    try:
        sys.exit(main())
    except Exception as exc:  # never report "clean" on an internal error
        print(f"check-protected-paths: {exc}", file=sys.stderr)
        sys.exit(3)
