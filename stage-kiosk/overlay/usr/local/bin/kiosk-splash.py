#!/usr/bin/env python3
"""Kiosk splash server.

Chromium's first page is always this server on 127.0.0.1, so a slow boot shows
progress instead of a blank screen. It probes the boot chain -- link, clock,
tailnet, target -- and the page sends itself to KIOSK_URL as soon as the target
answers. When something fails the page stays up and says what, which beats a
black screen on a board without a serial console attached.

Endpoints:
    GET /             splash page
    GET /api/status   JSON snapshot of the probes
    GET /healthz      200 "ok" (used by kiosk-watchdog)
"""

from __future__ import annotations

import json
import os
import re
import socket
import subprocess
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
from datetime import datetime, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

ENV_FILES = ("/etc/kiosk/kiosk.env", "/etc/kiosk/site.env")
SPLASH_HTML = "/usr/local/share/kiosk/splash.html"
SPLASH_LOGO = "/usr/local/share/kiosk/logo.png"
MENU_HTML = "/usr/local/share/kiosk/menu.html"
AUTHKEY = "/etc/tailscale/authkey"

# The oldest plausible build date: below this the clock has not been set yet,
# which breaks TLS and therefore most targets.
CLOCK_FLOOR_YEAR = 2025
# systemd-timesyncd touches this once the clock is trusted.
CLOCK_SYNC_FLAG = "/run/systemd/timesync/synchronized"
# A boot with no reachable NTP server must not leave the screen on the splash
# page forever: after this many seconds the clock is used as-is.
CLOCK_GRACE_S = 90
STARTED_AT = time.monotonic()


def load_env(paths):
    """Parse the KEY=value files shared with the shell scripts."""
    env = {}
    for path in paths:
        try:
            with open(path, encoding="utf-8") as fh:
                for line in fh:
                    line = line.strip()
                    if not line or line.startswith("#") or "=" not in line:
                        continue
                    key, value = line.split("=", 1)
                    env[key.strip()] = value.strip().strip("'\"")
        except FileNotFoundError:
            continue
    return env


ENV = load_env(ENV_FILES)
TARGET_URL = ENV.get("KIOSK_URL", "")
INTERVAL = float(ENV.get("KIOSK_PROBE_INTERVAL", "2"))
TIMEOUT = float(ENV.get("KIOSK_TARGET_TIMEOUT", "10"))
PORT = int(ENV.get("KIOSK_SPLASH_PORT", "8099"))
TAILSCALE_REQUIRED = os.path.isfile(AUTHKEY) and os.path.getsize(AUTHKEY) > 0

STEPS = (
    ("link", "Wi-Fi"),
    ("clock", "System clock"),
    ("tailnet", "Tailscale"),
    ("target", "Target page"),
)


def run(args, timeout=10):
    try:
        result = subprocess.run(
            args, capture_output=True, text=True, timeout=timeout, check=False
        )
    except (OSError, subprocess.SubprocessError):
        return ""
    return result.stdout.strip()


def probe_link():
    """A routable IPv4 address, preferring Wi-Fi over Ethernet."""
    found = {}
    for line in run(["ip", "-4", "-o", "addr", "show"]).splitlines():
        match = re.match(r"\d+:\s+(\S+)\s+inet\s+(\d+\.\d+\.\d+\.\d+)/", line)
        if match:
            found[match.group(1)] = match.group(2)
    for prefix in ("wlan", "eth", "en"):
        for dev, addr in found.items():
            if dev.startswith(prefix):
                return True, f"{dev} · {addr}"
    if found:
        dev, addr = next(iter(found.items()))
        return True, f"{dev} · {addr}"
    return False, "no IPv4 address"


def probe_clock():
    """The clock must be trusted, not merely plausible.

    A Pi has no usable RTC, so the clock is minutes-to-hours stale at boot. If
    the page is opened before NTP corrects it, the jump tears down and rebuilds
    the tailnet path and any WebRTC connection on the page dies mid-stream.
    Wait for the sync (bounded, so an offline network still shows the kiosk).
    """
    now = datetime.now(timezone.utc)
    detail = f"{now:%Y-%m-%d %H:%M} UTC"
    if now.year < CLOCK_FLOOR_YEAR:
        return False, f"{detail} (not set yet)"
    if os.path.exists(CLOCK_SYNC_FLAG):
        return True, detail
    if time.monotonic() - STARTED_AT < CLOCK_GRACE_S:
        return False, f"{detail} (waiting for NTP)"
    return True, f"{detail} (NTP unreachable)"


