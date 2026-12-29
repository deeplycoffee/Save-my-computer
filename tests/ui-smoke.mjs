// 端到端 UI 冒烟测试：真实浏览器驱动 + 临时数据目录，绝不点击“确认并执行”。
// 运行方式：node tests/ui-smoke.mjs
import { spawn } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import net from 'node:net';
import { fileURLToPath } from 'node:url';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const ROOT = path.resolve(__dirname, '..');

function findEdge() {
  const candidates = [
    process.env['ProgramFiles(x86)'] && path.join(process.env['ProgramFiles(x86)'], 'Microsoft/Edge/Application/msedge.exe'),
    process.env.ProgramFiles && path.join(process.env.ProgramFiles, 'Microsoft/Edge/Application/msedge.exe'),
    process.env.LOCALAPPDATA && path.join(process.env.LOCALAPPDATA, 'Microsoft/Edge/Application/msedge.exe'),
  ].filter(Boolean);
  for (const c of candidates) if (fs.existsSync(c)) return c;
  throw new Error('未找到 Microsoft Edge，可跳过 UI 冒烟测试');
}

function freePort() {
  return new Promise((resolve, reject) => {
    const srv = net.createServer();
    srv.once('error', reject);
    srv.listen(0, '127.0.0.1', () => {
      const p = srv.address().port;
      srv.close(() => resolve(p));
    });
  });
}

const sleep = ms => new Promise(r => setTimeout(r, ms));

async function waitFor(fn, timeoutMs = 25000, label = 'condition') {
  const start = Date.now();
  while (Date.now() - start < timeoutMs) {
    try { const v = await fn(); if (v) return v; } catch { /* retry */ }
    await sleep(200);
  }
  throw new Error('超时等待: ' + label);
}

class CdpClient {
  constructor(wsUrl) {
    this.ws = new WebSocket(wsUrl);
    this.id = 0;
    this.pending = new Map();
    this.exceptions = [];
    this.ready = new Promise((resolve, reject) => {
      this.ws.addEventListener('open', resolve, { once: true });
      this.ws.addEventListener('error', reject, { once: true });
    });
    this.ws.addEventListener('message', ev => {
      const msg = JSON.parse(typeof ev.data === 'string' ? ev.data : Buffer.from(ev.data).toString('utf8'));
      if (msg.id && this.pending.has(msg.id)) {
        const { resolve, reject } = this.pending.get(msg.id);
        this.pending.delete(msg.id);
        if (msg.error) reject(new Error(JSON.stringify(msg.error)));
        else resolve(msg.result);
      } else if (msg.method === 'Runtime.exceptionThrown') {
        this.exceptions.push(msg.params.exceptionDetails?.exception?.description || msg.params.exceptionDetails?.text || 'exception');
      }
    });
  }
  async send(method, params = {}) {
    await this.ready;
    const id = ++this.id;
    return new Promise((resolve, reject) => {
      this.pending.set(id, { resolve, reject });
      this.ws.send(JSON.stringify({ id, method, params }));
    });
  }
  async eval(expression) {
    const r = await this.send('Runtime.evaluate', { expression, returnByValue: true, awaitPromise: true });
    if (r.exceptionDetails) throw new Error(r.exceptionDetails.exception?.description || r.exceptionDetails.text);
    return r.result?.value;
  }
  close() { try { this.ws.close(); } catch {} }
}

