#!/usr/bin/env python3
"""个人电脑维护中心 —— 按需本地 HTTP 服务（不常驻后台）。

安全模型：
1. 仅监听 127.0.0.1，随机 256-bit token 放在 URL 查询参数中由前端读取后从地址栏抹除；
2. 所有写操作 API 要求 X-MC-Token 请求头，且严格校验 Host 与 Origin（防 DNS rebinding / 跨站请求）；
3. 浏览器不会传入任何文件路径或脚本命令，只传维护类型与 ID，所有路径由 PowerShell 白名单解析；
4. 清理/修改系统设置采用 Prepare -> 前端弹窗输入“确认” -> Execute 两阶段，计划 15 分钟过期且只能执行一次；
5. 浏览器关闭后心跳停止，默认 10 分钟无 API 活动自动退出；也可点击界面右上角“安全退出后台”。
"""
from __future__ import annotations

import argparse
import ctypes
import hmac
import json
import os
from pathlib import Path
import re
import sys
import secrets
import threading
import time
import urllib.request
import uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import webbrowser

sys.path.insert(0, str(Path(__file__).resolve().parent))
from psbridge import PROJECT_ROOT, call_worker, read_json, run_scan

HEX32_RE = re.compile(r"^[0-9a-fA-F]{32}$")
WEB_FILES = {
    "/": ("index.html", "text/html; charset=utf-8"),
    "/index.html": ("index.html", "text/html; charset=utf-8"),
    "/app.js": ("app.js", "application/javascript; charset=utf-8"),
    "/styles.css": ("styles.css", "text/css; charset=utf-8"),
}

DEFAULT_CONFIG = json.loads((PROJECT_ROOT / "config" / "settings.default.json").read_text(encoding="utf-8"))


def default_data_dir() -> Path:
    env = os.environ.get("PCMC_DATA_DIR")
    if env:
        return Path(env)
    local = os.environ.get("LOCALAPPDATA", str(Path.home() / "AppData" / "Local"))
    return Path(local) / "PCCheckLocal"


def is_windows_admin() -> bool:
    try:
        return bool(ctypes.windll.shell32.IsUserAnAdmin())
    except Exception:
        return False


def default_project_roots() -> list[str]:
    home = str(Path.home())
    cands = [r"C:\code", home + r"\code", home + r"\source\repos", home + r"\Projects"]
    return [c for c in cands if os.path.isdir(c)]


PROTECTED_SCAN_ROOTS = {
    os.path.normcase(os.path.normpath(p))
    for p in (
        os.environ.get("WINDIR", r"C:\Windows"),
        os.path.join(os.environ.get("WINDIR", r"C:\Windows"), "System32"),
        os.environ.get("USERPROFILE", ""),
        os.environ.get("LOCALAPPDATA", ""),
        os.environ.get("APPDATA", ""),
        os.environ.get("ProgramData", ""),
    )
    if p
}


class LocalHTTPServer(ThreadingHTTPServer):
    # Windows 下 SO_REUSEADDR 允许两个进程抢占同一端口，关闭它以便端口冲突时正确顺延到下一个端口
    allow_reuse_address = False
    daemon_threads = True


