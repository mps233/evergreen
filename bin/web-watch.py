#!/usr/bin/env python3
"""Web page monitoring for upstream-watch.

Sources live in <runtime>/web-sources.json; state and reports live beside them.
The fetcher is read-only, blocks private/loopback addresses (SSRF), follows at
most five validated redirects, and caps response size.

Commands:
  list [--json]
  add [--json -|JSON]
  update --slug SLUG [--json -|JSON]
  remove --slug SLUG
  check [--slug SLUG] [--force] [--json]
"""
from __future__ import annotations

import argparse
import hashlib
import ipaddress
import json
import os
import re
import socket
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from contextlib import contextmanager
from datetime import datetime
from difflib import unified_diff
from html.parser import HTMLParser
from pathlib import Path

MAX_BYTES = 2 * 1024 * 1024
MAX_REDIRECTS = 5
TIMEOUT = 20
UA = "upstream-watch-web/0.1 (local monitor)"
ALLOW_PRIVATE = os.environ.get("UW_WEB_ALLOW_PRIVATE") == "1"
# Surge/Clash fake-IP mode maps public names into 198.18.0.0/15. Allow that
# mapping only for hostnames (never for literal IPs) unless explicitly disabled.
ALLOW_FAKE_IP = os.environ.get("UW_WEB_ALLOW_FAKE_IP", "1") == "1"
FAKE_IP_NET = ipaddress.ip_network("198.18.0.0/15")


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
PROFILE_DATA = json.loads(PROFILE.read_text(encoding="utf-8"))
ROOT = Path(os.environ.get("UW_PROJECT_ROOT") or PROFILE_DATA["projectRoot"]).resolve()
RUNTIME = Path(os.environ.get("UW_RUNTIME_ROOT") or PROFILE_DATA["runtimeRoot"]).resolve()
SOURCES = RUNTIME / "web-sources.json"
STATE = RUNTIME / "web-state.json"
REPORTS = RUNTIME / "reports"
LOCK = RUNTIME / "locks" / ".web-watch.lock"
LOCK_STALE_SECONDS = 3600


@contextmanager
def state_lock():
    """Serialize state-changing web commands across the CLI and the dashboard."""
    LOCK.parent.mkdir(parents=True, exist_ok=True)
    try:
        os.mkdir(LOCK)
    except FileExistsError:
        try:
            if time.time() - LOCK.stat().st_mtime > LOCK_STALE_SECONDS:
                LOCK.rmdir()
                os.mkdir(LOCK)
            else:
                raise SystemExit("another web-watch operation is running")
        except FileNotFoundError:
            os.mkdir(LOCK)
    try:
        yield
    finally:
        try:
            LOCK.rmdir()
        except FileNotFoundError:
            pass


def now_iso() -> str:
    return datetime.now().astimezone().isoformat(timespec="seconds")


def load_json(path: Path, default):
    try:
        return json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return default


def atomic_write(path: Path, data) -> None:
    tmp = path.with_suffix(path.suffix + ".tmp")
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w", encoding="utf-8") as fh:
        fh.write(json.dumps(data, ensure_ascii=False, indent=2) + "\n")
    os.chmod(tmp, 0o600)
    os.replace(tmp, path)


def slugify(value: str) -> str:
    slug = re.sub(r"[^a-z0-9]+", "-", value.lower()).strip("-")
    return (slug or "source")[:40]


def public_host(host: str) -> bool:
    if ALLOW_PRIVATE:
        return True
    literal = False
    try:
        ipaddress.ip_address(host.strip("[]"))
        literal = True
    except ValueError:
        literal = False
    try:
        infos = socket.getaddrinfo(host, None)
    except OSError:
        return False
    for info in infos:
        try:
            addr = ipaddress.ip_address(info[4][0])
        except ValueError:
            return False
        if ALLOW_FAKE_IP and not literal and addr in FAKE_IP_NET:
            continue
        if (not addr.is_global or addr.is_private or addr.is_loopback or addr.is_link_local
                or addr.is_multicast or addr.is_reserved or addr.is_unspecified):
            return False
    return True


def validate_url(url: str) -> str:
    parsed = urllib.parse.urlparse(url)
    if parsed.scheme not in ("http", "https") or not parsed.hostname:
        raise ValueError("URL must be http(s) with a host")
    if parsed.username or parsed.password:
        raise ValueError("URL must not contain credentials")
    if not public_host(parsed.hostname):
        raise ValueError("URL host is private, loopback or unresolvable")
    return url


