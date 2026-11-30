#!/usr/bin/env python3
"""Local dashboard for upstream-watch.

Status, managed web sources, and an explicit watch trigger. Binds 127.0.0.1;
state-changing POSTs require a same-origin request and the X-UW-Dashboard header.
"""
from __future__ import annotations

import argparse
import json
import os
import re
import subprocess
import sys
import time
import urllib.parse
import webbrowser
from datetime import datetime
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

TOOL_ROOT = Path(__file__).resolve().parent.parent
DASHBOARD = TOOL_ROOT / "dashboard"
MAX_BODY = 64 * 1024


def _profile_path() -> Path:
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
    raise SystemExit("no project profile selected")


PROFILE = Path(os.environ.get("UW_PROFILE_JSON") or _profile_path()).resolve()
os.environ.setdefault("UPSTREAM_WATCH_PROFILE", str(PROFILE))
PROFILE_DATA = json.loads(PROFILE.read_text(encoding="utf-8"))
ROOT = Path(os.environ.get("UW_PROJECT_ROOT") or PROFILE_DATA["projectRoot"]).resolve()
RUNTIME = Path(os.environ.get("UW_RUNTIME_ROOT") or PROFILE_DATA["runtimeRoot"]).resolve()
REPORTS = Path(os.environ.get("UW_REPORTS") or RUNTIME / "reports")
STATE = RUNTIME / "state.json"
DECISIONS = RUNTIME / "decisions.md"
WEB_SCRIPT = TOOL_ROOT / "bin" / "web-watch.py"


def read_json(path: Path, default):
    try:
        return json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return default


def run(cmd: list[str], timeout: int = 60, stdin: str | None = None):
    try:
        proc = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout,
                              input=stdin, cwd=str(ROOT))
        return proc.returncode, proc.stdout.strip(), proc.stderr.strip()
    except (OSError, subprocess.SubprocessError) as exc:
        return 1, "", str(exc)


def iso(ts: float) -> str:
    return datetime.fromtimestamp(ts).astimezone().isoformat(timespec="seconds")


def pending_counts() -> dict:
    code, out, _ = run([str(TOOL_ROOT / "bin" / "pending.sh")], timeout=30)
    counts = {"review": 0, "apply": 0, "merge": 0}
    section = None
    for line in out.splitlines():
        if line.startswith("待决定"):
            section = "review"
        elif line.startswith("待实施"):
            section = "apply"
        elif line.startswith("待合并"):
            section = "merge"
        elif section and line.startswith("  - "):
            counts[section] += 1
    return counts


def latest_decisions() -> dict:
    result = {}
    try:
        text = DECISIONS.read_text(encoding="utf-8")
    except OSError:
        return result
    for line in text.splitlines():
        m = re.match(r"^-\s*([^|]+)\|\s*([^|]+?)\s*\|\s*([^|]+?)\s*\|\s*([a-z-]+)\s*\|", line)
        if not m:
            continue
        _, target, version, action = [x.strip() for x in m.groups()]
        result[target] = {"version": version, "action": action, "line": line.strip()}
    return result


def targets() -> list[dict]:
    state = read_json(STATE, {})
    installed = state.get("targets", {})
    decisions = latest_decisions()
    group_of = {}
    for gid, names in (PROFILE_DATA.get("groups") or {}).items():
        for name in names:
            group_of[name] = gid
    rows = []
    for name, cfg in (PROFILE_DATA.get("targets") or {}).items():
        st = installed.get(name, {})
        dec = decisions.get(name, {})
        rows.append({
            "name": name,
            "group": group_of.get(name, "-"),
            "ecosystem": cfg.get("ecosystem", "unknown"),
            "package": cfg.get("package", ""),
            "installed": st.get("installed", ""),
            "latest": dec.get("version", ""),
            "action": dec.get("action", ""),
            "pinned": name in (PROFILE_DATA.get("policy", {}).get("denyAutoApply") or []),
        })
    rows.sort(key=lambda r: (r["group"], r["name"]))
    return rows


def web_rows() -> list[dict]:
    code, out, err = run([sys.executable, str(WEB_SCRIPT), "list", "--json"], timeout=30)
    if code != 0:
        return []
    try:
        return json.loads(out)
    except ValueError:
        return []


def launchd_rows() -> list[dict]:
    expected = {}
    for job, cfg in ((PROFILE_DATA.get("launchd") or {}).get("jobs") or {}).items():
        if not cfg.get("enabled"):
            continue
        suffix = ((PROFILE_DATA.get("launchd") or {}).get("labelSuffixes") or {}).get(job, job)
        label = PROFILE_DATA["launchd"]["labelPrefix"] + "." + suffix
        expected[label] = job
    code, out, _ = run(["launchctl", "list"], timeout=10)
    found = {}
    for line in out.splitlines():
        parts = line.split("\t")
        if len(parts) != 3:
            parts = line.split(None, 2)
        if len(parts) == 3:
            found[parts[2]] = {"pid": parts[0], "status": parts[1]}
    rows = []
    for label, job in expected.items():
        info = found.get(label)
        rows.append({"job": job, "label": label, "loaded": bool(info),
                     "pid": info["pid"] if info else "", "status": info["status"] if info else ""})
    return rows


