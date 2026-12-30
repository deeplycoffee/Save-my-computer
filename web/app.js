/* 个人电脑维护中心 —— 纯原生 JS（零 CDN 依赖，支持在线面板与离线只读报告两种模式） */
(function () {
  'use strict';

  const params = new URLSearchParams(window.location.search);
  let token = params.get('token') || '';
  try {
    if (token) sessionStorage.setItem('pcm_token', token);
    else token = sessionStorage.getItem('pcm_token') || '';
  } catch (e) { /* sessionStorage 不可用时忽略 */ }
  if (params.has('token') && window.history && window.history.replaceState) {
    window.history.replaceState({}, '', window.location.pathname);
  }

  const STATIC = window.__STATIC_REPORT__ || null;
  const IS_STATIC = !!STATIC;

  const state = {
    tab: 'overview',
    snapshot: STATIC || null,
    catalog: { settings: [], schedule: null, bundles: [], audit: [], isAdmin: false },
    settings: { idleTimeoutMinutes: 10, projectRoots: [], staleNodeModulesDays: 90, scheduleDay: 'Sunday', scheduleTime: '20:00' },
    selected: new Map(),
    highlightKeys: new Set(),
    startupSearch: '', startupFilter: 'all',
    serviceSearch: '', serviceFilter: 'auto',
    taskSearch: '', taskFilter: 'enabled',
    storageGroup: 'all',
    softwareSearch: '', softwarePublisher: '',
    scanning: false,
    modalBusy: false,
    activePlan: null,
    activePlanMode: 'action',
    lastFocus: null
  };

  const TABS = {
    overview: ['总览', '健康评分、关键瓶颈、优先处理建议与历史趋势'],
    performance: ['性能与硬件', 'CPU、内存插槽、显卡、物理盘健康与电源/虚拟内存状态'],
    startup: ['启动与后台', '区分已启用与已禁用的自启动，以及第三方服务和非系统计划任务'],
    changes: ['变化追踪', '对比首次基线与上次体检：新增软件、版本升级、自启与后台变化'],
    storage: ['存储与缓存', '只清理白名单缓存与闲置 node_modules；个人文件只展示不自动删除'],
    system: ['系统与安全', '防护、更新、驱动、崩溃日志、网络与可确认的系统设置项'],
    software: ['已装软件', '已安装程序清单与有限的预装消费者应用管理'],
    maintenance: ['维护与恢复', '每周体检提醒、备份撤销、审计日志与本地偏好设置']
  };

  function arr(v) {
    if (v === null || v === undefined) return [];
    return Array.isArray(v) ? v : [v];
  }
  function esc(s) {
    return String(s === null || s === undefined ? '' : s)
      .replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;')
      .replace(/"/g, '&quot;').replace(/'/g, '&#39;');
  }
  function fmtGB(gb, digits) {
    if (gb === null || gb === undefined || isNaN(Number(gb))) return '—';
    const n = Number(gb);
    return n.toFixed(digits === undefined ? (n >= 100 ? 1 : 2) : digits);
  }
  function fmtBytes(b) {
    const n = Number(b || 0);
    if (!isFinite(n) || n <= 0) return '0 B';
    const units = ['B', 'KB', 'MB', 'GB', 'TB'];
    let i = 0; let v = n;
    while (v >= 1024 && i < units.length - 1) { v /= 1024; i++; }
    return (v >= 100 || i === 0 ? v.toFixed(0) : v.toFixed(1)) + ' ' + units[i];
  }
  function short(s, n) {
    const t = String(s || '');
    const lim = n || 80;
    return t.length > lim ? t.slice(0, lim) + '…' : t;
  }
  function badge(text, kind) {
    return '<span class="badge badge-' + (kind || 'muted') + '">' + esc(text) + '</span>';
  }
  function sevBadge(sev) {
    if (sev === 'critical') return badge('严重', 'crit');
    if (sev === 'warn') return badge('警告', 'warn');
    if (sev === 'info') return badge('建议', 'info');
    return badge('良好', 'good');
  }
  function riskBadge(r) {
    if (r === 'high') return badge('高风险', 'crit');
    if (r === 'medium') return badge('需核对', 'warn');
    return badge('低风险', 'good');
  }
  function impactBadge(i) {
    if (i === 'high') return badge('高影响', 'crit');
    if (i === 'medium') return badge('中影响', 'warn');
    return badge('低影响', 'good');
  }
  function recBadge(r) {
    if (r === 'disable') return badge('建议关闭', 'warn');
    if (r === 'keep') return badge('建议保留', 'good');
    return badge('按需决定', 'info');
  }
  function yesNo(b) { return b ? '是' : '否'; }

  function toast(msg, kind, ms) {
    const box = document.getElementById('toastBox');
    if (!box) return;
    const el = document.createElement('div');
    el.className = 'toast ' + (kind || '');
    el.textContent = msg;
    box.appendChild(el);
    setTimeout(() => { if (el.parentNode) el.parentNode.removeChild(el); }, ms || 4200);
  }

  async function api(path, body, method) {
    if (IS_STATIC) {
      toast('当前是离线只读报告。请双击项目目录中的「维护中心.cmd」打开交互面板执行操作。', 'error', 5500);
      throw new Error('离线报告为只读模式');
    }
    const opts = {
      method: method || (body === null ? 'GET' : 'POST'),
      headers: { 'X-MC-Token': token }
    };
    if (body !== null && opts.method !== 'GET') {
      opts.headers['Content-Type'] = 'application/json';
      opts.body = JSON.stringify(body);
    }
    const resp = await fetch(path, opts);
    let data = null;
    try { data = await resp.json(); } catch (e) { throw new Error('服务器响应异常（HTTP ' + resp.status + '）'); }
    if (!resp.ok || data.ok === false) {
      throw new Error(data.error || ('请求失败 HTTP ' + resp.status));
    }
    return data;
  }

  function selectionKey(kind, id) { return String(kind) + '|' + String(id); }
  function selectedCountByPrefix(prefix) {
    let c = 0;
    state.selected.forEach((v, k) => { if (k.startsWith(prefix)) c++; });
    return c;
  }

  function rowCheckHtml(kind, id, enabled, blockReason) {
    const key = selectionKey(kind, id);
    const checked = state.selected.has(key);
    const disabled = enabled === false;
    const cls = checked ? 'selected-row' : '';
    return {
      trClass: cls,
      cell: '<input type="checkbox" class="checkbox row-check" data-kind="' + esc(kind) + '" data-id="' + esc(id) + '" ' +
        (checked ? 'checked ' : '') + (disabled ? 'disabled ' : '') +
        (blockReason ? 'title="' + esc(blockReason) + '" ' : '') + 'aria-label="选择此项维护">'
    };
  }

  function selBarVisible() {
    const bar = document.getElementById('selectionBar');
    if (!bar) return;
    const n = state.selected.size;
    bar.classList.toggle('hidden', n === 0 || IS_STATIC);
    if (n === 0) return;
    document.getElementById('selectionCount').textContent = '已选择 ' + n + ' 项维护动作';
    const parts = [];
    const map = [
      ['cleanup|', '缓存清理'], ['nodemodules|', 'node_modules'], ['startup.', '自启'],
      ['service.', '服务'], ['task.', '计划任务'], ['setting.', '系统设置'], ['system.', '深度维护'],
      ['appx.', '应用卸载'], ['process.', '关闭进程'], ['schedule.', '提醒设置']
    ];
    map.forEach(([p, label]) => {
      const c = selectedCountByPrefix(p);
      if (c > 0) parts.push(label + ' ' + c);
    });
    document.getElementById('selectionSummary').textContent = parts.join(' · ') + '（全部默认不勾选，下一步可逐项核对）';
  }

  function clearSelection() {
    state.selected.clear();
    document.querySelectorAll('.row-check').forEach(cb => { cb.checked = false; const tr = cb.closest('tr'); if (tr) tr.classList.remove('selected-row'); });
    selBarVisible();
  }

  function switchTab(tab) {
    if (!TABS[tab]) return;
    state.tab = tab;
    document.querySelectorAll('.nav-btn').forEach(b => b.classList.toggle('active', b.dataset.tab === tab));
    renderCurrentTab();
    window.scrollTo({ top: 0, behavior: 'smooth' });
  }

  function renderNavBadges() {
    const s = state.snapshot;
    const b1 = document.getElementById('navStartupBadge');
    const b2 = document.getElementById('navChangeBadge');
    if (!s) { b1.classList.add('hidden'); b2.classList.add('hidden'); return; }
    const recN = Number((s.startup && s.startup.recommendedDisableCount) || 0);
    b1.textContent = recN;
    b1.classList.toggle('hidden', recN === 0);
    const chN = Number((s.diff && s.diff.counts && s.diff.counts.previousNewTotal) || 0);
    b2.textContent = chN;
    b2.classList.toggle('hidden', chN === 0);
  }

  function renderCurrentTab() {
    const meta = TABS[state.tab] || TABS.overview;
    document.getElementById('pageTitle').textContent = meta[0];
    document.getElementById('pageSubtitle').textContent = meta[1];
    renderNavBadges();
    const root = document.getElementById('appContent');
    if (!state.snapshot) {
      root.innerHTML = '<div class="card hero-card"><div><h2 style="margin-top:0">尚未生成体检快照</h2><p class="muted">点击右上角「快速体检」开始第一次完整体检。体检过程完全只读，约需 20~50 秒。</p><button class="btn btn-primary" data-action="start-scan" data-deep="false">立即开始体检</button></div></div>';
      return;
    }
    const fn = renderers[state.tab] || renderOverview;
    root.innerHTML = fn();
    selBarVisible();
  }

  function donutSvg(score, color) {
    const r = 53;
    const c = (2 * Math.PI * r).toFixed(2);
    const off = ((1 - Math.max(0, Math.min(100, score)) / 100) * Number(c)).toFixed(2);
    return '<svg width="130" height="130" viewBox="0 0 130 130" aria-label="健康评分">' +
      '<circle cx="65" cy="65" r="' + r + '" fill="none" stroke="var(--border)" stroke-width="11"/>' +
      '<circle cx="65" cy="65" r="' + r + '" fill="none" stroke="' + color + '" stroke-width="11" stroke-linecap="round" stroke-dasharray="' + c + '" stroke-dashoffset="' + off + '" transform="rotate(-90 65 65)"/>' +
      '</svg>';
  }

  function trendSvg(history) {
    const list = arr(history);
    if (list.length < 2) {
      return '<div class="alert-box info">目前只有 ' + list.length + ' 次体检记录。定期手动体检后，这里会显示健康评分与可用内存趋势曲线。</div>';
    }
    const W = 640, H = 210, L = 38, R = 38, T = 20, B = 38;
    const iw = W - L - R, ih = H - T - B;
    const maxMem = Math.max(8, ...list.map(h => Number(h.availableGB || 0))) * 1.1;
    const x = i => L + (list.length === 1 ? 0 : (i / (list.length - 1)) * iw);
    const yScore = v => T + (1 - Math.max(0, Math.min(100, Number(v || 0))) / 100) * ih;
    const yMem = v => T + (1 - Math.min(maxMem, Number(v || 0)) / maxMem) * ih;
    const pts1 = list.map((h, i) => x(i).toFixed(1) + ',' + yScore(h.score).toFixed(1)).join(' ');
    const pts2 = list.map((h, i) => x(i).toFixed(1) + ',' + yMem(h.availableGB).toFixed(1)).join(' ');
    let grid = '';
    [0, 25, 50, 75, 100].forEach(v => {
      const y = yScore(v).toFixed(1);
      grid += '<line x1="' + L + '" y1="' + y + '" x2="' + (W - R) + '" y2="' + y + '" stroke="var(--border)" stroke-dasharray="3,4"/>' +
        '<text x="4" y="' + (Number(y) + 4) + '" font-size="10" fill="var(--muted)">' + v + '</text>';
    });
    let labels = '';
    const step = Math.max(1, Math.ceil(list.length / 6));
    list.forEach((h, i) => {
      if (i % step === 0 || i === list.length - 1) {
        const lbl = String(h.time || '').slice(5, 16);
        labels += '<text x="' + x(i).toFixed(1) + '" y="' + (H - 12) + '" text-anchor="middle" font-size="10" fill="var(--muted)">' + esc(lbl) + '</text>';
      }
    });
    const last = list[list.length - 1];
    return '<svg viewBox="0 0 ' + W + ' ' + H + '" width="100%" height="210" role="img" aria-label="健康趋势图">' +
      grid + '<polyline fill="none" stroke="#2563eb" stroke-width="2.5" points="' + pts1 + '"/>' +
      '<polyline fill="none" stroke="#10b981" stroke-width="2.5" stroke-dasharray="5,3" points="' + pts2 + '"/>' +
      labels +
      '<text x="' + L + '" y="14" font-size="11" fill="#2563eb">— 健康评分（左轴）</text>' +
      '<text x="' + (L + 150) + '" y="14" font-size="11" fill="#10b981">--- 可用内存 GB（峰值 ' + fmtGB(maxMem, 1) + '）</text>' +
      '<circle cx="' + x(list.length - 1) + '" cy="' + yScore(last.score) + '" r="4" fill="#2563eb"/>' +
      '</svg>';
  }

  function quickToolButtons() {
    const tools = [
      ['taskmgr', '任务管理器'], ['startup', '启动应用设置'], ['storage', '存储感知设置'],
      ['windowsUpdate', 'Windows 更新'], ['security', '安全中心'], ['dfrgui', '磁盘优化']
    ];
    return '<div class="toolbar">' + tools.map(([t, label]) => '<button class="btn btn-sm" data-action="open-tool" data-tool="' + t + '">' + esc(label) + '</button>').join('') + '</div>';
  }

  function recCardHtml(r, idx) {
    const sevCls = r.severity === 'critical' ? 'critical' : (r.severity === 'warn' ? 'warn' : 'info');
    const refs = arr(r.actionRefs).filter(a => a && a.kind && a.id);
    let btns = '';
    if (refs.length > 0) {
      btns += '<button class="btn btn-sm btn-primary" data-action="preview-refs" data-idx="' + idx + '">预览建议维护项（需确认）</button>';
      btns += '<button class="btn btn-sm" data-action="locate-refs" data-idx="' + idx + '">在列表中定位</button>';
    }
    const steps = arr(r.manualSteps);
    const stepHtml = steps.length > 0
      ? '<details class="small"><summary class="muted" style="cursor:pointer">查看手动处理步骤（' + steps.length + '）</summary><ol class="rec-steps">' + steps.map(s => '<li>' + esc(s) + '</li>').join('') + '</ol></details>'
      : '';
    return '<div class="card rec-card ' + sevCls + '">' +
      '<div>' + sevBadge(r.severity) + ' ' + badge(r.category || '系统', 'muted') + '</div>' +
      '<div class="rec-title">' + esc(r.title) + '</div>' +
      '<div class="rec-detail">' + esc(r.detail) + '</div>' +
      (r.evidence ? '<div class="rec-evidence">' + esc(r.evidence) + '</div>' : '') +
      (btns ? '<div class="toolbar" style="margin-bottom:4px">' + btns + '</div>' : '') + stepHtml + '</div>';
  }

  function renderOverview() {
    const s = state.snapshot;
    const m = s.hardware.memory;
    const cpu = s.performance.cpu;
    const sysD = arr(s.disks.logical).find(d => d.drive === (s.systemDrive || '')) || arr(s.disks.logical)[0] || {};
    const score = Number(s.diagnostics.score || 0);
    const scoreColor = score >= 85 ? 'var(--good)' : (score >= 65 ? 'var(--warn)' : 'var(--crit)');
    const memUsedPct = Math.round(m.usedPercent);
    const memBarCls = m.availablePercent < 10 ? 'crit' : (m.availablePercent < 20 ? 'warn' : 'good');
    const diskBarCls = sysD.freePercent < 10 ? 'crit' : (sysD.freePercent < 20 ? 'warn' : 'good');

    const kpis =
      '<div class="grid grid-4">' +
        '<div class="card"><div class="kpi-label">可用物理内存</div><div class="kpi-value">' + fmtGB(m.availableGB) + ' <span class="small muted">/ ' + fmtGB(m.totalGB, 1) + ' GB</span></div>' +
          '<div class="progress"><div class="progress-bar ' + memBarCls + '" style="width:' + Math.min(100, memUsedPct) + '%"></div></div>' +
          '<div class="small muted">已用 ' + memUsedPct + '% · 提交内存 ' + m.commitPercent + '% · 压缩工作集 ' + (m.compressedMB || 0) + ' MB</div></div>' +
        '<div class="card"><div class="kpi-label">CPU 与电源</div><div class="kpi-value">' + (cpu.loadPercent !== null && cpu.loadPercent !== undefined ? cpu.loadPercent + '%' : '—') + '</div>' +
          '<div class="small muted">' + esc(cpu.physicalCores) + ' 核 ' + esc(cpu.logicalProcessors) + ' 线程 · ' + esc(s.hardware.power.activeSchemeName || '') + '</div></div>' +
        '<div class="card"><div class="kpi-label">系统盘剩余空间</div><div class="kpi-value">' + fmtGB(sysD.freeGB, 1) + ' <span class="small muted">GB</span></div>' +
          '<div class="progress"><div class="progress-bar ' + diskBarCls + '" style="width:' + Math.max(0, 100 - Number(sysD.freePercent || 0)) + '%"></div></div>' +
          '<div class="small muted">剩余 ' + sysD.freePercent + '% · 共 ' + sysD.totalGB + ' GB</div></div>' +
        '<div class="card"><div class="kpi-label">自启动与后台变化</div><div class="kpi-value">' + s.startup.enabledCount + ' <span class="small muted">项自启启用</span></div>' +
          '<div class="small muted">建议关闭自启 ' + s.startup.recommendedDisableCount + ' 项 · 相对首次新增 ' + s.diff.counts.baselineNewTotal + ' 项</div></div>' +
      '</div>';

    const recs = arr(s.diagnostics.recommendations);
    const recHtml = recs.length
      ? '<div class="grid grid-2">' + recs.map((r, i) => recCardHtml(r, i)).join('') + '</div>'
      : '<div class="alert-box info">本次体检没有发现需要特别告警的指标。继续保持每周体检与每周重启的习惯即可。</div>';

    const maxWs = Math.max(1, ...arr(s.performance.topMemory).map(p => Number(p.workingSetMB || 0)));
    const bars = arr(s.performance.topMemory).slice(0, 12).map(p => {
      const w = Math.min(100, (Number(p.workingSetMB || 0) / maxWs) * 100);
      const totalPct = Math.round((Number(p.workingSetMB || 0) / Math.max(1, m.totalGB * 1024)) * 1000) / 10;
      return '<div class="hbar-row"><div class="nowrap" title="' + esc(p.path || p.name) + '"><strong>' + esc(p.name) + '</strong> <span class="muted">×' + p.processCount + '</span></div>' +
        '<div class="hbar-track"><div class="hbar-fill" style="width:' + w.toFixed(1) + '%"></div></div>' +
        '<div class="nowrap" style="text-align:right">' + Math.round(p.workingSetMB) + ' MB (' + totalPct + '%)</div></div>';
    }).join('');

    return '<div class="card hero-card">' +
      '<div class="gauge-wrap">' + donutSvg(score, scoreColor) + '<div class="gauge-center"><div class="gauge-num">' + score + '</div><div class="gauge-grade">' + esc(s.diagnostics.grade) + '</div></div></div>' +
      '<div style="flex:1;min-width:240px"><h2 style="margin:0 0 8px">' + esc(s.computer.osName) + ' · ' + esc(s.hardware.cpuName || cpu.name) + '</h2>' +
      '<p class="muted" style="margin:0 0 8px;line-height:1.6">' + esc(s.computer.manufacturer + ' ' + s.computer.model) + ' · Build ' + esc(s.computer.build) + '<br>上次内核启动：' + esc(s.computer.lastBoot) + '（约 ' + s.computer.uptimeDays + ' 天前） · 本次采集用时 ' + s.durationSeconds + ' 秒</p>' +
      '<div>' + badge(s.isAdmin ? '当前面板拥有管理员权限' : '当前普通用户权限（部分系统操作需管理员面板）', s.isAdmin ? 'good' : 'info') +
      (s.systemHealth.pendingReboot.isPending ? ' ' + badge('存在挂起重启', 'warn') : '') + '</div></div></div>' +
      kpis +
      '<div class="section-title">优先关注与处理建议 <span class="muted small">（带维护按钮的建议也只会打开确认弹窗，绝不直接执行）</span></div>' + recHtml +
      '<div class="grid grid-2" style="margin-top:16px">' +
        '<div class="card"><div class="card-header"><h3 class="card-title">内存占用 Top 12（按程序名合计）</h3><span class="small muted">占比=占物理内存比例，共享内存可能重复计算</span></div>' + bars + '</div>' +
        '<div class="card"><div class="card-header"><h3 class="card-title">健康评分与可用内存趋势</h3><span class="small muted">最近 30 次记录</span></div>' + trendSvg(s.history) + '</div>' +
      '</div>' +
      '<div class="card" style="margin-top:16px"><div class="card-header"><h3 class="card-title">内置 Windows 工具快捷入口</h3><span class="small muted">仅打开系统原生界面，由你在系统界面中自行决定</span></div>' + quickToolButtons() + '</div>';
  }

  function renderPerformance() {
    const s = state.snapshot;
    const m = s.hardware.memory;
    const c = s.performance.cpu;
    const pw = s.hardware.power;
    const vbsLabel = (s.systemHealth.vbs && s.systemHealth.vbs.status === 2) ? '正在运行' : ((s.systemHealth.vbs && s.systemHealth.vbs.status === 1) ? '已启用未运行' : '未运行');
    const modsRows = arr(m.modules).map(x => '<tr><td>' + esc(x.locator) + '</td><td>' + x.capacityGB + ' GB</td><td>' + x.speed + ' / ' + x.configuredSpeed + '</td><td>' + esc(x.manufacturer) + '</td><td class="mono">' + esc(x.partNumber) + '</td></tr>').join('');
    const gpuRows = arr(s.hardware.gpus).map(g => '<tr><td class="strong">' + esc(g.name) + '</td><td class="mono">' + esc(g.driverVersion) + '</td><td>' + esc(g.driverDate) + '</td><td>' + (g.adapterRamGB ? g.adapterRamGB + ' GB' : '—') + '</td><td>' + (g.currentHorizontal ? g.currentHorizontal + '×' + g.currentVertical + ' @' + g.refreshRate + 'Hz' : '—') + '</td><td>' + esc(g.status) + '</td></tr>').join('');
    const physRows = arr(s.disks.physical).map(d => '<tr><td class="strong">' + esc(d.friendlyName) + '</td><td>' + esc(d.mediaType) + ' / ' + esc(d.busType) + '</td><td>' + d.sizeGB + ' GB</td><td>' + (d.healthStatus === 'Healthy' ? badge('健康', 'good') : badge(d.healthStatus || '未知', 'warn')) + '</td><td>' + (d.temperatureC !== null && d.temperatureC !== undefined ? d.temperatureC + '°C' : '—') + '</td><td>' + (d.wear !== null && d.wear !== undefined ? d.wear + '%' : '—') + '</td><td>' + (d.powerOnHours !== null && d.powerOnHours !== undefined ? Math.round(d.powerOnHours) + 'h' : '—') + '</td></tr>').join('');
    const logicalCards = arr(s.disks.logical).map(d => {
      const cls = d.freePercent < 10 ? 'crit' : (d.freePercent < 20 ? 'warn' : 'good');
      return '<div class="card"><div class="kpi-label">盘符 ' + esc(d.drive) + ' ' + esc(d.label ? '(' + d.label + ')' : '') + ' · ' + esc(d.fs) + '</div>' +
        '<div class="kpi-value">' + fmtGB(d.freeGB, 1) + ' <span class="small muted">GB 可用</span></div>' +
        '<div class="progress"><div class="progress-bar ' + cls + '" style="width:' + (100 - Number(d.freePercent || 0)) + '%"></div></div>' +
        '<div class="small muted">剩余 ' + d.freePercent + '% · 总计 ' + d.totalGB + ' GB</div></div>';
    }).join('');

    const closableRows = arr(s.performance.closableApps).map(p => {
      const rc = rowCheckHtml('process.close', p.id, true);
      return '<tr class="' + rc.trClass + '"><td>' + rc.cell + '</td><td class="strong">' + esc(p.processName) + '</td><td>' + p.pid + '</td><td>' + p.workingSetMB + ' MB</td><td class="mono small">' + esc(p.windowTitle || '(无标题)') + '</td></tr>';
    }).join('');

    return '<div class="grid grid-2">' +
      '<div class="card"><h3 class="card-title">内存详情与升级评估</h3><dl class="kv-list" style="margin-top:12px">' +
        '<dt>物理内存</dt><dd>' + fmtGB(m.totalGB) + ' GB（可用 ' + fmtGB(m.availableGB) + ' GB / ' + m.availablePercent + '%）</dd>' +
        '<dt>提交内存 (Commit)</dt><dd>' + m.commitUsedGB + ' / ' + m.commitLimitGB + ' GB（' + m.commitPercent + '%）</dd>' +
        '<dt>内存压缩工作集</dt><dd>' + m.compressedMB + ' MB</dd>' +
        '<dt>插槽</dt><dd>已用 ' + m.slotsUsed + ' / ' + m.slotsTotal + ' 槽 · 系统报告最大约 ' + m.maxCapacityGB + ' GB</dd></dl>' +
        '<div class="alert-box info" style="margin-top:12px"><strong>升级建议：</strong>' + esc(m.upgradeAdvice) + '</div>' +
        '<div class="table-wrap"><table class="data-table"><thead><tr><th>插槽</th><th>容量</th><th>标称/运行频率</th><th>厂商</th><th>型号</th></tr></thead><tbody>' + modsRows + '</tbody></table></div></div>' +
      '<div class="card"><h3 class="card-title">CPU、虚拟内存与性能特性</h3><dl class="kv-list" style="margin-top:12px">' +
        '<dt>处理器</dt><dd>' + esc(c.name) + '</dd>' +
        '<dt>核心 / 线程</dt><dd>' + c.physicalCores + ' 核 / ' + c.logicalProcessors + ' 线程 · 采样负载 ' + c.loadPercent + '%</dd>' +
        '<dt>频率</dt><dd>当前 ' + c.currentClockMHz + ' MHz / 标称最大 ' + c.maxClockMHz + ' MHz（瞬时值受负载与电源策略影响）</dd>' +
        '<dt>活动电源计划</dt><dd>' + esc(pw.activeSchemeName) + '</dd>' +
        '<dt>分页文件自动管理</dt><dd>' + badge(yesNo(pw.pagefileAutoManaged), pw.pagefileAutoManaged ? 'good' : 'warn') + '</dd>' +
        '<dt>分页文件用量</dt><dd>' + arr(pw.pagefiles).map(p => esc(p.name) + '：峰值 ' + p.peakUsageMB + ' MB / 分配 ' + p.allocatedMB + ' MB').join('<br>') + '</dd>' +
        '<dt>游戏模式 / Game DVR</dt><dd>' + badge(pw.gameModeEnabled ? '游戏模式开' : '游戏模式关', pw.gameModeEnabled ? 'good' : 'muted') + ' ' + badge(pw.gameDvrEnabled ? 'Game DVR 开' : 'Game DVR 关', pw.gameDvrEnabled ? 'warn' : 'good') + '</dd>' +
        '<dt>GPU 硬件加速调度</dt><dd>' + badge(pw.hagsEnabled ? '已开启' : '未开启/未报告', 'info') + '</dd>' +
        '<dt>VBS 虚拟化安全</dt><dd>' + badge(vbsLabel, 'info') + '</dd></dl>' +
        '<div class="alert-box warn small" style="margin-top:12px">说明：绝不建议禁用虚拟内存或定期清理注册表。VBS/HVCI 属于安全特性，部分场景有少量 CPU 开销；维护中心不会为了跑分一键关闭安全功能。若考虑关闭，请先了解安全风险后手动在 Windows 安全中心调整。</div></div>' +
    '</div>' +
    '<div class="section-title">物理磁盘健康 <span class="small muted">SMART 详情 24 小时内缓存，深度体检强制刷新</span></div>' +
    '<div class="table-wrap"><table class="data-table"><thead><tr><th>型号</th><th>介质 / 接口</th><th>容量</th><th>健康状态</th><th>温度</th><th>磨损</th><th>通电时长</th></tr></thead><tbody>' + (physRows || '<tr><td colspan="7" class="muted">未读取到物理盘健康数据（部分 USB 外接硬盘不支持 S.M.A.R.T.）</td></tr>') + '</tbody></table></div>' +
    '<div class="section-title">逻辑卷与显卡</div><div class="grid grid-3">' + logicalCards + '</div>' +
    '<div class="table-wrap" style="margin-top:12px"><table class="data-table"><thead><tr><th>显卡</th><th>驱动版本</th><th>驱动日期</th><th>显存报告值</th><th>当前显示模式</th><th>状态</th></tr></thead><tbody>' + gpuRows + '</tbody></table></div>' +
    '<div class="section-title">卡顿急救：正常关闭窗口进程 <span class="badge badge-info">仅 CloseMainWindow，不强杀</span></div>' +
    '<div class="alert-box warn">勾选你确认已经不再需要且已保存工作的软件窗口。执行时仅发送与点击窗口右上角「×」相同的关闭请求；若软件弹出保存对话框，请自行在软件中确认。</div>' +
    '<div class="table-wrap"><table class="data-table"><thead><tr><th></th><th>进程</th><th>PID</th><th>工作集</th><th>窗口标题</th></tr></thead><tbody>' + closableRows + '</tbody></table></div>';
  }

  function renderStartup() {
    return '<div class="section-title" style="margin-top:0">开机启动应用 <span class="muted small">共 ' + sTotalStartup() + ' 项，启用 ' + state.snapshot.startup.enabledCount + ' 项，已禁用 ' + state.snapshot.startup.disabledCount + ' 项</span></div>' +
      '<div class="alert-box info small">工具通过读取 Windows「StartupApproved」审批状态区分真正启用的启动项和已禁用的启动项（旧版脚本会把已禁用项也算作候选）。关闭自启动只阻止开机自动运行，不会卸载软件。涉及系统/声卡/更新/云同步的项会标为“建议保留”或“按需决定”。</div>' +
      '<div class="card"><div class="toolbar">' +
        '<input id="startupSearch" class="input search-input" placeholder="搜索名称、命令或原因…" value="' + esc(state.startupSearch) + '">' +
        '<select id="startupFilter" class="input">' +
          [['all', '全部启动项'], ['enabled', '仅启用中'], ['disabled', '仅已禁用'], ['recommended', '仅建议关闭的自启']].map(([v, l]) => '<option value="' + v + '" ' + (state.startupFilter === v ? 'selected' : '') + '>' + l + '</option>').join('') +
        '</select>' +
        '<button class="btn btn-sm btn-ghost" data-action="check-recommended-startup">勾选建议关闭项（仍需确认）</button>' +
      '</div><div id="startupItemsWrap">' + renderStartupItemsHtml() + '</div></div>' +

      '<div class="section-title">第三方后台服务 <span class="muted small">显示非系统目录服务；驱动相关与系统服务不可改为手动</span></div>' +
      '<div class="card"><div class="toolbar">' +
        '<input id="serviceSearch" class="input search-input" placeholder="搜索服务名、显示名或路径…" value="' + esc(state.serviceSearch) + '">' +
        '<select id="serviceFilter" class="input">' +
          [['auto', '自动启动'], ['manual', '手动 / 已禁用'], ['all', '全部第三方服务']].map(([v, l]) => '<option value="' + v + '" ' + (state.serviceFilter === v ? 'selected' : '') + '>' + l + '</option>').join('') +
        '</select></div><div id="servicesWrap">' + renderServicesHtml() + '</div></div>' +

      '<div class="section-title">非系统路径计划任务 <span class="muted small">已过滤 Windows 系统任务和 SoftLanding 系统组件</span></div>' +
      '<div class="card"><div class="toolbar">' +
        '<input id="taskSearch" class="input search-input" placeholder="搜索任务名或执行程序…" value="' + esc(state.taskSearch) + '">' +
        '<select id="taskFilter" class="input">' +
          [['enabled', '仅已启用'], ['disabled', '仅已禁用'], ['all', '全部']].map(([v, l]) => '<option value="' + v + '" ' + (state.taskFilter === v ? 'selected' : '') + '>' + l + '</option>').join('') +
        '</select></div><div id="tasksWrap">' + renderTasksHtml() + '</div></div>';
  }

  function sTotalStartup() { return state.snapshot ? state.snapshot.startup.totalCount : 0; }

  function matchesSearch(text, q) { return !q || String(text || '').toLowerCase().includes(q.toLowerCase()); }

  function startupLocationLabel(loc) {
    const s = String(loc || '');
    if (/StartupApproved|Startup/i.test(s) && !s.startsWith('HK')) return '启动文件夹';
    if (/^HKLM/i.test(s)) return /Run32/i.test(s) ? '系统 Run32' : '系统 Run';
    if (/^HKU/i.test(s)) return /WOW6432Node/i.test(s) ? '用户 Run32' : '当前用户 Run';
    if (/HKCU/i.test(s)) return '当前用户 Run';
    if (s.indexOf('隔离') >= 0) return '隔离区';
    return s.slice(0, 14) || '注册表';
  }

  function renderStartupItemsHtml() {
    const items = arr(state.snapshot.startup.items).filter(s => {
      if (state.startupFilter === 'enabled' && !s.enabled) return false;
      if (state.startupFilter === 'disabled' && s.enabled) return false;
      if (state.startupFilter === 'recommended' && !(s.enabled && s.recommendedDisable)) return false;
      return matchesSearch(s.name + ' ' + s.command + ' ' + s.reason, state.startupSearch);
    });
    const rows = items.map(s => {
      const kind = s.enabled ? 'startup.disable' : 'startup.enable';
      const id = s.id;
      const blocked = s.enabled ? false : !s.id;
      const rc = rowCheckHtml(kind, id, !blocked, '');
      const hl = state.highlightKeys.has(selectionKey(kind, id)) ? ' row-highlight' : '';
      return '<tr class="' + rc.trClass + hl + '"><td>' + rc.cell + '</td>' +
        '<td><strong>' + esc(s.name) + '</strong><br><span class="small muted">' + esc(short(s.command, 55)) + '</span></td>' +
        '<td>' + (s.enabled ? badge('启用中', 'warn') : badge('已禁用', 'muted')) + (s.enabledKnown ? '' : '<br><span class="small muted">按默认推断</span>') + '</td>' +
        '<td>' + impactBadge(s.impact) + '</td><td>' + recBadge(s.recommendation) + '</td>' +
        '<td><div class="reason-text">' + esc(s.reason) + '</div></td>' +
        '<td class="small muted nowrap" title="' + esc(s.location) + '">' + esc(startupLocationLabel(s.location)) + '</td></tr>';
    }).join('');
    return '<div class="table-wrap"><table class="data-table startup-table"><colgroup><col style="width:36px"><col style="width:29%"><col style="width:105px"><col style="width:85px"><col style="width:100px"><col><col style="width:105px"></colgroup><thead><tr><th></th><th>名称与命令</th><th>状态</th><th>影响</th><th>建议</th><th>原因</th><th>来源</th></tr></thead><tbody>' + (rows || '<tr><td colspan="7" class="muted">没有匹配的启动项</td></tr>') + '</tbody></table></div>';
  }

  function renderServicesHtml() {
    const items = arr(state.snapshot.services.items).filter(sv => {
      if (state.serviceFilter === 'auto' && sv.startMode !== 'Auto') return false;
      if (state.serviceFilter === 'manual' && sv.startMode !== 'Manual' && sv.startMode !== 'Disabled') return false;
      return matchesSearch(sv.name + ' ' + sv.displayName + ' ' + sv.pathName + ' ' + sv.reason, state.serviceSearch);
    });
    const rows = items.map(sv => {
      const kind = sv.startMode === 'Auto' ? 'service.manual' : 'service.auto';
      const rc = rowCheckHtml(kind, sv.name, sv.safeToManual, sv.reason);
      const hl = state.highlightKeys.has(selectionKey(kind, sv.name)) ? ' row-highlight' : '';
      return '<tr class="' + rc.trClass + hl + '"><td>' + rc.cell + '</td>' +
        '<td><strong>' + esc(sv.displayName) + '</strong><br><span class="mono small muted">' + esc(sv.name) + '</span></td>' +
        '<td>' + (sv.state === 'Running' ? badge('运行中', 'info') : badge(sv.state, 'muted')) + '<br>' + badge(sv.startMode, sv.startMode === 'Auto' ? 'warn' : 'muted') + '</td>' +
        '<td>' + (sv.safeToManual ? (sv.recommendedManual ? badge('建议改手动', 'warn') : badge('可选改手动', 'info')) : badge('不建议改', 'good')) + '</td>' +
        '<td><div class="reason-text">' + esc(sv.reason) + '</div><div class="mono small muted" style="max-width:330px;word-break:break-all">' + esc(short(sv.pathName, 90)) + '</div></td></tr>';
    }).join('');
    return '<div class="table-wrap"><table class="data-table"><thead><tr><th></th><th>服务</th><th>当前状态 / 启动类型</th><th>建议</th><th>说明与路径</th></tr></thead><tbody>' + (rows || '<tr><td colspan="5" class="muted">没有匹配的第三方服务</td></tr>') + '</tbody></table></div>' +
      '<p class="small muted" style="margin:10px 0 0">共 ' + state.snapshot.services.totalCount + ' 个服务，其中系统自动启动 ' + state.snapshot.services.autoCount + ' 个，第三方目录自动启动 ' + state.snapshot.services.thirdPartyAutoCount + ' 个。设为“手动”不会立即强停正在运行的服务，避免中断当前工作。</p>';
  }

  function renderTasksHtml() {
    const items = arr(state.snapshot.tasks.items).filter(t => {
      if (state.taskFilter === 'enabled' && !t.enabled) return false;
      if (state.taskFilter === 'disabled' && t.enabled) return false;
      return matchesSearch(t.fullName + ' ' + t.execute + ' ' + t.reason, state.taskSearch);
    });
    const rows = items.map(t => {
      const kind = t.enabled ? 'task.disable' : 'task.enable';
      const rc = rowCheckHtml(kind, t.id, t.safeToDisable, t.reason);
      const hl = state.highlightKeys.has(selectionKey(kind, t.id)) ? ' row-highlight' : '';
      return '<tr class="' + rc.trClass + hl + '"><td>' + rc.cell + '</td>' +
        '<td><strong class="mono small">' + esc(t.fullName) + '</strong><br><span class="mono small muted">' + esc(short(t.execute + ' ' + t.arguments, 95)) + '</span></td>' +
        '<td>' + (t.enabled ? badge(t.state, 'warn') : badge('已禁用', 'muted')) + '</td>' +
        '<td class="small">' + esc(t.triggers || '—') + '</td><td>' + recBadge(t.recommendation === 'disable' ? 'disable' : (t.recommendation === 'keep' ? 'keep' : 'optional')) + '</td>' +
        '<td><div class="reason-text">' + esc(t.reason) + '</div></td></tr>';
    }).join('');
    return '<div class="table-wrap"><table class="data-table"><thead><tr><th></th><th>任务与执行程序</th><th>状态</th><th>触发器</th><th>建议</th><th>说明</th></tr></thead><tbody>' + (rows || '<tr><td colspan="6" class="muted">没有匹配的非系统计划任务</td></tr>') + '</tbody></table></div>' +
      '<p class="small muted" style="margin:10px 0 0">禁用的任务执行前会自动导出完整 XML 到备份目录。以 SYSTEM 或专用账户运行的任务可能需要以管理员身份启动面板才能修改。</p>';
  }

  function renderStorage() {
    const st = state.snapshot.storage;
    const groups = ['all'].concat(Array.from(new Set(arr(st.caches).map(c => c.group))));
    const groupBtns = groups.map(g => '<button class="sub-tab ' + (state.storageGroup === g ? 'active' : '') + '" data-action="storage-group" data-group="' + esc(g) + '">' + esc(g === 'all' ? '全部缓存' : g) + '</button>').join('');
    const nmRows = arr(st.staleNodeModules).map(n => {
      const rc = rowCheckHtml('nodemodules', n.id, n.safe, n.blockReason);
      return '<tr class="' + rc.trClass + '"><td>' + rc.cell + '</td><td><strong>' + esc(n.projectName) + '</strong><br><span class="mono small muted">' + esc(n.path) + '</span></td>' +
        '<td>' + fmtBytes(n.sizeBytes) + (n.estimated ? '<br><span class="small muted">抽样估算下限</span>' : '') + '</td>' +
        '<td>' + n.daysSinceWrite + ' 天<br><span class="small muted">' + esc(n.lastWriteTime) + '</span></td><td>' + (n.safe ? badge('通过安全校验', 'good') : badge(n.blockReason, 'crit')) + '</td></tr>';
    }).join('');
    const dl = st.downloadsOldLarge || { folder: '', items: [] };
    const dlRows = arr(dl.items).map(f => '<tr><td class="strong">' + esc(f.name) + '</td><td>' + fmtBytes(f.sizeBytes) + '</td><td>' + esc(f.lastWriteTime) + '</td><td>' + f.daysSinceWrite + ' 天</td></tr>').join('');

    return '<div class="grid grid-3">' +
      '<div class="card"><div class="kpi-label">白名单缓存目录合计体积</div><div class="kpi-value">' + fmtBytes(st.cacheTotalBytes) + '</div><div class="small muted">含不可自动清理的统计项；仅表示规模</div></div>' +
      '<div class="card"><div class="kpi-label">当前未受阻清理项预计可释放</div><div class="kpi-value" style="color:var(--primary)">' + fmtBytes(st.reclaimableEstimateBytes) + '</div><div class="small muted">按文件年龄过滤；被占用/无权限文件实际跳过</div></div>' +
      '<div class="card"><div class="kpi-label">超期闲置 node_modules</div><div class="kpi-value">' + fmtBytes(st.staleNodeModulesBytes) + '</div><div class="small muted">阈值 ' + st.staleNodeModulesDays + ' 天 · 扫描目录：' + esc(arr(st.projectRootsScanned).join(', ')) + '</div></div>' +
    '</div>' +
    '<div class="section-title">白名单缓存清理 <span class="small muted">默认不勾选任何项，确认弹窗会列出每个具体路径</span></div>' +
    '<div class="sub-tabs">' + groupBtns + '</div>' +
    '<div id="storageCachesWrap">' + renderStorageCachesHtml() + '</div>' +
    '<div class="section-title">闲置 Node 项目 node_modules <span class="badge badge-info">不会删除 package.json / lockfile</span></div>' +
    '<div class="alert-box info small">判定条件（执行前会再次校验）：目录名严格为 node_modules、不在符号链接/重解析点上、位于允许的项目根目录内、父目录存在 package.json、修改时间超过阈值天数。恢复依赖：在有 package-lock.json 的项目中运行 <span class="mono">npm ci</span>。</div>' +
    '<div class="table-wrap"><table class="data-table"><thead><tr><th></th><th>项目与路径</th><th>估算大小</th><th>未修改天数</th><th>安全校验</th></tr></thead><tbody>' + (nmRows || '<tr><td colspan="5" class="muted">没有发现符合条件的超期闲置 node_modules</td></tr>') + '</tbody></table></div>' +
    '<div class="section-title">下载目录旧大文件（只读展示，绝不自动删除） <span class="small muted">' + esc(dl.folder) + '</span></div>' +
    '<div class="alert-box warn small">以下文件超过 30 天未修改且大于 200MB，仅供你人工核对。请确认无用后自行在资源管理器中移动或删除；本工具永远不会自动清理下载文件夹。</div>' +
    '<div class="table-wrap"><table class="data-table"><thead><tr><th>文件名</th><th>大小</th><th>最后修改</th><th>未修改天数</th></tr></thead><tbody>' + (dlRows || '<tr><td colspan="4" class="muted">没有超过 30 天且大于 200MB 的顶层下载文件</td></tr>') + '</tbody></table></div>';
  }

  function renderStorageCachesHtml() {
    const list = arr(state.snapshot.storage.caches).filter(c => state.storageGroup === 'all' || c.group === state.storageGroup);
    const rows = list.map(c => {
      const rc = rowCheckHtml('cleanup', c.id, !c.blocked, c.blockReason);
      const safety = c.safety === 'safe' ? badge('安全缓存', 'good') : (c.safety === 'caution' ? badge('需核对影响', 'warn') : badge('仅统计', 'info'));
      const methodLabel = c.method === 'native' ? '官方命令清理' : (c.method === 'recyclebin' ? '清空回收站' : (c.method === 'manual' ? '手动参考' : '白名单文件清理'));
      const ageText = c.minAgeHours > 0 ? '仅清理超过 ' + c.minAgeHours + ' 小时文件' : '按缓存策略清理';
      const hl = state.highlightKeys.has(selectionKey('cleanup', c.id)) ? ' row-highlight' : '';
      return '<tr class="' + rc.trClass + hl + '"><td>' + rc.cell + '</td>' +
        '<td><strong>' + esc(c.name) + '</strong><br>' + safety + ' ' + badge(methodLabel, 'muted') + '</td>' +
        '<td><strong>' + fmtBytes(c.sizeBytes) + '</strong><br><span class="small muted">预计可释放 ' + fmtBytes(c.reclaimableBytes) + '</span></td>' +
        '<td class="small">' + ageText + (c.estimated ? '<br><span class="muted">部分大目录为抽样下限</span>' : '') + '</td>' +
        '<td><div class="reason-text">' + esc(c.blocked ? c.blockReason : c.description) + '</div><div class="small muted" style="margin-top:4px">' + esc(c.impactNote) + '</div>' +
        (c.method !== 'recyclebin' ? '<div class="mono small muted" style="margin-top:4px;max-width:360px;overflow:hidden;text-overflow:ellipsis;white-space:nowrap" title="' + esc(arr(c.paths).join('\n')) + '">' + esc(arr(c.paths).slice(0, 2).join('；')) + '</div>' : '') + '</td></tr>';
    }).join('');
    return '<div class="table-wrap"><table class="data-table"><thead><tr><th></th><th>缓存项目</th><th>体积 / 可释放</th><th>过滤规则</th><th>范围、影响与路径</th></tr></thead><tbody>' + (rows || '<tr><td colspan="5" class="muted">该分组暂无缓存项</td></tr>') + '</tbody></table></div>';
  }

  function renderSystem() {
    const h = state.snapshot.systemHealth;
    const fw = arr(h.firewall).map(f => badge(f.name + (f.enabled ? ' 已启用' : ' 已关闭'), f.enabled ? 'good' : 'crit')).join(' ');
    const settingsCards = arr(state.catalog.settings).map(s => {
      const rc = rowCheckHtml(s.kind, s.id, s.enabled, s.blockReason);
      const hl = state.highlightKeys.has(selectionKey(s.kind, s.id)) ? ' row-highlight' : '';
      return '<tr class="' + rc.trClass + hl + '"><td>' + rc.cell + '</td>' +
        '<td><strong>' + esc(s.title) + '</strong><br><span class="small muted">' + esc(s.category) + '</span></td>' +
        '<td><div class="reason-text" style="max-width:360px">' + esc(s.summary) + '</div>' +
          '<details class="small" style="margin-top:4px"><summary class="muted" style="cursor:pointer">具体变更</summary><ul class="rec-steps">' + arr(s.details).map(d => '<li class="mono small">' + esc(d) + '</li>').join('') + '</ul></details></td>' +
        '<td>' + riskBadge(s.risk) + '<br>' + (s.reversible ? badge('可恢复', 'good') : badge('不可一键撤销', 'warn')) + '</td>' +
        '<td class="small">' + (s.requiresAdmin ? badge('需管理员', 'warn') + ' ' : '') + (s.requiresReboot ? badge('需重启', 'warn') : '') +
          (s.enabled ? '' : '<div class="small muted" style="margin-top:4px">' + esc(s.blockReason) + '</div>') + '</td></tr>';
    }).join('');

    const probRows = arr(h.problemDevices).map(d => '<tr><td class="strong">' + esc(d.name) + '</td><td>' + esc(d.class) + '</td><td>' + badge('错误码 ' + d.errorCode, 'crit') + '</td><td class="mono small">' + esc(d.pnpDeviceId) + '</td></tr>').join('');
    const srcBars = arr(h.reliability.topSources).map(s => '<li><strong>' + esc(s.source) + '</strong>：7 天内 ' + s.count + ' 次应用错误/挂起记录</li>').join('');
    const evRows = arr(h.reliability.recent).map(e => '<tr><td class="nowrap">' + esc(e.time) + '</td><td>' + esc(e.source) + ' (' + e.eventId + ')</td><td class="small">' + esc(e.message) + '</td></tr>').join('');
    const netRows = arr(h.network.adapters).map(a => '<tr><td class="strong">' + esc(a.name) + '</td><td>' + esc(a.description) + '</td><td>' + esc(a.linkSpeed) + '</td><td class="mono small">' + esc(arr(a.dnsServers).join(', ')) + '</td></tr>').join('');

    const def = h.defender || {};
    const defOk = def.available && def.realTimeEnabled;
    const dvr = h.pendingReboot.isPending;

    return (dvr ? '<div class="alert-box warn"><strong>系统存在挂起重启：</strong>' + esc(arr(h.pendingReboot.reasons).join('；')) + '。请保存工作后手动重启，维护中心不会自动重启电脑。</div>' : '') +
      '<div class="grid grid-4">' +
        '<div class="card"><div class="kpi-label">Windows 安全中心实时防护</div><div style="margin:10px 0">' + (def.available ? badge(defOk ? '实时防护开启' : '实时防护未开启', defOk ? 'good' : 'crit') : badge('未读取到 Defender（可能由第三方安全软件接管）', 'info')) + '</div>' +
          '<div class="small muted">病毒库年龄：' + (def.signatureAgeDays !== null && def.signatureAgeDays !== undefined ? def.signatureAgeDays + ' 天' : '—') + '</div>' +
          '<div style="margin-top:10px"><button class="btn btn-sm" data-action="open-tool" data-tool="security">打开安全中心</button></div></div>' +
        '<div class="card"><div class="kpi-label">Windows 防火墙</div><div style="margin:10px 0">' + (fw || '—') + '</div><div class="small muted">维护中心不会关闭防火墙</div></div>' +
        '<div class="card"><div class="kpi-label">Windows 更新服务</div><div style="margin:10px 0">' + badge(h.windowsUpdate.serviceStatus, h.windowsUpdate.serviceStatus === 'Disabled' ? 'warn' : 'good') + '</div>' +
          '<div class="small muted" style="word-break:break-all">最近成功更新：' + esc(h.windowsUpdate.lastSuccessTime || '未记录') + '</div>' +
          '<div style="margin-top:8px"><button class="btn btn-sm" data-action="open-tool" data-tool="windowsUpdate">检查更新</button></div></div>' +
        '<div class="card"><div class="kpi-label">PATH 环境变量健康（只读）</div><div class="kpi-value">' + h.environmentPath.totalEntries + ' <span class="small muted">条</span></div>' +
          '<div class="small muted">重复组 ' + h.environmentPath.duplicateGroups + ' · 不存在目录 ' + h.environmentPath.nonexistentEntries + '</div>' +
          '<div style="margin-top:8px"><button class="btn btn-sm" data-action="open-tool" data-tool="envVars">手动编辑环境变量</button></div></div>' +
      '</div>' +

      '<div class="section-title">可确认的系统设置与深度维护 <span class="small muted">修改前自动备份原值/导出注册表，可在“维护与恢复”页恢复</span></div>' +
      '<div class="table-wrap"><table class="data-table"><thead><tr><th></th><th>设置项目</th><th>当前状态与变更内容</th><th>风险 / 恢复性</th><th>权限要求</th></tr></thead><tbody>' + settingsCards + '</tbody></table></div>' +

      '<div class="section-title">设备异常与稳定性线索</div>' +
      '<div class="grid grid-3">' +
        '<div class="card"><div class="kpi-label">近 7 天应用崩溃 / 卡死事件</div><div class="kpi-value" style="color:' + (h.reliability.crashOrHangCount7d >= 15 ? 'var(--warn)' : 'var(--text)') + '">' + h.reliability.crashOrHangCount7d + '</div><div class="small muted">事件 ID 1000 (错误) 与 1002 (挂起)</div></div>' +
        '<div class="card"><div class="kpi-label">近 30 天 Kernel-Power 41</div><div class="kpi-value">' + h.reliability.unexpectedShutdowns30d + '</div><div class="small muted">异常断电/强制关机/部分蓝屏相关信号</div></div>' +
        '<div class="card"><div class="kpi-label">Minidump 蓝屏转储</div><div class="kpi-value">' + h.reliability.minidumpCount + '</div><div class="small muted">维护中心保留这些文件供蓝屏分析，不自动删除</div></div>' +
      '</div>' +
      '<div class="grid grid-2" style="margin-top:16px">' +
        '<div class="card"><h3 class="card-title">崩溃/挂起来源排行（近 7 天）</h3>' + (srcBars ? '<ul class="list-clean">' + srcBars + '</ul>' : '<p class="muted">近期无应用错误(1000)或挂起(1002)事件记录。</p>') + '</div>' +
        '<div class="card"><h3 class="card-title">异常设备（错误码非 0）</h3>' +
          (probRows ? '<div class="table-wrap"><table class="data-table"><thead><tr><th>设备</th><th>类别</th><th>代码</th><th>设备 ID</th></tr></thead><tbody>' + probRows + '</tbody></table></div>' : '<p class="muted">未检测到带错误代码的 PnP 设备（12 小时内缓存）。</p>') +
          '<div style="margin-top:10px"><button class="btn btn-sm" data-action="open-tool" data-tool="devmgmt">打开设备管理器</button> <button class="btn btn-sm" data-action="open-tool" data-tool="dfrgui">打开磁盘优化</button></div></div>' +
      '</div>' +
      '<div class="section-title">最近应用错误事件（最多 10 条）</div>' +
      '<div class="table-wrap"><table class="data-table"><thead><tr><th>时间</th><th>来源</th><th>事件摘要</th></tr></thead><tbody>' + (evRows || '<tr><td colspan="3" class="muted">暂无近期应用错误事件</td></tr>') + '</tbody></table></div>' +

      '<div class="section-title">网络连接与代理</div>' +
      '<div class="grid grid-2">' +
        '<div class="table-wrap"><table class="data-table"><thead><tr><th>适配器</th><th>描述</th><th>速率</th><th>IPv4 DNS</th></tr></thead><tbody>' + (netRows || '<tr><td colspan="4">未获取到活动物理网卡</td></tr>') + '</tbody></table></div>' +
        '<div class="card"><div style="margin-bottom:8px">' + badge(h.network.proxyEnabled ? '用户代理已开启' : '系统代理未开启', h.network.proxyEnabled ? 'warn' : 'good') + '</div><pre class="code-block">' + esc(h.network.tcpGlobal || '') + '</pre></div>' +
      '</div>';
  }

  function renderSoftware() {
    const sw = state.snapshot.software;
    const bloat = arr(sw.bloatAppx);
    const bloatHtml = bloat.length
      ? '<div class="section-title">识别到的常见预装消费者应用</div><div class="alert-box info small">仅列出，不默认勾选；只移除当前用户包（不加 -AllUsers），不会触碰系统核心应用。卸载后若需要可通过 Microsoft Store 重新安装。</div><div class="table-wrap"><table class="data-table"><thead><tr><th></th><th>名称</th><th>包全名</th></tr></thead><tbody>' +
        bloat.map(b => { const rc = rowCheckHtml('appx.remove', b.id, true); return '<tr class="' + rc.trClass + '"><td>' + rc.cell + '</td><td class="strong">' + esc(b.name) + '</td><td class="mono small">' + esc(b.id) + '</td></tr>'; }).join('') + '</tbody></table></div>'
      : '';

    return bloatHtml +
      '<div class="section-title" style="margin-top:' + (bloat.length ? '24px' : '0') + '">已安装桌面程序 <span class="small muted">共 ' + sw.count + ' 个 · 报告估计占用 ' + (sw.totalEstimatedMB / 1024).toFixed(1) + ' GB（卸载程序自报，可能不准）</span></div>' +
      '<div class="alert-box info small">卸载软件请优先使用软件自带卸载程序或 Windows「安装的应用」界面（避免残留与权限问题）。<button class="btn btn-sm" data-action="open-tool" data-tool="uninstall" style="margin-left:8px">打开系统“安装的应用”</button></div>' +
      '<div class="toolbar"><input id="softwareSearch" class="input search-input" placeholder="搜索软件名称、发布者或版本…" value="' + esc(state.softwareSearch) + '"></div>' +
      '<div id="softwareWrap">' + renderSoftwareRowsHtml() + '</div>';
  }

  function renderSoftwareRowsHtml() {
    const items = arr(state.snapshot.software.items).filter(x => matchesSearch(x.name + ' ' + x.publisher + ' ' + x.version, state.softwareSearch));
    const rows = items.map(x => '<tr><td class="strong">' + esc(x.name) + '</td><td class="mono small">' + esc(x.version) + '</td><td>' + esc(x.publisher) + '</td><td>' + (x.sizeMB ? x.sizeMB + ' MB' : '—') + '</td><td class="small muted">' + esc(x.installDate || '—') + '</td></tr>').join('');
    return '<div class="table-wrap" style="max-height:640px;overflow-y:auto"><table class="data-table"><thead><tr><th>名称</th><th>版本</th><th>发布者</th><th>估计大小</th><th>安装日期</th></tr></thead><tbody>' + (rows || '<tr><td colspan="5" class="muted">无匹配软件</td></tr>') + '</tbody></table></div>';
  }

  function renderChanges() {
    const s = state.snapshot;
    const b = s.diff.vsBaseline;
    const p = s.diff.vsPrevious;
    function chipList(title, items, colorKind, renderItem) {
      const list = arr(items);
      const body = list.length
        ? '<ul class="list-clean">' + list.map(x => '<li>' + (renderItem ? renderItem(x) : '<span class="mono small">' + esc(x) + '</span>') + '</li>').join('') + '</ul>'
        : '<p class="muted small">无</p>';
      return '<div class="card"><div class="card-header"><h3 class="card-title">' + esc(title) + '</h3>' + badge(list.length + ' 项', colorKind) + '</div>' + body + '</div>';
    }
    const vc = arr(p.softwareVersionChanged).map(v => '<div class="small">' + esc(v.name) + '：<span class="muted">' + esc(v.from || '?') + '</span> → <strong>' + esc(v.to || '?') + '</strong></div>').join('');
    const sc = arr(p.startupEnabledChanged).map(v => '<div class="small">' + esc(v.name) + '：' + (v.from ? '启用' : '禁用') + ' → <strong>' + (v.to ? '启用' : '禁用') + '</strong></div>').join('');
    const stc = arr(p.taskStateChanged).map(v => '<div class="small mono">' + esc(v.name) + '：' + (v.from ? '启用' : '禁用') + ' → <strong>' + (v.to ? '启用' : '禁用') + '</strong></div>').join('');
    const smc = arr(p.serviceStartModeChanged).map(v => '<div class="small">' + esc(v.name) + '：' + esc(v.from) + ' → <strong>' + esc(v.to) + '</strong></div>').join('');

    return '<div class="alert-box info">相比首次清单时，工具沿用首次清单的名称口径，并对软件做基础名匹配，避免把软件正常版本升级误报为“新装软件”。相比上次体检则按卸载注册表键、启动项位置和任务路径精确对比，单独列出“版本升级”和“启用状态切换”。</div>' +
      '<h3 class="section-title">相比首次体检基线 <span class="small muted">基线建立：' + esc(s.baselineInfo.createdAt) + (s.baselineInfo.migratedFromLegacy ? ' · 已继承 Codex 首检 baseline.txt' : '') + '</span></h3>' +
      '<div class="grid grid-2">' +
        chipList('新增软件（已排除纯版本升级）', b.softwareAdded, 'warn') +
        chipList('首次清单中现在未检测到的软件（卸载或改名）', b.softwareRemoved, 'muted') +
        chipList('新增自启动名称', b.startupAdded, 'warn') +
        chipList('新增自动启动服务', b.serviceAutoAdded, 'warn') +
      '</div>' +
      chipList('新增已启用的非系统计划任务', b.taskAdded, 'warn') +

      '<h3 class="section-title">相比上一次体检的变化 <span class="small muted">' + (p.hasPrevious ? '详细差异已分栏列出' : '这是首次新格式体检，下一次起显示逐项差异') + '</span></h3>' +
      '<div class="grid grid-2">' +
        chipList('新装软件', p.softwareAdded, 'warn') +
        chipList('卸载软件', p.softwareRemoved, 'muted') +
        '<div class="card"><div class="card-header"><h3 class="card-title">软件版本升级（非新增）</h3>' + badge(arr(p.softwareVersionChanged).length + ' 项', 'info') + '</div>' + (vc || '<p class="muted small">无</p>') + '</div>' +
        '<div class="card"><div class="card-header"><h3 class="card-title">启动项新增 / 消失 / 启停切换</h3></div>' +
          '<strong class="small">新增：</strong>' + (arr(p.startupAdded).map(x => '<div class="small">' + esc(x) + '</div>').join('') || '<span class="small muted">无</span>') +
          '<div style="margin-top:6px"><strong class="small">启停切换：</strong>' + (sc || '<span class="small muted">无</span>') + '</div></div>' +
        '<div class="card"><div class="card-header"><h3 class="card-title">服务启动类型变化</h3></div>' + (smc || '<p class="muted small">无</p>') + '</div>' +
        '<div class="card"><div class="card-header"><h3 class="card-title">计划任务变化</h3></div>' +
          '<strong class="small">新增任务：</strong>' + (arr(p.taskAdded).map(x => '<div class="small mono">' + esc(x) + '</div>').join('') || '<span class="small muted">无</span>') +
          '<div style="margin-top:6px"><strong class="small">状态切换：</strong>' + (stc || '<span class="small muted">无</span>') + '</div></div>' +
      '</div>' +

      '<h3 class="section-title">体检历史记录</h3>' +
      '<div class="card"><div class="table-wrap"><table class="data-table"><thead><tr><th>时间</th><th>评分</th><th>可用内存</th><th>CPU 负载</th><th>系统盘剩余</th><th>启用自启数</th><th>相比首检新增</th></tr></thead><tbody>' +
      arr(s.history).slice().reverse().map(h => '<tr><td>' + esc(h.time) + '</td><td><strong>' + h.score + '</strong></td><td>' + h.availableGB + ' GB</td><td>' + h.cpuPercent + '%</td><td>' + h.systemFreeGB + ' GB</td><td>' + h.enabledStartupCount + '</td><td>' + h.newSinceBaseline + '</td></tr>').join('') + '</tbody></table></div></div>';
  }

  const DAYS = [['Sunday', '星期日'], ['Monday', '星期一'], ['Tuesday', '星期二'], ['Wednesday', '星期三'], ['Thursday', '星期四'], ['Friday', '星期五'], ['Saturday', '星期六']];

  function renderMaintenance() {
    const cat = state.catalog || {};
    const ws = cat.schedule || {};
    const dayVal = (ws.exists && ws.dayOfWeek) ? ws.dayOfWeek : (state.settings.scheduleDay || 'Sunday');
    const timeVal = (ws.exists && ws.time) ? ws.time : (state.settings.scheduleTime || '20:00');
    const rootsText = arr(state.settings.projectRoots).join('\n');

    const bundles = arr(cat.bundles).map(b => {
      const itemRows = arr(b.items).map(it => '<tr><td>' + esc(it.title) + '</td><td>' + (it.status === 'success' ? badge('成功', 'good') : (it.status === 'skipped' ? badge('跳过', 'muted') : badge(it.status, 'crit'))) + '</td><td>' + (it.reversible ? (it.undoneAt ? badge('已恢复 ' + it.undoneAt, 'info') : badge('可恢复', 'good')) : badge('不可自动撤销', 'muted')) + '</td><td class="small muted">' + esc(short(it.message, 130)) + '</td></tr>').join('');
      return '<div class="card" style="padding:14px"><div class="card-header">' +
        '<div><strong>' + esc(b.createdAt || b.id) + '</strong> <span class="small muted">共 ' + b.count + ' 项 · 可恢复 ' + b.reversibleCount + ' 项 · 已恢复 ' + b.undoneCount + ' 项</span></div>' +
        '<div><button class="btn btn-sm btn-primary" data-action="undo-prepare" data-bundle="' + esc(b.id) + '" ' + (b.reversibleCount > 0 && !IS_STATIC ? '' : 'disabled') + '>预览恢复（需确认）</button></div></div>' +
        '<details><summary class="small muted" style="cursor:pointer">展开本次明细</summary><div class="table-wrap" style="margin-top:8px"><table class="data-table"><thead><tr><th>操作</th><th>状态</th><th>可恢复性</th><th>执行结果</th></tr></thead><tbody>' + itemRows + '</tbody></table></div></details></div>';
    }).join('');

    const auditRows = arr(cat.audit).slice(0, 30).map(a => '<tr><td class="nowrap small">' + esc(a.time) + '</td><td>' + (a.ok ? badge('正常', 'good') : badge('有异常', 'warn')) + '</td><td class="strong">' + esc(a.title) + '</td><td class="small muted">' + esc(short(a.detail, 160)) + '</td></tr>').join('');

    return '<div class="grid grid-2">' +
      '<div class="card"><h3 class="card-title">每周体检提醒（只提醒手动体检，绝不自动扫描）</h3>' +
        '<div style="margin:10px 0">' + (ws.exists ? badge('提醒任务已启用：' + ws.state, 'good') : badge('尚未安装提醒任务', 'warn')) + ' ' +
          (ws.dismissedThisCycle ? badge('本期已选择不再提醒', 'info') : (ws.coveredThisCycle ? badge('本周期已完成体检', 'good') : badge('本期待体检', 'warn'))) + '</div>' +
        '<dl class="kv-list">' +
          '<dt>任务名</dt><dd class="mono">' + esc(ws.name || 'SaveMyComputer-WeeklyReminder') + '</dd>' +
          '<dt>提醒规则</dt><dd>每周指定时间提醒一次；若到点时电脑未开机，则在之后每次开机登录时提醒</dd>' +
          '<dt>本周期起点</dt><dd>' + esc(ws.currentCycleStart || '—') + '</dd>' +
          '<dt>下次恢复提醒</dt><dd>' + esc(ws.effectiveNextReminder || ws.nextCycleStart || ws.nextRunTime || '—') + '</dd>' +
          '<dt>弹窗行为</dt><dd>纯弹窗提醒，不自动跑体检、不改设置；点击按钮后脚本立即退出，平时零后台</dd></dl>' +
        '<div class="toolbar" style="margin-top:14px">' +
          '<label class="field-label">每周哪一天<select id="schedDay" class="input">' + DAYS.map(([v, l]) => '<option value="' + v + '" ' + (dayVal === v ? 'selected' : '') + '>' + l + '</option>').join('') + '</select></label>' +
          '<label class="field-label">提醒时间<input id="schedTime" class="input" type="time" value="' + esc(timeVal) + '"></label>' +
        '</div>' +
        '<div class="toolbar">' +
          '<button class="btn btn-primary" data-action="schedule-install">预览开启 / 更新提醒</button>' +
          '<button class="btn btn-danger-outline" data-action="schedule-remove" ' + (ws.exists && !IS_STATIC ? '' : 'disabled') + '>预览关闭提醒</button>' +
          '<button class="btn" data-action="reminder-snooze" ' + (ws.exists && !ws.dismissedThisCycle && !IS_STATIC ? '' : 'disabled') + '>本期不再提醒（下周恢复）</button>' +
        '</div>' +
        '<p class="small muted" style="margin-bottom:0">开启或关闭提醒属于系统计划任务变更，因此同样要经过预览确认（输入「确认」）。你随时可以双击 <strong>Check.cmd</strong> 手动体检；本周期内只要体检过一次，本期也会自动停止提醒。</p></div>' +

      '<div class="card"><h3 class="card-title">维护中心本地偏好</h3>' +
        '<div class="grid grid-2">' +
          '<label class="field-label">面板无操作自动退出（分钟，5~120）<input id="setIdleMinutes" type="number" min="5" max="120" class="input" value="' + esc(state.settings.idleTimeoutMinutes || 10) + '"></label>' +
          '<label class="field-label">node_modules 闲置判定天数（30~730）<input id="setStaleDays" type="number" min="30" max="730" class="input" value="' + esc(state.settings.staleNodeModulesDays || 90) + '"></label>' +
        '</div>' +
        '<label class="field-label" style="margin-top:10px">扫描闲置 node_modules 的项目根目录（每行一个绝对路径，最多 10 个；不会自动删除其他目录）<textarea id="setRoots" class="input">' + esc(rootsText) + '</textarea></label>' +
        '<div class="toolbar" style="margin-top:10px"><button class="btn btn-primary" data-action="save-settings">保存本地偏好</button><span class="small muted">保存在用户数据目录，不进 Git 仓库</span></div></div>' +
    '</div>' +

    '<div class="section-title">可恢复备份与撤销 <span class="small muted">备份位置：%LOCALAPPDATA%\\PCCheckLocal\\backups</span></div>' +
    '<div class="alert-box warn small">可恢复项包括：自启动启停、服务启动类型、计划任务启停、存储感知/电源/Game DVR 等注册表设置、电源计划、分页文件开关、本工具创建的每周计划任务。<strong>不可自动撤销</strong>：临时/缓存文件删除（不可恢复删除）、清空回收站、卸载 AppX 应用、发送窗口关闭请求（未保存内容无法恢复）。</div>' +
    (bundles || '<div class="alert-box info">还没有维护备份记录。执行任何维护计划后，这里会出现可恢复批次。</div>') +

    '<div class="section-title">审计日志（最近记录）</div>' +
    '<div class="table-wrap"><table class="data-table"><thead><tr><th>时间</th><th>结果</th><th>事件</th><th>详情</th></tr></thead><tbody>' + (auditRows || '<tr><td colspan="4" class="muted">暂无审计日志</td></tr>') + '</tbody></table></div>' +

    '<div class="section-title">数据目录与文件位置</div>' +
    '<div class="toolbar">' +
      '<button class="btn" data-action="open-path" data-target="report">打开最新 HTML 报告</button>' +
      '<button class="btn" data-action="open-path" data-target="reports">打开报告目录</button>' +
      '<button class="btn" data-action="open-path" data-target="backups">打开备份目录</button>' +
      '<button class="btn" data-action="open-path" data-target="data">打开数据目录</button>' +
      '<button class="btn" data-action="open-path" data-target="snapshots">打开历史快照目录</button>' +
      '<button class="btn" data-action="open-path" data-target="project">打开项目源码目录</button>' +
      '<button class="btn" data-action="refresh-catalog">刷新备份与日志</button>' +
    '</div>' +

    '<div class="card" style="margin-top:16px"><h3 class="card-title">明确不做的高风险“伪优化”</h3><ul class="rec-steps">' +
      '<li>定期清理注册表、安装多个电脑管家、强制 EmptyWorkingSet 释放内存、批量禁用系统服务、禁用分页文件。</li>' +
      '<li>清理 Downloads、文档、桌面等个人目录；手动删除 C:\\Windows\\WinSxS；用 DISM /ResetBase 让更新永久不可卸载。</li>' +
      '<li>强杀进程（只发 CloseMainWindow 请求）、未经确认注册计划任务、禁用 Defender/防火墙、为跑分关闭安全功能。</li>' +
      '</ul></div>';
  }

  const renderers = {
    overview: renderOverview, performance: renderPerformance, startup: renderStartup,
    changes: renderChanges, storage: renderStorage, system: renderSystem,
    software: renderSoftware, maintenance: renderMaintenance
  };

  /* ---------- 扫描 ---------- */
  function setScanning(on, deep) {
    state.scanning = on;
    document.getElementById('btnQuickScan').disabled = on || IS_STATIC;
    document.getElementById('btnDeepScan').disabled = on || IS_STATIC;
    document.getElementById('scanProgress').classList.toggle('hidden', !on);
    if (on) {
      state.scanStart = Date.now();
      document.getElementById('scanStageText').textContent = deep
        ? '正在进行深度体检（含磁盘健康与组件存储分析，可能需要几分钟）…'
        : '正在采集体检数据（进程、自启、服务、任务、软件与缓存）…';
      if (state.scanTimer) clearInterval(state.scanTimer);
      state.scanTimer = setInterval(() => {
        const sec = Math.floor((Date.now() - state.scanStart) / 1000);
        const stages = ['正在采样内存与 CPU 负载…', '正在区分已启用与已禁用启动项…', '正在统计白名单缓存与闲置项目依赖…', '正在生成诊断建议与离线 HTML 报告…'];
        document.getElementById('scanStageText').textContent = stages[Math.floor(sec / 8) % stages.length];
        document.getElementById('scanElapsed').textContent = '已用时 ' + sec + ' 秒 · 体检过程只读，不会修改系统设置';
      }, 1000);
    } else if (state.scanTimer) {
      clearInterval(state.scanTimer); state.scanTimer = null;
    }
  }

  async function runScan(deep) {
    if (IS_STATIC) { toast('离线报告无法重新体检，请双击「维护中心.cmd」。', 'error'); return; }
    if (state.scanning) { toast('已有体检正在运行，请稍候'); return; }
    setScanning(true, deep);
    try {
      const data = await api('/api/scan', { deep: !!deep });
      state.snapshot = data.snapshot;
      if (data.catalog) state.catalog = data.catalog;
      toast('体检完成：' + state.snapshot.diagnostics.score + ' 分（' + state.snapshot.diagnostics.grade + '），用时 ' + state.snapshot.durationSeconds + ' 秒', 'success');
      renderCurrentTab();
    } catch (err) {
      toast('体检失败：' + err.message, 'error', 8000);
    } finally {
      setScanning(false, deep);
    }
  }

  /* ---------- 确认流程 ---------- */
  function closeModal(force) {
    if (state.modalBusy && !force) { toast('操作正在执行，请等待完成'); return; }
    document.getElementById('modalOverlay').classList.add('hidden');
    state.activePlan = null;
    if (state.lastFocus && state.lastFocus.focus) { try { state.lastFocus.focus(); } catch (e) {} }
  }

  function renderPlanItemsRows(plan) {
    return arr(plan.items).map(it => {
      const det = arr(it.details).length > 0
        ? '<details class="small" style="margin-top:4px"><summary class="muted" style="cursor:pointer">展开路径与详情</summary><ul class="rec-steps">' + arr(it.details).map(d => '<li class="mono small" style="word-break:break-all">' + esc(d) + '</li>').join('') + '</ul></details>'
        : '';
      const statusHtml = it.enabled
        ? badge('将执行', 'good')
        : badge('将跳过', 'muted');
      return '<tr><td>' + statusHtml + '</td><td><strong>' + esc(it.title) + '</strong><br><span class="small muted">' + esc(short(it.summary, 110)) + '</span>' + det + '</td>' +
        '<td>' + riskBadge(it.risk) + '<br>' + (it.reversible ? badge('可恢复', 'good') : badge('不可撤销', 'warn')) + '</td>' +
        '<td class="small">' + (it.effectType === 'disk' ? fmtBytes(it.expectedBytes) : (it.effectType === 'memory' ? '约 ' + fmtBytes(it.expectedBytes) + ' 内存' : '—')) + '</td>' +
        '<td class="small">' + (it.requiresAdmin ? badge('管理员', 'warn') + ' ' : '') + (it.requiresReboot ? badge('重启', 'warn') : '') +
          (it.blockReason ? '<div class="muted" style="margin-top:4px">' + esc(it.blockReason) + '</div>' : '') + '</td></tr>';
    }).join('');
  }

  function showConfirmPlan(plan) {
    state.activePlan = plan;
    state.activePlanMode = plan.kind === 'undo' ? 'undo' : 'action';
    state.lastFocus = document.activeElement;
    const items = arr(plan.items);
    const disabledCount = items.filter(i => !i.enabled).length;
    const irreversible = items.filter(i => i.enabled && !i.reversible).length;
    const diskBytes = items.filter(i => i.enabled && i.effectType === 'disk').reduce((sum, i) => sum + Number(i.expectedBytes || 0), 0);
    const rebootItems = items.filter(i => i.enabled && i.requiresReboot);
    const adminItems = items.filter(i => i.enabled && i.requiresAdmin);

    document.getElementById('modalTitle').textContent = state.activePlanMode === 'undo' ? '确认恢复备份（恢复修改前状态）' : '最终确认：即将执行以下维护';
    document.getElementById('modalBody').innerHTML =
      '<div class="alert-box info">请逐项核对下表。只有显示「将执行」的项目会运行；标记「将跳过」的项目不会执行。计划有效期 15 分钟，且只能执行一次。</div>' +
      (irreversible > 0 ? '<div class="alert-box crit"><strong>包含 ' + irreversible + ' 个不可一键撤销的项目！</strong> 文件清理/清空回收站属于不可恢复删除，卸载应用和关闭进程也不自动还原。请确认没有勾错。</div>' : '') +
      (diskBytes > 0 ? '<div class="alert-box warn">预计释放磁盘空间约 <strong>' + fmtBytes(diskBytes) + '</strong>（实际释放取决于锁定与权限跳过情况，执行结果页会给出真实数值）。</div>' : '') +
      (disabledCount > 0 ? '<div class="alert-box warn">有 ' + disabledCount + ' 个项目因当前状态、进程占用或安全检查不会执行，原因已列在对应行。</div>' : '') +
      (adminItems.length > 0 ? '<div class="alert-box warn">其中 ' + adminItems.length + ' 项需要管理员权限；若当前面板非管理员运行，对应项目可能失败并提示权限不足，不会中断其他项目。</div>' : '') +
      (rebootItems.length > 0 ? '<div class="alert-box warn">包含需重启生效的设置（' + rebootItems.map(r => esc(r.title)).join('、') + '）。维护中心不会自动重启电脑。</div>' : '') +
      (plan.targetBundleId ? '<p class="small muted">来源备份批次：' + esc(plan.targetBundleId) + '</p>' : '') +
      '<div class="table-wrap"><table class="data-table"><thead><tr><th>计划</th><th>项目与详情</th><th>风险/恢复性</th><th>预计效果</th><th>权限与备注</th></tr></thead><tbody>' + renderPlanItemsRows(plan) + '</tbody></table></div>' +
      (state.activePlanMode === 'action' ? '<label class="check-label" style="margin:16px 0 10px"><input id="rpCheckbox" type="checkbox" class="checkbox">尝试创建 Windows 系统还原点（需管理员权限，受系统频率限制可能跳过；还原点不包含普通缓存文件恢复，请以备份恢复为主）</label>' : '') +
      '<div class="card" style="background:var(--panel-soft);box-shadow:none;margin-bottom:0;padding:14px">' +
        '<label class="check-label" style="font-weight:700;font-size:14px">输入确认短语后点击执行：</label>' +
        '<div class="toolbar" style="margin-top:10px;margin-bottom:0"><input id="confirmPhraseInput" class="input confirm-phrase-input" placeholder="确认" autocomplete="off" maxlength="10"> <span class="small muted">请输入两个字：<strong>确认</strong>（不含引号），有效期至 ' + esc(plan.expiresAt || '') + '</span></div>' +
      '</div>';

    document.getElementById('modalFooter').innerHTML =
      '<span class="small muted" style="margin-right:auto">可执行 ' + plan.executableCount + ' / ' + plan.totalCount + ' 项</span>' +
      '<button class="btn" data-action="modal-cancel">取消，什么都不改</button>' +
      '<button id="btnModalExecute" class="btn btn-primary" disabled data-action="modal-execute">确认并执行</button>';
    document.getElementById('modalOverlay').classList.remove('hidden');
    setTimeout(() => { const inp = document.getElementById('confirmPhraseInput'); if (inp) inp.focus(); }, 60);
  }

  function showInfoModal(title, html, footerHtml) {
    document.getElementById('modalTitle').textContent = title;
    document.getElementById('modalBody').innerHTML = html;
    document.getElementById('modalFooter').innerHTML = footerHtml || '<button class="btn btn-primary" data-action="modal-close-force">关闭</button>';
    document.getElementById('modalOverlay').classList.remove('hidden');
  }

  async function openPrepare(items) {
    if (IS_STATIC) { toast('离线报告只读。请双击「维护中心.cmd」执行确认维护。', 'error'); return; }
    if (!items || items.length === 0) { toast('请先勾选至少一项维护内容'); return; }
    try {
      toast('正在生成维护预览（重新核对当前路径与状态）…');
      const res = await api('/api/actions/prepare', { items, createRestorePoint: false });
      if (!res.plan || arr(res.plan.items).length === 0) throw new Error('没有匹配到可预览的项目');
      showConfirmPlan(res.plan);
    } catch (err) {
      toast('生成预览失败：' + err.message, 'error', 7000);
    }
  }

  async function executeActivePlan() {
    if (state.modalBusy || !state.activePlan) return;
    const input = document.getElementById('confirmPhraseInput');
    if (!input || input.value.trim() !== '确认') { toast('请输入确认短语「确认」', 'error'); return; }
    const rp = document.getElementById('rpCheckbox');
    state.modalBusy = true;
    const btn = document.getElementById('btnModalExecute');
    if (btn) { btn.disabled = true; btn.textContent = '正在逐项执行，请勿关闭…'; }
    try {
      const res = await api('/api/actions/execute', {
        planId: state.activePlan.planId,
        confirmPhrase: '确认',
        createRestorePoint: rp ? !!rp.checked : false
      });
      const r = res.result;
      const t = r.totals || {};
      const rows = arr(r.items).map(it => '<tr><td>' + esc(it.title) + '</td><td>' +
        (it.status === 'success' ? badge('成功', 'good') : (it.status === 'skipped' ? badge('跳过', 'muted') : badge('失败', 'crit'))) + '</td>' +
        '<td class="small">' + (it.freedBytes ? fmtBytes(it.freedBytes) + '<br>' : '') + esc(it.message) + '</td></tr>').join('');
      const rpHtml = r.restorePoint && r.restorePoint.requested
        ? '<div class="alert-box info small">系统还原点结果：' + esc(r.restorePoint.message || r.restorePoint.status) + '</div>' : '';
      clearSelection();
      state.highlightKeys.clear();
      // 先刷新启动项与备份目录再弹出结果页，确保用户点「查看备份与恢复」时看到的是刚生成的可恢复批次（而不是旧缓存）
      await refreshAfterMaintenance();
      state.modalBusy = false;
      closeModal(true);
      showInfoModal('维护执行结果（计划已完成并封存，不会重复执行）',
        '<div class="alert-box ' + (t.failed > 0 ? 'warn' : 'info') + '"><strong>结果汇总：</strong>成功 ' + (t.success || 0) + ' 项 · 跳过 ' + (t.skipped || 0) + ' 项 · 失败 ' + (t.failed || 0) + ' 项' +
          (t.freedBytes ? ' · 实测释放磁盘/内存约 ' + fmtBytes(t.freedBytes) : '') + '</div>' + rpHtml +
        '<div class="table-wrap"><table class="data-table"><thead><tr><th>项目</th><th>结果</th><th>详情与释放空间</th></tr></thead><tbody>' + rows + '</tbody></table></div>',
        '<button class="btn" data-action="result-go-maintenance">查看备份与恢复</button>' +
        '<button class="btn btn-primary" data-action="result-rescan">立即重新体检</button>' +
        '<button class="btn btn-ghost" data-action="modal-close-force">完成并关闭</button>');
    } catch (err) {
      await refreshAfterMaintenance();
      state.modalBusy = false;
      closeModal(true);
      showInfoModal('本次维护未全部完成', '<div class="alert-box crit">' + esc(err.message) + '</div><p class="small muted">已执行成功的项目不会自动回滚；列表已按系统真实状态重新核对。如需撤销可在“维护与恢复”页恢复备份。</p>');
    }
  }

  async function refreshAfterMaintenance() {
    try {
      const s = await api('/api/startup/refresh', {});
      if (s && s.startup && state.snapshot) {
        state.snapshot.startup = s.startup;
        state.snapshot.startup.enabledCount = arr(s.startup.items).filter(x => x.enabled).length;
        state.snapshot.startup.disabledCount = arr(s.startup.items).filter(x => !x.enabled).length;
        state.snapshot.startup.recommendedDisableCount = arr(s.startup.items).filter(x => x.enabled && x.recommendedDisable).length;
      }
    } catch (e) { /* 轻量刷新失败再退化为重渲染 */ }
    try {
      state.catalog = (await api('/api/catalog', null, 'GET')).catalog || state.catalog;
    } catch (e) { /* 后台目录刷新失败不影响结果 */ }
    renderCurrentTab();
  }

  /* ---------- 事件绑定 ---------- */
  function initEvents() {
    document.getElementById('navList').addEventListener('click', e => {
      const b = e.target.closest('.nav-btn');
      if (b) switchTab(b.dataset.tab);
    });
    document.getElementById('btnQuickScan').addEventListener('click', () => runScan(false));
    document.getElementById('btnDeepScan').addEventListener('click', () => runScan(true));
    document.getElementById('btnOpenReport').addEventListener('click', () => doOpenPath('report'));
    document.getElementById('btnTheme').addEventListener('click', toggleTheme);
    document.getElementById('btnStopServer').addEventListener('click', async () => {
      if (IS_STATIC) { window.close(); return; }
      if (!window.confirm('确认关闭维护中心本地后台？关闭后本次打开的交互页面将无法继续执行维护（下次双击「维护中心.cmd」即可重新打开）。')) return;
      try { await api('/api/server/stop', {}); } catch (e) {}
      showInfoModal('后台已安全退出', '<div class="alert-box info">本地面板服务已关闭，没有后台进程驻留。此标签页可以关闭了。</div>', '');
    });

    document.getElementById('btnClearSelection').addEventListener('click', clearSelection);
    document.getElementById('btnPreviewSelection').addEventListener('click', () => openPrepare(Array.from(state.selected.values())));

    document.getElementById('modalCloseX').addEventListener('click', () => closeModal(false));
    document.getElementById('modalOverlay').addEventListener('click', e => { if (e.target.id === 'modalOverlay') closeModal(false); });
    document.addEventListener('keydown', e => { if (e.key === 'Escape') closeModal(false); });

    document.addEventListener('change', e => {
      const t = e.target;
      if (t.classList && t.classList.contains('row-check')) {
        const key = selectionKey(t.dataset.kind, t.dataset.id);
        if (t.checked) state.selected.set(key, { kind: t.dataset.kind, id: t.dataset.id });
        else state.selected.delete(key);
        const tr = t.closest('tr');
        if (tr) tr.classList.toggle('selected-row', t.checked);
        selBarVisible();
        return;
      }
      if (t.id === 'startupFilter') { state.startupFilter = t.value; refreshWrap('startupItemsWrap', renderStartupItemsHtml); }
      if (t.id === 'serviceFilter') { state.serviceFilter = t.value; refreshWrap('servicesWrap', renderServicesHtml); }
      if (t.id === 'taskFilter') { state.taskFilter = t.value; refreshWrap('tasksWrap', renderTasksHtml); }
    });

    document.addEventListener('input', e => {
      const t = e.target;
      if (t.id === 'confirmPhraseInput') {
        const b = document.getElementById('btnModalExecute');
        if (b) b.disabled = !(t.value.trim() === '确认') || state.modalBusy;
      } else if (t.id === 'startupSearch') { state.startupSearch = t.value; refreshWrap('startupItemsWrap', renderStartupItemsHtml); }
      else if (t.id === 'serviceSearch') { state.serviceSearch = t.value; refreshWrap('servicesWrap', renderServicesHtml); }
      else if (t.id === 'taskSearch') { state.taskSearch = t.value; refreshWrap('tasksWrap', renderTasksHtml); }
      else if (t.id === 'softwareSearch') { state.softwareSearch = t.value; refreshWrap('softwareWrap', renderSoftwareRowsHtml); }
    });

    document.addEventListener('click', async e => {
      const btn = e.target.closest('[data-action]');
      if (!btn) return;
      const act = btn.dataset.action;
      try {
        if (act === 'modal-cancel') closeModal(false);
        else if (act === 'modal-close-force') closeModal(true);
        else if (act === 'modal-execute') await executeActivePlan();
        else if (act === 'result-go-maintenance') { closeModal(true); switchTab('maintenance'); }
        else if (act === 'result-rescan') { closeModal(true); switchTab('overview'); runScan(false); }
        else if (act === 'start-scan') await runScan(btn.dataset.deep === 'true');
        else if (act === 'open-tool') {
          if (IS_STATIC) { toast('离线报告只读，请打开系统设置或双击维护中心.cmd。'); return; }
          await api('/api/open-tool', { tool: btn.dataset.tool });
        } else if (act === 'open-path') await doOpenPath(btn.dataset.target);
        else if (act === 'preview-refs') {
          const r = arr(state.snapshot.diagnostics.recommendations)[Number(btn.dataset.idx)];
          if (r) await openPrepare(arr(r.actionRefs).map(a => ({ kind: a.kind, id: a.id })));
        } else if (act === 'locate-refs') {
          const r = arr(state.snapshot.diagnostics.recommendations)[Number(btn.dataset.idx)];
          if (r) {
            state.highlightKeys = new Set(arr(r.actionRefs).map(a => selectionKey(a.kind, a.id)));
            const first = arr(r.actionRefs)[0];
            let targetTab = 'startup';
            if (first) {
              if (first.kind === 'cleanup' || first.kind === 'nodemodules') targetTab = 'storage';
              else if (first.kind.startsWith('setting.') || first.kind.startsWith('system.')) targetTab = 'system';
              else if (first.kind.startsWith('service.')) { targetTab = 'startup'; state.serviceFilter = 'all'; }
              else if (first.kind.startsWith('task.')) { targetTab = 'startup'; state.taskFilter = 'all'; }
              else if (first.kind.startsWith('startup.')) { targetTab = 'startup'; state.startupFilter = 'all'; }
            }
            switchTab(targetTab);
            toast('已高亮相关项目。勾选左侧复选框后，在底部点击「预览并确认执行」。');
          }
        } else if (act === 'check-recommended-startup') {
          arr(state.snapshot.startup.items).forEach(s => {
            if (s.enabled && s.recommendedDisable) state.selected.set(selectionKey('startup.disable', s.id), { kind: 'startup.disable', id: s.id });
          });
          renderCurrentTab();
          toast('已在当前页勾选建议关闭的自启动项（未执行），核对无误后点击底部「预览并确认执行」。');
        } else if (act === 'storage-group') {
          state.storageGroup = btn.dataset.group; renderCurrentTab();
        } else if (act === 'schedule-install') {
          const day = document.getElementById('schedDay').value;
          const time = document.getElementById('schedTime').value;
          await openPrepare([{ kind: 'schedule.install', id: 'weekly_task', options: { dayOfWeek: day, time: time } }]);
        } else if (act === 'schedule-remove') {
          await openPrepare([{ kind: 'schedule.remove', id: 'weekly_task' }]);
        } else if (act === 'reminder-snooze') {
          btn.disabled = true;
          try {
            const res = await api('/api/reminder/snooze', {});
            toast('本期已不再提醒，将从 ' + (res.result.nextCycleStart || '下一周期') + ' 起恢复提醒。', 'success');
            const c = await api('/api/catalog', null, 'GET');
            state.catalog = c.catalog;
            renderCurrentTab();
          } finally { btn.disabled = false; }
        } else if (act === 'undo-prepare') {
          btn.disabled = true;
          try {
            const res = await api('/api/undo/prepare', { bundleId: btn.dataset.bundle });
            showConfirmPlan(res.plan);
          } finally { btn.disabled = false; }
        } else if (act === 'save-settings') {
          const idle = parseInt(document.getElementById('setIdleMinutes').value, 10);
          const days = parseInt(document.getElementById('setStaleDays').value, 10);
          const roots = document.getElementById('setRoots').value.split('\n').map(s => s.trim()).filter(Boolean);
          const res = await api('/api/settings', { idleTimeoutMinutes: idle, staleNodeModulesDays: days, projectRoots: roots });
          state.settings = res.settings;
          toast('本地偏好已保存（node_modules 目录列表会在下次体检更新）。', 'success');
        } else if (act === 'refresh-catalog') {
          const res = await api('/api/catalog', null, 'GET');
          state.catalog = res.catalog;
          renderCurrentTab();
          toast('备份与审计日志已刷新', 'success');
        }
      } catch (err) {
        toast(err.message || String(err), 'error', 7000);
      }
    });
  }

  function refreshWrap(id, fn) {
    const el = document.getElementById(id);
    if (el) el.innerHTML = fn();
  }

  async function doOpenPath(target) {
    if (IS_STATIC) { toast('离线报告中不启动本地目录浏览，请手动前往 %LOCALAPPDATA%\\PCCheckLocal。'); return; }
    try { await api('/api/open-path', { target }); } catch (err) { toast(err.message, 'error'); }
  }

  function toggleTheme() {
    const cur = document.documentElement.getAttribute('data-theme');
    const next = cur === 'dark' ? 'light' : 'dark';
    document.documentElement.setAttribute('data-theme', next);
    try { localStorage.setItem('pcm_theme', next); } catch (e) {}
  }

  async function bootstrap() {
    try { const t = localStorage.getItem('pcm_theme'); if (t === 'dark') document.documentElement.setAttribute('data-theme', 'dark'); } catch (e) {}

    if (IS_STATIC) {
      const banner = document.getElementById('staticBanner');
      banner.classList.remove('hidden');
      banner.textContent = '这是离线只读体检报告（生成时间：' + (STATIC.collectedAt || '') + '）。要执行清理、启动项/服务/任务管理或每周提醒配置，请双击项目文件夹中的「维护中心.cmd」。';
      document.getElementById('serverModeLabel').textContent = '离线报告模式 · 只读';
      document.getElementById('btnQuickScan').disabled = true;
      document.getElementById('btnDeepScan').disabled = true;
      document.getElementById('btnStopServer').textContent = '关闭提示';
      document.getElementById('btnStopServer').addEventListener('click', e => { e.stopImmediatePropagation(); banner.classList.add('hidden'); }, true);
      initEvents();
      renderCurrentTab();
      return;
    }

    document.getElementById('serverModeLabel').textContent = '在线面板 · ' + window.location.host;
    initEvents();
    try {
      const data = await api('/api/bootstrap', null, 'GET');
      state.snapshot = data.snapshot;
      state.catalog = data.catalog || state.catalog;
      state.settings = data.settings || state.settings;
      renderCurrentTab();
      const hasRecent = state.snapshot && state.snapshot.collectedAt &&
        ((Date.now() - new Date(String(state.snapshot.collectedAt).replace(/-/g, '/')).getTime()) < 2 * 3600 * 1000);
      if (!hasRecent) runScan(false);
      else toast('已加载最近体检快照（' + state.snapshot.collectedAt + '）。可点击「快速体检」获取最新状态。');
    } catch (err) {
      document.getElementById('appContent').innerHTML = '<div class="alert-box crit">无法连接维护中心后端：' + esc(err.message) + '<br>请通过项目目录中的「维护中心.cmd」打开面板，确保地址栏带有完整 token 参数。</div>';
    }

    setInterval(() => {
      if (IS_STATIC) return;
      api('/api/heartbeat', {}).catch(() => {});
    }, 20000);
  }

  if (document.readyState === 'loading') document.addEventListener('DOMContentLoaded', bootstrap);
  else bootstrap();
})();
