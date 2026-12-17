#!/usr/bin/env python3
"""Tests for the WebDAV config sync plugin scripts (sync.sh and sync.ps1).

Runs both scripts against a local fake WebDAV server implemented with the Python
standard library. Every scenario is executed against each interpreter found on
the machine: bash/sh for sync.sh, and Windows PowerShell 5.1 and/or pwsh for
sync.ps1.
"""

from __future__ import annotations

import base64
import os
import shutil
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from email.utils import formatdate
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SH_SCRIPT = ROOT / "webdav" / "scripts" / "sync.sh"
PS_SCRIPT = ROOT / "webdav" / "scripts" / "sync.ps1"

ACCOUNT = "user@example.com"
PASSWORD = 's3cr"et\\pw'

MOUNT = "/dav"
REMOTE = "winc/config.json"
REMOTE_KEY = "/winc/config.json"

SAMPLE_V1 = (
    b"{\n"
    b"  // Winc user config with comments that must survive sync\n"
    b'  "theme": "dark",\n'
    b'  "keyboard": {\n'
    b'    "shortcuts": [\n'
    b'      { "key": "ctrl+alt+n", "command": "workbench.action.run" },\n'
    b'      { "key": "ctrl+shift+p", "command": "workbench.action.showCommands" }\n'
    b"    ]\n"
    b"  },\n"
    b'  "ai": { "apiKey": "sk-test-secret-0123456789", "baseUrl": "https://api.example.com" }\n'
    b"}\n"
)

SAMPLE_V2 = (
    b"{\n"
    b"  // Winc user config, edited on this machine\n"
    b'  "theme": "light",\n'
    b'  "keyboard": {\n'
    b'    "shortcuts": [\n'
    b'      { "key": "ctrl+alt+n", "command": "workbench.action.run" },\n'
    b'      { "key": "ctrl+k ctrl+t", "command": "workbench.action.toggleTheme" }\n'
    b"    ]\n"
    b"  },\n"
    b'  "ai": { "apiKey": "sk-test-secret-0123456789", "baseUrl": "https://api.example.com" }\n'
    b"}\n"
)

SAMPLE_V3 = (
    b"{\r\n"
    b"  // Winc user config, local unsaved-by-upload edit\r\n"
    b'  "theme": "solarized",\r\n'
    b'  "keyboard": {\r\n'
    b'    "shortcuts": [\r\n'
    b'      { "key": "ctrl+alt+n", "command": "workbench.action.run" }\r\n'
    b"    ]\r\n"
    b"  },\r\n"
    b'  "ai": { "apiKey": "sk-test-secret-0123456789", "baseUrl": "https://api.example.com" }\r\n'
    b"}\r\n"
)

HTML_ERROR = b"<!DOCTYPE html><html><head><title>Login</title></head><body><h1>Please sign in</h1></body></html>"


class DavState:
    def __init__(self, mount: str, user: str, password: str) -> None:
        self.mount = mount
        self.user = user
        self.password = password
        self.lock = threading.Lock()
        self.reset()

    def reset(self) -> None:
        with self.lock:
            self.files: dict[str, bytes] = {}
            self.mtimes: dict[str, float] = {}
            self.dirs: set[str] = {"/"}
            self.requests: list[dict[str, object]] = []
            self.html_on_get = False