class AppState:
    def __init__(self, data_dir: Path, token: str, port: int):
        self.data_dir = data_dir
        self.token = token
        self.port = port
        self.lock = threading.Lock()
        self.scan_lock = threading.Lock()
        self.catalog_lock = threading.Lock()
        self.last_activity = time.monotonic()
        self.started_at = time.time()
        self.inflight = 0
        self.is_admin = is_windows_admin()
        self.idle_timeout_seconds = int(self.get_settings().get("idleTimeoutMinutes", 10)) * 60
        self.catalog_cache = None
        self.catalog_cache_at = 0.0

    def get_settings(self) -> dict:
        s = dict(DEFAULT_CONFIG)
        custom = read_json(self.data_dir / "settings.json")
        if isinstance(custom, dict):
            s.update(custom)
        if s.get("projectRoots") is None:
            s["projectRoots"] = default_project_roots()
        return s

    def touch(self):
        self.last_activity = time.monotonic()

    def begin_request(self):
        with self.lock:
            self.inflight += 1
            self.last_activity = time.monotonic()

    def end_request(self):
        with self.lock:
            self.inflight = max(0, self.inflight - 1)
            self.last_activity = time.monotonic()

    def should_idle_shutdown(self) -> bool:
        # 长耗时维护（如 DISM/SFC 可能跑十几分钟）期间绝不能触发空闲看门狗退出
        return self.inflight == 0 and (time.monotonic() - self.last_activity) > self.idle_timeout_seconds

    def invalidate_catalog(self):
        self.catalog_cache = None
        self.catalog_cache_at = 0.0

    def get_catalog(self, refresh: bool = False):
        if not refresh and self.catalog_cache is not None and (time.time() - self.catalog_cache_at) < 10:
            return self.catalog_cache
        with self.catalog_lock:
            if not refresh and self.catalog_cache is not None and (time.time() - self.catalog_cache_at) < 10:
                return self.catalog_cache
            cat = call_worker("catalog", self.data_dir, timeout=90)
            self.catalog_cache = cat
            self.catalog_cache_at = time.time()
            return cat


