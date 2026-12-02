#!/usr/bin/env python3
"""Refresh state.json installed versions from the actual checkout/toolchain.

The watch agents may only read the repo (and a few read-only commands), so
they cannot reliably discover pinned tool versions themselves. This script
runs outside the agent guard before each watch and after an apply run.

Version sources come from the profile's `installedSources` block:
  npm-lockfile  {path}
  go-mod        {path}
  command-regex {argv: [...], match: "label <version>"}
  file-regex    {path, match: "label = <version>"}
  static        {value}

Targets without an explicit entry fall back to the npm/go ecosystem source.
"""
from __future__ import annotations

import json
import os
import re
import subprocess
from pathlib import Path

def _profile_path() -> Path:
    """Resolve the profile the same way bin/lib/context.sh does."""
    name = os.environ.get("UPSTREAM_WATCH_PROFILE") or os.environ.get("UPSTREAM_WATCH_PROJECT")
    base = Path.home() / ".config" / "upstream-watch"
    if name:
        candidate = Path(name)
        if candidate.is_file():
            return candidate
        return base / "projects" / name / "project.json"
    config = base / "config.json"
    if config.is_file():
        default = json.loads(config.read_text(encoding="utf-8")).get("defaultProject")
        if default:
            return base / "projects" / default / "project.json"
    raise SystemExit("no project profile selected (set UPSTREAM_WATCH_PROJECT or -p)")


PROFILE = Path(os.environ.get("UW_PROFILE_JSON") or _profile_path()).resolve()
_PROFILE_DATA = json.loads(PROFILE.read_text(encoding="utf-8"))
ROOT = Path(os.environ.get("UW_PROJECT_ROOT") or _PROFILE_DATA["projectRoot"]).resolve()
RUNTIME = Path(os.environ.get("UW_RUNTIME_ROOT") or _PROFILE_DATA["runtimeRoot"]).resolve()
STATE = RUNTIME / "state.json"
# Read targets from the profile, not the derived runtime copy: a stale copy
# silently keeps monitoring packages that were removed from the project.
TARGETS = PROFILE

PROFILE_DATA = _PROFILE_DATA
SOURCES = PROFILE_DATA.get("installedSources") or {}
GIT = PROFILE_DATA.get("git") or {}
PM = PROFILE_DATA.get("packageManagers") or {}
REMOTE = GIT.get("remote") or "origin"
BASE = GIT.get("baseBranch") or "main"
BASE_REF = f"{REMOTE}/{BASE}"

_default_npm_path = (PM.get("npm") or {}).get("lockfile") or "client/package-lock.json"
_default_go_path = (PM.get("go") or {}).get("manifest") or "go/go.mod"


def read_main(relative: str) -> str:
    """Read from the configured base ref, not the possibly stale checkout."""
    try:
        subprocess.run(
            ["git", "-C", str(ROOT), "fetch", REMOTE, BASE],
            capture_output=True, text=True, check=True, timeout=30,
        )
    except (OSError, subprocess.SubprocessError):
        pass
    try:
        result = subprocess.run(
            ["git", "-C", str(ROOT), "show", f"{BASE_REF}:{relative}"],
            capture_output=True, text=True, check=True, timeout=15,
        )
        return result.stdout
    except (OSError, subprocess.SubprocessError):
        return (ROOT / relative).read_text(encoding="utf-8")


def npm_versions(path: str) -> dict[str, str]:
    packages = json.loads(read_main(path)).get("packages", {})
    versions: dict[str, str] = {}
    for name, entry in packages.items():
        if "node_modules/" not in name:
            continue
        version = entry.get("version")
        if not version:
            continue
        package = name.rsplit("node_modules/", 1)[-1]
        versions.setdefault(package, version)
    return versions


def go_versions(path: str) -> dict[str, str]:
    versions: dict[str, str] = {}
    for line in read_main(path).splitlines():
        match = re.match(r"^\s*(\S+)\s+(v\S+)", line)
        if match:
            versions[match.group(1)] = match.group(2)
    return versions