def validate_source(payload: dict, existing: list[dict], current_slug: str | None = None) -> dict:
    name = str(payload.get("name") or "").strip()
    if not name or len(name) > 80:
        raise ValueError("name is required (max 80 chars)")
    url = validate_url(str(payload.get("url") or "").strip())
    slug = str(payload.get("slug") or "").strip() or slugify(name)
    if not re.fullmatch(r"[a-z0-9-]{1,40}", slug):
        raise ValueError("slug must match [a-z0-9-]{1,40}")
    for src in existing:
        if src["slug"] == slug and slug != current_slug:
            raise ValueError(f"slug already exists: {slug}")
    selector = str(payload.get("selector") or "").strip()
    if len(selector) > 200:
        raise ValueError("selector is too long")
    mode = str(payload.get("mode") or "change")
    if mode not in ("change", "keyword"):
        raise ValueError("mode must be change or keyword")
    keyword = str(payload.get("keyword") or "").strip()
    if mode == "keyword" and not keyword:
        raise ValueError("keyword mode requires a keyword")
    interval = int(payload.get("intervalMinutes") or 60)
    if interval < 5 or interval > 10080:
        raise ValueError("intervalMinutes must be between 5 and 10080")
    enabled = payload.get("enabled", True)
    if not isinstance(enabled, bool):
        raise ValueError("enabled must be boolean")
    return {
        "slug": slug,
        "name": name,
        "url": url,
        "selector": selector,
        "mode": mode,
        "keyword": keyword,
        "intervalMinutes": interval,
        "enabled": enabled,
        "createdAt": payload.get("createdAt") or now_iso(),
    }


def load_sources() -> list[dict]:
    data = load_json(SOURCES, [])
    return data if isinstance(data, list) else []


def source_by_slug(slug: str) -> dict:
    for src in load_sources():
        if src.get("slug") == slug:
            return src
    raise SystemExit(f"unknown source: {slug}")


class TextExtractor(HTMLParser):
    SKIP = {"script", "style", "noscript", "template", "svg"}
    VOID = {"area", "base", "br", "col", "embed", "hr", "img", "input", "link",
            "meta", "param", "source", "track", "wbr"}

    def __init__(self, selector: str):
        super().__init__(convert_charrefs=True)
        self.selector = parse_selector(selector)
        self.depth = 0
        self.active_depth = None
        self.active_text: list[str] = []
        self.skip_depth = None
        self.results: list[str] = []

    def handle_starttag(self, tag, attrs):
        tag = tag.lower()
        if tag in self.VOID:
            return
        self.depth += 1
        if self.skip_depth is not None:
            return
        if tag in self.SKIP or (self.selector is None and tag == "head"):
            self.skip_depth = self.depth
            return
        if self.active_depth is None:
            attrd = {k.lower(): (v or "") for k, v in attrs}
            if self.matches(tag, attrd):
                self.active_depth = self.depth
                self.active_text = []

    def handle_startendtag(self, tag, attrs):
        pass

    def handle_data(self, data):
        if self.skip_depth is not None:
            return
        if self.selector is None:
            self.results.append(data)
        elif self.active_depth is not None:
            self.active_text.append(data)

    def handle_endtag(self, tag):
        tag = tag.lower()
        if self.skip_depth is not None and self.depth == self.skip_depth:
            self.skip_depth = None
        elif self.active_depth is not None and self.depth == self.active_depth:
            self.results.append("".join(self.active_text))
            self.active_depth = None
            self.active_text = []
        self.depth = max(0, self.depth - 1)

    def matches(self, tag: str, attrs: dict) -> bool:
        if self.selector is None:
            return False
        want_tag, want_id, want_classes = self.selector
        if want_tag and tag != want_tag:
            return False
        if want_id and attrs.get("id") != want_id:
            return False
        classes = set(attrs.get("class", "").split())
        return all(c in classes for c in want_classes)