def _make_handler() -> type[BaseHTTPRequestHandler]:
    class DavHandler(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, fmt: str, *args: object) -> None:
            pass

        @property
        def state(self) -> DavState:
            return self.server.state  # type: ignore[attr-defined]

        def _read_body(self) -> bytes:
            length = self.headers.get("Content-Length")
            if not length:
                return b""
            try:
                count = int(length)
            except ValueError:
                return b""
            return self.rfile.read(count) if count > 0 else b""

        def _record(self, status: int) -> None:
            with self.state.lock:
                self.state.requests.append(
                    {"method": self.command, "path": self.path, "status": status}
                )

        def _send(self, status: int, body: bytes = b"", headers: dict[str, str] | None = None) -> None:
            self.send_response(status)
            if headers:
                for key, value in headers.items():
                    self.send_header(key, value)
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            if self.command != "HEAD" and body:
                self.wfile.write(body)
            self._record(status)

        def _authorized(self) -> bool:
            header = self.headers.get("Authorization", "")
            if not header.startswith("Basic "):
                return False
            try:
                decoded = base64.b64decode(header[6:].strip()).decode("utf-8")
            except Exception:
                return False
            return decoded == f"{self.state.user}:{self.state.password}"

        def _unauthorized(self) -> None:
            self._send(
                401,
                b"Unauthorized",
                {"WWW-Authenticate": 'Basic realm="winc-test"', "Content-Type": "text/plain"},
            )

        def _relative(self) -> str | None:
            raw = self.path.split("?", 1)[0]
            mount = self.state.mount
            if raw == mount:
                rel = "/"
            elif raw.startswith(mount + "/"):
                rel = raw[len(mount):]
            else:
                return None
            if ".." in rel.split("/"):
                return None
            return rel

        def _handle_read(self) -> None:
            if not self._authorized():
                self._unauthorized()
                return
            rel = self._relative()
            if rel is None:
                self._send(404, b"Not Found")
                return
            with self.state.lock:
                html = self.state.html_on_get
                data = self.state.files.get(rel)
                mtime = self.state.mtimes.get(rel, time.time())
            if html:
                self._send(200, HTML_ERROR, {"Content-Type": "text/html; charset=utf-8"})
                return
            if data is None:
                parent = rel.rsplit("/", 1)[0] or "/"
                if parent not in self.state.dirs:
                    self._send(409, b"Conflict")
                else:
                    self._send(404, b"Not Found")
                return
            self._send(
                200,
                data,
                {
                    "Content-Type": "application/json",
                    "Last-Modified": formatdate(mtime, usegmt=True),
                },
            )

        def do_GET(self) -> None:
            self._handle_read()

        def do_HEAD(self) -> None:
            self._handle_read()

        def do_PUT(self) -> None:
            body = self._read_body()
            if not self._authorized():
                self._unauthorized()
                return
            rel = self._relative()
            if rel is None:
                self._send(404, b"Not Found")
                return
            with self.state.lock:
                is_dir = rel in self.state.dirs
                parent = rel.rsplit("/", 1)[0] or "/"
                parent_ok = parent in self.state.dirs
                existed = rel in self.state.files
                if not is_dir and parent_ok:
                    self.state.files[rel] = body
                    self.state.mtimes[rel] = time.time()
            if is_dir:
                self._send(405, b"Method Not Allowed")
                return
            if not parent_ok:
                self._send(409, b"Conflict")
                return
            self._send(204 if existed else 201)

        def do_MKCOL(self) -> None:
            self._read_body()
            if not self._authorized():
                self._unauthorized()
                return
            rel = self._relative()
            if rel is None:
                self._send(404, b"Not Found")
                return
            with self.state.lock:
                if rel in self.state.dirs or rel in self.state.files:
                    status = 405
                else:
                    parent = rel.rsplit("/", 1)[0] or "/"
                    if parent not in self.state.dirs:
                        status = 409
                    else:
                        self.state.dirs.add(rel)
                        status = 201
            if status == 405:
                self._send(405, b"Method Not Allowed", {"Allow": "MKCOL"})
            elif status == 409:
                self._send(409, b"Conflict")
            else:
                self._send(201)

    return DavHandler


class TestDavServer(ThreadingHTTPServer):
    daemon_threads = True

    def __init__(self, address: tuple[str, int], state: DavState) -> None:
        self.state = state
        super().__init__(address, _make_handler())

    def handle_error(self, request: object, client_address: object) -> None:
        exc = sys.exc_info()[1]
        if isinstance(exc, (ConnectionResetError, ConnectionAbortedError, BrokenPipeError)):
            return
        super().handle_error(request, client_address)