def probe_tailscale():
    if not TAILSCALE_REQUIRED:
        return True, "no auth key configured"
    raw = run(["tailscale", "status", "--json"], timeout=5)
    if not raw:
        return False, "tailscaled is not responding"
    try:
        status = json.loads(raw)
    except ValueError:
        return False, "unreadable tailscale status"
    state = status.get("BackendState") or "unknown"
    self_node = status.get("Self") or {}
    name = (self_node.get("DNSName") or "").rstrip(".")
    addresses = self_node.get("TailscaleIPs") or []
    if name:
        detail = f"{state.lower()} · {name}"
    elif addresses:
        detail = f"{state.lower()} · {addresses[0]}"
    else:
        detail = state.lower()
    return state == "Running", detail


def probe_target():
    if not TARGET_URL:
        return False, "KIOSK_URL is not set"
    request = urllib.request.Request(
        TARGET_URL, headers={"User-Agent": "rpi-kiosk-splash/1"}
    )
    started = time.monotonic()
    try:
        with urllib.request.urlopen(request, timeout=TIMEOUT) as response:
            response.read(1)
            code = response.status
    except urllib.error.HTTPError as exc:
        return False, f"HTTP {exc.code} from target"
    except urllib.error.URLError as exc:
        return False, f"unreachable: {exc.reason}"
    except OSError as exc:
        return False, f"unreachable: {exc}"
    elapsed = int((time.monotonic() - started) * 1000)
    return code < 400, f"HTTP {code} in {elapsed} ms"


PROBES = {
    "link": probe_link,
    "clock": probe_clock,
    "tailnet": probe_tailscale,
    "target": probe_target,
}

# Query parameters that must not be printed on the splash page, which is what
# anyone standing in front of the kiosk can read.
SENSITIVE_PARAMS = frozenset(
    {
        "usr",
        "user",
        "username",
        "pwd",
        "pass",
        "password",
        "token",
        "key",
        "apikey",
        "secret",
        "auth",
    }
)


def display_target(url):
    """The target URL with credential-looking query values masked."""
    if not url:
        return "not configured"
    try:
        parts = urllib.parse.urlsplit(url)
    except ValueError:
        return url
    if not parts.query:
        return url
    masked = [
        (name, "***" if name.lower() in SENSITIVE_PARAMS else value)
        for name, value in urllib.parse.parse_qsl(parts.query, keep_blank_values=True)
    ]
    # Built by hand: urlencode() would turn the mask into %2A%2A%2A.
    query = "&".join(
        f"{urllib.parse.quote(name, safe='')}={value if value == '***' else urllib.parse.quote(value, safe='')}"
        for name, value in masked
    )
    return urllib.parse.urlunsplit(parts._replace(query=query))

_state_lock = threading.Lock()
_state = {
    "hostname": socket.gethostname(),
    "target": TARGET_URL,
    "ready": False,
    "checked_at": None,
    "steps": [{"id": key, "label": label, "ok": False, "detail": "checking…"} for key, label in STEPS],
}


def probe_all():
    results = {}
    for key, _ in STEPS:
        try:
            results[key] = PROBES[key]()
        except Exception as exc:  # a bad probe must not kill the thread
            results[key] = (False, f"probe error: {exc}")
    steps = [
        {"id": key, "label": label, "ok": results[key][0], "detail": results[key][1]}
        for key, label in STEPS
    ]
    return {
        "hostname": socket.gethostname(),
        "target": TARGET_URL,
        "ready": all(step["ok"] for step in steps),
        "checked_at": datetime.now(timezone.utc).isoformat(timespec="seconds"),
        "steps": steps,
    }


def poll_loop():
    while True:
        try:
            snapshot = probe_all()
            with _state_lock:
                _state.update(snapshot)
        except Exception as exc:  # never let the poller die
            print(f"kiosk-splash: probe pass failed: {exc}", flush=True)
        time.sleep(INTERVAL)


def render_page():
    try:
        with open(SPLASH_HTML, encoding="utf-8") as fh:
            page = fh.read()
    except OSError as exc:
        return f"<h1>kiosk splash</h1><p>missing {SPLASH_HTML}: {exc}</p>"
    return (
        page.replace("__HOSTNAME__", socket.gethostname())
        .replace("__TARGET__", display_target(TARGET_URL))
        .replace("__POLL_MS__", str(int(INTERVAL * 1000)))
    )