def parse_selector(selector: str):
    selector = (selector or "").strip()
    if not selector:
        return None
    if re.search(r"[\s>+~\[\]:]", selector):
        raise ValueError("selector supports tag, .class, #id and compounds only")
    m = re.match(r"^([a-zA-Z0-9-]*)((?:[.#][A-Za-z0-9_-]+)*)$", selector)
    if not m:
        raise ValueError("invalid selector")
    tag = m.group(1).lower() or None
    ident = None
    classes = []
    for part in re.findall(r"[.#][A-Za-z0-9_-]+", m.group(2)):
        if part.startswith("#"):
            ident = part[1:]
        else:
            classes.append(part[1:])
    return (tag, ident, tuple(classes))


class SafeRedirect(urllib.request.HTTPRedirectHandler):
    max_redirections = MAX_REDIRECTS

    def redirect_request(self, req, fp, code, msg, headers, newurl):
        validate_url(newurl)
        return super().redirect_request(req, fp, code, msg, headers, newurl)


def fetch(url: str) -> str:
    validate_url(url)
    opener = urllib.request.build_opener(SafeRedirect)
    req = urllib.request.Request(url, headers={"User-Agent": UA, "Accept": "text/html,*/*"})
    with opener.open(req, timeout=TIMEOUT) as resp:
        ctype = resp.headers.get("Content-Type", "")
        if "text" not in ctype and "html" not in ctype and "xml" not in ctype:
            raise ValueError(f"unsupported content type: {ctype}")
        raw = resp.read(MAX_BYTES + 1)
    if len(raw) > MAX_BYTES:
        raise ValueError("response too large")
    charset = "utf-8"
    m = re.search(r"charset=([\w-]+)", ctype)
    if m:
        charset = m.group(1)
    return raw.decode(charset, errors="replace")


def extract_text(html: str, selector: str) -> str:
    parser = TextExtractor(selector)
    parser.feed(html)
    text = "\n".join(parser.results) if selector else "".join(parser.results)
    return re.sub(r"\s+", " ", text).strip()


def diff_snippet(old: str, new: str) -> str:
    lines = list(unified_diff(
        old[:4000].splitlines(), new[:4000].splitlines(),
        fromfile="before", tofile="after", lineterm="",
    ))
    return "\n".join(lines[:120])


def check_one(src: dict, state: dict, force: bool, out: dict) -> None:
    slug = src["slug"]
    prev = state.get(slug, {})
    last = prev.get("lastCheckedAt")
    if not force and last:
        try:
            age = time.time() - datetime.fromisoformat(last).timestamp()
        except ValueError:
            age = 1e9
        if age < int(src.get("intervalMinutes", 60)) * 60:
            out["skipped"].append(slug)
            return
    try:
        html = fetch(src["url"])
        selector = src.get("selector", "")
        text = extract_text(html, selector)
        digest = hashlib.sha256(text.encode("utf-8")).hexdigest()
        empty_selector = bool(selector) and not text
        keyword = src.get("keyword", "").lower()
        present = bool(keyword) and keyword in text.lower()
        old_text = prev.get("text", "")
        old_hash = prev.get("hash")
        old_present = bool(prev.get("keywordPresent"))
        mode = src.get("mode", "change")
        if mode == "keyword":
            changed = bool(keyword) and old_hash is not None and present != old_present
            reason = "keyword appeared" if present and not old_present else "keyword disappeared"
        else:
            changed = old_hash is not None and digest != old_hash
            reason = "content changed"
        status = "empty" if empty_selector else "ok"
        report = None
        if changed:
            report = write_report(src, old_text, text, reason)
            out["changed"].append({"slug": slug, "name": src["name"], "report": report.name, "reason": reason})
        state[slug] = {
            "lastCheckedAt": now_iso(),
            "hash": digest,
            "text": text[:4000],
            "keywordPresent": present,
            "status": status,
            "error": "选择器没有匹配到内容" if empty_selector else None,
            "changedAt": now_iso() if changed else prev.get("changedAt"),
            "report": report.name if report else prev.get("report"),
        }
        out["checked"].append(slug)
    except (OSError, ValueError, urllib.error.URLError) as exc:
        state[slug] = {**prev, "lastCheckedAt": now_iso(), "status": "error", "error": str(exc)}
        out["errors"].append({"slug": slug, "name": src["name"], "error": str(exc)})