def make_handler(state: AppState):
    expected_hosts = {f"127.0.0.1:{state.port}", f"localhost:{state.port}"}
    expected_origins = {f"http://127.0.0.1:{state.port}", f"http://localhost:{state.port}"}

    class Handler(BaseHTTPRequestHandler):
        server_version = "PCMCLocal/1.0"

        def log_message(self, fmt, *args):
            # 不记录查询串（避免 token 落盘），仅记录方法、路径与状态码
            safe_path = self.path.split("?", 1)[0]
            msg = f"[{self.log_date_time_string()}] {self.command} {safe_path} {args[1] if len(args) > 1 else ''}\n"
            try:
                log_dir = state.data_dir / "logs"
                log_dir.mkdir(parents=True, exist_ok=True)
                with open(log_dir / "server-access.log", "a", encoding="utf-8") as f:
                    f.write(msg)
            except OSError:
                pass

        def _check_host_and_origin(self) -> bool:
            host = (self.headers.get("Host") or "").lower()
            if host not in expected_hosts:
                return False
            origin = self.headers.get("Origin")
            if self.command in ("POST", "PUT", "DELETE") and origin and origin.lower() not in expected_origins:
                return False
            return True

        def _send_json(self, code: int, obj, touch: bool = True):
            payload = json.dumps(obj, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
            self.send_response(code)
            self.send_header("Content-Type", "application/json; charset=utf-8")
            self.send_header("Content-Length", str(len(payload)))
            self.send_header("Cache-Control", "no-store")
            self.send_header("X-Content-Type-Options", "nosniff")
            self.send_header("X-Frame-Options", "DENY")
            self.send_header("Referrer-Policy", "no-referrer")
            self.end_headers()
            self.wfile.write(payload)
            if touch:
                state.touch()

        def _send_error_json(self, code: int, message: str):
            self._send_json(code, {"ok": False, "error": str(message)})

        def _read_body(self) -> dict:
            length_str = self.headers.get("Content-Length") or "0"
            try:
                length = int(length_str)
            except ValueError:
                raise ValueError("非法 Content-Length")
            if length < 0 or length > 1024 * 1024:
                raise ValueError("请求体超过 1MB 限制")
            if length == 0:
                return {}
            raw = self.rfile.read(length)
            data = json.loads(raw.decode("utf-8"))
            if not isinstance(data, dict):
                raise ValueError("请求 JSON 必须是对象")
            return data

        def _authed(self) -> bool:
            if not self._check_host_and_origin():
                self._send_error_json(403, "Host 或 Origin 校验未通过")
                return False
            tok = self.headers.get("X-MC-Token") or ""
            if not hmac.compare_digest(tok, state.token):
                self._send_error_json(401, "会话令牌无效，请通过“维护中心.cmd”重新打开面板")
                return False
            return True

        def do_GET(self):
            state.begin_request()
            try:
                self._handle_get()
            finally:
                state.end_request()

        def do_POST(self):
            state.begin_request()
            try:
                self._handle_post()
            finally:
                state.end_request()

        def _handle_get(self):
            clean_path = self.path.split("?", 1)[0]
            if clean_path == "/api/ping":
                self._send_json(200, {"ok": True, "service": "save-my-computer", "pid": os.getpid(), "isAdmin": state.is_admin, "projectRoot": str(PROJECT_ROOT)}, touch=False)
                return
            if clean_path.startswith("/api/"):
                if not self._authed():
                    return
                state.touch()
                try:
                    if clean_path == "/api/bootstrap":
                        snap = read_json(state.data_dir / "latest.json")
                        cat = state.get_catalog()
                        settings = state.get_settings()
                        self._send_json(200, {"ok": True, "snapshot": snap, "catalog": cat, "settings": settings, "idleTimeoutMinutes": settings.get("idleTimeoutMinutes", 10)})
                        return
                    if clean_path == "/api/catalog":
                        cat = state.get_catalog(refresh=True)
                        self._send_json(200, {"ok": True, "catalog": cat})
                        return
                    self._send_error_json(404, "未知 API")
                except Exception as exc:  # noqa: BLE001
                    self._send_error_json(500, str(exc))
                return

            # 静态资源白名单，不暴露任何项目其他文件
            if not self._check_host_and_origin():
                self._send_error_json(403, "Host 校验未通过")
                return
            entry = WEB_FILES.get(clean_path)
            if entry is None:
                if clean_path == "/favicon.ico":
                    self.send_response(204)
                    self.end_headers()
                    return
                self.send_error(404)
                return
            fpath = PROJECT_ROOT / "web" / entry[0]
            if not fpath.is_file():
                self.send_error(404)
                return
            data = fpath.read_bytes()
            self.send_response(200)
            self.send_header("Content-Type", entry[1])
            self.send_header("Content-Length", str(len(data)))
            self.send_header("Cache-Control", "no-store")
            self.send_header("X-Content-Type-Options", "nosniff")
            self.send_header("X-Frame-Options", "DENY")
            self.end_headers()
            self.wfile.write(data)
            state.touch()

        def _handle_post(self):
            clean_path = self.path.split("?", 1)[0]
            if not clean_path.startswith("/api/"):
                self._send_error_json(404, "未知路径")
                return
            if not self._authed():
                return
            try:
                body = self._read_body()
            except Exception as exc:  # noqa: BLE001
                self._send_error_json(400, f"请求体解析失败：{exc}")
                return
            state.touch()

            try:
                if clean_path == "/api/heartbeat":
                    self._send_json(200, {"ok": True})
                    return

                if clean_path == "/api/scan":
                    if not state.scan_lock.acquire(blocking=False):
                        self._send_error_json(409, "已有一个体检任务正在运行，请稍候")
                        return
                    try:
                        snap = run_scan(state.data_dir, deep=bool(body.get("deep")), timeout=300)
                    finally:
                        state.scan_lock.release()
                    state.invalidate_catalog()
                    cat = state.get_catalog(refresh=True)
                    self._send_json(200, {"ok": True, "snapshot": snap, "catalog": cat})
                    return

                if clean_path == "/api/actions/prepare":
                    items = body.get("items")
                    if not isinstance(items, list) or not (1 <= len(items) <= 100):
                        raise ValueError("items 数量必须在 1~100 之间")
                    for it in items:
                        if not isinstance(it, dict) or not isinstance(it.get("kind"), str) or not isinstance(it.get("id"), str):
                            raise ValueError("items 元素格式不正确")
                        if len(it["kind"]) > 50 or len(it["id"]) > 300:
                            raise ValueError("动作标识长度超限")
                    payload = {
                        "planId": uuid.uuid4().hex,
                        "items": items,
                        "createRestorePoint": bool(body.get("createRestorePoint", False)),
                    }
                    plan = call_worker("prepare", state.data_dir, payload, timeout=150)
                    self._send_json(200, {"ok": True, "plan": plan})
                    return

                if clean_path == "/api/actions/execute":
                    plan_id = str(body.get("planId") or "")
                    if not HEX32_RE.match(plan_id):
                        raise ValueError("非法 planId")
                    if body.get("confirmPhrase") != "确认":
                        raise ValueError("确认短语不正确")
                    # 从服务端本地计划文件判断是维护还是恢复，绝不接受客户端传入任意命令名
                    plan_file = (state.data_dir / "plans" / f"{plan_id}.json").resolve()
                    plans_root = (state.data_dir / "plans").resolve()
                    if plans_root not in plan_file.parents or not plan_file.is_file():
                        raise ValueError("计划文件不存在或已过期")
                    plan_meta = read_json(plan_file) or {}
                    kind = plan_meta.get("kind")
                    if kind == "action":
                        cmd = "execute"
                        timeout = 2400
                    elif kind == "undo":
                        cmd = "undo-execute"
                        timeout = 900
                    else:
                        raise ValueError("未知计划类型")
                    result = call_worker(cmd, state.data_dir, {"planId": plan_id, "confirmPhrase": "确认", "createRestorePoint": bool(body.get("createRestorePoint", False))}, timeout=timeout)
                    state.invalidate_catalog()
                    self._send_json(200, {"ok": True, "result": result})
                    return

                if clean_path == "/api/undo/prepare":
                    bundle_id = str(body.get("bundleId") or "")
                    if not HEX32_RE.match(bundle_id):
                        raise ValueError("非法备份批次 ID")
                    plan = call_worker("undo-prepare", state.data_dir, {"bundleId": bundle_id}, timeout=90)
                    self._send_json(200, {"ok": True, "plan": plan})
                    return

                if clean_path == "/api/startup/refresh":
                    info = call_worker("refresh-startup", state.data_dir, {}, timeout=30)
                    state.invalidate_catalog()
                    self._send_json(200, {"ok": True, "startup": info})
                    return

                if clean_path == "/api/reminder/snooze":
                    info = call_worker("reminder-snooze", state.data_dir, {}, timeout=30)
                    state.invalidate_catalog()
                    self._send_json(200, {"ok": True, "result": info})
                    return

                if clean_path == "/api/open-tool":
                    tool = str(body.get("tool") or "")
                    if not re.fullmatch(r"[A-Za-z]{2,20}", tool):
                        raise ValueError("非法工具标识")
                    info = call_worker("open-tool", state.data_dir, {"tool": tool}, timeout=30)
                    self._send_json(200, {"ok": True, "result": info})
                    return

                if clean_path == "/api/open-path":
                    target = str(body.get("target") or "")
                    paths = {
                        "data": state.data_dir,
                        "reports": state.data_dir / "reports",
                        "backups": state.data_dir / "backups",
                        "project": PROJECT_ROOT,
                        "snapshots": state.data_dir / "snapshots",
                    }
                    if target == "report":
                        rp = state.data_dir / "report.html"
                        if not rp.is_file():
                            raise ValueError("尚未生成 HTML 报告，请先运行一次体检")
                        os.startfile(str(rp))  # noqa: S606 - 固定白名单路径
                        self._send_json(200, {"ok": True})
                        return
                    p = paths.get(target)
                    if p is None:
                        raise ValueError("不允许打开的目标目录")
                    p.mkdir(parents=True, exist_ok=True)
                    os.startfile(str(p))  # noqa: S606 - 固定白名单路径
                    self._send_json(200, {"ok": True})
                    return

                if clean_path == "/api/settings":
                    current = state.get_settings()
                    if "idleTimeoutMinutes" in body:
                        try:
                            val = int(body["idleTimeoutMinutes"])
                        except (TypeError, ValueError):
                            raise ValueError("面板空闲自动退出时间必须是整数（5~120）")
                        if isinstance(body["idleTimeoutMinutes"], bool) or not (5 <= val <= 120):
                            raise ValueError("面板空闲自动退出时间需在 5~120 分钟之间")
                        current["idleTimeoutMinutes"] = val
                        state.idle_timeout_seconds = val * 60
                    if "staleNodeModulesDays" in body:
                        try:
                            val = int(body["staleNodeModulesDays"])
                        except (TypeError, ValueError):
                            raise ValueError("node_modules 闲置天数阈值必须是整数（30~730）")
                        if isinstance(body["staleNodeModulesDays"], bool) or not (30 <= val <= 730):
                            raise ValueError("node_modules 闲置天数阈值需在 30~730 天之间")
                        current["staleNodeModulesDays"] = val
                    if "projectRoots" in body:
                        roots = body["projectRoots"]
                        if not isinstance(roots, list) or len(roots) > 10:
                            raise ValueError("项目根目录最多 10 个，且必须是数组")
                        clean_roots = []
                        for r in roots:
                            if not isinstance(r, str):
                                raise ValueError("项目根目录每一项都必须是路径字符串")
                            r = r.strip()
                            if not r:
                                continue
                            if not re.fullmatch(r"[A-Za-z]:\\[^*?\"<>|\x00-\x1f]*", r):
                                raise ValueError(f"项目根目录格式不正确（需为 D:\\\\Projects 形式的本地绝对路径）：{r}")
                            norm = os.path.normcase(os.path.normpath(r))
                            # 禁止把盘符根目录（如 C:\）、系统目录或个人目录本身设为依赖扫描根，避免大范围遍历与误伤
                            is_drive_root = (norm.rstrip("\\")[-1:] == ":") or not os.path.splitdrive(norm)[1].strip("\\/")
                            if is_drive_root or norm.rstrip("\\") in PROTECTED_SCAN_ROOTS:
                                raise ValueError(f"不允许将整个磁盘根目录或系统/个人核心目录设为扫描根：{r}（请指定具体的项目子目录）")
                            clean_roots.append(os.path.normpath(r))
                        # 允许空数组 []：明确表示不扫描闲置 node_modules
                        current["projectRoots"] = clean_roots
                    tmp = state.data_dir / f"settings-{uuid.uuid4().hex}.tmp"
                    tmp.write_text(json.dumps(current, ensure_ascii=False, indent=2), encoding="utf-8")
                    tmp.replace(state.data_dir / "settings.json")
                    self._send_json(200, {"ok": True, "settings": current})
                    return

                if clean_path == "/api/server/stop":
                    self._send_json(200, {"ok": True, "message": "本地维护面板后台正在安全退出。"})
                    threading.Timer(0.5, state_httpd_shutdown).start()
                    return

                self._send_error_json(404, "未知 API")
            except ValueError as exc:
                self._send_error_json(400, str(exc))
            except TimeoutError as exc:
                self._send_error_json(504, str(exc))
            except Exception as exc:  # noqa: BLE001
                self._send_error_json(500, str(exc))

    return Handler


state_httpd: ThreadingHTTPServer | None = None


def state_httpd_shutdown():
    if state_httpd is not None:
        try:
            state_httpd.shutdown()
        except Exception:
            pass


def try_reuse_running(data_dir: Path, no_open: bool, require_admin: bool = False) -> bool:
    sess_path = data_dir / "server-session.json"
    sess = read_json(sess_path)
    if not isinstance(sess, dict):
        return False
    port = sess.get("port")
    token = sess.get("token")
    if not port or not token:
        return False
    try:
        req = urllib.request.Request(f"http://127.0.0.1:{port}/api/ping")
        with urllib.request.urlopen(req, timeout=1.2) as resp:
            body = json.loads(resp.read().decode("utf-8"))
        # 只复用「同一份代码目录」且满足当前管理员要求的面板，避免开了普通面板后再点管理员版却复用了普通后台
        same_root = os.path.normcase(str(body.get("projectRoot") or "")) == os.path.normcase(str(PROJECT_ROOT))
        admin_ok = (body.get("isAdmin") is True) if require_admin else True
        if body.get("service") == "save-my-computer" and same_root and admin_ok:
            if not no_open:
                webbrowser.open(f"http://127.0.0.1:{port}/?token={token}")
            print(f"维护中心面板已在运行：http://127.0.0.1:{port} （本窗口可直接关闭）")
            return True
    except Exception:
        return False
    return False


def main():
    global state_httpd
    parser = argparse.ArgumentParser(description="个人电脑维护中心（按需本地面板）")
    parser.add_argument("--no-open", action="store_true", help="不自动打开浏览器")
    parser.add_argument("--port", type=int, default=0, help="指定监听端口（默认自动选择 18765~18784）")
    parser.add_argument("--data-dir", default=str(default_data_dir()), help="数据目录")
    parser.add_argument("--require-admin", action="store_true", help="要求复用已有面板时对方同样具备管理员权限")
    args = parser.parse_args()

    data_dir = Path(args.data_dir).resolve()
    data_dir.mkdir(parents=True, exist_ok=True)
    for sub in ("plans", "backups", "logs", "reports", "snapshots"):
        (data_dir / sub).mkdir(parents=True, exist_ok=True)

    if try_reuse_running(data_dir, args.no_open, require_admin=args.require_admin):
        return

    token = secrets.token_urlsafe(32)
    state = None
    httpd = None
    p_low, p_high = DEFAULT_CONFIG.get("ports", [18765, 18784])
    candidates = [args.port] if args.port else list(range(int(p_low), int(p_high) + 1))
    for port in candidates:
        try:
            httpd = LocalHTTPServer(("127.0.0.1", port), BaseHTTPRequestHandler)
            break
        except OSError:
            continue
    if httpd is None:
        print("无法绑定本地端口（18765~18784 均被占用），请先关闭旧面板进程或指定 --port。")
        raise SystemExit(2)

    # 重新构造带真实 port 的 handler（Host 校验依赖真实端口）
    port = httpd.server_address[1]
    state = AppState(data_dir, token, port)
    httpd.RequestHandlerClass = make_handler(state)
    httpd.daemon_threads = True
    state_httpd = httpd

    session_file = data_dir / "server-session.json"
    sess = {
        "pid": os.getpid(),
        "port": port,
        "token": token,
        "startedAt": time.strftime("%Y-%m-%d %H:%M:%S"),
        "projectRoot": str(PROJECT_ROOT),
        "isAdmin": state.is_admin,
    }
    session_file.write_text(json.dumps(sess, ensure_ascii=False, indent=2), encoding="utf-8")
    try:
        os.chmod(session_file, 0o600)
    except OSError:
        pass

    url = f"http://127.0.0.1:{port}/?token={token}"
    print("=" * 64)
    print("  个人电脑维护中心已按需启动（仅本机可访问，非后台常驻）")
    print(f"  面板地址：http://127.0.0.1:{port}")
    print(f"  空闲 {state.idle_timeout_seconds // 60} 分钟无操作或点击页面右上角“安全退出后台”后自动退出。")
    print("  直接关闭本窗口也可以立即停止面板。")
    print("=" * 64, flush=True)

    stop_flag = threading.Event()

    def watchdog():
        while not stop_flag.is_set():
            stop_flag.wait(5)
            if state.should_idle_shutdown():
                print("面板长时间无活动，自动安全退出。")
                httpd.shutdown()
                break

    wd = threading.Thread(target=watchdog, daemon=True)
    wd.start()
    if not args.no_open:
        webbrowser.open(url)
    try:
        httpd.serve_forever(poll_interval=0.5)
    except KeyboardInterrupt:
        pass
    finally:
        stop_flag.set()
        httpd.server_close()
        try:
            cur = read_json(session_file) or {}
            if cur.get("pid") == os.getpid() and session_file.exists():
                session_file.unlink()
        except OSError:
            pass
        print("维护中心后台已退出，没有任何常驻进程残留。")


if __name__ == "__main__":
    main()
