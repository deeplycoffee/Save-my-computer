"""跨机器适配与发布格式不变量测试：
1. 所有 .ps1/.psm1 必须是 UTF-8 BOM + CRLF（否则 PS 5.1 在中文系统下可能按 GBK 误读源码）；
2. 所有 .cmd 必须是纯 ASCII + CRLF，且不得出现尾随反斜杠紧邻引号的 "%~dp0" 参数；
3. 将纯代码复制到「含中文 + 空格」的深层路径，实测 Check.cmd 体检与 维护中心.cmd 面板启动/接口/安全退出。
"""
from __future__ import annotations

import http.client
import json
import os
from pathlib import Path
import re
import shutil
import socket
import subprocess
import sys
import tempfile
import time
import unittest

ROOT = Path(__file__).resolve().parent.parent
PS_EXE = os.path.join(os.environ.get("WINDIR", r"C:\Windows"), "System32", "WindowsPowerShell", "v1.0", "powershell.exe")
CREATE_NO_WINDOW = getattr(subprocess, "CREATE_NO_WINDOW", 0x08000000)

EXCLUDE_DIRS = {".git", ".workbuddy", "dist", "__pycache__", ".shots", "node_modules"}


def copy_pure_code(dst: Path):
    def ignore(dir_name, names):
        skipped = [n for n in names if n in EXCLUDE_DIRS or n.endswith(".pyc")]
        return skipped
    shutil.copytree(ROOT, dst, ignore=ignore)


def free_port() -> int:
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


class PackagingAndEncodingTest(unittest.TestCase):
    def test_ps1_utf8_bom_and_crlf(self):
        files = list(ROOT.rglob("*.ps1")) + list(ROOT.rglob("*.psm1"))
        files = [f for f in files if not any(part in EXCLUDE_DIRS for part in f.parts)]
        self.assertGreaterEqual(len(files), 10)
        for f in files:
            raw = f.read_bytes()
            self.assertTrue(raw.startswith(b"\xef\xbb\xbf"), f"{f.name} 缺少 UTF-8 BOM，中文系统 PS 5.1 会乱码")
            body = raw[3:].replace(b"\r\n", b"")
            self.assertNotIn(b"\n", body, f"{f.name} 存在裸 LF 换行")

    def test_cmd_ascii_crlf_and_safe_quoting(self):
        files = list(ROOT.rglob("*.cmd"))
        files = [f for f in files if not any(part in EXCLUDE_DIRS for part in f.parts)]
        self.assertGreaterEqual(len(files), 7)
        for f in files:
            raw = f.read_bytes()
            self.assertTrue(all(b < 128 for b in raw), f"{f.name} 含非 ASCII 字符，GBK/英文系统 cmd 下可能乱码或解析失败")
            self.assertNotIn(b"\n", raw.replace(b"\r\n", b""), f"{f.name} 不是 CRLF 换行")
            text = raw.decode("ascii")
            # 外部程序（如 python）接收 "%~dp0" 时尾反斜杠会转义右引号导致参数粘连，必须禁止（cd /d 是 cmd 内建命令不受影响）
            for line in text.splitlines():
                if "python" in line.lower():
                    self.assertNotIn('"%~dp0"', line, f'{f.name} 向外部程序传递了 "%~dp0"')
            self.assertIn("\r\n", text)


