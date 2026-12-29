"""PowerShell 子进程桥接：无窗口执行、超时回收、UTF-8 文件 JSON 通信。"""
from __future__ import annotations

import json
import os
from pathlib import Path
import subprocess
import uuid

PROJECT_ROOT = Path(__file__).resolve().parent.parent
PS_EXE = os.path.join(os.environ.get("WINDIR", r"C:\Windows"), "System32", "WindowsPowerShell", "v1.0", "powershell.exe")
CREATE_NO_WINDOW = getattr(subprocess, "CREATE_NO_WINDOW", 0x08000000)


def _run_ps(script: Path, args: list[str], timeout: int) -> subprocess.CompletedProcess:
    cmd = [
        PS_EXE,
        "-NoProfile",
        "-ExecutionPolicy",
        "Bypass",
        "-File",
        str(script),
        *args,
    ]
    proc = subprocess.Popen(
        cmd,
        cwd=str(PROJECT_ROOT),
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        creationflags=CREATE_NO_WINDOW,
    )
    try:
        out, err = proc.communicate(timeout=timeout)
    except subprocess.TimeoutExpired:
        # 仅终止本桥接进程树，避免孤儿 PowerShell 继续执行维护动作
        subprocess.run(
            ["taskkill", "/PID", str(proc.pid), "/T", "/F"],
            capture_output=True,
            creationflags=CREATE_NO_WINDOW,
            timeout=15,
        )
        try:
            proc.kill()
        except OSError:
            pass
        raise TimeoutError(f"PowerShell 操作超过 {timeout} 秒未完成，已终止本次子进程。")
    return subprocess.CompletedProcess(cmd, proc.returncode, out, err)


def read_json(path: Path):
    if not path.exists():
        return None
    raw = path.read_text(encoding="utf-8-sig")
    if not raw.strip():
        return None
    return json.loads(raw)


def run_scan(data_dir: Path, deep: bool = False, timeout: int = 300) -> dict:
    script = PROJECT_ROOT / "Check.ps1"
    args = ["-Mode", "Interactive", "-NoOpen", "-DataDir", str(data_dir)]
    if deep:
        args.append("-Deep")
    res = _run_ps(script, args, timeout=timeout)
    latest_path = data_dir / "latest.json"
    snap = read_json(latest_path)
    if res.returncode != 0 or snap is None:
        detail = (res.stderr or b"").decode("utf-8", errors="replace")[-1200:]
        raise RuntimeError(f"体检脚本执行失败（退出码 {res.returncode}）：{detail or '未生成 latest.json'}")
    return snap


def call_worker(command: str, data_dir: Path, payload: dict | None = None, timeout: int = 180) -> dict:
    ipc_dir = data_dir / "ipc"
    ipc_dir.mkdir(parents=True, exist_ok=True)
    tag = uuid.uuid4().hex
    req_path = ipc_dir / f"{tag}-req.json"
    res_path = ipc_dir / f"{tag}-res.json"
    try:
        req_path.write_text(json.dumps(payload or {}, ensure_ascii=False), encoding="utf-8")
        args = [
            "-Command", command,
            "-RequestFile", str(req_path),
            "-ResponseFile", str(res_path),
            "-DataDir", str(data_dir),
            "-ProjectRoot", str(PROJECT_ROOT),
        ]
        res = _run_ps(PROJECT_ROOT / "src" / "ActionWorker.ps1", args, timeout=timeout)
        env = read_json(res_path)
        if env is None:
            err = (res.stderr or b"").decode("utf-8", errors="replace")[-1200:]
            raise RuntimeError(f"PowerShell Worker 未返回结果（退出码 {res.returncode}）：{err}")
        if not env.get("ok"):
            raise ValueError(env.get("error") or "未知维护操作错误")
        return env.get("data")
    finally:
        for p in (req_path, res_path):
            try:
                p.unlink(missing_ok=True)
            except OSError:
                pass
