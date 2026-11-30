'use strict';

const $ = (sel) => document.querySelector(sel);
const state = { summary: null, targets: [], web: [], reports: [], tab: 'overview' };

function esc(value) {
  return String(value ?? '').replace(/[&<>"']/g, (c) => ({
    '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;',
  }[c]));
}

function fmt(iso) {
  if (!iso) return '—';
  const d = new Date(iso);
  if (Number.isNaN(d.getTime())) return String(iso);
  return d.toLocaleString('zh-CN', { month: '2-digit', day: '2-digit', hour: '2-digit', minute: '2-digit' });
}

function rel(iso) {
  if (!iso) return '';
  const d = new Date(iso);
  if (Number.isNaN(d.getTime())) return '';
  const s = Math.floor((Date.now() - d.getTime()) / 1000);
  if (s < 60) return `${s} 秒前`;
  if (s < 3600) return `${Math.floor(s / 60)} 分钟前`;
  if (s < 86400) return `${Math.floor(s / 3600)} 小时前`;
  return `${Math.floor(s / 86400)} 天前`;
}

function toast(message, isError = false) {
  const el = $('#toast');
  el.textContent = message;
  el.classList.toggle('error', isError);
  el.classList.add('show');
  clearTimeout(toast._t);
  toast._t = setTimeout(() => el.classList.remove('show'), 3200);
}

async function api(path, options = {}) {
  const headers = { 'X-UW-Dashboard': '1', ...(options.headers || {}) };
  if (options.body !== undefined) headers['Content-Type'] = 'application/json';
  const res = await fetch(path, {
    ...options,
    headers,
    body: options.body !== undefined ? JSON.stringify(options.body) : undefined,
  });
  const data = await res.json().catch(() => ({}));
  if (!res.ok) throw new Error(data.error || `HTTP ${res.status}`);
  return data;
}

async function post(path, payload) {
  return api(path, { method: 'POST', body: payload });
}

function statusTag(value) {
  const v = String(value || '').toLowerCase();
  if (['ok', 'done', 'merged', 'pushed', 'idle', 'running', 'loaded'].includes(v)) return `<span class="tag ok">${esc(v)}</span>`;
  if (['error', 'failed', 'fail', 'blocked'].includes(v)) return `<span class="tag err">${esc(v)}</span>`;
  if (['warn', 'partial', 'interrupted', 'skipped', 'empty'].includes(v)) return `<span class="tag warn">${esc(v)}</span>`;
  return `<span class="tag">${esc(v || '—')}</span>`;
}

function setTab(name) {
  state.tab = name;
  document.querySelectorAll('.tab').forEach((b) => b.classList.toggle('active', b.dataset.tab === name));
  document.querySelectorAll('.panel').forEach((p) => p.classList.toggle('active', p.id === `tab-${name}`));
  if (name === 'reports' && !state.reports.length) loadReports();
}

/* ---------------------------------------------------------------- summary */

async function loadSummary() {
  const s = await api('/api/summary');
  state.summary = s;
  $('#profileLine').textContent = `${s.profile.displayName} · ${s.profile.projectRoot}`;
  const pill = $('#statePill');
  pill.textContent = s.state.enabled ? '已启用' : '已停用';
  pill.className = `pill ${s.state.enabled ? 'ok' : 'off'}`;

  const lr = s.state.lastRun || {};
  $('#lastRun').textContent = lr.status ? `${lr.status} · ${lr.groupsOk ?? '?'}/${lr.groupsTotal ?? '?'} 组` : '—';
  $('#lastRunMeta').textContent = lr.startedAt ? `${fmt(lr.startedAt)} · ${rel(lr.startedAt)}` : '还没有运行记录';

  const p = s.pending;
  $('#pendingLine').textContent = `${p.review} / ${p.apply} / ${p.merge}`;

  const la = s.state.lastApply || {};
  $('#lastApply').textContent = la.status ? la.status : '—';
  $('#lastApplyMeta').textContent = la.startedAt ? `${fmt(la.startedAt)} · ${rel(la.startedAt)}` : '没有实施记录';

  const lm = s.state.lastMerge || {};
  const lmSha = lm.mainSha || lm.sha || '';
  const lmAt = lm.at || lm.startedAt || '';
  $('#lastMerge').textContent = lmSha ? lmSha.slice(0, 8) : (lm.status || '—');
  $('#lastMergeMeta').textContent = lmAt ? `${fmt(lmAt)} · ${rel(lmAt)}` : '没有合并记录';

  const rows = (s.launchd || []).map((j) => `
    <tr>
      <td>${esc(j.job)}</td>
      <td>${j.loaded ? statusTag(j.pid && j.pid !== '-' ? 'running' : 'loaded') : '<span class="tag err">未加载</span>'}</td>
      <td class="mono">${esc(j.pid || '—')}</td>
      <td class="mono">${esc(j.status || '—')}</td>
    </tr>`).join('');
  $('#launchdRows').innerHTML = rows || '<tr><td colspan="4" class="muted">无任务</td></tr>';
  $('#launchdHint').textContent = `${(s.launchd || []).filter((j) => j.loaded).length}/${(s.launchd || []).length} 已加载`;

  const web = state.web.length ? state.web : await loadWeb(false);
  $('#webOverview').innerHTML = web.slice(0, 5).map((w) => `
    <li><div class="row"><span>${esc(w.name)}</span>${statusTag(w.state ? w.state.status : 'never')}</div>
    <div class="sub">${esc(w.url)}${w.state && w.state.lastCheckedAt ? ` · ${rel(w.state.lastCheckedAt)}` : ''}</div></li>
  `).join('') || '<li class="muted">还没有网页源</li>';
}

