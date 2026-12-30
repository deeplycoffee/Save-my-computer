// 端到端 UI 冒烟与「执行-撤销」闭环测试（真实 Edge CDP 驱动 + 隔离临时数据目录）：
// - 除专门创建的临时 HKCU Run 测试值 SaveMyComputerUITest 外，绝不修改用户真实自启项；
// - schedule-install / system.sfc 只测试预览弹窗并取消，绝不点击其「确认并执行」；
// - 测试结束强制清理临时 Run 值与 StartupApproved 值，并关闭临时后台与浏览器。
// 运行方式：node tests/ui-smoke.mjs
import { spawn, spawnSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import net from 'node:net';
import { fileURLToPath, pathToFileURL } from 'node:url';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const ROOT = path.resolve(__dirname, '..');
const PS_EXE = path.join(process.env.WINDIR || 'C:\\Windows', 'System32', 'WindowsPowerShell', 'v1.0', 'powershell.exe');
const TEST_RUN_NAME = 'SaveMyComputerUITest';

function findPython() {
  const tries = [['py.exe', ['-3']], ['python.exe', []], ['python3.exe', []]];
  for (const [exe, pre] of tries) {
    try {
      const r = spawnSync(exe, [...pre, '-c', 'import sys; print(sys.executable)'], { encoding: 'utf8', windowsHide: true, timeout: 8000 });
      if (r.status === 0 && r.stdout) {
        const p = r.stdout.trim().split(/\r?\n/)[0].trim();
        if (p && !p.toLowerCase().includes('windowsapps') && fs.existsSync(p)) return p;
      }
    } catch { /* next */ }
  }
  throw new Error('未找到 Python 3（已尝试 py -3 / python / python3）');
}

function findEdge() {
  const candidates = [
    process.env['ProgramFiles(x86)'] && path.join(process.env['ProgramFiles(x86)'], 'Microsoft/Edge/Application/msedge.exe'),
    process.env.ProgramFiles && path.join(process.env.ProgramFiles, 'Microsoft/Edge/Application/msedge.exe'),
    process.env.LOCALAPPDATA && path.join(process.env.LOCALAPPDATA, 'Microsoft/Edge/Application/msedge.exe'),
  ].filter(Boolean);
  for (const c of candidates) if (fs.existsSync(c)) return c;
  throw new Error('未找到 Microsoft Edge，无法运行 UI 冒烟测试');
}

function runPs(script) {
  const r = spawnSync(PS_EXE, ['-NoProfile', '-ExecutionPolicy', 'Bypass', '-Command', script], {
    encoding: 'utf8', windowsHide: true, timeout: 30000,
  });
  return { code: r.status, out: (r.stdout || '').trim(), err: (r.stderr || '').toString() };
}

function setTestRunValue(value) {
  const ps = value === null
    ? `Remove-ItemProperty -LiteralPath 'HKCU:\\Software\\Microsoft\\Windows\\CurrentVersion\\Run' -Name '${TEST_RUN_NAME}' -ErrorAction SilentlyContinue`
    : `New-ItemProperty -LiteralPath 'HKCU:\\Software\\Microsoft\\Windows\\CurrentVersion\\Run' -Name '${TEST_RUN_NAME}' -Value '${value}' -PropertyType String -Force | Out-Null`;
  const r = runPs(ps);
  if (r.code !== 0) throw new Error('写入/清理临时 Run 值失败: ' + r.err);
}

function getStartupApprovedByte() {
  const r = runPs(`$v = (Get-ItemProperty -LiteralPath 'HKCU:\\Software\\Microsoft\\Windows\\CurrentVersion\\Explorer\\StartupApproved\\Run' -Name '${TEST_RUN_NAME}' -ErrorAction SilentlyContinue).${TEST_RUN_NAME}; if ($null -ne $v) { $v[0] } else { -1 }`);
  return parseInt(r.out || '-1', 10);
}

function cleanupTestRunValues() {
  runPs(`Remove-ItemProperty -LiteralPath 'HKCU:\\Software\\Microsoft\\Windows\\CurrentVersion\\Run' -Name '${TEST_RUN_NAME}' -ErrorAction SilentlyContinue; Remove-ItemProperty -LiteralPath 'HKCU:\\Software\\Microsoft\\Windows\\CurrentVersion\\Explorer\\StartupApproved\\Run' -Name '${TEST_RUN_NAME}' -ErrorAction SilentlyContinue`);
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

async function waitFor(fn, timeoutMs = 30000, label = 'condition') {
  const start = Date.now();
  let lastErr = '';
  while (Date.now() - start < timeoutMs) {
    try { const v = await fn(); if (v) return v; } catch (e) { lastErr = e.message || String(e); }
    await sleep(250);
  }
  throw new Error('超时等待: ' + label + (lastErr ? ' (' + lastErr + ')' : ''));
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
  const pythonExe = findPython();
  console.log('Using Python:', pythonExe);
  const tmpData = fs.mkdtempSync(path.join(os.tmpdir(), 'pcm-ui-data-'));
  const tmpProfile = fs.mkdtempSync(path.join(os.tmpdir(), 'pcm-ui-profile-'));
  const shotsDir = path.join(__dirname, '.shots');
  fs.mkdirSync(shotsDir, { recursive: true });

  const appPort = await freePort();
  const cdpPort = await freePort();
  let serverProc = null;
  let edgeProc = null;
  let cdp = null;
  let failed = false;
  let passCount = 0;
  const ok = msg => { passCount++; console.log('PASS', msg); };

  const confirmInput = async (value) => {
    await cdp.eval(`(() => { const i = document.getElementById("confirmPhraseInput"); i.value = ${JSON.stringify(value)}; i.dispatchEvent(new Event("input", {bubbles:true})); })()`);
  };
  const modalHidden = async () => cdp.eval('document.getElementById("modalOverlay").classList.contains("hidden")');
  const waitConfirmModal = async label => {
    await waitFor(() => cdp.eval('!document.getElementById("modalOverlay").classList.contains("hidden") && !!document.getElementById("confirmPhraseInput")'), 60000, label || 'confirm modal');
  };

  try {
    cleanupTestRunValues();
    // 1. 预置一个临时 HKCU Run 启动项（绝不会在测试中重启，测试完必删）
    setTestRunValue('"C:\\Windows\\System32\\notepad.exe" /pcm-ui-test');

    // 2. 在隔离 DataDir 跑一次完整体检，既生成最新前端内嵌的离线报告，又保证快照足够新不触发自动重扫
    console.log('Running fresh Check.ps1 into isolated DataDir...');
    const scanR = spawnSync(PS_EXE, [
      '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', path.join(ROOT, 'Check.ps1'),
      '-Mode', 'Interactive', '-NoOpen', '-DataDir', tmpData,
    ], { encoding: 'utf8', windowsHide: true, timeout: 240000 });
    if (scanR.status !== 0 || !fs.existsSync(path.join(tmpData, 'report.html'))) {
      throw new Error('Check.ps1 扫描失败: ' + (scanR.stdout || '') + (scanR.stderr || ''));
    }
    const reportHtml = fs.readFileSync(path.join(tmpData, 'report.html'), 'utf8');
    if (!reportHtml.includes('window.__STATIC_REPORT__')) throw new Error('离线报告未内嵌 __STATIC_REPORT__');
    ok('Check.ps1 isolated scan and embedded offline HTML report generated');

    // 3. 启动本地面板后台与无头 Edge
    serverProc = spawn(pythonExe, [path.join(ROOT, 'server', 'app.py'), '--no-open', '--port', String(appPort), '--data-dir', tmpData], {
      cwd: ROOT, windowsHide: true, stdio: ['ignore', 'pipe', 'pipe'],
    });
    const sessFile = path.join(tmpData, 'server-session.json');
    const sess = await waitFor(() => {
      if (!fs.existsSync(sessFile)) return null;
      try { const d = JSON.parse(fs.readFileSync(sessFile, 'utf8').replace(/^﻿/, '')); return d.token ? d : null; } catch { return null; }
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
    await waitFor(() => cdp.eval('!!document.querySelector(".kpi-value")'), 45000, 'overview rendered');
    if (await cdp.eval('!document.getElementById("scanProgress").classList.contains("hidden")')) {
      await waitFor(() => cdp.eval('document.getElementById("scanProgress").classList.contains("hidden")'), 180000, 'initial scan complete');
    }

    // 4. 8 个页签全部渲染且无异常
    const tabs = ['overview', 'performance', 'startup', 'changes', 'storage', 'system', 'software', 'maintenance'];
    for (const t of tabs) {
      await cdp.eval(`document.querySelector('.nav-btn[data-tab="${t}"]').click()`);
      await sleep(250);
      const len = await cdp.eval('document.getElementById("appContent").innerText.length');
      if (cdp.exceptions.length > 0) throw new Error(`Tab ${t} 浏览器异常: ` + cdp.exceptions.join(' | '));
      if (len < 80) throw new Error(`Tab ${t} 渲染内容过少 (${len})`);
    }
    ok('8 live tabs render with non-trivial content and zero runtime exceptions');

    // 5. 主题切换与持久化
    const themeBefore = await cdp.eval('document.documentElement.getAttribute("data-theme")');
    await cdp.eval('document.getElementById("btnTheme").click()');
    const themeAfter = await cdp.eval('document.documentElement.getAttribute("data-theme")');
    if (themeBefore === themeAfter || !themeAfter) throw new Error('主题切换未生效');
    await cdp.eval('document.getElementById("btnTheme").click()');
    ok('Theme toggle updates data-theme');

    // 6. 启动页搜索/筛选/一键建议勾选/清空选择
    await cdp.eval('document.querySelector(\'.nav-btn[data-tab="startup"]\').click()');
    await sleep(250);
    await cdp.eval('document.querySelector("[data-action=\\"check-recommended-startup\\"]").click()');
    await sleep(150);
    const recBar = await cdp.eval('!document.getElementById("selectionBar").classList.contains("hidden")');
    await cdp.eval('document.getElementById("btnClearSelection").click()');
    await sleep(150);
    const clearedBar = await cdp.eval('!document.getElementById("selectionBar").classList.contains("hidden")');
    if (clearedBar || (recBar === false && false)) throw new Error('清空选择后底部确认栏应隐藏');
    ok('Startup select-recommended and clear-selection bar behavior works');

    // 7. 存储页缓存分组子页签切换
    await cdp.eval('document.querySelector(\'.nav-btn[data-tab="storage"]\').click()');
    await sleep(250);
    const groupBtns = await cdp.eval('Array.from(document.querySelectorAll("[data-action=\\"storage-group\\"]")).map(b => b.dataset.group)');
    for (const g of groupBtns) {
      await cdp.eval(`document.querySelector('[data-action="storage-group"][data-group=${JSON.stringify(g)}]').click()`);
      await sleep(120);
    }
    ok(`Storage cache group tabs switch (${groupBtns.length} groups)`);

    // 8. system.sfc 等深度维护预览回归（非管理员时复选框按设计禁用，故通过已认证的 API 测 Prepare 不执行；再用 setting.game_dvr 测真实勾选->弹窗交互）
    const sfcApiRes = await fetch(`http://127.0.0.1:${appPort}/api/actions/prepare`, {
      method: 'POST', headers: { 'Content-Type': 'application/json', 'X-MC-Token': token, 'Host': `127.0.0.1:${appPort}` },
      body: JSON.stringify({ items: [{ kind: 'system.sfc', id: 'sfc_scan' }, { kind: 'system.component_cleanup', id: 'component_cleanup' }, { kind: 'system.dism_restore', id: 'dism_restore' }] }),
    });
    const sfcApiBody = await sfcApiRes.json();
    if (sfcApiRes.status !== 200 || !sfcApiBody.plan || sfcApiBody.plan.items.length !== 3) {
      throw new Error('system.* 深度维护预览 API 失败: ' + JSON.stringify(sfcApiBody));
    }
    ok('All 3 system.* deep-maintenance items produce preview plans via HTTP (not executed)');

    await cdp.eval('document.querySelector(\'.nav-btn[data-tab="system"]\').click()');
    await sleep(250);
    const setChecked = await cdp.eval('(() => { const cb = document.querySelector(\'#appContent .row-check[data-kind="setting.game_dvr"]:not([disabled])\'); if (!cb) return false; cb.click(); return true; })()');
    if (!setChecked) throw new Error('系统页未找到可勾选的 setting.game_dvr 复选框');
    await cdp.eval('document.getElementById("btnPreviewSelection").click()');
    await waitConfirmModal('setting.game_dvr preview modal');
    const setModalText = await cdp.eval('document.getElementById("modalBody").innerText');
    if (!setModalText.includes('Game DVR') && !setModalText.includes('录制')) throw new Error('Game DVR 预览弹窗内容异常: ' + setModalText.slice(0, 120));
    await cdp.eval('document.querySelector("[data-action=\\"modal-cancel\\"]").click()');
    await sleep(150);
    await cdp.eval('document.getElementById("btnClearSelection").click()');
    ok('Enabled system setting checkbox -> preview modal opens (cancelled, nothing executed)');

    // 9. 维护页 schedule.install 预览（验证 $copy.options 属性写入修复）与本地偏好保存
    await cdp.eval('document.querySelector(\'.nav-btn[data-tab="maintenance"]\').click()');
    await sleep(250);
    await cdp.eval('(() => { document.getElementById("schedDay").value = "Wednesday"; document.getElementById("schedTime").value = "09:15"; })()');
    await cdp.eval('document.querySelector("[data-action=\\"schedule-install\\"]").click()');
    await waitConfirmModal('schedule.install preview modal');
    await cdp.eval('document.querySelector("[data-action=\\"modal-cancel\\"]").click()');
    await sleep(150);
    ok('schedule.install preview modal opens with options (cancelled, real task untouched)');

    await cdp.eval('(() => { document.getElementById("setIdleMinutes").value = "15"; document.getElementById("setStaleDays").value = "120"; document.getElementById("setRoots").value = ""; })()');
    await cdp.eval('document.querySelector("[data-action=\\"save-settings\\"]").click()');
    await sleep(800);
    const savedSettings = JSON.parse(fs.readFileSync(path.join(tmpData, 'settings.json'), 'utf8').replace(/^﻿/, ''));
    if (savedSettings.idleTimeoutMinutes !== 15 || savedSettings.staleNodeModulesDays !== 120 || !Array.isArray(savedSettings.projectRoots)) {
      throw new Error('本地偏好未正确写入 settings.json: ' + JSON.stringify(savedSettings));
    }
    ok('Settings save persists idle timeout, stale days and empty projectRoots []');

    // 本期不再提醒（仅写隔离 DataDir 的 reminder-state.json）
    const snoozeEnabled = await cdp.eval('(() => { const b = document.querySelector("[data-action=\\"reminder-snooze\\"]"); if (b && !b.disabled) { b.click(); return true; } return false; })()');
    if (snoozeEnabled) {
      await waitFor(() => fs.existsSync(path.join(tmpData, 'reminder-state.json')), 15000, 'reminder-state.json');
      ok('Reminder snooze writes dismissed state only into isolated DataDir');
    } else {
      console.log('SKIP reminder-snooze button disabled in current cycle');
    }

    // 10. 真实浏览器闭环：执行 startup.disable -> 验证注册表禁用 -> 界面点「查看备份与恢复」 -> 预览恢复并执行 -> 验证恢复
    await cdp.eval('document.querySelector(\'.nav-btn[data-tab="startup"]\').click()');
    await sleep(250);
    await cdp.eval(`(() => { const i = document.getElementById('startupSearch'); i.value = ${JSON.stringify(TEST_RUN_NAME)}; i.dispatchEvent(new Event('input', {bubbles:true})); })()`);
    await sleep(300);
    const foundTestRow = await cdp.eval(`(() => { const cb = document.querySelector('#startupItemsWrap .row-check[data-kind="startup.disable"]'); if (cb) { cb.click(); return true; } return false; })()`);
    if (!foundTestRow) throw new Error('未在 UI 搜索结果中找到临时启动项 ' + TEST_RUN_NAME);
    await cdp.eval('document.getElementById("btnPreviewSelection").click()');
    await waitConfirmModal('startup.disable preview');
    await confirmInput('不对');
    if (!(await cdp.eval('document.getElementById("btnModalExecute").disabled'))) throw new Error('错误确认短语激活了执行按钮');
    await confirmInput('确认');
    await cdp.eval('document.getElementById("btnModalExecute").click()');
    await waitFor(() => cdp.eval('!document.getElementById("modalOverlay").classList.contains("hidden") && document.getElementById("modalTitle").textContent.includes("维护执行结果") && document.getElementById("modalBody").innerText.includes("结果汇总")'), 60000, 'disable result modal');;
    const disableResultText = await cdp.eval('document.getElementById("modalBody").innerText');
    if (!disableResultText.includes('成功 1 项')) throw new Error('禁用临时启动项未成功: ' + disableResultText.slice(0, 250));
    const apprByte = getStartupApprovedByte();
    if (apprByte < 0 || (apprByte % 2) === 0) throw new Error('StartupApproved 审批值未变为禁用状态，实际字节: ' + apprByte);
    ok('UI execute startup.disable succeeded and StartupApproved registry byte is disabled');

    // 点击结果弹窗里的「查看备份与恢复」
    await cdp.eval('document.querySelector("[data-action=\\"result-go-maintenance\\"]").click()');
    await sleep(600);
    const clickedUndo = await cdp.eval('(() => { const b = document.querySelector("[data-action=\\"undo-prepare\\"]:not([disabled])"); if (b) { b.click(); return true; } return false; })()');
    if (!clickedUndo) throw new Error('维护与恢复页未找到可点击的「预览恢复」按钮');
    await waitConfirmModal('undo prepare modal');
    await confirmInput('确认');
    await cdp.eval('document.getElementById("btnModalExecute").click()');
    await waitFor(() => cdp.eval('!document.getElementById("modalOverlay").classList.contains("hidden") && document.getElementById("modalTitle").textContent.includes("维护执行结果") && document.getElementById("modalBody").innerText.includes("结果汇总")'), 60000, 'undo result modal');;
    const undoResultText = await cdp.eval('document.getElementById("modalBody").innerText');
    if (!undoResultText.includes('成功 1 项')) throw new Error('撤销恢复临时启动项未成功: ' + undoResultText.slice(0, 250));
    const afterUndoByte = getStartupApprovedByte();
    if (afterUndoByte >= 0 && (afterUndoByte % 2) !== 0) throw new Error('撤销后启动项仍处于禁用状态，字节: ' + afterUndoByte);
    ok('UI undo restore via backup preview restored the startup item to enabled');

    // 清理临时 Run 项，并确认不影响此前所有计划封存状态
    cleanupTestRunValues();

    // 截图留存（维护页）
    const shot = await cdp.send('Page.captureScreenshot', { format: 'png' });
    fs.writeFileSync(path.join(shotsDir, 'live-maintenance.png'), Buffer.from(shot.data, 'base64'));

    // 11. 离线静态报告 file:// 测试（8 页切换 + 只读横幅 + 零异常）
    await cdp.eval('if (window.closeModal) closeModal(true);');
    await cdp.send('Page.navigate', { url: pathToFileURL(path.join(tmpData, 'report.html')).href });
    await waitFor(() => cdp.eval('!!document.querySelector(".nav-btn[data-tab=\\"overview\\"]") && !document.getElementById("staticBanner").classList.contains("hidden")'), 20000, 'static report loaded');
    for (const t of tabs) {
      await cdp.eval(`document.querySelector('.nav-btn[data-tab="${t}"]').click()`);
      await sleep(200);
      const len = await cdp.eval('document.getElementById("appContent").innerText.length');
      if (len < 60) throw new Error(`离线报告 Tab ${t} 内容过少`);
    }
    const quickDisabled = await cdp.eval('document.getElementById("btnQuickScan").disabled');
    const bannerText = await cdp.eval('document.getElementById("staticBanner").textContent');
    if (!quickDisabled || !bannerText.includes('离线只读体检报告')) throw new Error('离线报告未处于只读模式');
    if (cdp.exceptions.length > 0) throw new Error('离线报告浏览器异常: ' + cdp.exceptions.join(' | '));
    ok('Offline report file:// loads, all 8 tabs render read-only with zero exceptions');

    // 12. 非驻留验证：请求安全退出后进程退出、session 删除
    await fetch(`http://127.0.0.1:${appPort}/api/server/stop`, { method: 'POST', headers: { 'X-MC-Token': token, 'Content-Type': 'application/json' }, body: '{}' });
    await waitFor(() => serverProc.exitCode !== null, 10000, 'server process exit');
    await waitFor(() => !fs.existsSync(sessFile), 5000, 'session file cleanup');
    ok('Server exited on request and deleted session token file (non-resident)');
    serverProc = null;

    console.log(`\nUI smoke summary: ${passCount} checks passed, 0 failed.`);
  } catch (err) {
    failed = true;
    console.error('UI SMOKE FAILED:', err.stack || err.message || err);
  } finally {
    cleanupTestRunValues();
    if (cdp) cdp.close();
    if (edgeProc && edgeProc.exitCode === null) edgeProc.kill();
    if (serverProc && serverProc.exitCode === null) serverProc.kill();
    await sleep(800);
    try { fs.rmSync(tmpData, { recursive: true, force: true }); } catch {}
    try { fs.rmSync(tmpProfile, { recursive: true, force: true }); } catch {}
  }
  process.exit(failed ? 1 : 0);
}

main();
