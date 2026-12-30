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


def load_app_module():
    import importlib.util
    spec = importlib.util.spec_from_file_location("pcm_app", str(APP))
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


class InProcessApiTest(unittest.TestCase):
    """在进程内启动 handler 并 mock 外部调用，测试所有白名单与边界分支，不弹任何系统窗口。"""

    @classmethod
    def setUpClass(cls):
        cls.app = load_app_module()
        cls.tmp = tempfile.TemporaryDirectory(prefix="pcm-inproc-test-")
        cls.data_dir = Path(cls.tmp.name)
        (cls.data_dir / "report.html").write_text("<html>report</html>", encoding="utf-8")
        cls.token = "test-token-" + "a" * 32
        # 先拿一个空闲端口再让 server 绑定它，保证 Host 校验匹配真实端口
        probe = socket.socket()
        probe.bind(("127.0.0.1", 0))
        cls.port = probe.getsockname()[1]
        probe.close()
        cls.state = cls.app.AppState(cls.data_dir, cls.token, cls.port)
        cls.httpd = cls.app.LocalHTTPServer(("127.0.0.1", cls.port), cls.app.BaseHTTPRequestHandler)
        cls.httpd.RequestHandlerClass = cls.app.make_handler(cls.state)
        import threading
        cls.thread = threading.Thread(target=cls.httpd.serve_forever, kwargs={"poll_interval": 0.05}, daemon=True)
        cls.thread.start()

    @classmethod
    def tearDownClass(cls):
        cls.httpd.shutdown()
        cls.httpd.server_close()
        cls.thread.join(timeout=5)
        cls.tmp.cleanup()

    def req(self, method: str, path: str, body=None, headers=None):
        h = {"Host": f"127.0.0.1:{self.port}", "X-MC-Token": self.token}
        if headers:
            h.update(headers)
        payload = None
        if body is not None:
            payload = json.dumps(body, ensure_ascii=False).encode("utf-8")
            h["Content-Type"] = "application/json"
        conn = http.client.HTTPConnection("127.0.0.1", self.port, timeout=15)
        try:
            conn.request(method, path, body=payload, headers=h)
            resp = conn.getresponse()
            raw = resp.read()
            try:
                data = json.loads(raw.decode("utf-8")) if raw else None
            except json.JSONDecodeError:
                data = raw
            return resp.status, data
        finally:
            conn.close()

    def test_ping_fields_and_inflight_watchdog_protection(self):
        code, body = self.req("GET", "/api/ping")
        self.assertEqual(code, 200)
        self.assertEqual(body["projectRoot"], str(self.app.PROJECT_ROOT))
        self.assertIn("isAdmin", body)
        self.assertIsInstance(body["pid"], int)

        # 模拟长任务正在请求中：即使空闲时间远超阈值，也绝不能触发空闲退出
        self.state.idle_timeout_seconds = 1
        self.state.last_activity -= 100
        self.assertTrue(self.state.should_idle_shutdown())
        self.state.begin_request()
        try:
            self.assertFalse(self.state.should_idle_shutdown(), "有请求正在执行时看门狗不得杀后台")
        finally:
            self.state.end_request()
        self.assertFalse(self.state.should_idle_shutdown(), "请求刚结束会刷新活动时间，不应立刻退出")
        self.state.last_activity -= 100
        self.assertTrue(self.state.should_idle_shutdown(), "请求结束且再次空闲超时后才允许退出")

    def test_open_path_all_whitelist_targets_and_rejections(self):
        from unittest import mock
        opened = []
        with mock.patch.object(self.app.os, "startfile", side_effect=lambda p: opened.append(str(p))):
            for target in ("data", "reports", "backups", "project", "snapshots", "report"):
                code, body = self.req("POST", "/api/open-path", body={"target": target})
                self.assertEqual(code, 200, f"{target}: {body}")
            self.assertEqual(len(opened), 6)
            # 非法目标 / 路径穿越 / 任意路径一律拒绝，且不得调用 startfile
            before = list(opened)
            for bad in ("..\\..\\Windows", "C:\\Windows", "REPORT", "", "explorer"):
                code, _ = self.req("POST", "/api/open-path", body={"target": bad})
                self.assertEqual(code, 400, bad)
            self.assertEqual(opened, before)
        # report 不存在时返回中文 400 而不是崩溃
        rp = self.data_dir / "report.html"
        saved = rp.read_bytes()
        rp.unlink()
        try:
            with mock.patch.object(self.app.os, "startfile") as m_start:
                code, body = self.req("POST", "/api/open-path", body={"target": "report"})
                self.assertEqual(code, 400)
                self.assertIn("体检", body["error"])
                m_start.assert_not_called()
        finally:
            rp.write_bytes(saved)

    def test_open_tool_whitelist_and_worker_bridge(self):
        from unittest import mock
        with mock.patch.object(self.app, "call_worker", return_value={"ok": True, "tool": "services"}) as m_worker:
            for tool in ("services", "taskmgr", "devmgmt", "windowsUpdate"):
                code, body = self.req("POST", "/api/open-tool", body={"tool": tool})
                self.assertEqual(code, 200, f"{tool}: {body}")
            # 不符合标识格式的由 Python 直接 400；符合格式但不在 PS 白名单的由 worker 拒绝（返回 ValueError -> 400）
            for bad in ("cmd.exe", "services.msc;calc", "a" * 30, "sfc /scannow", ""):
                code, _ = self.req("POST", "/api/open-tool", body={"tool": bad})
                self.assertEqual(code, 400, bad)
            self.assertEqual(m_worker.call_count, 4)

    def test_reminder_snooze_and_startup_refresh_and_reuse_rules(self):
        from unittest import mock
        with mock.patch.object(self.app, "call_worker", side_effect=lambda cmd, dd, payload=None, timeout=30: {"cmd": cmd}) as m_w:
            code, b1 = self.req("POST", "/api/reminder/snooze", body={})
            self.assertEqual(code, 200)
            self.assertEqual(b1["result"]["cmd"], "reminder-snooze")
            code, b2 = self.req("POST", "/api/startup/refresh", body={})
            self.assertEqual(code, 200)
            self.assertEqual(b2["startup"]["cmd"], "refresh-startup")
            self.assertEqual(m_w.call_count, 2)

    def test_settings_project_roots_security_and_limits(self):
        home = os.environ.get("USERPROFILE", r"C:\Users\Public")
        for bad_root in (["C:\\"], ["c:\\"], [home], ["C:\\Windows"], "D:\\Projects", [123], [Path.home().drive + "\\"]):
            code, body = self.req("POST", "/api/settings", body={"projectRoots": bad_root})
            self.assertEqual(code, 400, f"应拒绝 {bad_root}: {body}")

        # 空数组（关闭 node_modules 扫描）、含中文与空格的子目录、非 C 盘路径均合法
        code, body = self.req("POST", "/api/settings", body={"projectRoots": []})
        self.assertEqual(code, 200, body_text(body))
        self.assertEqual(body["settings"]["projectRoots"], [])
        valid_sub = r"D:\Projects\我的 项目"
        code, body = self.req("POST", "/api/settings", body={"projectRoots": [valid_sub]})
        self.assertEqual(code, 200, body_text(body))
        self.assertEqual(body["settings"]["projectRoots"], [os.path.normpath(valid_sub)])

        # 超过 10 个根目录拒绝；布尔值不能当作整数分钟/天数
        code, _ = self.req("POST", "/api/settings", body={"projectRoots": [rf"D:\Projects\{i}" for i in range(11)]})
        self.assertEqual(code, 400)
        for bad_int in (True, False, "abc", "5.5", 2, 999):
            code, _ = self.req("POST", "/api/settings", body={"idleTimeoutMinutes": bad_int})
            self.assertEqual(code, 400, f"idleTimeoutMinutes={bad_int} 应拒绝")

    def test_try_reuse_running_respects_project_root_and_admin(self):
        from unittest import mock
        sess_dir = Path(self.tmp.name) / "reuse-check"
        sess_dir.mkdir(exist_ok=True)
        (sess_dir / "server-session.json").write_text(
            json.dumps({"port": 19999, "token": "tok"}), encoding="utf-8"
        )

        class FakeResp:
            def __init__(self, payload):
                self.payload = payload
            def read(self):
                return json.dumps(self.payload).encode("utf-8")
            def __enter__(self):
                return self
            def __exit__(self, *a):
                return False

        cases = [
            ({"service": "save-my-computer", "projectRoot": str(self.app.PROJECT_ROOT), "isAdmin": True}, False, True),
            ({"service": "save-my-computer", "projectRoot": str(self.app.PROJECT_ROOT), "isAdmin": True}, True, True),
            ({"service": "save-my-computer", "projectRoot": str(self.app.PROJECT_ROOT), "isAdmin": False}, True, False),
            ({"service": "save-my-computer", "projectRoot": r"D:\Another\Copy", "isAdmin": True}, False, False),
            ({"service": "other-service", "projectRoot": str(self.app.PROJECT_ROOT)}, False, False),
        ]
        for payload, require_admin, expected in cases:
            with mock.patch.object(self.app.urllib.request, "urlopen", return_value=FakeResp(payload)):
                got = self.app.try_reuse_running(sess_dir, no_open=True, require_admin=require_admin)
            self.assertEqual(got, expected, f"{payload} require_admin={require_admin}")

    def test_local_server_rejects_double_bind_on_same_port(self):
        from http.server import BaseHTTPRequestHandler
        srv = self.app.LocalHTTPServer(("127.0.0.1", 0), BaseHTTPRequestHandler)
        try:
            port = srv.server_address[1]
            with self.assertRaises(OSError, msg="Windows 下不应允许两个进程抢占同一端口"):
                s2 = self.app.LocalHTTPServer(("127.0.0.1", port), BaseHTTPRequestHandler)
                s2.server_close()
        finally:
            srv.server_close()


if __name__ == "__main__":
    unittest.main(verbosity=2)
