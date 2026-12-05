// AiCeo dashboard. Same-origin JSON only; every untrusted string uses textContent.
'use strict';

const state = { csrf: null, offset: 0 };
const $ = (id) => document.getElementById(id);

function el(tag, text, cls) {
  const e = document.createElement(tag);
  if (text !== undefined && text !== null) e.textContent = String(text);
  if (cls) e.className = cls;
  return e;
}
function when(ts) { return ts ? new Date(ts).toLocaleString() : '—'; }
function row(cells) {
  const tr = document.createElement('tr');
  for (const c of cells) {
    const td = document.createElement('td');
    if (c instanceof Node) td.appendChild(c); else td.textContent = c === null || c === undefined ? '—' : String(c);
    tr.appendChild(td);
  }
  return tr;
}
function fill(id, nodes, emptyText, cols) {
  const t = $(id);
  t.replaceChildren(...nodes);
  if (!nodes.length) { const tr = row([emptyText]); tr.firstChild.colSpan = cols; t.appendChild(tr); }
}

async function api(path, opts = {}) {
  const headers = { 'Accept': 'application/json' };
  if (opts.body !== undefined) headers['Content-Type'] = 'application/json';
  if (opts.method === 'POST' && state.csrf) headers['X-CSRF-Token'] = state.csrf;
  const res = await fetch(path, { method: opts.method || 'GET', headers, credentials: 'same-origin',
    body: opts.body === undefined ? undefined : JSON.stringify(opts.body) });
  let data = null;
  try { data = await res.json(); } catch (_) { /* non-JSON */ }
  return { status: res.status, data };
}

function showLogin(msg) {
  $('app').hidden = true; $('controls').hidden = true; $('login').hidden = false;
  $('login-error').textContent = msg || '';
}

async function login(ev) {
  ev.preventDefault();
  const r = await api('/api/login', { method: 'POST', body: { token: $('token').value.trim() } });
  $('token').value = '';
  if (r.status !== 200) {
    showLogin(r.status === 429 ? 'Too many attempts. Wait a minute.' : 'Token rejected.');
    return;
  }
  state.csrf = r.data.csrf;
  start();
}

async function start() {
  const s = await api('/api/session');
  if (s.status !== 200) { showLogin(); return; }
  state.csrf = s.data.csrf;
  $('login').hidden = true; $('app').hidden = false; $('controls').hidden = false;
  await refresh();
}

function renderDashboard(d) {
  const t = d.tickets || {}, m = d.messages || {}, q = d.queue || {}, model = d.model || {};
  $('s-tracked').textContent = t.tracked ?? '–';
  $('s-progress').textContent = t.in_progress ?? '–';
  $('s-awaiting').textContent = t.awaiting_answer ?? '–';
  $('s-blockers').textContent = (d.blockers || []).length;
  $('s-sent').textContent = m.sent_24h ?? '–';
  $('s-replies').textContent = m.replies_24h ?? '–';
  $('s-lag').textContent = q.lag_s === undefined ? 'no heartbeat' : `${q.lag_s}s`;
  $('s-latency').textContent = model.avg_latency_ms_24h ? `${(model.avg_latency_ms_24h / 1000).toFixed(1)}s` : '–';

  const r = d.readiness || {};
  const labels = { migrations_ok: 'Migrations', scheduler_ok: 'Scheduler', queue_ok: 'Queue', model_ok: 'Model',
    jira_ok: 'Jira', slack_ok: 'Slack', manager_ok: 'Manager', outbound_enabled: 'Outbound enabled' };
  $('readiness').replaceChildren(...Object.keys(labels).map((k) =>
    el('li', `${r[k] ? '✔' : '✖'} ${labels[k]}`, r[k] ? 'ok' : 'bad')));
  const pill = $('mode-pill');
  if (r.paused) { pill.textContent = 'Paused'; pill.className = 'pill bad'; }
  else if (r.outbound_enabled) { pill.textContent = 'Managing'; pill.className = 'pill ok'; }
  else { pill.textContent = 'Outbound off'; pill.className = 'pill warnc'; }
  $('notice').textContent = (model.provider && !model.provider.local)
    ? `Inference uses a remote provider (${model.provider.kind}); selected organization data leaves this machine.` : '';

  fill('integrations', (d.integrations || []).map((i) => {
    const st = el('span', i.enabled ? i.status : 'disabled', i.status === 'ok' && i.enabled ? 'ok' : 'bad');
    return row([i.kind, i.name, st, when(i.last_success_at), ['jira', 'slack', 'openai'].includes(i.kind) ? 'yes' : 'no']);
  }), 'No integrations configured yet.', 5);

  fill('blockers', (d.blockers || []).map((b) =>
    row([b.ticket, b.title, b.dependency, b.dependency_status, b.origin, when(b.since)])),
  'No known blockers. Synergy is at record levels (or nobody has told us).', 6);

  $('alerts').replaceChildren(...(d.alerts || []).map((a) =>
    el('li', `${when(a.at)} — ${a.event} (${a.severity})`, a.severity === 'alert' ? 'bad' : 'warnc')));
  if (!(d.alerts || []).length) $('alerts').replaceChildren(el('li', 'No alerts in the last 24 hours.', 'ok'));
}

