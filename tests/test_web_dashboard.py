#!/usr/bin/env python3
"""Tests for web source monitoring and the local dashboard."""
import json
import os
import socket
import subprocess
import sys
import tempfile
import threading
import time
import unittest
import urllib.error
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
WEB = ROOT / "bin" / "web-watch.py"
DASH = ROOT / "bin" / "dashboard.py"


class Page(BaseHTTPRequestHandler):
    body = "<html><body><div class='post'>Hello</div></body></html>"

    def do_GET(self):
        if self.path != "/page":
            self.send_error(404)
            return
        data = self.body.encode()
        self.send_response(200)
        self.send_header("Content-Type", "text/html; charset=utf-8")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def log_message(self, *args):
        pass


class Fixture:
    def __init__(self):
        self.tmp = Path(tempfile.mkdtemp(prefix="uw-web-test-"))
        self.project = self.tmp / "project"
        self.runtime = self.tmp / "runtime"
        for d in ("data", "client", "go"):
            (self.project / d).mkdir(parents=True)
        for d in ("reports", "logs", "worktrees", "cache", "generated", "locks"):
            (self.runtime / d).mkdir(parents=True)
        profile = {
            "slug": "web-test", "displayName": "Web Test",
            "projectRoot": str(self.project), "runtimeRoot": str(self.runtime),
            "git": {"remote": "origin", "baseBranch": "main", "branchPrefix": "upstream-watch/",
                    "syncLocalMain": False},
            "policy": {"searchRoots": ["client"], "sensitivePaths": ["data/"], "denyAutoApply": []},
            "herdr": {"workspace": "test", "tabs": {}, "agentPrefix": "uw-test"},
            "launchd": {"labelPrefix": "com.example.uw", "labelSuffixes": {}, "jobs": {}},
            "modules": {"web": {"enabled": True}, "watch": {"enabled": False},
                        "apply": {"enabled": False}, "merge": {"enabled": False}},
            "targets": {"foo": {"ecosystem": "npm", "package": "foo"}},
            "groups": {"default": ["foo"]},
            "packageManagers": {"npm": {"workdir": "client", "lockfile": "client/package-lock.json"}},
            "verify": {"merge": []},
        }
        self.profile = self.tmp / "project.json"
        self.profile.write_text(json.dumps(profile, indent=2), encoding="utf-8")
        os.chmod(self.profile, 0o600)
        (self.runtime / "state.json").write_text(json.dumps({
            "enabled": True, "autoApply": False, "autoMergeToMain": False,
            "targets": {"foo": {"installed": "1.0.0"}},
            "lastRun": {"status": "ok", "startedAt": "2026-11-27T09:07:00+0800"},
            "lastApplyRun": {"status": "ok", "startedAt": "2026-11-27T09:30:00+0800"},
            "lastMergeRun": {"status": "pushed", "at": "2026-11-27T09:40:00+0800",
                             "mainSha": "abc12345"},
        }), encoding="utf-8")
        (self.runtime / "decisions.md").write_text("", encoding="utf-8")
        self.env = {
            **os.environ,
            "UPSTREAM_WATCH_PROFILE": str(self.profile),
            "UW_WEB_ALLOW_PRIVATE": "1",
        }
        self.env.pop("UPSTREAM_WATCH_PROJECT", None)

    def run(self, *args, stdin=None, timeout=60):
        return subprocess.run([sys.executable, *args], input=stdin, text=True,
                              capture_output=True, env=self.env, timeout=timeout)

    def cleanup(self):
        import shutil
        shutil.rmtree(self.tmp, ignore_errors=True)


class WebWatchTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.fx = Fixture()
        cls.http = ThreadingHTTPServer(("127.0.0.1", 0), Page)
        cls.thread = threading.Thread(target=cls.http.serve_forever, daemon=True)
        cls.thread.start()
        cls.port = cls.http.server_address[1]

    @classmethod
    def tearDownClass(cls):
        cls.http.shutdown()
        cls.fx.cleanup()

    def add(self, payload):
        proc = self.fx.run(str(WEB), "add", "--json", "-", stdin=json.dumps(payload))
        self.assertEqual(proc.returncode, 0, proc.stderr)
        return json.loads(proc.stdout)

    def check(self, *args):
        proc = self.fx.run(str(WEB), "check", *args)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        return proc.stdout

    def test_change_detection(self):
        Page.body = "<html><body><div class='post'>Hello</div></body></html>"
        src = self.add({"name": "Example", "url": f"http://127.0.0.1:{self.port}/page",
                        "selector": ".post", "mode": "change", "intervalMinutes": 5})
        self.assertEqual(src["slug"], "example")
        first = json.loads(self.check("--force", "--json"))
        self.assertEqual(first["changed"], [])
        Page.body = "<html><body><div class='post'>Hello world</div></body></html>"
        second = json.loads(self.check("--force", "--json"))
        self.assertEqual(len(second["changed"]), 1)
        report = self.fx.runtime / "reports" / second["changed"][0]["report"]
        self.assertTrue(report.is_file())
        self.assertIn("Hello world", report.read_text(encoding="utf-8"))

    def test_keyword_mode_and_remove(self):
        Page.body = "<html><body><div class='post'>Quiet</div></body></html>"
        self.add({"name": "Keyword", "url": f"http://127.0.0.1:{self.port}/page",
                  "selector": ".post", "mode": "keyword", "keyword": "Sale",
                  "intervalMinutes": 5})
        self.check("--force", "--json")
        Page.body = "<html><body><div class='post'>Big Sale</div></body></html>"
        out = json.loads(self.check("--force", "--json"))
        self.assertTrue(any(item["slug"] == "keyword" for item in out["changed"]))
        proc = self.fx.run(str(WEB), "remove", "--slug", "keyword")
        self.assertEqual(proc.returncode, 0, proc.stderr)
        listing = json.loads(self.fx.run(str(WEB), "list", "--json").stdout)
        self.assertFalse(any(item["slug"] == "keyword" for item in listing))

    def test_private_host_blocked_without_override(self):
        env = {**self.fx.env}
        env.pop("UW_WEB_ALLOW_PRIVATE", None)
        proc = subprocess.run(
            [sys.executable, str(WEB), "add", "--json", "-"],
            input=json.dumps({"name": "Private", "url": f"http://127.0.0.1:{self.port}/page"}),
            text=True, capture_output=True, env=env,
        )
        self.assertNotEqual(proc.returncode, 0)
        self.assertIn("private", proc.stderr.lower())

    def test_cgnat_range_blocked_without_override(self):
        env = {**self.fx.env}
        env.pop("UW_WEB_ALLOW_PRIVATE", None)
        proc = subprocess.run(
            [sys.executable, str(WEB), "add", "--json", "-"],
            input=json.dumps({"name": "CGNAT", "url": "http://100.64.0.1/"}),
            text=True, capture_output=True, env=env,
        )
        self.assertNotEqual(proc.returncode, 0)
        self.assertIn("private", proc.stderr.lower())

    def test_check_lock_busy(self):
        lock = self.fx.runtime / "locks" / ".web-watch.lock"
        lock.mkdir()
        try:
            proc = self.fx.run(str(WEB), "check", "--force")
            self.assertNotEqual(proc.returncode, 0)
            self.assertIn("running", proc.stderr.lower())
        finally:
            lock.rmdir()


class DashboardTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.fx = Fixture()
        cls.http = ThreadingHTTPServer(("127.0.0.1", 0), Page)
        cls.thread = threading.Thread(target=cls.http.serve_forever, daemon=True)
        cls.thread.start()
        cls.page_port = cls.http.server_address[1]
        with socket.socket() as s:
            s.bind(("127.0.0.1", 0))
            cls.port = s.getsockname()[1]
        cls.proc = subprocess.Popen(
            [sys.executable, str(DASH), "--port", str(cls.port), "--no-open"],
            env=cls.fx.env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
        )
        deadline = time.time() + 15
        while time.time() < deadline:
            try:
                urllib.request.urlopen(f"http://127.0.0.1:{cls.port}/api/summary", timeout=1)
                break
            except Exception:
                time.sleep(0.2)
        else:
            raise RuntimeError("dashboard did not start")

    @classmethod
    def tearDownClass(cls):
        cls.proc.terminate()
        try:
            cls.proc.wait(timeout=5)
        except subprocess.TimeoutExpired:
            cls.proc.kill()
        cls.http.shutdown()
        cls.fx.cleanup()

    def get(self, path):
        with urllib.request.urlopen(f"http://127.0.0.1:{self.port}{path}", timeout=10) as r:
            return r.status, r.read().decode()

    def post(self, path, payload, headers=True):
        req = urllib.request.Request(
            f"http://127.0.0.1:{self.port}{path}",
            data=json.dumps(payload).encode(), method="POST",
            headers={"Content-Type": "application/json",
                     **({"X-UW-Dashboard": "1",
                         "Origin": f"http://127.0.0.1:{self.port}"} if headers else {})},
        )
        try:
            with urllib.request.urlopen(req, timeout=20) as r:
                return r.status, json.loads(r.read().decode())
        except urllib.error.HTTPError as e:
            return e.code, json.loads(e.read().decode() or "{}")

    def test_summary_and_page(self):
        status, body = self.get("/")
        self.assertEqual(status, 200)
        self.assertIn("Upstream Watch", body)
        status, body = self.get("/api/summary")
        self.assertEqual(status, 200)
        data = json.loads(body)
        self.assertEqual(data["profile"]["slug"], "web-test")
        self.assertEqual(data["counts"]["targets"], 1)
        self.assertEqual(data["state"]["lastApply"]["status"], "ok")
        self.assertEqual(data["state"]["lastMerge"]["mainSha"], "abc12345")

    def test_add_requires_csrf_and_works(self):
        payload = {"action": "add", "name": "Dash Page",
                   "url": f"http://127.0.0.1:{self.page_port}/page",
                   "selector": ".post", "mode": "change", "intervalMinutes": 5}
        status, _ = self.post("/api/web", payload, headers=False)
        self.assertEqual(status, 403)
        status, data = self.post("/api/web", payload)
        self.assertEqual(status, 200)
        self.assertTrue(data["ok"])
        _, listing = self.get("/api/web")
        self.assertTrue(any(s["slug"] == "dash-page" for s in json.loads(listing)["sources"]))
        status, data = self.post("/api/web", {"action": "check", "slug": "dash-page"})
        self.assertEqual(status, 200)
        self.assertTrue(data["ok"])

    def test_watch_lock_blocks_start(self):
        lock = self.fx.runtime / "locks" / ".watch.lock"
        lock.mkdir()
        try:
            status, data = self.post("/api/watch", {})
            self.assertEqual(status, 200)
            self.assertFalse(data["ok"])
            self.assertIn("已有巡检", data["error"])
        finally:
            lock.rmdir()


if __name__ == "__main__":
    unittest.main()
