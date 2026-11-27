#!/usr/bin/env python3
"""Emit Seatbelt (deny file-read*) rules for the profile's sensitive paths.

Usage: render-sensitive-rules.py <project.json> <project-root>
The tool-owned floor (secret.key, .env*) is always included; the profile adds more.
"""
import json
import re
import sys
from pathlib import Path

FLOOR = ["secret.key", ".env*"]

profile = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))
root = Path(sys.argv[2]).resolve()
patterns = FLOOR + list((profile.get("policy") or {}).get("sensitivePaths") or [])


def seatbelt_string(value: str) -> str:
    return json.dumps(str(value), ensure_ascii=False)


def glob_to_re(pattern: str) -> str:
    out = ""
    for ch in pattern:
        if ch == "*":
            out += "[^/]*"
        elif ch == "?":
            out += "[^/]"
        else:
            out += re.escape(ch)
    return out


rules = []
seen = set()
for raw in patterns:
    pattern = str(raw).strip()
    if not pattern or pattern in seen:
        continue
    seen.add(pattern)
    if pattern.endswith("/"):
        path = root / pattern[:-1]
        rules.append(f"(deny file-read* (subpath {seatbelt_string(path)}))")
    elif "/" in pattern and not any(c in pattern for c in "*?"):
        path = root / pattern
        kind = "subpath" if path.is_dir() else "literal"
        rules.append(f"(deny file-read* ({kind} {seatbelt_string(path)}))")
    else:
        escaped = re.escape(str(root)) + "(/.*)?" + "/" + glob_to_re(pattern)
        rules.append(f'(deny file-read* (regex #"^{escaped}$"))')

print("\n".join(rules))
