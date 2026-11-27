#!/usr/bin/env python3
"""Render one launchd plist from a project profile.

Usage: render-plist.py <project.json>
Reads UW_LABEL, UW_SCRIPT, UW_JOB from the environment.
"""
import json
import os
import plistlib
import sys
from pathlib import Path

profile = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))
label = os.environ["UW_LABEL"]
script = os.environ["UW_SCRIPT"]
job = os.environ["UW_JOB"]

home = Path.home()
runtime = Path(profile["runtimeRoot"])
project = Path(profile["projectRoot"])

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
        "PATH": "/opt/homebrew/bin:/opt/homebrew/sbin:/Users/miaopasi/.local/bin:/usr/local/go/bin:/usr/bin:/bin:/usr/sbin:/sbin",
        "UPSTREAM_WATCH_PROJECT": profile["slug"],
    },
    "StandardOutPath": str(Path(job_cfg.get("stdout") or runtime / "logs" / f"{job}-launchd.out.log")),
    "StandardErrorPath": str(Path(job_cfg.get("stderr") or runtime / "logs" / f"{job}-launchd.err.log")),
    "Umask": 0o077,
}

if kind == "calendar":
    data["StartCalendarInterval"] = {
        "Hour": int(job_cfg.get("hour", 9)),
        "Minute": int(job_cfg.get("minute", 7)),
    }
elif kind == "interval":
    data["StartInterval"] = int(job_cfg.get("seconds", 21600))
    data["ThrottleInterval"] = int(job_cfg.get("throttleSeconds", 60))
elif kind == "watchpath":
    rel = job_cfg.get("path", "decisions.md")
    watch = Path(rel)
    if not watch.is_absolute():
        watch = runtime / rel
    data["WatchPaths"] = [str(watch)]
    data["ThrottleInterval"] = int(job_cfg.get("throttleSeconds", 60))
else:
    raise SystemExit(f"unsupported launchd job kind: {kind}")

sys.stdout.buffer.write(plistlib.dumps(data, fmt=plistlib.FMT_XML))