/* ---------------------------------------------------------------- targets */

async function loadTargets() {
  const data = await api('/api/targets');
  state.targets = data.targets || [];
  renderTargets();
}

function renderTargets() {
  const q = ($('#targetFilter').value || '').trim().toLowerCase();
  const rows = state.targets.filter((t) =>
    !q || [t.name, t.group, t.ecosystem, t.installed, t.latest, t.action].join(' ').toLowerCase().includes(q));
  $('#targetRows').innerHTML = rows.map((t) => `
    <tr>
      <td class="mono">${esc(t.name)}${t.pinned ? ' <span class="tag warn">pinned</span>' : ''}</td>
      <td>${esc(t.group)}</td><td>${esc(t.ecosystem)}</td>
      <td class="mono">${esc(t.installed || '—')}</td>
      <td class="mono">${esc(t.latest || '—')}</td>
      <td>${statusTag(t.action || '—')}</td>
    </tr>`).join('') || '<tr><td colspan="6" class="muted">没有匹配的 target</td></tr>';
}

/* ------------------------------------------------------------------- web */

function webItem(w) {
  const st = w.state || {};
  const status = st.status || 'never';
  const enabled = w.enabled !== false;
  return `<div class="web-item" data-slug="${esc(w.slug)}">
    <div class="head">
      <div>
        <div class="name">${esc(w.name)} ${enabled ? '' : '<span class="tag">已停用</span>'}</div>
        <div class="url">${esc(w.url)}</div>
      </div>
      <div>${statusTag(status)}</div>
    </div>
    <div class="meta">
      <span>${esc(w.mode === 'keyword' ? `关键词：${w.keyword}` : '内容变化')}</span>
      <span>选择器：${esc(w.selector || '整页')}</span>
      <span>每 ${esc(w.intervalMinutes)} 分钟</span>
      <span>检查：${st.lastCheckedAt ? `${fmt(st.lastCheckedAt)} · ${rel(st.lastCheckedAt)}` : '从未'}</span>
      ${st.changedAt ? `<span class="tag warn">最近变化 ${rel(st.changedAt)}</span>` : ''}
    </div>
    ${st.error ? `<div class="sub" style="color:var(--danger)">${esc(st.error)}</div>` : ''}
    <div class="actions">
      <button class="btn btn-quiet" data-action="check" type="button">立即检查</button>
      <button class="btn btn-quiet" data-action="toggle" type="button">${enabled ? '停用' : '启用'}</button>
      ${st.report ? `<button class="btn btn-quiet" data-action="report" data-report="${esc(st.report)}" type="button">查看报告</button>` : ''}
      <button class="btn btn-danger" data-action="remove" type="button">删除</button>
    </div>
  </div>`;
}

async function loadWeb(render = true) {
  const data = await api('/api/web');
  state.web = data.sources || [];
  if (render) {
    $('#webCount').textContent = `${state.web.length} 个源`;
    $('#webList').innerHTML = state.web.map(webItem).join('') || '<p class="muted">还没有网页源。左侧添加一个。</p>';
  }
  return state.web;
}

async function onWebClick(event) {
  const btn = event.target.closest('button[data-action]');
  if (!btn) return;
  const item = btn.closest('.web-item');
  const slug = item.dataset.slug;
  const action = btn.dataset.action;
  if (action === 'report') {
    setTab('reports');
    await loadReport(btn.dataset.report);
    return;
  }
  btn.disabled = true;
  try {
    if (action === 'check') {
      toast(`检查 ${slug}…`);
      const res = await post('/api/web', { action: 'check', slug });
      if (!res.ok) throw new Error(res.error);
      const changed = (res.result.changed || []).length;
      const errors = (res.result.errors || []).length;
      toast(changed ? `${slug} 有变化` : errors ? `${slug} 检查失败` : `${slug} 无变化`, !!errors);
      await Promise.all([loadWeb(), loadSummary()]);
    } else if (action === 'toggle') {
      const src = state.web.find((w) => w.slug === slug);
      const res = await post('/api/web', { action: 'update', slug, enabled: !(src.enabled !== false) });
      if (!res.ok) throw new Error(res.error);
      await loadWeb();
    } else if (action === 'remove') {
      if (!confirm(`删除网页源 ${slug}？`)) return;
      const res = await post('/api/web', { action: 'remove', slug });
      if (!res.ok) throw new Error(res.error);
      toast(`已删除 ${slug}`);
      await loadWeb();
    }
  } catch (err) {
    toast(err.message, true);
  } finally {
    btn.disabled = false;
  }
}