# Actions the on-screen menu may trigger. The splash server only listens on
# 127.0.0.1, so only the browser on this machine can reach them. Privileged
# commands go through the narrow sudoers rule in /etc/sudoers.d/kiosk-menu.
MENU_ACTIONS = {
    "resume": ("/usr/local/bin/kiosk-cdp", "navigate", TARGET_URL),
    "reload": ("/usr/local/bin/kiosk-cdp", "reload"),
    "tv-on": ("/usr/local/bin/kiosk-tv", "on"),
    "restart-kiosk": ("/usr/bin/sudo", "-n", "/usr/bin/systemctl", "restart", "kiosk.service"),
    "reboot": ("/usr/bin/sudo", "-n", "/usr/sbin/reboot"),
    "poweroff": ("/usr/bin/sudo", "-n", "/usr/sbin/poweroff"),
}

_logo_cache = None


def logo_bytes():
    """The splash icon, read once. Empty when the image has no logo installed."""
    global _logo_cache
    if _logo_cache is None:
        try:
            with open(SPLASH_LOGO, "rb") as fh:
                _logo_cache = fh.read()
        except OSError:
            _logo_cache = b""
    return _logo_cache


def render_menu():
    try:
        with open(MENU_HTML, encoding="utf-8") as fh:
            page = fh.read()
    except OSError as exc:
        return f"<h1>kiosk menu</h1><p>missing {MENU_HTML}: {exc}</p>"
    return (
        page.replace("__HOSTNAME__", socket.gethostname())
        .replace("__TARGET__", display_target(TARGET_URL))
    )


class Handler(BaseHTTPRequestHandler):
    server_version = "kiosk-splash"
    protocol_version = "HTTP/1.1"

    def _send(self, code, body, content_type):
        payload = body if isinstance(body, bytes) else body.encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(payload)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(payload)

    def do_GET(self):  # noqa: N802 - BaseHTTPRequestHandler API
        path = self.path.split("?", 1)[0]
        if path == "/":
            self._send(200, render_page(), "text/html; charset=utf-8")
        elif path == "/api/status":
            with _state_lock:
                snapshot = dict(_state)
            self._send(200, json.dumps(snapshot), "application/json")
        elif path == "/menu":
            self._send(200, render_menu(), "text/html; charset=utf-8")
        elif path == "/logo.png":
            icon = logo_bytes()
            if icon:
                self._send(200, icon, "image/png")
            else:
                self._send(404, "no logo installed", "text/plain; charset=utf-8")
        elif path == "/healthz":
            self._send(200, "ok", "text/plain; charset=utf-8")
        else:
            self._send(404, "not found", "text/plain; charset=utf-8")

    def do_POST(self):  # noqa: N802 - BaseHTTPRequestHandler API
        path = self.path.split("?", 1)[0]
        if not path.startswith("/api/menu/"):
            self._send(404, "not found", "text/plain; charset=utf-8")
            return
        action = path.rsplit("/", 1)[-1]
        if action not in MENU_ACTIONS:
            self._send(
                400,
                json.dumps({"ok": False, "detail": f"unknown action {action!r}"}),
                "application/json",
            )
            return
        try:
            result = subprocess.run(
                MENU_ACTIONS[action], capture_output=True, text=True, timeout=20
            )
            ok = result.returncode == 0
            detail = (result.stderr or result.stdout).strip()[:400] or f"exit {result.returncode}"
        except (OSError, subprocess.SubprocessError) as exc:
            ok, detail = False, str(exc)
        print(f"kiosk-splash: menu action {action}: {'ok' if ok else 'failed'} {detail}", flush=True)
        self._send(
            200 if ok else 500,
            json.dumps({"ok": ok, "action": action, "detail": detail}),
            "application/json",
        )

    do_HEAD = do_GET

    def log_message(self, fmt, *args):
        """Silence per-request logging; journald is noisy enough at 30 req/min."""


def main():
    threading.Thread(target=poll_loop, name="probe", daemon=True).start()
    server = ThreadingHTTPServer(("127.0.0.1", PORT), Handler)
    server.daemon_threads = True
    print(
        f"kiosk-splash: listening on 127.0.0.1:{PORT}, target {TARGET_URL or '(unset)'}",
        flush=True,
    )
    server.serve_forever()


if __name__ == "__main__":
    main()
