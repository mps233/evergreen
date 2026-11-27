#!/usr/bin/env python3
"""Refresh state.json installed versions from the actual checkout/toolchain.

The watch agents may only read the repo (and a few read-only commands), so
they cannot reliably discover pinned tool versions themselves.  This script
runs outside the agent guard before each watch and after an apply run.
"""
from __future__ import annotations

import json
import os
import re
import subprocess
from pathlib import Path

ROOT = Path(os.environ['UW_PROJECT_ROOT']).resolve()
RUNTIME = Path(os.environ['UW_RUNTIME_ROOT']).resolve()
PROFILE = Path(os.environ['UW_PROFILE_JSON']).resolve()
STATE = RUNTIME / 'state.json'
TARGETS = RUNTIME / 'targets.json'
def _pm() -> dict:
    try:
        return json.loads(PROFILE.read_text(encoding='utf-8')).get('packageManagers') or {}
    except Exception:
        return {}

_PM = _pm()
CLIENT_LOCK = ROOT / (_PM.get('npm') or {}).get('lockfile', 'client/package-lock.json')
GO_MOD = ROOT / (_PM.get('go') or {}).get('manifest', 'go/go.mod')
SCRCPY_SESSION = ROOT / 'go' / 'internal' / 'infra' / 'scrcpy' / 'session.go'


def read_main(relative: str) -> str:
    """Read the file from origin/main, not the (possibly stale) local checkout."""
    try:
        subprocess.run(
            ['git', '-C', str(ROOT), 'fetch', 'origin', 'main'],
            capture_output=True, text=True, check=True, timeout=30,
        )
    except (OSError, subprocess.SubprocessError):
        pass
    try:
        result = subprocess.run(
            ['git', '-C', str(ROOT), 'show', f'origin/main:{relative}'],
            capture_output=True, text=True, check=True, timeout=15,
        )
        return result.stdout
    except (OSError, subprocess.SubprocessError):
        return (ROOT / relative).read_text(encoding='utf-8')


def npm_versions() -> dict[str, str]:
    packages = json.loads(read_main('client/package-lock.json')).get('packages', {})
    versions: dict[str, str] = {}
    for name, entry in packages.items():
        if not name.endswith('node_modules/') and 'node_modules/' not in name:
            continue
        version = entry.get('version')
        if not version:
            continue
        package = name.rsplit('node_modules/', 1)[-1]
        versions.setdefault(package, version)
    return versions


def go_versions() -> dict[str, str]:
    versions: dict[str, str] = {}
    for line in read_main('go/go.mod').splitlines():
        match = re.match(r'^\s*(\S+)\s+(v\S+)', line)
        if match:
            versions[match.group(1)] = match.group(2)
    return versions


def external_versions() -> dict[str, str]:
    versions: dict[str, str] = {}
    try:
        output = subprocess.run(
            ['maa', 'version'], capture_output=True, text=True, timeout=20,
            env={**os.environ, 'PATH': '/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin'},
        ).stdout
        for line in output.splitlines():
            match = re.match(r'^\s*(maa-cli|MaaCore)\s+v?(\S+)', line)
            if match:
                versions[match.group(1)] = match.group(2)
    except (OSError, subprocess.SubprocessError):
        pass
    try:
        text = read_main('go/internal/infra/scrcpy/session.go')
        match = re.search(r'defaultServerVersion\s*=\s*"([^"]+)"', text)
        if match:
            versions['scrcpy'] = match.group(1)
    except OSError:
        pass
    return versions


def main() -> None:
    if not STATE.exists() or not TARGETS.exists():
        return
    state = json.loads(STATE.read_text(encoding='utf-8'))
    targets = json.loads(TARGETS.read_text(encoding='utf-8'))
    target_state = state.setdefault('targets', {})
    npm = npm_versions()
    go = go_versions()
    external = external_versions()
    changes: list[str] = []

    for target, config in targets.items():
        ecosystem = config.get('ecosystem')
        package = config.get('package')
        version = None
        if ecosystem == 'npm' and package:
            version = npm.get(package)
        elif ecosystem == 'go' and package:
            version = go.get(package)
        elif target == 'scrcpy':
            version = external.get('scrcpy')
        elif target in ('MaaCore', 'maa-cli'):
            version = external.get(target)
        if not version:
            continue
        entry = target_state.setdefault(target, {})
        if entry.get('installed') != version:
            changes.append(f'{target}: {entry.get("installed")} -> {version}')
            entry['installed'] = version

    if changes:
        STATE.write_text(json.dumps(state, ensure_ascii=False, indent=2) + '\n', encoding='utf-8')
        print('installed 已同步：' + '; '.join(changes))
    else:
        print('installed 已是最新')


if __name__ == '__main__':
    main()
