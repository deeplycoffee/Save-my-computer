"""个人电脑维护中心 HTTP 服务安全与生命周期测试（不执行任何真实维护动作）。"""
from __future__ import annotations

import http.client
import json
import os
from pathlib import Path
import socket
import subprocess
import sys
import tempfile
import time
import unittest

ROOT = Path(__file__).resolve().parent.parent
APP = ROOT / "server" / "app.py"


def free_port() -> int:
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


class MaintenanceServerTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.tmp = tempfile.TemporaryDirectory(prefix="pcm-server-test-")
        cls.data_dir = Path(cls.tmp.name)
        # 提供一份只读快照 fixture，使 bootstrap 测试快速且不触发全盘扫描
        real_latest = Path(os.environ["LOCALAPPDATA"]) / "PCCheckLocal" / "latest.json"
        if real_latest.exists():
            (cls.data_dir / "latest.json").write_bytes(real_latest.read_bytes())
        cls.port = free_port()
        creationflags = getattr(subprocess, "CREATE_NO_WINDOW", 0x08000000)
        cls.proc = subprocess.Popen(
            [sys.executable, str(APP), "--no-open", "--port", str(cls.port), "--data-dir", str(cls.data_dir)],
            cwd=str(ROOT),
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            creationflags=creationflags,
        )
        cls.token = None
        deadline = time.time() + 20
        sess_file = cls.data_dir / "server-session.json"
        while time.time() < deadline:
            if sess_file.exists():
                try:
                    sess = json.loads(sess_file.read_text(encoding="utf-8"))
                    if sess.get("port") == cls.port and sess.get("token"):
                        cls.token = sess["token"]
                        break
                except (json.JSONDecodeError, OSError):
                    pass
            time.sleep(0.15)
        assert cls.token, "服务器未在限定时间内写入会话文件"

    @classmethod
    def tearDownClass(cls):
        if cls.proc.poll() is None:
            cls.proc.terminate()
            try:
                cls.proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                cls.proc.kill()
        if cls.proc.stdout:
            cls.proc.stdout.close()
        if cls.proc.stderr:
            cls.proc.stderr.close()
        cls.tmp.cleanup()

    def req(self, method: str, path: str, body=None, headers=None):
        h = {"Host": f"127.0.0.1:{self.port}"}
        if headers:
            h.update(headers)
        payload = None
        if body is not None:
            payload = json.dumps(body, ensure_ascii=False).encode("utf-8")
            h["Content-Type"] = "application/json"
        conn = http.client.HTTPConnection("127.0.0.1", self.port, timeout=60)
        try:
            conn.request(method, path, body=payload, headers=h)
            resp = conn.getresponse()
            raw = resp.read()
            data = None
            if raw:
                try:
                    data = json.loads(raw.decode("utf-8"))
                except json.JSONDecodeError:
                    data = raw
            return resp.status, data
        finally:
            conn.close()

    def auth_headers(self, **extra):
        h = {"X-MC-Token": self.token}
        h.update(extra)
        return h

    def test_01_ping_open_but_bootstrap_requires_token(self):
        code, body = self.req("GET", "/api/ping")
        self.assertEqual(code, 200)
        self.assertEqual(body["service"], "save-my-computer")

        code, _ = self.req("GET", "/api/bootstrap")
        self.assertEqual(code, 401)
        code, _ = self.req("GET", "/api/bootstrap?token=" + self.token)
        self.assertEqual(code, 401, "仅查询参数带 token 不能绕过 X-MC-Token 头校验")

    def test_02_host_origin_and_token_enforced(self):
        code, _ = self.req("GET", "/api/bootstrap", headers=self.auth_headers(Host="evil.example.com"))
        self.assertEqual(code, 403)

        code, _ = self.req("POST", "/api/heartbeat", body={}, headers=self.auth_headers(Origin="https://evil.example.com"))
        self.assertEqual(code, 403)

        code, _ = self.req("GET", "/api/bootstrap", headers={"X-MC-Token": "wrong-token"})
        self.assertEqual(code, 401)

        code, data = self.req("POST", "/api/heartbeat", body={}, headers=self.auth_headers(Origin=f"http://127.0.0.1:{self.port}"))
        self.assertEqual(code, 200, body_text(data))
        self.assertTrue(data["ok"])

    def test_03_static_file_allowlist_blocks_source_access(self):
        for path in ("/server/app.py", "/../Check.ps1", "/config/settings.default.json", "/nonexistent.css"):
            code, _ = self.req("GET", path, headers=self.auth_headers())
            self.assertEqual(code, 404, path)
        code, data = self.req("GET", "/app.js", headers=self.auth_headers())
        self.assertEqual(code, 200)
        self.assertIsInstance(data, (bytes, str))
        code, html = self.req("GET", "/index.html")
        self.assertEqual(code, 200)
        self.assertIn(b"app.js", html if isinstance(html, bytes) else html.encode("utf-8"))

    def test_04_action_apis_reject_bad_ids_and_confirmations(self):
        for bad_id in ("../../evil", "abcd", "x" * 64):
            code, _ = self.req("POST", "/api/actions/execute", body={"planId": bad_id, "confirmPhrase": "确认"}, headers=self.auth_headers())
            self.assertEqual(code, 400, bad_id)

        code, _ = self.req(
            "POST", "/api/actions/execute",
            body={"planId": "a" * 32, "confirmPhrase": "不对"}, headers=self.auth_headers()
        )
        self.assertEqual(code, 400)

        # 白名单外的任意命令名在 PowerShell 侧也会被拒绝
        code, body = self.req(
            "POST", "/api/actions/prepare",
            body={"items": [{"kind": "run_script", "id": "rm -rf"}]},
            headers=self.auth_headers(),
        )
        self.assertEqual(code, 400, body_text(body))

        code, body = self.req(
            "POST", "/api/undo/prepare", body={"bundleId": "../../backups"}, headers=self.auth_headers()
        )
        self.assertEqual(code, 400)

    def test_05_bootstrap_and_settings_validation(self):
        code, body = self.req("GET", "/api/bootstrap", headers=self.auth_headers())
        self.assertEqual(code, 200, body_text(body))
        self.assertIn("catalog", body)
        self.assertIn("schedule", body["catalog"])

        code, _ = self.req("POST", "/api/settings", body={"idleTimeoutMinutes": 1}, headers=self.auth_headers())
        self.assertEqual(code, 400)
        code, body = self.req("POST", "/api/settings", body={"idleTimeoutMinutes": 15, "staleNodeModulesDays": 120}, headers=self.auth_headers())
        self.assertEqual(code, 200, body_text(body))
        self.assertEqual(body["settings"]["staleNodeModulesDays"], 120)

    def test_06_open_tool_and_open_path_reject_arbitrary_values(self):
        code, _ = self.req("POST", "/api/open-tool", body={"tool": "cmd.exe /c whoami"}, headers=self.auth_headers())
        self.assertEqual(code, 400)
        code, _ = self.req("POST", "/api/open-path", body={"target": "C:\\Windows"}, headers=self.auth_headers())
        self.assertEqual(code, 400)

    def test_07_second_instance_reuses_and_server_stops_cleanly(self):
        # 在独立端口启动第二套临时实例以测试“重复双击复用已有面板”
        p2_port = free_port()
        tmp2 = tempfile.TemporaryDirectory(prefix="pcm-server-reuse-")
        creationflags = getattr(subprocess, "CREATE_NO_WINDOW", 0x08000000)
        env = dict(os.environ)
        def close_p2():
            if p2.stdout:
                p2.stdout.close()
            if p2.stderr:
                p2.stderr.close()
        self.addCleanup(close_p2)
        self.addCleanup(lambda: tmp2.cleanup())
        p2 = subprocess.Popen(
            [sys.executable, str(APP), "--no-open", "--port", str(p2_port), "--data-dir", tmp2.name],
            cwd=str(ROOT), stdout=subprocess.PIPE, stderr=subprocess.PIPE, creationflags=creationflags,
        )
        self.addCleanup(lambda: p2.kill() if p2.poll() is None else None)
        sess2 = Path(tmp2.name) / "server-session.json"
        deadline = time.time() + 15
        tok2 = None
        while time.time() < deadline:
            if sess2.exists():
                try:
                    d = json.loads(sess2.read_text(encoding="utf-8"))
                    if d.get("port") == p2_port:
                        tok2 = d.get("token")
                        break
                except Exception:
                    pass
            time.sleep(0.15)
        self.assertIsNotNone(tok2)

        # 同端口第二次启动应复用并立即退出
        p2_dup = subprocess.run(
            [sys.executable, str(APP), "--no-open", "--port", str(p2_port), "--data-dir", tmp2.name],
            cwd=str(ROOT), capture_output=True, timeout=15, creationflags=creationflags,
        )
        self.assertEqual(p2_dup.returncode, 0)

        # 请求安全退出后，服务进程在限定时间内退出，并清理会话文件
        conn = http.client.HTTPConnection("127.0.0.1", p2_port, timeout=10)
        conn.request("POST", "/api/server/stop", body=b"{}", headers={"Host": f"127.0.0.1:{p2_port}", "X-MC-Token": tok2, "Content-Type": "application/json"})
        resp = conn.getresponse()
        resp.read()
        conn.close()
        self.assertEqual(resp.status, 200)
        p2.wait(timeout=10)
        self.assertFalse(sess2.exists(), "服务退出后应删除 server-session.json，避免留下失效令牌")


def body_text(body):
    return json.dumps(body, ensure_ascii=False) if not isinstance(body, (bytes, str)) else str(body)[:300]


if __name__ == "__main__":
    unittest.main(verbosity=2)