def disk_rows() -> dict:
    sizes = {}
    for name, path in [("worktrees", RUNTIME / "worktrees"), ("logs", RUNTIME / "logs"),
                       ("reports", RUNTIME / "reports"), ("cache", RUNTIME / "cache")]:
        if path.exists():
            code, out, _ = run(["du", "-sh", str(path)], timeout=20)
            sizes[name] = out.split("\t")[0] if code == 0 else "?"
        else:
            sizes[name] = "0"
    return sizes


def summary() -> dict:
    state = read_json(STATE, {})
    web = web_rows()
    return {
        "profile": {
            "slug": PROFILE_DATA.get("slug"),
            "displayName": PROFILE_DATA.get("displayName") or PROFILE_DATA.get("slug"),
            "projectRoot": str(ROOT),
            "runtimeRoot": str(RUNTIME),
        },
        "state": {
            "enabled": state.get("enabled", False),
            "autoApply": state.get("autoApply", False),
            "autoMergeToMain": state.get("autoMergeToMain", False),
            "lastRun": state.get("lastRun", {}),
            "lastApply": state.get("lastApplyRun", {}),
            "lastMerge": state.get("lastMergeRun", {}),
        },
        "pending": pending_counts(),
        "launchd": launchd_rows(),
        "disk": disk_rows(),
        "counts": {
            "targets": len(PROFILE_DATA.get("targets") or {}),
            "groups": len(PROFILE_DATA.get("groups") or {}),
            "webSources": len(web),
            "webChanged": sum(1 for w in web if w.get("state", {}).get("changedAt")),
        },
    }


def runs() -> dict:
    state = read_json(STATE, {})
    records = []
    for path in sorted(REPORTS.glob("apply-*.json"), key=lambda p: p.stat().st_mtime, reverse=True)[:30]:
        data = read_json(path, {})
        records.append({
            "file": path.name,
            "mtime": iso(path.stat().st_mtime),
            "batch": data.get("batch", ""),
            "targets": data.get("targets", []),
            "branch": data.get("branch", ""),
            "status": data.get("status", ""),
            "commit": data.get("commit", ""),
        })
    return {"lastRun": state.get("lastRun", {}), "lastApply": state.get("lastApplyRun", {}),
            "lastMerge": state.get("lastMergeRun", {}), "records": records}


def reports() -> list[dict]:
    rows = []
    if not REPORTS.exists():
        return rows
    for path in sorted(REPORTS.glob("*.md"), key=lambda p: p.stat().st_mtime, reverse=True)[:200]:
        name = path.name
        kind = "web" if name.startswith("web-") else "applied" if "applied" in name else \
            "activity" if name.startswith("activity-") else "research" if name.startswith("research-") else "report"
        rows.append({"name": name, "kind": kind, "mtime": iso(path.stat().st_mtime),
                     "size": path.stat().st_size})
    return rows


def read_report(name: str) -> str:
    if not name or Path(name).name != name or not name.endswith(".md"):
        raise ValueError("invalid report name")
    path = (REPORTS / name).resolve()
    if REPORTS.resolve() not in path.parents or not path.is_file():
        raise ValueError("report not found")
    if path.stat().st_size > 512 * 1024:
        raise ValueError("report too large")
    return path.read_text(encoding="utf-8")


def web_action(payload: dict) -> dict:
    action = payload.get("action")
    args = [sys.executable, str(WEB_SCRIPT)]
    if action == "add":
        cmd = args + ["add", "--json", "-"]
        code, out, err = run(cmd, timeout=60, stdin=json.dumps(payload))
    elif action == "update":
        cmd = args + ["update", "--slug", str(payload.get("slug", "")), "--json", "-"]
        code, out, err = run(cmd, timeout=60, stdin=json.dumps(payload))
    elif action == "remove":
        cmd = args + ["remove", "--slug", str(payload.get("slug", ""))]
        code, out, err = run(cmd, timeout=30)
    elif action == "check":
        cmd = args + ["check", "--force", "--json"]
        if payload.get("slug"):
            cmd += ["--slug", str(payload["slug"])]
        code, out, err = run(cmd, timeout=180)
    else:
        return {"ok": False, "error": "unknown action"}
    if code != 0:
        return {"ok": False, "error": err or out or f"exit {code}"}
    try:
        parsed = json.loads(out) if out else {}
    except ValueError:
        parsed = {"output": out}
    return {"ok": True, "result": parsed}