def extract_version(text: str, match: str) -> str | None:
    """Extract the token at <version> from the line containing the label."""
    if not match:
        return None
    prefix = match.split("<version>", 1)[0].strip()
    for line in text.splitlines():
        if prefix and prefix not in line:
            continue
        rest = line.split(prefix, 1)[-1] if prefix else line
        rest = rest.strip().lstrip("=:").strip()
        found = re.match(r'"?v?([^"\s]+)"?', rest)
        if found:
            return found.group(1)
    return None


def command_version(source: dict) -> str | None:
    argv = source.get("argv") or []
    if not argv:
        return None
    try:
        out = subprocess.run(
            argv, capture_output=True, text=True, timeout=20,
            env={**os.environ, "PATH": "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"},
        ).stdout
    except (OSError, subprocess.SubprocessError):
        return None
    return extract_version(out, source.get("match", ""))


def file_version(source: dict) -> str | None:
    path = source.get("path")
    if not path:
        return None
    try:
        return extract_version(read_main(path), source.get("match", ""))
    except OSError:
        return None


_npm_cache: dict[str, dict[str, str]] | None = None
_go_cache: dict[str, dict[str, str]] | None = None


def npm_map(source: dict | None) -> dict[str, str]:
    global _npm_cache
    if _npm_cache is None:
        _npm_cache = npm_versions((source or {}).get("path") or _default_npm_path)
    return _npm_cache


def go_map(source: dict | None) -> dict[str, str]:
    global _go_cache
    if _go_cache is None:
        _go_cache = go_versions((source or {}).get("path") or _default_go_path)
    return _go_cache


def resolve(target: str, config: dict) -> str | None:
    source = SOURCES.get(target)
    if isinstance(source, dict):
        kind = source.get("type")
        if kind == "static":
            return source.get("value")
        if kind == "npm-lockfile":
            return npm_map(source).get(config.get("package") or target)
        if kind == "go-mod":
            return go_map(source).get(config.get("package") or target)
        if kind == "command-regex":
            return command_version(source)
        if kind == "file-regex":
            return file_version(source)
    ecosystem = config.get("ecosystem")
    package = config.get("package")
    if ecosystem == "npm" and package:
        src = SOURCES.get("npm")
        return npm_map(src if isinstance(src, dict) else None).get(package)
    if ecosystem == "go" and package:
        src = SOURCES.get("go")
        return go_map(src if isinstance(src, dict) else None).get(package)
    return None


def main() -> None:
    if not STATE.exists():
        return
    state = json.loads(STATE.read_text(encoding="utf-8"))
    targets = PROFILE_DATA.get("targets") or {}
    target_state = state.setdefault("targets", {})
    changes: list[str] = []

    # A target whose package is no longer in the manifest is gone, not "version
    # unknown": leaving the old installed value makes the next watch compare a
    # stale baseline against the registry and report a phantom update forever.
    for target, config in targets.items():
        version = resolve(target, config)
        entry = target_state.setdefault(target, {})
        if not version:
            ecosystem = config.get("ecosystem")
            source = SOURCES.get(target)
            resolvable = (
                ecosystem in ("npm", "registry", "go")
                or (isinstance(source, dict) and source.get("type") != "static")
            )
            if resolvable:
                if entry.get("present") is not False:
                    changes.append(f"{target}: 已从项目移除")
                entry["present"] = False
                entry.pop("installed", None)
            continue
        if entry.get("present") is False:
            entry.pop("present", None)
        if entry.get("installed") != version:
            changes.append(f'{target}: {entry.get("installed")} -> {version}')
            entry["installed"] = version

    if changes:
        # Atomic replace: a truncated state.json silently stops the whole pipeline.
        tmp = STATE.with_suffix(".json.tmp")
        fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            fh.write(json.dumps(state, ensure_ascii=False, indent=2) + "\n")
        os.chmod(tmp, 0o600)
        os.replace(tmp, STATE)
        print("installed 已同步：" + "; ".join(changes))
    else:
        print("installed 已是最新")


if __name__ == "__main__":
    main()
