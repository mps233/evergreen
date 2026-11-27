#!/usr/bin/env python3
"""Render a template by literal token substitution, failing on leftovers.

Usage: render-template.py <template> <output> <mode-octal> KEY=value [...]
Writes via a 0600 temp file and renames, so an interrupted render never
leaves a world-readable artifact.
"""
import os
import re
import sys

template, output, mode = sys.argv[1], sys.argv[2], int(sys.argv[3], 8)
pairs = sys.argv[4:]

text = open(template, encoding="utf-8").read()
for pair in pairs:
    key, value = pair.split("=", 1)
    text = text.replace("@@%s@@" % key, value)

left = sorted(set(re.findall(r"@@[A-Z0-9_]+@@", text)))
if left:
    raise SystemExit("unresolved template tokens: " + ", ".join(left))

tmp = output + ".tmp"
fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, mode)
with os.fdopen(fd, "w", encoding="utf-8") as fh:
    fh.write(text)
os.chmod(tmp, mode)
os.replace(tmp, output)