def write_report(src: dict, old: str, new: str, reason: str) -> Path:
    REPORTS.mkdir(parents=True, exist_ok=True)
    stamp = datetime.now().strftime("%Y-%m-%d-%H%M%S")
    path = REPORTS / f"web-{stamp}-{src['slug']}.md"
    body = [
        f"# 网页变化：{src['name']}",
        "",
        f"- URL：{src['url']}",
        f"- 检查时间：{now_iso()}",
        f"- 模式：{src.get('mode', 'change')}",
        f"- 选择器：{src.get('selector') or '（整页）'}",
        f"- 原因：{reason}",
    ]
    if src.get("keyword"):
        body.append(f"- 关键词：{src['keyword']}")
    body += ["", "## 文本差异", "", "```diff", diff_snippet(old, new) or "（无文本差异）", "```", ""]
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w", encoding="utf-8") as fh:
        fh.write("\n".join(body))
    os.chmod(path, 0o600)
    return path


def cmd_list(args) -> int:
    sources = load_sources()
    state = load_json(STATE, {})
    rows = []
    for src in sources:
        st = state.get(src["slug"], {})
        rows.append({**src, "state": st})
    if args.json:
        print(json.dumps(rows, ensure_ascii=False, indent=2))
    else:
        for row in rows:
            st = row["state"]
            print(f"{row['slug']:20} {row['name'][:30]:30} {st.get('status', 'never'):8} {st.get('lastCheckedAt', '')}")
    return 0


def cmd_add(args) -> int:
    payload = json.loads(args.json) if args.json and args.json != "-" else json.load(sys.stdin)
    with state_lock():
        sources = load_sources()
        src = validate_source(payload, sources)
        sources.append(src)
        atomic_write(SOURCES, sources)
    print(json.dumps(src, ensure_ascii=False))
    return 0


def cmd_update(args) -> int:
    payload = json.loads(args.json) if args.json and args.json != "-" else json.load(sys.stdin)
    with state_lock():
        sources = load_sources()
        for i, src in enumerate(sources):
            if src["slug"] == args.slug:
                merged = {**src, **payload}
                sources[i] = validate_source(merged, sources, current_slug=args.slug)
                atomic_write(SOURCES, sources)
                print(json.dumps(sources[i], ensure_ascii=False))
                return 0
    raise SystemExit(f"unknown source: {args.slug}")


def cmd_remove(args) -> int:
    with state_lock():
        sources = load_sources()
        kept = [s for s in sources if s["slug"] != args.slug]
        if len(kept) == len(sources):
            raise SystemExit(f"unknown source: {args.slug}")
        atomic_write(SOURCES, kept)
        state = load_json(STATE, {})
        state.pop(args.slug, None)
        atomic_write(STATE, state)
    print(f"removed {args.slug}")
    return 0


def cmd_check(args) -> int:
    with state_lock():
        sources = [s for s in load_sources() if s.get("enabled", True)]
        if args.slug:
            sources = [s for s in sources if s["slug"] == args.slug]
        state = load_json(STATE, {})
        out = {"checked": [], "changed": [], "errors": [], "skipped": []}
        for src in sources:
            check_one(src, state, args.force, out)
        atomic_write(STATE, state)
        if args.json:
            print(json.dumps(out, ensure_ascii=False, indent=2))
        else:
            print(f"checked={len(out['checked'])} changed={len(out['changed'])} "
                  f"skipped={len(out['skipped'])} errors={len(out['errors'])}")
        return 0 if not out["errors"] else 1


def main() -> int:
    ap = argparse.ArgumentParser()
    sub = ap.add_subparsers(dest="cmd", required=True)
    p = sub.add_parser("list"); p.add_argument("--json", action="store_true"); p.set_defaults(fn=cmd_list)
    p = sub.add_parser("add"); p.add_argument("--json"); p.set_defaults(fn=cmd_add)
    p = sub.add_parser("update"); p.add_argument("--slug", required=True); p.add_argument("--json"); p.set_defaults(fn=cmd_update)
    p = sub.add_parser("remove"); p.add_argument("--slug", required=True); p.set_defaults(fn=cmd_remove)
    p = sub.add_parser("check"); p.add_argument("--slug"); p.add_argument("--force", action="store_true"); p.add_argument("--json", action="store_true"); p.set_defaults(fn=cmd_check)
    args = ap.parse_args()
    try:
        return args.fn(args)
    except (ValueError, OSError, json.JSONDecodeError) as exc:
        print(str(exc), file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main())