async function onWebSubmit(event) {
  event.preventDefault();
  const form = event.target;
  const payload = Object.fromEntries(new FormData(form).entries());
  payload.intervalMinutes = Number(payload.intervalMinutes || 60);
  $('#webFormMsg').textContent = '添加中…';
  try {
    const res = await post('/api/web', { action: 'add', ...payload });
    if (!res.ok) throw new Error(res.error);
    const slug = res.result.slug;
    toast(`已添加 ${payload.name}`);
    form.reset();
    $('#webFormMsg').textContent = '已添加，正在首次检查…';
    const checked = await post('/api/web', { action: 'check', slug });
    $('#webFormMsg').textContent = checked.ok ? '已添加并完成首次检查' : '已添加；首次检查失败';
    await Promise.all([loadWeb(), loadSummary()]);
  } catch (err) {
    $('#webFormMsg').textContent = '';
    toast(err.message, true);
  }
}

/* ------------------------------------------------------------------ runs */

async function loadRuns() {
  const data = await api('/api/runs');
  $('#runJson').textContent = JSON.stringify({
    lastRun: data.lastRun, lastApply: data.lastApply, lastMerge: data.lastMerge,
  }, null, 2);
  $('#recordRows').innerHTML = (data.records || []).map((r) => `
    <tr>
      <td>${esc(r.mtime)}</td><td>${esc(r.batch)}</td>
      <td>${esc((r.targets || []).join(', '))}</td>
      <td class="mono">${esc(r.branch)}</td>
      <td>${statusTag(r.status)}</td>
      <td class="mono">${esc((r.commit || '').slice(0, 8))}</td>
    </tr>`).join('') || '<tr><td colspan="6" class="muted">没有实施记录</td></tr>';
}

/* --------------------------------------------------------------- reports */

async function loadReports() {
  const data = await api('/api/reports');
  state.reports = data.reports || [];
  $('#reportsCount').textContent = `${state.reports.length} 份`;
  $('#reportList').innerHTML = state.reports.map((r) => `
    <li data-report="${esc(r.name)}">
      <div class="row"><span class="mono">${esc(r.name)}</span><span class="tag">${esc(r.kind)}</span></div>
      <div class="sub">${esc(r.mtime)} · ${Math.max(1, Math.round(r.size / 1024))} KB</div>
    </li>`).join('') || '<li class="muted">还没有报告</li>';
}

async function loadReport(name) {
  if (!name) return;
  try {
    const data = await api(`/api/report?name=${encodeURIComponent(name)}`);
    $('#reportTitle').textContent = name;
    $('#reportBody').textContent = data.text;
    document.querySelectorAll('#reportList li').forEach((li) =>
      li.classList.toggle('active', li.dataset.report === name));
  } catch (err) {
    toast(err.message, true);
  }
}

async function onReportClick(event) {
  const li = event.target.closest('#reportList li[data-report]');
  if (li) await loadReport(li.dataset.report);
}

/* ---------------------------------------------------------------- wiring */

function bind() {
  document.querySelectorAll('.tab').forEach((btn) =>
    btn.addEventListener('click', () => setTab(btn.dataset.tab)));
  document.querySelectorAll('[data-goto]').forEach((btn) =>
    btn.addEventListener('click', () => setTab(btn.dataset.goto)));
  $('#refreshBtn').addEventListener('click', () => refreshAll(true));
  $('#runWatch').addEventListener('click', async () => {
    if (!confirm('立即启动一轮完整巡检？会启动 agent 并产生费用。')) return;
    const btn = $('#runWatch');
    btn.disabled = true;
    try {
      const res = await post('/api/watch', {});
      toast(`巡检已启动（pid ${res.pid}）`);
    } catch (err) {
      toast(err.message, true);
    } finally {
      btn.disabled = false;
    }
  });
  $('#targetFilter').addEventListener('input', renderTargets);
  $('#webForm').addEventListener('submit', onWebSubmit);
  $('#webList').addEventListener('click', onWebClick);
  $('#reportList').addEventListener('click', onReportClick);
}

async function refreshAll(showError = false) {
  try {
    await Promise.all([loadSummary(), loadTargets(), loadWeb(), loadRuns()]);
  } catch (err) {
    if (showError) toast(err.message, true);
  }
}

document.addEventListener('DOMContentLoaded', async () => {
  bind();
  await refreshAll(true);
  setInterval(() => { if (!document.hidden) loadSummary().catch(() => {}); }, 30000);
});