function renderReports(items) {
  const box = $('reports');
  box.replaceChildren();
  if (!items.length) { box.appendChild(el('p', 'No reports yet. The next one is generated after the reporting hour.')); return; }
  for (const r of items.slice(0, 5)) {
    const div = el('div', null, 'report');
    div.appendChild(el('h3', `${r.local_date} · ${r.manager}`));
    if (r.narrative) {
      div.appendChild(el('strong', r.narrative.headline));
      div.appendChild(el('p', r.narrative.narrative));
    } else {
      div.appendChild(el('p', r.narrative_error || 'Narrative pending.', 'warnc'));
    }
    const f = r.facts || {}, tk = f.tickets || {};
    const lines = [
      `Open ${tk.open} · in progress ${tk.in_progress} · blocked ${tk.blocked} · unmapped ${tk.unassigned_or_unmapped}`,
      ...(f.blockers || []).map((b) => `Blocker: ${b.ticket} waits on ${b.dependency} (${b.dependency_status})`),
      ...(f.warnings || []).map((w) => `Warning: ${w}`),
    ];
    div.appendChild(el('div', lines.join('\n'), 'facts'));
    box.appendChild(div);
  }
}

function renderActions(items) {
  fill('actions', items.map((a) => {
    const detail = [a.classification, a.dependency && `waits on ${a.dependency}`, a.summary, a.last_error]
      .filter(Boolean).join(' · ');
    let btn = '';
    if (a.state === 'approval_required') {
      btn = el('button', 'Approve resend');
      btn.addEventListener('click', async () => {
        btn.disabled = true;
        await api('/api/approve', { method: 'POST', body: { action_id: a.id } });
        refresh();
      });
    }
    const st = el('span', a.state, ['failed', 'uncertain', 'approval_required'].includes(a.state) ? 'bad'
      : a.state === 'done' ? 'ok' : 'warnc');
    return row([when(a.created_at), a.kind, st, (a.ticket_keys || []).join(', '), detail, btn]);
  }), 'Nothing has happened yet. Very on-brand for management.', 6);
}

function renderNotes(items) {
  const box = $('notes');
  box.replaceChildren();
  if (!items.length) { box.appendChild(el('p', 'No note yet. Configure a market integration to get one every Monday.')); return; }
  for (const n of items.slice(0, 5)) {
    const div = el('div', null, 'report');
    div.appendChild(el('h3', `Week of ${n.week_start} · ${n.company} (${n.symbol})`));
    if (n.comment) {
      div.appendChild(el('strong', n.headline));
      div.appendChild(el('p', n.comment));
    } else {
      div.appendChild(el('p', n.error || 'Note pending.', 'warnc'));
    }
    div.appendChild(el('div', `Actual figures: ${n.figures}`, 'facts'));
    box.appendChild(div);
  }
}

async function refresh() {
  const [d, r, a] = await Promise.all([api('/api/dashboard'), api('/api/reports'),
    api(`/api/actions?offset=${state.offset}`)]);
  if (d.status === 401) { showLogin('Session expired.'); return; }
  if (d.data) renderDashboard(d.data);
  if (r.data) { renderReports(r.data.items || []); renderNotes(r.data.shareholder_notes || []); }
  if (a.data) renderActions(a.data.items || []);
}

async function post(path, body) {
  const r = await api(path, { method: 'POST', body: body || {} });
  if (r.status === 409 && r.data && r.data.failed) {
    alert(`Cannot resume yet. Failing checks: ${r.data.failed.join(', ')}`);
  } else if (r.status >= 400) {
    alert(`Request failed (${r.status}).`);
  }
  refresh();
}

document.addEventListener('DOMContentLoaded', () => {
  $('login-form').addEventListener('submit', login);
  $('btn-pause').addEventListener('click', () => post('/api/pause'));
  $('btn-resume').addEventListener('click', () => {
    if (confirm('Enable outbound management messages to employees?')) post('/api/resume', { enable_outbound: true });
  });
  $('btn-logout').addEventListener('click', async () => { await api('/api/logout', { method: 'POST', body: {} }); showLogin(); });
  $('prev').addEventListener('click', () => { state.offset = Math.max(0, state.offset - 50); refresh(); });
  $('next').addEventListener('click', () => { state.offset += 50; refresh(); });
  start();
  setInterval(() => { if (!$('app').hidden) refresh(); }, 15000);
});