class Impl:
    def __init__(self, name: str, kind: str, exe: str, ps_prefix: list[str] | None = None) -> None:
        self.name = name
        self.kind = kind
        self.exe = exe
        self.ps_prefix = ps_prefix or []

    def command(self, action: str) -> list[str]:
        if self.kind == "sh":
            return [self.exe, SH_SCRIPT.as_posix(), action]
        return [self.exe] + self.ps_prefix + [str(PS_SCRIPT), action]

    def env_for(self, local: Path, port: int) -> dict[str, str]:
        env = os.environ.copy()
        config_path = local.as_posix() if self.kind == "sh" else str(local)
        env.update(
            {
                "PLUGIN_WEBDAV_URL": f"http://127.0.0.1:{port}{MOUNT}/",
                "PLUGIN_WEBDAV_ACCOUNT": ACCOUNT,
                "PLUGIN_WEBDAV_PASSWORD": PASSWORD,
                "PLUGIN_WEBDAV_REMOTE": REMOTE,
                "PLUGIN_WINC_CONFIG": config_path,
            }
        )
        return env


def _probe(exe: str, args: list[str]) -> bool:
    try:
        result = subprocess.run(
            [exe] + args,
            capture_output=True,
            text=True,
            timeout=20,
        )
        return result.returncode == 0
    except Exception:
        return False


def discover_implementations() -> tuple[list[Impl], list[str]]:
    impls: list[Impl] = []
    skipped: list[str] = []

    bash_override = os.environ.get("WINC_TEST_BASH")
    bash_candidates: list[str] = []
    if bash_override:
        bash_candidates.append(bash_override)
    for name in ("bash", "bash.exe", "sh", "sh.exe"):
        found = shutil.which(name)
        if found and found not in bash_candidates:
            bash_candidates.append(found)
    for path in (
        r"C:\Program Files\Git\bin\bash.exe",
        r"C:\Program Files\Git\usr\bin\bash.exe",
        r"C:\Program Files (x86)\Git\bin\bash.exe",
        "/bin/bash",
        "/usr/bin/bash",
    ):
        if Path(path).exists() and path not in bash_candidates:
            bash_candidates.append(path)

    for exe in bash_candidates:
        if _probe(exe, ["-c", "command -v curl >/dev/null 2>&1 && (command -v sha256sum >/dev/null 2>&1 || command -v shasum >/dev/null 2>&1)"]):
            label = "sh (bash)" if "bash" in Path(exe).name.lower() else "sh"
            impls.append(Impl(label, "sh", exe))
            break
    else:
        skipped.append("sh: no bash/sh with curl and sha256sum or shasum found")

    def add_ps(name: str, exe: str | None, is_windows: bool, label_hint: str) -> None:
        if not exe:
            skipped.append(name + ": not found")
            return
        prefix = ["-NoProfile", "-NonInteractive"]
        if is_windows:
            prefix += ["-ExecutionPolicy", "Bypass"]
        prefix += ["-File"]
        if _probe(exe, ["-NoProfile", "-NonInteractive", "-Command", "exit 0"]):
            impls.append(Impl(name, "ps", exe, prefix))
        else:
            skipped.append(name + ": failed to start (" + label_hint + ")")

    if os.name == "nt":
        ps_exe = shutil.which("powershell.exe") or shutil.which("powershell")
        if not ps_exe:
            root = os.environ.get("SystemRoot", r"C:\Windows")
            candidate = os.path.join(root, "System32", "WindowsPowerShell", "v1.0", "powershell.exe")
            if Path(candidate).exists():
                ps_exe = candidate
        add_ps("Windows PowerShell 5.1", ps_exe, True, "powershell.exe")

        pwsh_exe = shutil.which("pwsh.exe") or shutil.which("pwsh")
        if not pwsh_exe:
            local_app = os.environ.get("LOCALAPPDATA", "")
            if local_app:
                candidate = os.path.join(local_app, r"Microsoft\WindowsApps\pwsh.exe")
                if Path(candidate).exists():
                    pwsh_exe = candidate
        add_ps("PowerShell 7 (pwsh)", pwsh_exe, True, "pwsh")
    else:
        # Winc runs the sh script on macOS and Linux; the PowerShell script targets Windows.
        skipped.append("PowerShell (pwsh): Windows-only script, skipped on this host")

    return impls, skipped


class Result:
    def __init__(self, completed: subprocess.CompletedProcess[str]) -> None:
        self.returncode = completed.returncode
        self.stdout = completed.stdout or ""
        self.stderr = completed.stderr or ""
        self.output = self.stdout + "\n" + self.stderr