class CrossMachinePathTest(unittest.TestCase):
    def setUp(self):
        self.base_tmp = Path(tempfile.mkdtemp(prefix="pcm xmachine "))
        self.copy_root = self.base_tmp / "中文 目录 with space" / "Save My PC 维护中心"
        self.data_dir = self.base_tmp / "独立 数据目录 Data"
        self.data_dir.mkdir(parents=True, exist_ok=True)
        copy_pure_code(self.copy_root)

    def tearDown(self):
        shutil.rmtree(self.base_tmp, ignore_errors=True)

    def test_01_check_cmd_in_chinese_space_path(self):
        cmd_file = self.copy_root / "Check.cmd"
        self.assertTrue(cmd_file.is_file())
        # 模拟资源管理器双击/带参调用：直接给 CreateProcess 传原始命令行字符串，避免 Python list2cmdline 二次转义引号
        full_cmd = f'cmd.exe /d /c ""{cmd_file}" -NoOpen -DataDir "{self.data_dir}""'
        proc = subprocess.run(
            full_cmd,
            input=b"\r\n", capture_output=True, timeout=240, creationflags=CREATE_NO_WINDOW,
        )
        self.assertEqual(proc.returncode, 0, (proc.stdout + proc.stderr).decode("utf-8", "replace")[-1500:])
        latest = json.loads((self.data_dir / "latest.json").read_text(encoding="utf-8-sig"))
        self.assertIn("diagnostics", latest)
        self.assertTrue((self.data_dir / "baseline.json").is_file(), "全新机器首检应生成基线文件")
        html = (self.data_dir / "report.html").read_text(encoding="utf-8")
        self.assertIn("__STATIC_REPORT__", html)
        self.assertIsNone(re.search(r'<script[^>]+src=["\']https?://', html), "离线报告不得引用外部 CDN 脚本")

    def test_02_panel_cmd_from_moved_copy_starts_and_stops_cleanly(self):
        env = dict(os.environ)
        env["PCMC_DATA_DIR"] = str(self.data_dir)
        port = free_port()
        cmd_file = self.copy_root / "维护中心.cmd"
        full_cmd = f'cmd.exe /d /c ""{cmd_file}" --no-open --port {port}"'
        proc = subprocess.Popen(
            full_cmd,
            cwd=str(self.copy_root), env=env,
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
            creationflags=CREATE_NO_WINDOW,
        )
        sess_file = self.data_dir / "server-session.json"
        try:
            deadline = time.time() + 45
            sess = None
            while time.time() < deadline:
                if sess_file.exists():
                    try:
                        d = json.loads(sess_file.read_text(encoding="utf-8-sig"))
                        if d.get("port") == port and d.get("token"):
                            sess = d
                            break
                    except (json.JSONDecodeError, OSError):
                        pass
                if proc.poll() is not None:
                    out = proc.stdout.read() + proc.stderr.read()
                    self.fail("维护中心.cmd 提前退出：" + out.decode("utf-8", "replace")[-1000:])
                time.sleep(0.3)
            self.assertIsNotNone(sess, "超时未生成会话文件")
            self.assertEqual(Path(sess["projectRoot"]).resolve(), self.copy_root.resolve())

            # /api/ping 无需 token；/api/bootstrap 必须带 token 且 projectRoot 为新路径
            conn = http.client.HTTPConnection("127.0.0.1", port, timeout=60)
            try:
                conn.request("GET", "/api/ping", headers={"Host": f"127.0.0.1:{port}"})
                r1 = conn.getresponse()
                ping = json.loads(r1.read().decode("utf-8"))
                self.assertEqual(r1.status, 200)
                self.assertEqual(Path(ping["projectRoot"]).resolve(), self.copy_root.resolve())

                conn.request("GET", "/api/bootstrap", headers={"Host": f"127.0.0.1:{port}", "X-MC-Token": sess["token"]})
                r2 = conn.getresponse()
                boot = json.loads(r2.read().decode("utf-8"))
                self.assertEqual(r2.status, 200, boot)
                self.assertTrue(boot["ok"])
                self.assertIn("schedule", boot["catalog"])

                conn.request("POST", "/api/server/stop", body=b"{}", headers={
                    "Host": f"127.0.0.1:{port}", "X-MC-Token": sess["token"], "Content-Type": "application/json",
                })
                r3 = conn.getresponse()
                r3.read()
                self.assertEqual(r3.status, 200)
            finally:
                conn.close()

            proc.communicate(input=b"\r\n", timeout=20)
            self.assertFalse(sess_file.exists(), "安全退出后应删除 server-session.json")
        finally:
            if proc.poll() is None:
                proc.kill()
                proc.wait(timeout=10)
            for pipe in (proc.stdin, proc.stdout, proc.stderr):
                try:
                    pipe.close()
                except Exception:
                    pass


if __name__ == "__main__":
    unittest.main(verbosity=2)
