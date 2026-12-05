// Admin/admin_requisitions.js  -  PHYNX ERP Admin: live Requisition Management
// Uses the existing global client (window.supabaseClient). No keys here.
// The auth check below is only for navigation; the database enforces who may approve.
(async function () {
  const sb = window.supabaseClient;
  const LOGIN = '../Log_in/login.html';
  if (!sb) { console.error('supabaseClient not found: load your connection file first.'); return; }

  // ---------- Helpers ----------
  const $ = (s, r = document) => r.querySelector(s);
  const esc = v => String(v ?? '').replace(/[&<>"']/g,
    c => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));
  const fmtDate = d => d ? new Date(d).toLocaleDateString('en-PH',
    { month: 'short', day: 'numeric', year: 'numeric' }) : '–';
  // Date-only values (YYYY-MM-DD) stay date-only; full timestamps also show the time.
  const fmtStamp = d => {
    if (!d) return '';
    const s = String(d);
    if (s.length === 10) return fmtDate(s + 'T00:00');
    const x = new Date(s);
    if (isNaN(x)) return '';
    return x.toLocaleDateString('en-PH', { month: 'short', day: 'numeric', year: 'numeric' }) + ', ' +
      x.toLocaleTimeString('en-PH', { hour: 'numeric', minute: '2-digit' });
  };
  const toTime = d => { if (!d) return NaN; const s = String(d); return new Date(s.length === 10 ? s + 'T00:00' : s).getTime(); };
  const num = n => Number(n).toLocaleString('en-PH', { maximumFractionDigits: 3 });
  const STAGES = {
    'Admin Review': ['Awaiting Admin Approval','pending'],
    'Rejected': ['Rejected by Admin','rejected'],
    'Rejection Unknown': ['Rejected (decision unverified)','rejected'],
    'Inventory Declined': ['Declined by Inventory','rejected'],
    'Inventory Validation': ['Awaiting Inventory Review','received'],
    'Ready to Release': ['Awaiting Stock Release','received'],
    'Partially Released': ['Partially Released','inspection'],
    'Released': ['Awaiting Receipt Confirmation','inspection'],
    'Awaiting Procurement': ['Awaiting Procurement','received'],
    'Awaiting Finance': ['Awaiting Finance Approval','pending'],
    'Budget Revision': ['Budget Needs Revision','inspection'],
    'Ready to Order': ['Awaiting Purchase Order','received'],
    'Awaiting Delivery': ['Awaiting Delivery','received'],
    'Awaiting Inspection': ['Awaiting Inspection','inspection'],
    'Delivery Issues': ['Delivery Issues','inspection'],
    'Completed': ['Completed','approved'],
    'Unknown': ['Progress Unverified','']
  };
  // Queue membership and filters use the requisition's stored status, not linked purchasing stages.
  const statusLabels = {Pending:'Pending Approval', Approved:'Approved', Partial:'Partially Released', Rejected:'Rejected', Completed:'Completed'};
  const groups = {'For Approval':['Pending'], 'In Progress':['Approved','Partial'], 'Completed':['Completed'], 'Rejected':['Rejected'], 'All Records':Object.keys(statusLabels)};
  const inGroup = (r,g) => g === 'All Records' || groups[g].includes(r.source_status);
  const sourceBadge = r => { const colors = {Pending:'pending',Approved:'approved',Partial:'inspection',Rejected:'rejected',Completed:'approved'}; return `<span class="status ${colors[r.source_status] || ''}">${esc(statusLabels[r.source_status] || r.source_status || 'Status unavailable')}</span>`; };
  let linked = new Map(), finance = new Map(), linkedError = false;
  const keyOf = r => `${r.source_table}:${r.source_id}`;
  const stageOf = r => {
    if (r.source_status === 'Pending') return 'Admin Review';
    if (r.source_status === 'Rejected') return r.adminDecision === 'Approved' ? 'Inventory Declined' : r.adminDecision === 'Rejected' ? 'Rejected' : 'Rejection Unknown';
    if (r.source_status === 'Completed') return 'Completed';
    if (r.workflow_stage === 'Released') return 'Released';
    if (r.source_status === 'Partial' || r.workflow_stage === 'Partially Released') return 'Partially Released';
    const ps = linked.get(keyOf(r)) || [];
    const stages = ps.map(p => {
      const f = finance.get(String(p.pr_id));
      if (p.delivery_status === 'With Issues') return 'Delivery Issues';
      if (p.delivery_status === 'Received' && p.accepted_qty == null) return 'Awaiting Inspection';
      if (p.delivery_status === 'Completed' || (p.delivery_status === 'Received' && p.accepted_qty != null)) return 'Inventory Validation';
      if (p.po_id) return 'Awaiting Delivery';
      if (f?.finance_status === 'Rejected' || p.pr_status === 'Rejected') return 'Budget Revision';
      if (f?.finance_status === 'Approved' || p.pr_status === 'Approved') return 'Ready to Order';
      if (f?.procurement_submitted_at && f.finance_status === 'Pending') return 'Awaiting Finance';
      return f ? 'Awaiting Procurement' : 'Unknown';
    });
    for (const st of ['Delivery Issues','Budget Revision','Awaiting Inspection','Awaiting Procurement','Awaiting Finance','Ready to Order','Awaiting Delivery','Unknown','Inventory Validation','Ready to Release']) if (stages.includes(st)) return st;
    if (r.workflow_stage === 'Awaiting Procurement') return 'Awaiting Procurement';
    if (linkedError) return 'Unknown';
    if (r.inventory_confirmed) return 'Ready to Release';
    return r.workflow_stage === 'Inventory Validation' || r.source_status === 'Approved' ? 'Inventory Validation' : 'Unknown';
  };
  const stageBadge = st => { const [l,c] = STAGES[st] || STAGES.Unknown; return `<span class="status ${c}">${esc(l)}</span>`; };
  const progressBadge = stageBadge;
  const decisionLabel = r => r.source_status === 'Pending' ? 'Pending' : r.adminDecision || 'Decision unverified';
  const itemsText = r => (r.items || []).map(i => `${i.name}, ${num(i.qty)} ${i.unit}`).join('; ') || '–';

  function toast(message) {
    document.querySelectorAll('.rw-toast').forEach(t => t.remove());
    const t = document.createElement('div');
    t.className = 'rw-toast'; t.setAttribute('role', 'status'); t.textContent = message;
    document.body.appendChild(t);
    setTimeout(() => t.remove(), 3000);
  }

  async function logout() {
    if (document.querySelector('#admin-logout-dialog')) return;
    const dialog = document.createElement('dialog');
    dialog.id = 'admin-logout-dialog';
    dialog.innerHTML = `<h2>Log out?</h2><p>You will be returned to the login page.</p><p class="acts"><button type="button" data-cancel>Cancel</button><button type="button" class="pri" data-confirm>Log out</button></p><p role="alert" hidden></p>`;
    document.body.appendChild(dialog);
    dialog.addEventListener('close', () => { dialog.remove(); $('#logout-link').focus(); });
    dialog.querySelector('[data-cancel]').onclick = () => dialog.close();
    dialog.addEventListener('click', e => { if(e.target === dialog) { const r=dialog.getBoundingClientRect(); if(e.clientX<r.left||e.clientX>r.right||e.clientY<r.top||e.clientY>r.bottom) dialog.close(); } });
    dialog.querySelector('[data-confirm]').onclick = async () => {
      const buttons = dialog.querySelectorAll('button'); buttons.forEach(b=>b.disabled=true);
      try { const {error}=await sb.auth.signOut(); if(error) throw error; location.replace(LOGIN); }
      catch(e) { const msg=dialog.querySelector('[role=alert]'); msg.hidden=false; msg.textContent=e.message || 'Could not log out. Try again.'; buttons.forEach(b=>b.disabled=false); }
    };
    dialog.showModal();
  }
  const logoutLink = $('#logout-link');
  if (logoutLink) logoutLink.addEventListener('click', e => { e.preventDefault(); logout(); });

  // ---------- Auth gate ----------
  const { data: { session } } = await sb.auth.getSession();
  if (!session) { location.href = LOGIN; return; }
  const { data: me } = await sb.from('profiles').select('username, department')
    .eq('id', session.user.id).single();
  if (!me || String(me.department).toLowerCase() !== 'admin') {
    alert('This page is for Admin accounts only.'); location.href = LOGIN; return;
  }
  const nameEl = $('.staff span'), avEl = $('.avatar');
  if (nameEl) nameEl.textContent = me.username;
  if (avEl) avEl.textContent = me.username.charAt(0).toUpperCase();
  sb.auth.onAuthStateChange(ev => { if (ev === 'SIGNED_OUT') location.href = LOGIN; });

  // ---------- Elements (found by structure, so no HTML ids are required) ----------
  const sec = $('#requisitions');
  const tbody = $('tbody', sec);
  const search = $('.toolbar input[type=search]', sec);
  const [deptSel, statusSel] = sec.querySelectorAll('.toolbar select');
  const reqMetrics = sec.querySelectorAll('.metrics .metric-value');
  const dashVals = document.querySelectorAll('#dashboard .metrics .metric-value');
  const dashFoots = document.querySelectorAll('#dashboard .metrics .metric-foot');
  const dashBody = $('#dashboard .content-grid .panel tbody');

  const actions = $('.actions', sec);
  if (actions) {
    const rb = document.createElement('button');
    rb.type = 'button'; rb.className = 'button button-light'; rb.id = 'rw-refresh'; rb.textContent = 'Refresh';
    actions.prepend(rb);
    rb.addEventListener('click', () => load());
  }

  // Dashboard counters 3 and 4 are filled by admin_modules.js; only touch them if it is not loaded.
  [2, 3].forEach(i => {
    if (dashVals[i] && dashVals[i].textContent.trim() === '…') {
      setTimeout(() => {
        if (dashVals[i].textContent.trim() === '…') { dashVals[i].textContent = '–'; if (dashFoots[i]) dashFoots[i].textContent = 'Not available'; }
      }, 8000);
    }
  });

  let rows = [];
  let activeGroup = "For Approval", page = 1;
  const pageSize = 10;
  const groupBar = $("#req-status-tabs");
  const pager = $("#req-pagination");
  let loading = false, loadFailed = false;
  const queueTitles = {"For Approval":"Pending requisitions","In Progress":"Ongoing requisitions","Completed":"Completed requisitions","Rejected":"Rejected requisitions","All Records":"All requisitions"};

  // ---------- Loading / error states ----------
  function showLoading() {
    reqMetrics.forEach(m => { m.textContent = '…'; });
    [0, 1].forEach(i => { if (dashVals[i]) dashVals[i].textContent = '…'; });
    tbody.innerHTML = '<tr><td colspan="6" class="loading-msg">Loading requisitions…</td></tr>';
    if (dashBody) dashBody.innerHTML = '<tr><td colspan="5" class="loading-msg">Loading…</td></tr>';
  }
  function showError(msg) {
    loadFailed = true;
    groupBar.innerHTML = ""; pager.innerHTML = "";
    $("#req-queue-count").textContent = "Records unavailable";
    [search,deptSel,statusSel].forEach(e=>e.disabled=true);
    reqMetrics.forEach(m => { m.textContent = '–'; });
    [0, 1].forEach(i => { if (dashVals[i]) dashVals[i].textContent = '–'; });
    const html = cols => `<tr><td colspan="${cols}" class="error-msg">Could not load requisitions: ${esc(msg)}
      <button type="button" class="mini" data-retry>Try again</button></td></tr>`;
    tbody.innerHTML = html(6);
    if (dashBody) dashBody.innerHTML = html(5);
  }

  // ---------- Data ----------
  async function load(silent) {
    if (loading) return;
    loading = true;
    if (!silent) showLoading();
    try {
    const { data, error } = await sb.from('v_admin_requisitions').select('*')
      .order('submitted_at', { ascending: false });
    if (error) { loading = false; }
    if (error) {
      console.error(error);
      showError(error.message);
      return;
    }
    rows = data || [];
    const [pr, fin, approvals] = await Promise.all([
      sb.from('v_requisition_procurement').select('*'),
      sb.from('purchase_requests').select('id,finance_status,procurement_submitted_at'),
      sb.from('requisition_approvals').select('workflow_id,decision,decided_at').order('decided_at',{ascending:false})
    ]);
    linked = new Map(); finance = new Map(); linkedError = !!(pr.error || fin.error);
    for (const p of pr.data || []) { const k = `${p.source_table}:${p.requisition_id}`; if (!linked.has(k)) linked.set(k,[]); linked.get(k).push(p); }
    for (const f of fin.data || []) finance.set(String(f.id),f);
    const decisions = new Map(); for (const a of approvals.data || []) if (!decisions.has(String(a.workflow_id))) decisions.set(String(a.workflow_id),a.decision);
    for (const r of rows) r.adminDecision = decisions.get(String(r.workflow_id));
    $('#req-data-note').textContent = [linkedError ? 'Some purchasing progress could not be verified.' : '', approvals.error ? 'Some Admin decision history could not be verified.' : ''].filter(Boolean).join(' ');
    loadFailed = false;
    [search,deptSel,statusSel].forEach(e=>e.disabled=false);
    fillFilters(); render(); renderDashboard();
    } catch(e) { showError(e.message || "Connection failed"); } finally { loading = false; }
  }

  function fillFilters() {
    const d = deptSel.value, s = statusSel.value;
    const depts = [...new Set(rows.map(r => r.department))].sort();
    deptSel.innerHTML = '<option value="">All departments</option>' +
      depts.map(x => `<option value="${esc(x)}">${esc(x)}</option>`).join('');
    statusSel.innerHTML = '<option value="">All statuses</option>' +
      groups[activeGroup].map(k => `<option value="${esc(k)}">${esc(statusLabels[k])}</option>`).join('');
    statusSel.hidden = groups[activeGroup].length === 1;
    deptSel.value = depts.includes(d) ? d : ""; statusSel.value = groups[activeGroup].includes(s) ? s : "";
  }

  // ---------- Requisition Management page ----------
  function rowHtml(r) {
    const pending = r.source_status === 'Pending';
    return `<tr>
      <td class="primary-cell">${esc(r.reference)}</td><td>${esc(r.department)}</td>
      <td>${esc(itemsText(r))}</td><td>${fmtDate(r.submitted_at)}</td><td>${sourceBadge(r)}<div class="secondary-cell">Admin: ${esc(decisionLabel(r))}</div></td>
      <td><div class="row-actions">
        <button class="mini" data-act="view" data-id="${r.workflow_id}">${pending ? 'Review' : 'View'}</button>
      </div></td></tr>`;
  }

  function render() {
    if (loadFailed) return;
    const q = search.value.trim().toLowerCase();
    groupBar.innerHTML = Object.keys(groups).map(g => `<button type="button" data-group="${g}" aria-pressed="${g===activeGroup}"><span>${g}</span><span class="req-count">${rows.filter(r=>inGroup(r,g)).length}</span></button>`).join('');
    const list = rows.filter(r =>
      inGroup(r,activeGroup) &&
      (!deptSel.value || r.department === deptSel.value) &&
      (!statusSel.value || r.source_status === statusSel.value) &&
      (!q || [r.reference, r.department, r.title, itemsText(r)].join(' ').toLowerCase().includes(q)));
    $("#req-queue-title").textContent = queueTitles[activeGroup];
    $("#req-queue-count").textContent = `${list.length} ${list.length===1?"requisition":"requisitions"}`;
    const filtered = !!(q || deptSel.value || statusSel.value);
    const emptyTitle = filtered ? "No matching requisitions" : ({"For Approval":"You’re all caught up","In Progress":"No ongoing requisitions","Completed":"No completed requisitions yet","Rejected":"No rejected requisitions","All Records":"No requisitions yet"})[activeGroup];
    const emptyNote = filtered ? "Try adjusting your search or filters." : ({"For Approval":"New requests awaiting Admin approval will appear here.","In Progress":"Approved requests awaiting fulfillment will appear here.","Completed":"Completed requests will appear here.","Rejected":"Rejected and declined requests will appear here.","All Records":"Submitted requests will appear here."})[activeGroup];
    const pages = Math.max(1,Math.ceil(list.length/pageSize)); page = Math.min(page,pages);
    tbody.innerHTML = list.length ? list.slice((page-1)*pageSize,page*pageSize).map(rowHtml).join('')
      : `<tr><td colspan="6"><div class="req-empty"><span class="req-empty-icon" aria-hidden="true"><svg width="26" height="26" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.5"><rect x="5" y="4" width="14" height="17" rx="2"/><path d="M9 4V2h6v2M9 10h6M9 14h6"/></svg></span><strong>${emptyTitle}</strong><p>${emptyNote}</p>${filtered?'<button type="button" class="mini" data-clear>Clear filters</button>':""}</div></td></tr>`;

    pager.innerHTML = `<span>${list.length ? `${(page-1)*pageSize+1}–${Math.min(page*pageSize,list.length)} of ${list.length} records` : "0 records"}</span><div><button type="button" data-page="-1" ${page===1?'disabled':''}>Previous</button> <span>Page ${page} of ${pages}</span> <button type="button" data-page="1" ${page===pages?'disabled':''}>Next</button></div>`;
    const now = new Date(), sameMonth = d => d && new Date(d).getMonth() === now.getMonth()
      && new Date(d).getFullYear() === now.getFullYear();
    const set = (i, v) => { if (reqMetrics[i]) reqMetrics[i].textContent = v; };
    ['For Approval','In Progress','Completed','Rejected'].forEach((g,i)=>set(i,rows.filter(r=>inGroup(r,g)).length));
  }

  [search, deptSel, statusSel].forEach(el => el.addEventListener(el === search ? 'input' : 'change', () => {page=1; render();}));
  groupBar.addEventListener('click',e=>{const b=e.target.closest('[data-group]'); if(!b)return; activeGroup=b.dataset.group; page=1; statusSel.value=''; fillFilters(); render();});
  pager.addEventListener('click',e=>{const b=e.target.closest('[data-page]'); if(!b||b.disabled)return; page+=Number(b.dataset.page); render();});

  // ---------- Dashboard (counters + awaiting-approval table) ----------
  function renderDashboard() {
    const pending = rows.filter(r => r.source_status === 'Pending');
    const now = new Date();
    const month = rows.filter(r => { const d = new Date(r.submitted_at);
      return d.getMonth() === now.getMonth() && d.getFullYear() === now.getFullYear(); }).length;
    
    
    if (dashVals[0]) dashVals[0].textContent = rows.length;
    if (dashFoots[0]) dashFoots[0].textContent = `${month} submitted this month`;
    if (dashVals[1]) dashVals[1].textContent = pending.length;
    if (dashFoots[1]) dashFoots[1].textContent = 'Waiting for Admin decision';
    if (dashBody) dashBody.innerHTML = pending.length ? pending.slice(0, 5).map(r => `<tr>
      <td class="primary-cell">${esc(r.reference)}</td><td>${esc(r.department)}</td>
      <td>${esc(itemsText(r))}</td><td>${fmtDate(r.submitted_at)}</td><td>${stageBadge('Admin Review')}</td></tr>`).join('')
      : '<tr><td colspan="5" class="empty-msg">No requisitions are waiting for approval.</td></tr>';
  }

  // ---------- Row buttons ----------
  function onTableClick(e) {
    if (e.target.closest('[data-clear]')) { search.value=deptSel.value=statusSel.value=""; page=1; render(); return; }
    if (e.target.closest('[data-retry]')) { load(); return; }
    const b = e.target.closest('button[data-act]'); if (!b) return;
    const r = rows.find(x => String(x.workflow_id) === b.dataset.id);
    if (r) openModal(r, b.dataset.act);
  }
  tbody.addEventListener('click', onTableClick);
  if (dashBody) dashBody.addEventListener('click', onTableClick);

  // ==========================================================================
  // Requisition detail (modal)
  // A Request Information · B Requested Items · C Request Progress
  // D Procurement Progress · E Admin Decision
  // Everything shown comes from the database; nothing is invented.
  // ==========================================================================
  function closeModal() {
    if (deciding) return;
    const m = $('#rw-modal'); if (m) m.remove();
    document.body.classList.remove('modal-open');
  }
  document.addEventListener('keydown', e => { if (e.key === 'Escape') closeModal(); });

  const section = (letter, title, body, id) =>
    `<section class="rq-sec"><h3 class="rq-sec-title">${esc(title)}</h3>
     <div${id ? ` id="${id}"` : ''}>${body}</div></section>`;

  // ----- A. Request information -----
  function infoHtml(r) {
    const f = (label, value, wide) =>
      `<div class="rq-field${wide ? ' rq-wide' : ''}"><dt>${esc(label)}</dt><dd>${value}</dd></div>`;
    return `<dl class="rq-info">
      ${f('Department', esc(r.department))}
      ${f('Submitted by', esc(r.submitted_by_name || '–'))}
      ${f('Date submitted', fmtDate(r.submitted_at))}
      ${f('Needed by', fmtDate(r.needed_by))}
      ${f('Project / Purpose', esc(r.title || '–'))}
      ${f('Reason for request', esc(r.reason || '–'), true)}
    </dl>`;
  }

  // ----- B. Requested items -----
  function itemsHtml(r) {
    const items = r.items || [];
    const pending = r.source_status === 'Pending' || (r.source_status === 'Rejected' && !items.some(i => Number(i.released)>0));
    if (!items.length) return '<div class="mut">No items on this requisition.</div>';
    return `<div class="table-wrap"><table><thead><tr><th>ITEM</th><th class="r">REQUESTED</th>${pending ? '' : '<th class="r">RELEASED</th><th class="r">REMAINING</th>'}</tr></thead><tbody>` +
      items.map(i => {
        const req = Number(i.qty) || 0, rel = Number(i.released) || 0, rem = Math.max(0, req - rel);
        return `<tr><td class="primary-cell">${esc(i.name)}<div class="secondary-cell">${esc(i.sku || '–')}</div></td>
          <td class="r">${num(req)} ${esc(i.unit)}</td>${pending ? '' : `<td class="r">${num(rel)} ${esc(i.unit)}</td><td class="r"><b class="${rem > 0 ? 'rq-rem' : 'rq-done'}">${num(rem)} ${esc(i.unit)}</b></td>`}</tr>`;
      }).join('') + '</tbody></table></div>';
  }

  function fulfillmentHtml(r) {
    const items = r.items || [];
    if (!items.length) return '<div class="mut">No item quantities recorded.</div>';
    const totals = new Map();
    for (const i of items) {
      const unit = i.unit || 'Unit not recorded';
      const t = totals.get(unit) || {req:0,rel:0,rem:0};
      const q = Number(i.qty)||0, l = Number(i.released)||0;
      t.req += q; t.rel += l; t.rem += Math.max(0,q-l); totals.set(unit,t);
    }
    return [...totals].map(([unit,t]) => {
      const pct = t.req > 0 ? Math.min(100,Math.max(0,t.rel/t.req*100)) : 0;
      return `<div class="rq-summary"><div class="rq-summary-grid">${[['Requested',t.req],['Released',t.rel],['Remaining',t.rem]].map(([label,value])=>`<div><span>${label}</span><strong>${num(value)}</strong><small>${esc(unit)}</small></div>`).join('')}</div><progress max="100" value="${pct}" aria-label="Released percentage"></progress><div class="mut">${num(pct)}% released</div>${r.source_status==='Completed' && t.rem>0 ? '<div class="error-msg">Completed status differs from recorded release quantities.</div>' : ''}</div>`;
    }).join('');
  }

  // ----- C. Request progress (timeline from real records only) -----
  // History "to" stages mapped to readable events. null = already covered by another event.
  const HISTORY_EVENT = {
    'Admin Review': null,
    'Rejected': 'Request Rejected',
    'Inventory Validation': 'Inventory Checking',
    'Partially Released': 'Partially Released',
    'Awaiting Procurement': 'Procurement Forwarded',
    'Released': 'Inventory Released',
    'Completed': 'Request Completed'
  };
  const isDelivered = p => !!p.received_date || ['Received', 'Completed'].includes(p.delivery_status);

  function buildEvents(r, tl, proc) {
    const ev = [];
    const ap = (tl && tl.approvals) || [], hi = (tl && tl.history) || [];
    ev.push({ t: r.submitted_at, title: 'Request Submitted',
      sub: r.submitted_by_name ? `by ${r.submitted_by_name} (${r.department})` : r.department, kind: 'info' });
    ap.forEach(a => ev.push({ t: a.at,
      title: a.decision === 'Approved' ? 'Admin Approved' : a.decision === 'Rejected' ? 'Admin Rejected' : `Admin ${a.decision}`,
      sub: a.by ? `by ${a.by}` : '', note: a.remarks,
      kind: a.decision === 'Approved' ? 'ok' : a.decision === 'Rejected' ? 'bad' : 'info' }));
    const hasRejection = ap.some(a => a.decision === 'Rejected');
    hi.forEach(h => {
      const known = Object.prototype.hasOwnProperty.call(HISTORY_EVENT, h.to);
      const title = known ? HISTORY_EVENT[h.to] : h.to;
      if (!title) return;
      if (h.to === 'Rejected' && hasRejection) return;
      ev.push({ t: h.at, title, sub: h.note ? h.note : '',
        kind: h.to === 'Rejected' ? 'bad' : (h.to === 'Completed' || h.to === 'Released') ? 'ok' : 'info' });
    });

    const dated = ev.filter(e => !isNaN(toTime(e.t)));
    const undated = ev.filter(e => isNaN(toTime(e.t)));
    // Delivery received: real received_date. Purchase order: no creation date exists in the data, so it is shown without one.
    const seenDel = new Set(), seenPo = new Set(), poEv = [];
    (proc || []).forEach(p => {
      if (p.po_code && !seenPo.has(p.po_code)) {
        seenPo.add(p.po_code);
        poEv.push({ t: null, title: 'Purchase Order Created', sub: `${p.po_code}${p.po_status ? ' · ' + p.po_status : ''}`, kind: 'info' });
      }
      if (p.delivery_code && isDelivered(p) && p.received_date && !seenDel.has(p.delivery_code)) {
        seenDel.add(p.delivery_code);
        dated.push({ t: p.received_date, title: 'Delivery Received',
          sub: `${p.delivery_code}${p.accepted_qty != null ? ' · accepted ' + num(p.accepted_qty) : ''}`, kind: 'ok' });
      }
    });
    dated.sort((a, b) => toTime(a.t) - toTime(b.t));
    const result = [...dated];
    const at = result.findIndex(e => e.title === 'Delivery Received');
    const extra = [...undated, ...poEv];
    if (at === -1) result.push(...extra); else result.splice(at, 0, ...extra);
    return result;
  }

  function timelineHtml(events) {
    return `<ol class="rq-timeline">` + events.map(e => `<li class="rq-ev rq-ev--${e.kind}">
      <span class="rq-dot"></span>
      <div class="rq-ev-body">
        <div class="rq-ev-title">${esc(e.title)}</div>
        ${e.sub ? `<div class="rq-ev-sub">${esc(e.sub)}</div>` : ''}
        ${e.note ? `<div class="rq-ev-note">“${esc(e.note)}”</div>` : ''}
        <div class="rq-ev-time">${fmtStamp(e.t) || 'Date not recorded'}</div>
      </div></li>`).join('') + '</ol>';
  }

  // ----- D. Procurement progress -----
  function procStatus(p) {
    if (p.delivery_status === 'With Issues') return ['Delivery Issues', 'pill--warn'];
    if (p.delivery_status === 'Received' && p.accepted_qty == null) return ['Awaiting Inspection', 'pill--warn'];
    if (isDelivered(p)) return ['Delivery Received', 'pill--proc'];
    if (p.delivery_code) return ['Awaiting Supplier Delivery', 'pill--warn'];
    if (p.po_code) return ['Purchase Order Created', 'pill--proc'];
    return ['Shortage Forwarded', 'pill--mut'];
  }

  function procurementHtml(r, proc) {
    if (!proc.length) {
      return stageOf(r) === 'Awaiting Procurement'
        ? '<div class="rq-state"><span class="pill pill--proc">Shortage forwarded to Procurement</span><span class="mut">No purchase request has been recorded yet.</span></div>'
        : '<div class="rq-state"><span class="pill pill--mut">Not started</span><span class="mut">No shortage forwarded to Procurement.</span></div>';
    }
    const allDone = proc.every(isDelivered);
    const stage = stageOf(r);
    let overall;
    if (allDone && (stage === 'Completed' || stage === 'Released')) overall = ['Remaining Items Released', 'pill--ok'];
    else if (allDone) overall = ['Delivery Received', 'pill--ok'];
    else if (proc.some(p => p.delivery_code)) overall = ['Awaiting Supplier Delivery', 'pill--warn'];
    else if (proc.some(p => p.po_code)) overall = ['Purchase Order Created', 'pill--proc'];
    else overall = ['Shortage Forwarded to Procurement', 'pill--proc'];

    return `<div class="rq-state"><span class="pill ${overall[1]}">${esc(overall[0])}</span></div>
      <div class="table-wrap"><table><thead><tr><th>ITEM</th><th>PURCHASE REQUEST</th><th>PURCHASE ORDER</th><th>DELIVERY</th><th>STATUS</th></tr></thead><tbody>` +
      proc.map(p => { const [l, c] = procStatus(p); return `<tr><td>${esc(p.item)} × ${num(p.pr_qty)}</td>
        <td>${esc(p.pr_code)}<div class="secondary-cell">${esc(p.pr_status)}${finance.get(String(p.pr_id))?.finance_status ? ' · Finance: '+esc(finance.get(String(p.pr_id)).finance_status) : ''}</div></td>
        <td>${p.po_code ? `${esc(p.po_code)}<div class="secondary-cell">${esc(p.po_status)} · ₱${num(p.po_total)}</div>` : '–'}</td>
        <td>${p.delivery_code ? `${esc(p.delivery_code)}<div class="secondary-cell">${esc(p.delivery_status)}${p.accepted_qty != null ? ' · accepted ' + num(p.accepted_qty) : ''}${p.received_date ? ' · ' + fmtDate(p.received_date) : ''}</div>` : '–'}</td>
        <td><span class="pill ${c}">${esc(l)}</span></td></tr>`; }).join('') +
      '</tbody></table></div>';
  }

  // ----- E. Admin decision -----
  function decisionFormHtml() {
    return `<label for="rw-remarks" class="rq-label">Decision remarks</label>
      <textarea id="rw-remarks" rows="2" placeholder="Add remarks about this request..."></textarea>
      <p class="mut rq-lead">Optional for approval. Required when rejecting (at least 5 characters).</p>`;
  }
  function decisionResultHtml(tl) {
    const ap = ((tl && tl.approvals) || []).slice().sort((a, b) => toTime(a.at) - toTime(b.at));
    const last = ap[ap.length - 1];
    if (!last) return '<div class="mut">No Admin decision has been recorded for this request.</div>';
    const ok = last.decision === 'Approved';
    return `<div class="rq-result ${ok ? 'rq-result--ok' : 'rq-result--bad'}">
      <div class="rq-result-top"><span class="pill ${ok ? 'pill--ok' : 'pill--bad'}">${esc(ok ? 'Approved' : last.decision)}</span>
        <span class="mut">${last.by ? 'by ' + esc(last.by) + ' · ' : ''}${esc(fmtStamp(last.at) || '–')}</span></div>
      <div class="rq-result-remarks"><span>Remarks</span>${last.remarks ? esc(last.remarks) : '<i class="mut">No remarks entered.</i>'}</div></div>`;
  }

  function rejectionHtml(tl) {
    const history = (tl.history || []).filter(h=>h.to==='Rejected').sort((a,b)=>toTime(a.at)-toTime(b.at));
    const h = history[history.length-1];
    if (!h) return '<p class="mut">No separate rejection history recorded.</p>';
    return `<div class="rq-result"><strong>Recorded rejection event</strong><div>${esc(fmtStamp(h.at)||'Date not recorded')}</div><div>${esc(h.note||'Reason not recorded')}</div></div>`;
  }

  async function openModal(r, mode) {
    if (deciding) return;
    closeModal();
    const pending = r.source_status === 'Pending';
    const ov = document.createElement('div');
    ov.id = 'rw-modal'; ov.className = 'rq-overlay';
    ov.setAttribute('role', 'dialog'); ov.setAttribute('aria-modal', 'true');
    ov.innerHTML = `<div class="rq-dialog rq-review">
      <header class="rq-head">
        <div><div class="rq-kicker">${pending ? 'Review requisition' : 'Requisition details'}</div><h2>${esc(r.reference)}</h2>
          <div class="panel-sub">${esc(r.department)} · ${esc(r.title || '')}</div></div>
        <div class="rq-head-side">${sourceBadge(r)}
          <button type="button" class="rq-x" id="rw-x" aria-label="Close">×</button></div>
      </header>
      <div class="rq-body">
        ${section('', 'Request details', infoHtml(r))}
        ${section('', 'Requested products', itemsHtml(r))}
        ${['Approved','Partial','Completed'].includes(r.source_status) ? section('', 'Fulfillment summary', fulfillmentHtml(r)) : ''}
        ${pending ? section('', 'Decision', decisionFormHtml()) : section('', r.source_status === 'Rejected' ? 'Decision history' : 'Recorded decision', '<div class="loading-msg">Loading…</div>', 'rw-decision')}
        ${pending ? '' : '<section class="rq-sec" id="rw-proc-section"><h3 class="rq-sec-title">Related purchasing</h3><div id="rw-proc">Loading…</div></section>'}
        <details class="rq-history"><summary>Request history</summary><div id="rw-timeline">Loading…</div></details>
      </div>
      <footer class="rq-foot"><div id="rw-msg" class="error-msg" role="alert"></div><div class="rq-footer-actions"><button type="button" id="rw-close">${pending ? 'Cancel' : 'Close'}</button>${pending ? '<button type="button" class="rq-reject" id="rw-reject">Reject</button><button type="button" class="pri" id="rw-approve">Approve Request</button>' : ''}</div></footer>
    </div>`;
    document.body.appendChild(ov);
    document.body.classList.add('modal-open');
    ov.addEventListener('mousedown', e => { if (e.target === ov) closeModal(); });
    $('#rw-close').onclick = closeModal;
    $('#rw-x').onclick = closeModal;

    if (pending) {
      $('#rw-approve').onclick = () => decide(r, 'Approved');
      $('#rw-reject').onclick = () => decide(r, 'Rejected');
      if (mode === 'reject') $('#rw-remarks').focus();
    }

    // Procurement rows + approval timeline load in parallel; each fails on its own.
    const [pRes, tRes] = await Promise.all([
      sb.from('v_requisition_procurement').select('*')
        .eq('source_table', r.source_table).eq('requisition_id', r.source_id).order('pr_id'),
      sb.rpc('rw_requisition_timeline', { p_workflow_id: r.workflow_id })
    ]);
    if ($('#rw-modal') !== ov) return;   // closed while loading

    const proc = pRes.error ? null : (pRes.data || []);
    const tl = tRes.error ? null : (tRes.data || { approvals: [], history: [] });
    if (pRes.error) console.error(pRes.error);
    if (tRes.error) console.error(tRes.error);

    const tlBox = $('#rw-timeline'), prBox = $('#rw-proc'), dcBox = $('#rw-decision');
    if (tlBox) tlBox.innerHTML = tl ? timelineHtml(buildEvents(r, tl, proc || []))
      : '<div class="error-msg">Could not load request progress.</div>';
    if (prBox && proc && !proc.length) $('#rw-proc-section').hidden = true;
    else if (prBox) prBox.innerHTML = proc ? procurementHtml(r, proc)
      : '<div class="error-msg">Could not load procurement progress.</div>';
    if (dcBox && !pending) dcBox.innerHTML = tl ? decisionResultHtml(tl) + (r.source_status === 'Rejected' ? rejectionHtml(tl) : '')
      : '<div class="error-msg">Could not load the Admin decision.</div>';
  }

  let deciding = false;
  async function decide(r, decision) {
    if (deciding) return;
    const remarks = ($('#rw-remarks').value || '').trim(), msg = $('#rw-msg');
    if (decision === 'Rejected' && remarks.length < 5) { msg.textContent = 'Enter a rejection reason (at least 5 characters).'; return; }
    msg.textContent = '';
    const confirm = document.createElement('dialog');
    confirm.className = 'rq-confirm';
    confirm.innerHTML = `<h3>${decision === 'Approved' ? 'Approve requisition?' : 'Reject requisition?'}</h3><p>${esc(r.reference)} ${decision === 'Approved' ? 'will be forwarded to Inventory for stock review.' : 'will be rejected with your recorded remarks.'}</p><form method="dialog"><button value="cancel">Cancel</button><button class="${decision === 'Approved' ? 'pri' : 'dng'}" value="confirm">${decision === 'Approved' ? 'Approve' : 'Reject'}</button></form>`;
    document.body.appendChild(confirm);
    deciding = true;
    const confirmed = await new Promise(resolve => { confirm.addEventListener('close', () => resolve(confirm.returnValue === 'confirm'), {once:true}); confirm.showModal(); });
    confirm.remove();
    if (!confirmed) { deciding = false; return; }
    const btns = document.querySelectorAll('#rw-modal button'); btns.forEach(b => b.disabled = true);
    let error;
    const action = $(decision === 'Approved' ? '#rw-approve' : '#rw-reject');
    const original = action.textContent; action.textContent = decision === 'Approved' ? 'Approving…' : 'Rejecting…';
    try { ({error} = await sb.rpc('rw_admin_decide', {
      p_source: r.source_table, p_source_id: r.source_id, p_decision: decision, p_remarks: remarks })); } catch (e) { error = e; }
    action.textContent = original;
    deciding = false;
    if (error) { msg.textContent = error.message; btns.forEach(b => b.disabled = false); return; }
    closeModal();
    toast(`${r.reference} ${decision.toLowerCase()}.`);
    await load(true);
  }

  // ---------- Live updates ----------
  // When Marketing or Inventory change a requisition, the list refreshes by itself.
  // Needs Realtime enabled for these tables in Supabase; the 60-second refresh below is the fallback.
  try {
    let liveTimer;
    const soft = () => {
      clearTimeout(liveTimer);
      liveTimer = setTimeout(() => {
        if (!$('#rw-modal') && !deciding) load(true);
      }, 600);
    };
    sb.channel('admin-req-live')
      .on('postgres_changes', { event: '*', schema: 'public', table: 'marketing_requisitions' }, soft)
      .on('postgres_changes', { event: '*', schema: 'public', table: 'marketing_requisition_items' }, soft)
      .on('postgres_changes', { event: '*', schema: 'public', table: 'inventory_requisition_checks' }, soft)
      .on('postgres_changes', { event: '*', schema: 'public', table: 'inventory_purchase_requests' }, soft)
      .on('postgres_changes', { event: '*', schema: 'public', table: 'logistics_requisitions' }, soft)
      .on('postgres_changes', { event: '*', schema: 'public', table: 'purchase_requests' }, soft)
      .on('postgres_changes', { event: '*', schema: 'public', table: 'purchase_orders' }, soft)
      .on('postgres_changes', { event: '*', schema: 'public', table: 'deliveries' }, soft)
      .subscribe();
  } catch (e) { console.warn('Live updates unavailable:', e); }

  // ---------- Start, then refresh every 60 seconds ----------
  await load();
  setInterval(() => {
    if (!document.hidden && !$('#rw-modal') && !deciding) load(true);
  }, 60000);
})();