class WebDavSyncTests(unittest.TestCase):
    server: TestDavServer
    thread: threading.Thread
    tmpdir: tempfile.TemporaryDirectory[str]
    impls: list[Impl]

    @classmethod
    def setUpClass(cls) -> None:
        cls.impls, skipped = discover_implementations()
        print(
            "[test] interpreters: " + ", ".join(i.name for i in cls.impls),
            file=sys.stderr,
        )
        for item in skipped:
            print("[test] skipped: " + item, file=sys.stderr)
        if not cls.impls:
            raise unittest.SkipTest("No sh/bash or PowerShell interpreter available")

    def setUp(self) -> None:
        self.state = DavState(MOUNT, ACCOUNT, PASSWORD)
        self.server = TestDavServer(("127.0.0.1", 0), self.state)
        self.thread = threading.Thread(target=self.server.serve_forever, daemon=True)
        self.thread.start()
        self.tmpdir = tempfile.TemporaryDirectory()
        self.dir = Path(self.tmpdir.name)
        self.local = self.dir / "config.json"
        self.local.write_bytes(SAMPLE_V1)

    def tearDown(self) -> None:
        self.server.shutdown()
        self.server.server_close()
        self.thread.join(timeout=5)
        self.tmpdir.cleanup()

    def reset(self) -> None:
        self.state.reset()
        self.local.write_bytes(SAMPLE_V1)
        backup = Path(str(self.local) + ".bak")
        if backup.exists():
            backup.unlink()

    def run_sync(
        self,
        impl: Impl,
        action: str,
        overrides: dict[str, str] | None = None,
    ) -> Result:
        env = impl.env_for(self.local, self.server.server_port)
        if overrides:
            for key, value in overrides.items():
                env[key] = value
        completed = subprocess.run(
            impl.command(action),
            cwd=str(self.dir),
            env=env,
            capture_output=True,
            text=True,
            encoding="utf-8",
            errors="replace",
            timeout=90,
        )
        return Result(completed)

    def assert_ok(self, result: Result, impl: Impl) -> None:
        self.assertEqual(
            result.returncode,
            0,
            msg=f"[{impl.name}] expected success, got {result.returncode}\n"
            f"stdout:\n{result.stdout}\nstderr:\n{result.stderr}",
        )

    def assert_fail(self, result: Result, impl: Impl) -> None:
        self.assertNotEqual(
            result.returncode,
            0,
            msg=f"[{impl.name}] expected failure, got 0\n"
            f"stdout:\n{result.stdout}\nstderr:\n{result.stderr}",
        )

    def requests(self) -> list[dict[str, object]]:
        with self.state.lock:
            return [dict(item) for item in self.state.requests]

    def methods(self) -> list[str]:
        return [str(item["method"]) for item in self.requests()]

    def test_status_remote_missing(self) -> None:
        for impl in self.impls:
            with self.subTest(impl=impl.name):
                self.reset()
                result = self.run_sync(impl, "status")
                self.assert_ok(result, impl)
                self.assertIn("not uploaded yet", result.output)
                self.assertIn("Local path:", result.output)
                self.assertIn("Local size:", result.output)
                self.assertEqual(self.methods(), ["GET"])

    def test_upload_creates_parent_and_preserves_bytes(self) -> None:
        for impl in self.impls:
            with self.subTest(impl=impl.name):
                self.reset()
                result = self.run_sync(impl, "upload")
                self.assert_ok(result, impl)
                self.assertIn("Uploaded:", result.output)
                self.assertEqual(self.state.files.get(REMOTE_KEY), SAMPLE_V1)
                self.assertIn("/winc", self.state.dirs)
                reqs = self.requests()
                self.assertIn(
                    {"method": "MKCOL", "path": MOUNT + "/winc", "status": 201},
                    reqs,
                )
                main_puts = [
                    r for r in reqs if r["method"] == "PUT" and r["path"] == MOUNT + REMOTE_KEY
                ]
                self.assertEqual(len(main_puts), 1)
                self.assertIn(main_puts[0]["status"], (201, 204))
                methods = [str(r["method"]) for r in reqs]
                self.assertLess(methods.index("MKCOL"), methods.index("PUT"))
                self.assertEqual(methods[-1], "GET")

    def test_upload_nested_folders(self) -> None:
        for impl in self.impls:
            with self.subTest(impl=impl.name):
                self.reset()
                result = self.run_sync(impl, "upload", {"PLUGIN_WEBDAV_REMOTE": "a/b/config.json"})
                self.assert_ok(result, impl)
                self.assertEqual(self.state.files.get("/a/b/config.json"), SAMPLE_V1)
                mkcols = [r for r in self.requests() if r["method"] == "MKCOL"]
                self.assertEqual(
                    [str(r["path"]) for r in mkcols],
                    [MOUNT + "/a", MOUNT + "/a/b"],
                )

    def test_status_in_sync(self) -> None:
        for impl in self.impls:
            with self.subTest(impl=impl.name):
                self.reset()
                self.assert_ok(self.run_sync(impl, "upload"), impl)
                result = self.run_sync(impl, "status")
                self.assert_ok(result, impl)
                self.assertIn("In sync", result.output)
                self.assertNotIn("Different", result.output)
                self.assertIn(f"Remote size: {len(SAMPLE_V1)} bytes", result.output)
                self.assertIn("Remote sha256:", result.output)
                self.assertIn("Remote Last-Modified:", result.output)
                self.assertNotIn("Remote Last-Modified: unknown", result.output)

    def test_status_different_after_local_edit(self) -> None:
        for impl in self.impls:
            with self.subTest(impl=impl.name):
                self.reset()
                self.assert_ok(self.run_sync(impl, "upload"), impl)
                self.local.write_bytes(SAMPLE_V2)
                result = self.run_sync(impl, "status")
                self.assert_ok(result, impl)
                self.assertIn("Different", result.output)
                self.assertNotIn("In sync", result.output)

    def test_upload_update_backup_and_up_to_date(self) -> None:
        for impl in self.impls:
            with self.subTest(impl=impl.name):
                self.reset()
                self.assert_ok(self.run_sync(impl, "upload"), impl)
                self.local.write_bytes(SAMPLE_V2)
                second = self.run_sync(impl, "upload")
                self.assert_ok(second, impl)
                self.assertIn("Remote backup:", second.output)
                self.assertEqual(self.state.files.get(REMOTE_KEY), SAMPLE_V2)
                self.assertEqual(self.state.files.get(REMOTE_KEY + ".bak"), SAMPLE_V1)
                put_count = sum(1 for m in self.methods() if m == "PUT")
                self.assertGreaterEqual(put_count, 3)

                third = self.run_sync(impl, "upload")
                self.assert_ok(third, impl)
                self.assertIn("Already up to date", third.output)
                self.assertEqual(sum(1 for m in self.methods() if m == "PUT"), put_count)
                self.assertEqual(self.local.read_bytes(), SAMPLE_V2)

    def test_download_restores_and_backs_up_local(self) -> None:
        for impl in self.impls:
            with self.subTest(impl=impl.name):
                self.reset()
                self.assert_ok(self.run_sync(impl, "upload"), impl)
                self.local.write_bytes(SAMPLE_V2)
                self.assert_ok(self.run_sync(impl, "upload"), impl)
                self.local.write_bytes(SAMPLE_V3)

                result = self.run_sync(impl, "download")
                self.assert_ok(result, impl)
                self.assertIn("Downloaded:", result.output)
                self.assertIn("Local backup:", result.output)
                self.assertIn(
                    "Restart Winc or reload the window before editing settings so the old config is not written back.",
                    result.output,
                )
                self.assertEqual(self.local.read_bytes(), SAMPLE_V2)
                backup = Path(str(self.local) + ".bak")
                self.assertTrue(backup.exists())
                self.assertEqual(backup.read_bytes(), SAMPLE_V3)
                self.assertEqual(self.state.files.get(REMOTE_KEY), SAMPLE_V2)

    def test_download_remote_missing(self) -> None:
        for impl in self.impls:
            with self.subTest(impl=impl.name):
                self.reset()
                result = self.run_sync(impl, "download")
                self.assert_fail(result, impl)
                self.assertIn("Run Upload Config first", result.output)
                self.assertEqual(self.local.read_bytes(), SAMPLE_V1)
                self.assertFalse(Path(str(self.local) + ".bak").exists())
                self.assertEqual(self.methods(), ["GET"])

    def test_download_rejects_html_error_page(self) -> None:
        for impl in self.impls:
            with self.subTest(impl=impl.name):
                self.reset()
                self.state.files[REMOTE_KEY] = HTML_ERROR
                self.state.mtimes[REMOTE_KEY] = time.time()
                result = self.run_sync(impl, "download")
                self.assert_fail(result, impl)
                self.assertIn("not a valid Winc config", result.output)
                self.assertEqual(self.local.read_bytes(), SAMPLE_V1)
                self.assertFalse(Path(str(self.local) + ".bak").exists())

    def test_download_rejects_invalid_payloads(self) -> None:
        bad_payloads = [
            b"",
            b"plain text without braces",
            b'{"unclosed": true',
            b"   \n  <!doctype html><html></html>",
        ]
        for impl in self.impls:
            with self.subTest(impl=impl.name):
                for payload in bad_payloads:
                    self.reset()
                    self.state.files[REMOTE_KEY] = payload
                    self.state.mtimes[REMOTE_KEY] = time.time()
                    result = self.run_sync(impl, "download")
                    self.assert_fail(result, impl)
                    self.assertIn("not a valid Winc config", result.output)
                    self.assertEqual(self.local.read_bytes(), SAMPLE_V1)

    def test_wrong_password(self) -> None:
        for impl in self.impls:
            with self.subTest(impl=impl.name):
                self.reset()
                bad = {"PLUGIN_WEBDAV_PASSWORD": "wrong-password"}
                result = self.run_sync(impl, "upload", bad)
                self.assert_fail(result, impl)
                self.assertIn("Authentication failed", result.output)
                self.assertNotIn("wrong-password", result.output)
                self.assertEqual(self.state.files, {})
                self.assertEqual(self.state.dirs, {"/"})
                self.assertEqual(self.local.read_bytes(), SAMPLE_V1)

                self.state.files[REMOTE_KEY] = SAMPLE_V2
                self.state.mtimes[REMOTE_KEY] = time.time()
                result = self.run_sync(impl, "download", bad)
                self.assert_fail(result, impl)
                self.assertIn("Authentication failed", result.output)
                self.assertNotIn("wrong-password", result.output)
                self.assertEqual(self.local.read_bytes(), SAMPLE_V1)
                self.assertFalse(Path(str(self.local) + ".bak").exists())

                result = self.run_sync(impl, "status", bad)
                self.assert_fail(result, impl)
                self.assertIn("Authentication failed", result.output)
                self.assertNotIn("wrong-password", result.output)

    def test_remote_path_validation(self) -> None:
        bad_remotes = [
            "winc/../evil.json",
            "../config.json",
            "..",
            "a/./b.json",
            "winc/..",
            "winc/con fig.json",
            "winc/con?fig.json",
            "",
        ]
        for impl in self.impls:
            with self.subTest(impl=impl.name):
                for remote in bad_remotes:
                    self.reset()
                    result = self.run_sync(
                        impl, "upload", {"PLUGIN_WEBDAV_REMOTE": remote}
                    )
                    self.assert_fail(result, impl)
                    self.assertTrue(
                        "Remote config path" in result.output or "remote" in result.output.lower(),
                        msg=result.output,
                    )
                    self.assertEqual(self.requests(), [], msg=f"remote={remote!r}")
                    self.assertEqual(self.state.files, {})

    def test_remote_path_normalized(self) -> None:
        cases = [
            ("winc\\config.json", "/winc/config.json"),
            ("winc//config.json", "/winc/config.json"),
            ("/winc/config.json", "/winc/config.json"),
        ]
        for impl in self.impls:
            with self.subTest(impl=impl.name):
                for raw, expected in cases:
                    self.reset()
                    result = self.run_sync(
                        impl, "upload", {"PLUGIN_WEBDAV_REMOTE": raw}
                    )
                    self.assert_ok(result, impl)
                    self.assertEqual(self.state.files.get(expected), SAMPLE_V1)
                    main_paths = [
                        str(r["path"])
                        for r in self.requests()
                        if r["method"] == "PUT"
                    ]
                    self.assertIn(MOUNT + expected, main_paths)

    def test_non_loopback_http_rejected(self) -> None:
        bad_urls = [
            "http://example.com/dav/",
            "http://192.168.1.10:8080/dav/",
            "http://127.0.0.1.evil.com/dav/",
            "ftp://127.0.0.1/dav/",
            "dav.jianguoyun.com/dav/",
        ]
        for impl in self.impls:
            with self.subTest(impl=impl.name):
                for url in bad_urls:
                    self.reset()
                    result = self.run_sync(impl, "upload", {"PLUGIN_WEBDAV_URL": url})
                    self.assert_fail(result, impl)
                    self.assertEqual(self.requests(), [], msg=f"url={url!r}")
                    self.assertTrue(
                        "https" in result.output.lower() or "url" in result.output.lower(),
                        msg=result.output,
                    )

    def test_missing_settings(self) -> None:
        cases = [
            ({"PLUGIN_WEBDAV_ACCOUNT": ""}, "account"),
            ({"PLUGIN_WEBDAV_PASSWORD": ""}, "password"),
            ({"PLUGIN_WEBDAV_URL": ""}, "url"),
        ]
        for impl in self.impls:
            with self.subTest(impl=impl.name):
                for overrides, token in cases:
                    self.reset()
                    result = self.run_sync(impl, "upload", overrides)
                    self.assert_fail(result, impl)
                    self.assertIn(token, result.output.lower(), msg=result.output)
                    self.assertEqual(self.requests(), [])
                    self.assertNotIn(PASSWORD, result.output)

    def test_local_missing(self) -> None:
        for impl in self.impls:
            with self.subTest(impl=impl.name):
                self.reset()
                self.local.unlink()
                result = self.run_sync(impl, "upload")
                self.assert_fail(result, impl)
                self.assertIn("not found", result.output.lower())
                self.assertEqual(self.requests(), [])
                self.assertEqual(self.state.files, {})

    def test_status_reports_missing_local(self) -> None:
        for impl in self.impls:
            with self.subTest(impl=impl.name):
                self.reset()
                self.assert_ok(self.run_sync(impl, "upload"), impl)
                self.local.unlink()
                result = self.run_sync(impl, "status")
                self.assert_ok(result, impl)
                self.assertIn("Local: not found", result.output)
                self.assertIn("Different", result.output)

    def test_invalid_local_config_rejected(self) -> None:
        bad_local = [
            b"",
            b"plain text",
            b"<html><body>not json</body></html>",
            b"{ incomplete",
        ]
        for impl in self.impls:
            with self.subTest(impl=impl.name):
                for payload in bad_local:
                    self.reset()
                    self.local.write_bytes(payload)
                    result = self.run_sync(impl, "upload")
                    self.assert_fail(result, impl)
                    self.assertIn("not a valid Winc config", result.output)
                    self.assertEqual(self.requests(), [])
                    self.assertEqual(self.state.files, {})

    def test_oversized_local_config_rejected(self) -> None:
        big = b"{" + (b" " * (8 * 1024 * 1024)) + b"}"
        for impl in self.impls:
            with self.subTest(impl=impl.name):
                self.reset()
                self.local.write_bytes(big)
                result = self.run_sync(impl, "upload")
                self.assert_fail(result, impl)
                self.assertIn("8 MiB", result.output)
                self.assertEqual(self.requests(), [])

    def test_mkcol_405_is_tolerated(self) -> None:
        for impl in self.impls:
            with self.subTest(impl=impl.name):
                self.reset()
                self.state.dirs.add("/winc")
                result = self.run_sync(impl, "upload")
                self.assert_ok(result, impl)
                self.assertEqual(self.state.files.get(REMOTE_KEY), SAMPLE_V1)
                self.assertIn(
                    {"method": "MKCOL", "path": MOUNT + "/winc", "status": 405},
                    self.requests(),
                )

    def test_bom_and_comment_start_accepted(self) -> None:
        payload = b"\xef\xbb\xbf  // leading comment\n{\n  \"theme\": \"dark\"\n}\n"
        for impl in self.impls:
            with self.subTest(impl=impl.name):
                self.reset()
                self.local.write_bytes(payload)
                result = self.run_sync(impl, "upload")
                self.assert_ok(result, impl)
                self.assertEqual(self.state.files.get(REMOTE_KEY), payload)


if __name__ == "__main__":
    unittest.main(verbosity=2)