async function main() {
  const edge = findEdge();
  const tmpData = fs.mkdtempSync(path.join(os.tmpdir(), 'pcm-ui-data-'));
  const tmpProfile = fs.mkdtempSync(path.join(os.tmpdir(), 'pcm-ui-profile-'));
  const shotsDir = path.join(__dirname, '.shots');
  fs.mkdirSync(shotsDir, { recursive: true });
  const realLatest = path.join(process.env.LOCALAPPDATA || '', 'PCCheckLocal', 'latest.json');
  if (fs.existsSync(realLatest)) fs.copyFileSync(realLatest, path.join(tmpData, 'latest.json'));

  const appPort = await freePort();
  const cdpPort = await freePort();
  let serverProc = null;
  let edgeProc = null;
  let cdp = null;
  let failed = false;

  try {
    serverProc = spawn('python', [path.join(ROOT, 'server', 'app.py'), '--no-open', '--port', String(appPort), '--data-dir', tmpData], {
      cwd: ROOT, windowsHide: true, stdio: ['ignore', 'pipe', 'pipe'],
    });
    const sessFile = path.join(tmpData, 'server-session.json');
    const sess = await waitFor(() => {
      if (!fs.existsSync(sessFile)) return null;
      try { const d = JSON.parse(fs.readFileSync(sessFile, 'utf8').replace(/^\uFEFF/, '')); return d.token ? d : null; } catch { return null; }
    }, 15000, 'session file');
    const token = sess.token;

    edgeProc = spawn(edge, [
      '--headless=new', '--disable-gpu', '--no-first-run', '--no-default-browser-check', '--disable-extensions',
      `--user-data-dir=${tmpProfile}`, `--remote-debugging-port=${cdpPort}`, '--window-size=1440,1050', 'about:blank',
    ], { stdio: 'ignore', windowsHide: true });

    const targets = await waitFor(async () => {
      const r = await fetch(`http://127.0.0.1:${cdpPort}/json/list`);
      const arr = await r.json();
      return arr.find(t => t.type === 'page') || null;
    }, 20000, 'CDP target');

    cdp = new CdpClient(targets.webSocketDebuggerUrl);
    await cdp.send('Runtime.enable');
    await cdp.send('Page.enable');
    await cdp.send('Page.navigate', { url: `http://127.0.0.1:${appPort}/?token=${token}` });
    await waitFor(() => cdp.eval('!!document.querySelector(".kpi-value") && !document.getElementById("scanProgress").classList.contains("hidden") ? false : !!document.querySelector(".kpi-value")'), 45000, 'overview rendered');

    // 如果触发了后台自动体检（快照过旧），等它跑完，保证后续 UI 测试稳定
    if (await cdp.eval('!document.getElementById("scanProgress").classList.contains("hidden")')) {
      await waitFor(() => cdp.eval('document.getElementById("scanProgress").classList.contains("hidden")'), 180000, 'initial scan complete');
    }

    const tabs = ['overview', 'performance', 'startup', 'changes', 'storage', 'system', 'software', 'maintenance'];
    for (const t of tabs) {
      await cdp.eval(`document.querySelector('.nav-btn[data-tab="${t}"]').click()`);
      await sleep(250);
      const curTitle = await cdp.eval('document.getElementById("pageTitle").textContent');
      const len = await cdp.eval('document.getElementById("appContent").innerText.length');
      if (cdp.exceptions.length > 0) throw new Error(`Tab ${t} 浏览器异常: ` + cdp.exceptions.join(' | '));
      if (len < 80) throw new Error(`Tab ${t} 渲染内容过少 (${len})`);
      console.log(`PASS tab ${t}: rendered ${len} chars`);
    }

    // 截图启动与后台页
    await cdp.eval('document.querySelector(\'.nav-btn[data-tab="startup"]\').click()');
    await sleep(300);
    const shot1 = await cdp.send('Page.captureScreenshot', { format: 'png' });
    fs.writeFileSync(path.join(shotsDir, 'live-startup.png'), Buffer.from(shot1.data, 'base64'));

    // 打开缓存确认弹窗，验证确认短语门禁，然后取消
    await cdp.eval('document.querySelector(\'.nav-btn[data-tab="storage"]\').click()');
    await sleep(250);
    await cdp.eval('(() => { const cb = Array.from(document.querySelectorAll("#storageCachesWrap .row-check")).find(x => !x.disabled); if (!cb) throw new Error("no selectable cache"); cb.click(); })()');
    await sleep(100);
    const barVisible = await cdp.eval('!document.getElementById("selectionBar").classList.contains("hidden")');
    if (!barVisible) throw new Error('勾选后底部确认栏未显示');
    await cdp.eval('document.getElementById("btnPreviewSelection").click()');
    await waitFor(() => cdp.eval('!document.getElementById("modalOverlay").classList.contains("hidden") && !!document.getElementById("confirmPhraseInput")'), 60000, 'confirm modal');
    const disabledInitially = await cdp.eval('document.getElementById("btnModalExecute").disabled');
    if (!disabledInitially) throw new Error('初始状态确认按钮不应可点击');
    await cdp.eval('(() => { const i = document.getElementById("confirmPhraseInput"); i.value = "好的"; i.dispatchEvent(new Event("input", {bubbles:true})); })()');
    const disabledWrong = await cdp.eval('document.getElementById("btnModalExecute").disabled');
    if (!disabledWrong) throw new Error('非「确认」短语不应激活按钮');
    await cdp.eval('(() => { const i = document.getElementById("confirmPhraseInput"); i.value = "确认"; i.dispatchEvent(new Event("input", {bubbles:true})); })()');
    const enabledRight = await cdp.eval('!document.getElementById("btnModalExecute").disabled');
    if (!enabledRight) throw new Error('输入「确认」后按钮应激活');
    const shot2 = await cdp.send('Page.captureScreenshot', { format: 'png' });
    fs.writeFileSync(path.join(shotsDir, 'live-confirm-modal.png'), Buffer.from(shot2.data, 'base64'));
    await cdp.eval('document.querySelector("[data-action=\\"modal-cancel\\"]").click()');
    await sleep(200);
    const closed = await cdp.eval('document.getElementById("modalOverlay").classList.contains("hidden")');
    if (!closed) throw new Error('取消按钮未关闭确认弹窗');
    console.log('PASS confirm modal phrase gate and cancel (nothing executed)');

    // 验证计划文件仍处于未执行状态
    const planDir = path.join(tmpData, 'plans');
    if (fs.existsSync(planDir)) {
      for (const f of fs.readdirSync(planDir).filter(x => x.endsWith('.json'))) {
        const p = JSON.parse(fs.readFileSync(path.join(planDir, f), 'utf8').replace(/^\uFEFF/, ''));
        if (p.executed) throw new Error('UI 测试过程中有维护计划被执行了！');
      }
    }

    if (cdp.exceptions.length > 0) throw new Error('浏览器运行时异常: ' + cdp.exceptions.join(' | '));
    console.log('PASS zero browser runtime exceptions');

    // 安全退出后台并验证进程退出、会话文件清理
    await fetch(`http://127.0.0.1:${appPort}/api/server/stop`, { method: 'POST', headers: { 'X-MC-Token': token, 'Content-Type': 'application/json' }, body: '{}' });
    await waitFor(() => serverProc.exitCode !== null, 10000, 'server process exit');
    await waitFor(() => !fs.existsSync(sessFile), 5000, 'session file cleanup');
    console.log('PASS server exited and cleaned session file (non-resident)');
    serverProc = null;
  } catch (err) {
    failed = true;
    console.error('UI SMOKE FAILED:', err.message || err);
  } finally {
    if (cdp) cdp.close();
    if (edgeProc && edgeProc.exitCode === null) edgeProc.kill();
    if (serverProc && serverProc.exitCode === null) {
      serverProc.kill();
    }
    await sleep(600);
    try { fs.rmSync(tmpData, { recursive: true, force: true }); } catch {}
    try { fs.rmSync(tmpProfile, { recursive: true, force: true }); } catch {}
  }
  process.exit(failed ? 1 : 0);
}

main();