def start_watch(group: str | None) -> dict:
    lock = RUNTIME / "locks" / ".watch.lock"
    if lock.exists():
        return {"ok": False, "error": "已有巡检在运行", "lock": str(lock)}
    cmd = [str(TOOL_ROOT / "bin" / "watch.sh")]
    if group:
        cmd += ["--group", group]
    log = RUNTIME / "logs" / "dashboard-watch.log"
    log.parent.mkdir(parents=True, exist_ok=True)
    with open(log, "a", encoding="utf-8") as fh:
        fh.write(f"\n=== dashboard trigger {datetime.now().isoformat(timespec='seconds')} ===\n")
        fh.flush()
        proc = subprocess.Popen(cmd, cwd=str(ROOT), stdout=fh, stderr=fh,
                                start_new_session=True, env=os.environ.copy())
    return {"ok": True, "pid": proc.pid, "log": str(log)}


class Handler(BaseHTTPRequestHandler):
    server_version = "uw-dashboard/0.1"

    def _host_ok(self) -> bool:
        host = (self.headers.get("Host") or "").split(":")[0]
        return host in ("127.0.0.1", "localhost", "[::1]")

    def _origin_ok(self) -> bool:
        if self.headers.get("X-UW-Dashboard") != "1":
            return False
        origin = self.headers.get("Origin")
        if not origin:
            return True
        port = self.server.server_address[1]
        return origin in (f"http://127.0.0.1:{port}", f"http://localhost:{port}")

    def _json(self, status: int, data) -> None:
        body = json.dumps(data, ensure_ascii=False).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("Referrer-Policy", "no-referrer")
        self.send_header("X-Frame-Options", "DENY")
        self.end_headers()
        self.wfile.write(body)

    def _static(self, name: str) -> None:
        path = (DASHBOARD / name).resolve()
        if DASHBOARD.resolve() not in path.parents or not path.is_file():
            self.send_error(404)
            return
        ctype = {"html": "text/html; charset=utf-8", "js": "text/javascript; charset=utf-8",
                 "css": "text/css; charset=utf-8"}.get(path.suffix.lstrip("."), "application/octet-stream")
        data = path.read_bytes()
        self.send_response(200)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("Referrer-Policy", "no-referrer")
        self.send_header("X-Frame-Options", "DENY")
        self.send_header("Content-Security-Policy",
                         "default-src 'self'; img-src 'self' data:; style-src 'self'; "
                         "script-src 'self'; connect-src 'self'; frame-ancestors 'none'")
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        if not self._host_ok():
            self.send_error(403); return
        parsed = urllib.parse.urlparse(self.path)
        path = parsed.path
        if path == "/":
            self._static("index.html"); return
        if path in ("/app.js", "/style.css"):
            self._static(path.lstrip("/")); return
        try:
            if path == "/api/summary":
                self._json(200, summary())
            elif path == "/api/targets":
                self._json(200, {"targets": targets()})
            elif path == "/api/web":
                self._json(200, {"sources": web_rows()})
            elif path == "/api/runs":
                self._json(200, runs())
            elif path == "/api/reports":
                self._json(200, {"reports": reports()})
            elif path == "/api/report":
                name = urllib.parse.parse_qs(parsed.query).get("name", [""])[0]
                self._json(200, {"name": name, "text": read_report(name)})
            else:
                self.send_error(404)
        except (ValueError, OSError) as exc:
            self._json(400, {"error": str(exc)})

    def do_POST(self):
        if not self._host_ok():
            self.send_error(403); return
        if not self._origin_ok():
            self._json(403, {"error": "missing same-origin dashboard header"}); return
        length = int(self.headers.get("Content-Length") or 0)
        if length > MAX_BODY:
            self._json(413, {"error": "body too large"}); return
        try:
            payload = json.loads(self.rfile.read(length) or b"{}")
        except ValueError:
            self._json(400, {"error": "invalid json"}); return
        path = urllib.parse.urlparse(self.path).path
        if path == "/api/web":
            self._json(200, web_action(payload))
        elif path == "/api/watch":
            self._json(200, start_watch(payload.get("group") or None))
        else:
            self.send_error(404)

    def log_message(self, fmt, *args):
        pass


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--port", type=int, default=8790)
    ap.add_argument("--no-open", action="store_true")
    args = ap.parse_args()
    server = ThreadingHTTPServer(("127.0.0.1", args.port), Handler)
    url = f"http://127.0.0.1:{args.port}/"
    print(f"upstream-watch dashboard: {url}")
    print(f"profile: {PROFILE_DATA.get('displayName') or PROFILE_DATA.get('slug')}")
    if not args.no_open:
        try:
            webbrowser.open(url)
        except Exception:
            pass
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        print("\nstopped")
    return 0


if __name__ == "__main__":
    sys.exit(main())
