#!/usr/bin/env python3
"""Render one launchd plist from a project profile.

Usage: render-plist.py <project.json>
Reads UW_LABEL, UW_SCRIPT, UW_JOB from the environment.
"""
import json
import os
import plistlib
import re
import sys
from pathlib import Path

profile = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))
label = os.environ["UW_LABEL"]
script = os.environ["UW_SCRIPT"]
job = os.environ["UW_JOB"]

if not re.fullmatch(r"[A-Za-z0-9._-]+", label):
    raise SystemExit(f"invalid launchd label: {label!r}")
script_path = Path(script).resolve()
if not script_path.is_file():
    raise SystemExit(f"launchd script missing: {script}")

home = Path.home()
runtime = Path(profile["runtimeRoot"])
project = Path(profile["projectRoot"])

def _runtime_path(value, default: Path) -> Path:
    """Keep launchd I/O inside the runtime root."""
    candidate = Path(value) if value else default
    if not candidate.is_absolute():
        candidate = runtime / candidate
    resolved = candidate.resolve()
    if resolved != runtime and runtime.resolve() not in resolved.parents:
        raise SystemExit(f"launchd path outside runtime: {resolved}")
    return resolved


jobs = profile.get("launchd", {}).get("jobs", {})
job_cfg = jobs.get(job, {}) or {}
kind = job_cfg.get("kind", "calendar")

data = {
    "Label": label,
    "ProgramArguments": ["/opt/homebrew/bin/bash", script],
    "WorkingDirectory": str(project),
    "RunAtLoad": False,
    "EnvironmentVariables": {
        "HOME": str(home),
        "PATH": f"/opt/homebrew/bin:/opt/homebrew/sbin:{home / '.local' / 'bin'}:/usr/local/go/bin:/usr/bin:/bin:/usr/sbin:/sbin",
        "UPSTREAM_WATCH_PROJECT": profile["slug"],
    },
    "StandardOutPath": str(_runtime_path(job_cfg.get("stdout"), runtime / "logs" / f"{job}-launchd.out.log")),
    "StandardErrorPath": str(_runtime_path(job_cfg.get("stderr"), runtime / "logs" / f"{job}-launchd.err.log")),
    "Umask": 0o077,
}

if kind == "calendar":
    hour, minute = int(job_cfg.get("hour", 9)), int(job_cfg.get("minute", 7))
    if not (0 <= hour <= 23 and 0 <= minute <= 59):
        raise SystemExit(f"invalid calendar time: {hour}:{minute}")
    data["StartCalendarInterval"] = {"Hour": hour, "Minute": minute}
elif kind == "interval":
    seconds = int(job_cfg.get("seconds", 21600))
    if seconds <= 0:
        raise SystemExit(f"invalid StartInterval: {seconds}")
    data["StartInterval"] = seconds
    data["ThrottleInterval"] = int(job_cfg.get("throttleSeconds", 60))
elif kind == "watchpath":
    rel = job_cfg.get("path", "decisions.md")
    watch = _runtime_path(rel, runtime / rel)
    data["WatchPaths"] = [str(watch)]
    data["ThrottleInterval"] = int(job_cfg.get("throttleSeconds", 60))
else:
    raise SystemExit(f"unsupported launchd job kind: {kind}")

sys.stdout.buffer.write(plistlib.dumps(data, fmt=plistlib.FMT_XML))
