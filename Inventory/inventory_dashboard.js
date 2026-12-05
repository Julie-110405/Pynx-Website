/* ==========================================================================
   PYNX Inventory — one script for all menus
   Menus: Dashboard, Requisition, Products, Delivery, Inventory Reports, Logout
   Data: inventory_products, inventory_movements, inventory_purchase_requests,
         inventory_requisition_checks, marketing_requisitions, marketing_designs,
         deliveries (Supabase)
   Connected to: Marketing (requisitions + design projects), Admin (approvals),
         Procurement (purchase requests + orders), Logistics (deliveries + inspection)
   ========================================================================== */
(function () {
  'use strict';

  const sb = window.supabaseClient;
  const LOGIN_URL = '../Log_in/login.html';
  const ALLOWED_DEPARTMENTS = ['inventory'];
  const REQ_DEPT = 'Marketing & Design';
  const PRODUCT_CATEGORIES = ['Bikini', 'Cap'];
  const STOCKIN_PREFIX = 'Delivery stock-in: ';

  const CFG = {
    locale: 'en-US',
    currency: '₱',
    toastMs: 2800,
    defaultView: 'dashboard'
  };

  const NAV = [
    { id: 'dashboard',   icon: '▦', label: 'Dashboard' },
    { id: 'requisition', icon: '☰', label: 'Requisition' },
    { id: 'products',    icon: '▤', label: 'Products & Materials' },
    { id: 'delivery',    icon: '▷', label: 'Purchasing & Deliveries' },
    { id: 'reports',     icon: '▥', label: 'Inventory Reports' }
  ];

  const state = { products: [], movements: [], purchases: [], checks: [], profile: null };
  let current = null;
  let loadToken = 0;
  let livePending = false;
  let liveTimer = null;
  let syncingDeliveries = false;

  /* ---------------------------------------------------------------------
     Small helpers
     --------------------------------------------------------------------- */
  const $ = (sel, root = document) => root.querySelector(sel);

  const esc = s => String(s ?? '').replace(/[&<>"']/g, c => (
    { '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]
  ));

  const num = x => Number(x || 0).toLocaleString(CFG.locale, { maximumFractionDigits: 3 });

  const money = x => CFG.currency + Number(x || 0).toLocaleString(CFG.locale, {
    minimumFractionDigits: 2, maximumFractionDigits: 2
  });

  const iso = d => new Date(d.getTime() - d.getTimezoneOffset() * 6e4).toISOString().slice(0, 10);
  const today = () => iso(new Date());

  const fdate = s => {
    if (!s) return '—';
    const d = new Date(s + 'T00:00');
    return isNaN(d) ? String(s) : d.toLocaleDateString(CFG.locale, { month: 'short', day: 'numeric', year: 'numeric' });
  };

  /* Date for timestamp columns (created_at, delivered_at, ...) */
  const fstamp = s => {
    if (!s) return '—';
    const d = new Date(s);
    return isNaN(d) ? '—' : d.toLocaleDateString(CFG.locale, { month: 'short', day: 'numeric', year: 'numeric' });
  };

  const STATUS = { In: 'In Stock', Low: 'Low Stock', Out: 'Out of Stock' };
  const TONE = { In: 'ok', Low: 'warn', Out: 'bad' };
  const statusOf = p => (Number(p.qty) <= 0 ? 'Out' : Number(p.qty) <= Number(p.min_level) ? 'Low' : 'In');
  const pill = (tone, label) => `<span class="pill pill--${tone}">${esc(label)}</span>`;
  const statusPill = p => pill(TONE[statusOf(p)], STATUS[statusOf(p)]);

  const activeProducts = () => state.products.filter(p => !p.archived);
  const findProduct = sku => state.products.find(p => p.sku === sku);
  const productName = sku => (findProduct(sku) || {}).name || sku;
  const productUnit = sku => (findProduct(sku) || {}).unit || '';

  /* Finds the product with the same name (active products first) */
  const matchProduct = itemName => {
    const needle = String(itemName || '').trim().toLowerCase();
    if (!needle) return null;
    const hits = state.products.filter(p => String(p.name).trim().toLowerCase() === needle);
    return hits.find(p => !p.archived) || hits[0] || null;
  };

  /* Purchasing helpers */
  const CLOSED = ['Rejected', 'Stocked', 'Cancelled'];
  const isOpenReq = r => !CLOSED.includes(r.status);

  /* The three stages shown to the person: Pending for purchase, Purchasing, Purchase completed */
  const STAGE = {
    'Pending Admin':   { label: 'Legacy approval pending', tone: 'warn', note: 'Existing request awaiting Admin approval' },
    'With Purchasing': { label: 'Pending for purchase', tone: 'warn', note: 'Approved · waiting for Procurement to order' },
    'Ordered':         { label: 'Purchasing',           tone: 'warn', note: 'Ordered from the supplier · waiting for delivery' },
    'Delivered':       { label: 'Purchasing',           tone: 'warn', note: 'Delivered · waiting to be added to Products' },
    'Stocked':         { label: 'Purchase completed',   tone: 'ok',   note: 'Added to Products' },
    'Rejected':        { label: 'Rejected',             tone: 'bad',  note: 'Request was rejected' },
    'Cancelled':       { label: 'Cancelled',            tone: 'mut',  note: 'Request was cancelled' }
  };
  const stageOf = r => STAGE[r.status] || { label: r.status, tone: 'mut', note: '' };
  const stagePill = r => { const s = stageOf(r); return pill(s.tone, s.label); };

  const ADMIN_TONE = { Pending: 'warn', Approved: 'ok', Rejected: 'bad' };
  const INV_TONE = { Accepted: 'ok', Rejected: 'bad' };
  const openPurchaseFor = sku => state.purchases.find(r => r.sku === sku && isOpenReq(r));
  const deliveredCount = () => state.purchases.filter(r => r.status === 'Delivered').length;
  const originLabel = r => (r.source === 'inventory' ? 'Inventory Department' : r.origin_department);
  const isAdmin = () => !!state.profile && String(state.profile.department).toLowerCase() === 'admin';
  const isDeclined = r => state.checks.some(c => String(c.requisition_id) === String(r.id) && c.decision === 'Declined');

  const head = (title, sub = '') => `<h1>${esc(title)}</h1>${sub ? `<p class="sub">${esc(sub)}</p>` : ''}`;

  /* Headers starting with '#' are right-aligned numeric columns. */
  function table(headers, rowsHtml, empty = 'Nothing to show yet.') {
    const th = headers.map(h => `<th class="${h[0] === '#' ? 'r' : ''}">${esc(h.replace('#', ''))}</th>`).join('');
    const body = rowsHtml || `<tr><td colspan="${headers.length}" class="mut">${esc(empty)}</td></tr>`;
    return `<div class="tw"><table><thead><tr>${th}</tr></thead><tbody>${body}</tbody></table></div>`;
  }

  const options = (pairs, selected) =>
    pairs.map(([v, l]) => `<option value="${esc(v)}" ${v === selected ? 'selected' : ''}>${esc(l)}</option>`).join('');

  function on(root, type, selector, fn) {
    root.addEventListener(type, ev => {
      const el = ev.target.closest(selector);
      if (el && root.contains(el)) fn(el, ev);
    });
  }

  function toast(message) {
    document.querySelectorAll('.toast').forEach(el => el.remove());
    const t = document.createElement('div');
    t.className = 'toast';
    t.setAttribute('role', 'status');
    t.textContent = message;
    document.body.appendChild(t);
    setTimeout(() => t.remove(), CFG.toastMs);
  }

  /* Calls a Supabase function; shows the error as a toast and returns false on failure */
  async function call(name, args) {
    const { error } = await sb.rpc(name, args);
    if (error) { toast(error.message); return false; }
    return true;
  }

  const newKey = () => (window.crypto && crypto.randomUUID) ? crypto.randomUUID() : (Date.now() + '-' + Math.random());

  /* ---------- Modal ---------- */
  let onModalClose = null;

  function closeModal() {
    const m = $('#modal');
    if (m) m.remove();
    document.body.classList.remove('modal-open');
    if (onModalClose) { const f = onModalClose; onModalClose = null; f(); }
    if (livePending && !$('#modal')) { livePending = false; softRefresh(); }
  }

  function modal(html, wide) {
    closeModal();
    const m = document.createElement('div');
    m.className = 'modal';
    m.id = 'modal';
    m.setAttribute('role', 'dialog');
    m.setAttribute('aria-modal', 'true');
    m.innerHTML = `<div class="card${wide ? ' wide' : ''}">${html}</div>`;
    m.addEventListener('click', ev => {
      if (ev.target === m || ev.target.closest('[data-close]')) closeModal();
    });
    document.body.appendChild(m);
    document.body.classList.add('modal-open');
    return m;
  }

  document.addEventListener('keydown', ev => { if (ev.key === 'Escape') closeModal(); });

  function confirmBox(title, message, okLabel, danger) {
    return new Promise(resolve => {
      const m = modal(`
        <h2>${esc(title)}</h2>
        <p>${esc(message)}</p>
        <p class="acts">
          <button type="button" data-close>Cancel</button>
          <button type="button" class="${danger ? 'dng' : 'pri'}" data-yes>${esc(okLabel)}</button>
        </p>`);
      onModalClose = () => resolve(false);
      $('[data-yes]', m).addEventListener('click', () => {
        onModalClose = null;
        closeModal();
        resolve(true);
      });
    });
  }

  function actionDialog(title,message,label,reason=false){
    return new Promise(resolve=>{
      const overlay=document.createElement('div'); overlay.className='modal'; overlay.style.zIndex='9999'; overlay.setAttribute('role','dialog'); overlay.setAttribute('aria-modal','true');
      overlay.innerHTML=`<div class="card"><h2>${esc(title)}</h2><p>${esc(message)}</p>${reason?'<label>Reason for declining *</label><textarea rows="3" aria-label="Reason for declining"></textarea>':''}<p class="acts"><button data-cancel>Cancel</button><button class="${reason?'dng':'pri'}" data-confirm ${reason?'disabled':''}>${esc(label)}</button></p></div>`;
      document.body.appendChild(overlay); const input=$('textarea',overlay), yes=$('[data-confirm]',overlay); const finish=v=>{overlay.remove();document.removeEventListener('keydown',escape,true);resolve(v);}; const escape=e=>{if(e.key==='Escape'){e.stopImmediatePropagation();finish(false);}};document.addEventListener('keydown',escape,true);
      if(input){input.oninput=()=>yes.disabled=input.value.trim().length<5;input.focus();}else yes.focus();
      $('[data-cancel]',overlay).onclick=()=>finish(false);yes.onclick=()=>finish(input?input.value.trim():true);
    });
  }

  /* ---------- CSV ---------- */
  function downloadCsv(filename, rows) {
    const text = rows.map(r => r.map(c => '"' + String(c ?? '').replace(/"/g, '""') + '"').join(',')).join('\r\n');
    const blob = new Blob(['\ufeff' + text], { type: 'text/csv;charset=utf-8' });
    const url = URL.createObjectURL(blob);
    const a = document.createElement('a');
    a.href = url;
    a.download = filename;
    document.body.appendChild(a);
    a.click();
    a.remove();
    setTimeout(() => URL.revokeObjectURL(url), 1000);
  }

  /* ---------------------------------------------------------------------
     Data (Supabase)
     --------------------------------------------------------------------- */
  async function fetchAll() {
    const [p, m, pr, ck] = await Promise.all([
      sb.from('inventory_products').select('*').order('name'),
      sb.from('inventory_movements').select('*').order('created_at', { ascending: false }).limit(1000),
      sb.from('inventory_purchase_requests').select('*').order('created_at', { ascending: false }).limit(1000),
      sb.from('inventory_requisition_checks').select('*')
    ]);
    if (p.error) throw p.error;
    if (m.error) throw m.error;
    if (pr.error) throw pr.error;
    if (ck.error) throw ck.error;
    state.products = p.data || [];
    state.movements = (m.data || []).sort((a, b) =>
      String(b.movement_date).localeCompare(String(a.movement_date)) || b.id - a.id);
    state.purchases = pr.data || [];
    state.checks = ck.data || [];
  }

  /* Asks the database to add every inspected, not-yet-recorded delivery to Products.
     The database also does this by itself the moment Logistics finishes an inspection. */
  async function syncDeliveryStockIn() {
    if (syncingDeliveries) return 0;
    syncingDeliveries = true;
    try {
      const { data, error } = await sb.rpc('inventory_sync_deliveries');
      if (error) { console.warn('Delivery sync skipped:', error.message); return 0; }
      return Number(data) || 0;
    } catch (err) {
      console.warn('Delivery sync skipped:', err);
      return 0;
    } finally {
      syncingDeliveries = false;
    }
  }

  /* Loads everything, then adds newly received deliveries to Products */
  async function loadData() {
    await fetchAll();
    const added = await syncDeliveryStockIn();
    if (added > 0) {
      await fetchAll();
      toast(added === 1 ? '1 delivery was added to Inventory Products.' : added + ' deliveries were added to Inventory Products.');
    }
  }

  async function refresh() {
    try {
      await loadData();
      render();
    } catch (err) {
      showError(err);
    }
  }

  /* Live updates: when Admin, Procurement, Logistics or Marketing change something, the screen updates by itself */
  function softRefresh() {
    clearTimeout(liveTimer);
    liveTimer = setTimeout(async () => {
      if ($('#modal')) { livePending = true; return; }
      const a = document.activeElement;
      if (a && /^(INPUT|TEXTAREA|SELECT)$/.test(a.tagName)) { livePending = true; return; }
      try { await loadData(); render(); } catch (err) { console.warn(err); }
    }, 600);
  }

  function startLive() {
    try {
      sb.channel('inventory-live')
        .on('postgres_changes', { event: '*', schema: 'public', table: 'inventory_purchase_requests' }, softRefresh)
        .on('postgres_changes', { event: '*', schema: 'public', table: 'marketing_requisitions' }, softRefresh)
        .on('postgres_changes', { event: '*', schema: 'public', table: 'logistics_requisitions' }, softRefresh)
        .on('postgres_changes', { event: '*', schema: 'public', table: 'marketing_designs' }, softRefresh)
        .on('postgres_changes', { event: '*', schema: 'public', table: 'deliveries' }, softRefresh)
        .on('postgres_changes', { event: '*', schema: 'public', table: 'inventory_products' }, softRefresh)
        .on('postgres_changes', { event: '*', schema: 'public', table: 'inventory_movements' }, softRefresh)
        .on('postgres_changes', { event: '*', schema: 'public', table: 'inventory_requisition_checks' }, softRefresh)
        .subscribe();
    } catch (err) { console.warn(err); }
  }

  function showError(err) {
    console.error(err);
    $('#main').innerHTML = head('Something went wrong', (err && err.message) || 'The inventory data could not be loaded.') +
      '<div class="card"><p>Check that you ran the Inventory SQL in Supabase and that you are signed in with an Inventory account.</p></div>';
  }

  /* ---------------------------------------------------------------------
     Navigation
     --------------------------------------------------------------------- */
  function renderNav() {
    const dc = deliveredCount();
    $('#nav').innerHTML = NAV.map(n => `
      <a href="#${esc(n.id)}" class="${n.id === current ? 'on' : ''}" ${n.id === current ? 'aria-current="page"' : ''}>
        <span class="nav-icon" aria-hidden="true">${n.icon}</span>${esc(n.label)}${n.id === 'delivery' && dc ? `<span class="count-badge">${dc}</span>` : ''}
      </a>`).join('') + `
      <a href="#" class="logout" data-logout>
        <span class="nav-icon" aria-hidden="true">⇥</span>Log out
      </a>`;
  }

  async function logout() {
    const ok = await confirmBox('Log out?', 'You will be returned to the login page.', 'Log out', false);
    if (!ok) return;
    try { await sb.auth.signOut(); } catch (err) { console.warn(err); }
    window.location.href = LOGIN_URL;
  }

  const idFromHash = () => {
    const h = location.hash.slice(1);
    return NAV.some(n => n.id === h) ? h : null;
  };

  async function show(id) {
    current = id;
    closeModal();
    renderNav();
    const token = ++loadToken;
    $('#main').innerHTML = head('Loading…');
    try {
      await loadData();
      if (token !== loadToken) return;
      render();
      scrollTo(0, 0);
    } catch (err) {
      if (token === loadToken) showError(err);
    }
  }

  function render() {
    renderNav();
    const root = document.createElement('div');
    root.className = 'view';
    $('#main').replaceChildren(root);
    const views = {
      dashboard: viewDashboard, requisition: viewRequisition, products: viewProducts,
      delivery: viewDelivery, reports: viewReports
    };
    (views[current] || viewDashboard)(root);
  }

  function go(id) {
    if (location.hash.slice(1) === id) show(id);
    else location.hash = id;
  }

  /* ---------------------------------------------------------------------
     Shared product table rows
     --------------------------------------------------------------------- */
  function dashboardRow(p) {
    return `<tr>
      <td>${esc(p.sku)}</td>
      <td><b>${esc(p.name)}</b></td>
      <td>${esc(p.category)}</td>
      <td class="r">${num(p.qty)} ${esc(p.unit)}</td>
      <td class="r">${num(p.min_level)}</td>
      <td>${statusPill(p)}</td>
    </tr>`;
  }

  /* ---------------------------------------------------------------------
     DASHBOARD
     --------------------------------------------------------------------- */
  async function viewDashboard(root) {
    const [requests, inspections, logistics] = await Promise.all([sb.from("marketing_requisitions").select("id,status,inventory_confirmed").in("status",["Approved","Partial"]),sb.from("deliveries").select("id",{count:"exact",head:true}).eq("status","Received"),sb.from("logistics_requisitions").select("id,code,status").in("status",["Approved","Partial"])]);
    if(!root.isConnected)return;
    const pending=[...(requests.data||[]),...(logistics.data||[]).map(r=>({...r,id:r.code||r.id,inventory_confirmed:state.purchases.some(p=>p.requisition_id===`LOG:${r.id}`&&isOpenReq(p))}))];
    const act = activeProducts();
    const units = {}; act.forEach(p=>{const u=p.unit||'unspecified';units[u]=(units[u]||0)+Number(p.qty);});
    const outCount=act.filter(p=>statusOf(p)==='Out').length;
    const alerts = act.filter(p => statusOf(p) !== 'In').sort((a, b) => a.qty - b.qty);
    const lastIn = state.movements.find(m => m.type === 'in' && m.party !== 'Opening balance' && m.party !== 'Stock adjustment');
    const recent = state.movements.filter(m => m.party !== 'Opening balance').slice(0, 6);

    const activityRows = recent.map(m => `<tr>
      <td>${fdate(m.movement_date)}</td>
      <td>${esc(m.ref_no)}</td>
      <td>${pill(m.type==='in'?'ok':'warn', /adjustment/i.test(m.party||'')?'Stock Adjustment':/requisition/i.test(m.reason||'')?'Requisition Release':/delivery/i.test([m.reason,m.party].join(' '))?'Supplier Delivery':m.type==='in'?'Stock In':'Stock Out')}</td>
      <td><b>${esc(productName(m.sku))}</b></td>
      <td class="r">${m.type === 'in' ? '+' : '-'}${num(m.qty)} ${esc(productUnit(m.sku))}</td>
      <td>${esc(m.type === 'in' ? (m.party || '—') : [m.reason, m.party].filter(Boolean).join(' / ') || '—')}</td>
    </tr>`).join('');

    root.innerHTML = `
      ${head('Welcome to Inventory!', new Date().toLocaleDateString(CFG.locale, { weekday: 'long', year: 'numeric', month: 'long', day: 'numeric' }))}
      <div class="grid g4">${[['Requests to Review',(requests.error||logistics.error)?'—':pending.filter(r=>r.status==='Approved'&&!r.inventory_confirmed).length,'requisition'],['Pending Fulfillment',(requests.error||logistics.error)?'—':pending.filter(r=>r.status==='Partial'||r.inventory_confirmed).length,'requisition'],['Awaiting Inspection',inspections.error?'—':inspections.count,'delivery'],['Stock Alerts',alerts.length,'products']].map(([label,count,target])=>`<div class="card"><div class="mut">${label}</div><div class="big">${count}</div><button data-go="${target}">View details →</button></div>`).join('')}</div>
      <div class="grid g2"><div class="card"><h2>Needs Your Attention</h2>${alerts.slice(0,5).map(p=>`<div class="row"><span>${esc(p.name)}</span><span>${num(p.qty)} ${esc(p.unit)} ${statusPill(p)}</span></div>`).join('')||'<p class="mut">No stock alerts.</p>'}${pending.filter(r=>r.status==='Partial').slice(0,5).map(r=>`<div class="row"><b>${esc(r.id)}</b><span>Partially fulfilled</span></div>`).join('')}<p class="mut">${state.purchases.filter(isOpenReq).length} open purchasing requests</p></div><div class="card"><h2>Stock Overview</h2><div class="row"><span>Registered items</span><b>${act.length}</b></div><div class="row"><span>Out of stock</span><b>${outCount}</b></div>${Object.entries(units).map(([u,q])=>`<div class="row"><span>Stock in ${esc(u)}</span><b>${num(q)}</b></div>`).join('')}</div></div>
      <div class="card">
        <h2>Recent Inventory Activity</h2>
        ${table(['Date', 'Reference', 'Type', 'Product', '#Quantity', 'Source / Issued to'], activityRows,
          'No deliveries or releases recorded yet.')}
      </div>
      <div class="tools">
        <h2 class="title">Products</h2>
        <span class="sp"></span>
        <input class="grow" id="dash-q" type="search" placeholder="Search product" aria-label="Search product">
        <button type="button" data-go="products">View all products →</button>
      </div>
      <div class="card" id="dash-table"></div>`;

    const box = $('#dash-table', root);
    function drawRows() {
      const needle = $('#dash-q', root).value.trim().toLowerCase();
      const rows = act.filter(p => (p.name + p.sku + p.supplier + p.category).toLowerCase().includes(needle))
        .slice(0, 8).map(dashboardRow).join('');
      box.innerHTML = table(['SKU', 'Product', 'Category', '#On hand', '#Min. level', 'Status'], rows, 'No products found.');
    }
    drawRows();
    $('#dash-q', root).addEventListener('input', drawRows);
    on(root, 'click', '[data-go]', el => {if(el.dataset.go==='delivery')dv.tab='deliveries';go(el.dataset.go);});
  }

  /* ---------------------------------------------------------------------
     REQUISITION: Accept (confirm + release + deduct stock), Decline, request purchasing
     Also: project design requests from Marketing (check stock, send shortage to Purchasing)
     --------------------------------------------------------------------- */
  const rq = { status: 'review', q: '', page: 1, filter: '' };

  /* Works out, for every material of a requisition, what can be released and what is short */
  function analyzeReq(r) {
    const lines = r.items.map(it => {
      const p = it.sku ? findProduct(it.sku) : null;
      const remaining = Number(it.qty) - Number(it.released);
      const onHand = p && !p.archived ? Number(p.qty) : 0;
      const minLevel = p && !p.archived ? Number(p.min_level) : 0;
      /* Stock that can be released without dropping below the minimum level */
      const spare = Math.max(0, onHand);
      const reserveShort = Math.max(0, remaining - spare);
      return {
        it, p, remaining, onHand, minLevel,
        canRelease: Math.max(0, Math.min(remaining, onHand)),
        shortage: Math.max(0, remaining - onHand),
        reserveShort,
        /* What Purchasing must supply: the real shortage once confirmed, the shortage to the minimum level before */
        need: r.inventory_confirmed ? Math.max(0, remaining - onHand) : reserveShort
      };
    });
    const totalShort = lines.reduce((s, L) => s + L.shortage, 0);
    /* totalBlock > 0 means the request cannot be accepted (not enough stock, or it would go below the minimum level) */
    const totalBlock = lines.reduce((s, L) => s + L.reserveShort, 0);
    return { lines, totalShort, totalBlock };
  }

  /* Minimum stock is a warning only; actual shortages remain open. */
  function blockReason(a) {
    return a.lines.filter(L => L.shortage > 0).map(L =>
      `${L.it.material_name}: ${num(L.onHand)} ${L.it.unit} available, ${num(L.remaining)} needed, ${num(L.shortage)} short.`
    ).join(' ');
  }

  /* Same idea for the products of a Marketing design project */
  function analyzeDesign(d) {
    const lines = d.items.map(it => {
      const p = (it.sku ? findProduct(it.sku) : null) || matchProduct(it.material_name);
      const onHand = p && !p.archived ? Number(p.qty) : 0;
      return { it, onHand, shortage: Math.max(0, Number(it.qty) - onHand) };
    });
    return { lines, totalShort: lines.reduce((s, L) => s + L.shortage, 0) };
  }

  let stockRequestType = "req", designSearch = "", designPage = 1, designStage = "review";
  async function viewRequisition(root, openId) {
    root.innerHTML = head('Requisition', 'Process approved material requests from other departments.') +
      '<div class="card"><p class="mut">Loading requisitions…</p></div>';

    const { data, error } = await sb.from('marketing_requisitions')
      .select('id, project, reason, needed_by, status, inventory_confirmed, remarks, created_at, ' +
              'marketing_requisition_items(id, sku, material_name, unit, qty, released)')
      .in('status', ['Approved', 'Partial', 'Completed', 'Rejected'])
      .order('created_at', { ascending: false });

    if (error) {
      root.innerHTML = head('Requisition') + `<div class="card"><p>${esc(error.message)}</p></div>`;
      return;
    }

    const reqs = (data || []).map(r => ({
      ...r, source:"marketing", ref:r.id, items: (r.marketing_requisition_items || []).sort((a, b) => a.id - b.id)
    }));

    const lr = await sb.from('logistics_requisitions').select('id,code,purpose,reason,needed_by,status,remarks,logistics_requisition_items(id,sku,item,unit,qty,released)').in('status',['Approved','Partial','Completed','Rejected']);
    if(lr.error){root.innerHTML=head('Requisition')+`<div class="card">${esc(lr.error.message)}</div>`;return;}
    reqs.push(...(lr.data||[]).map(r=>({...r,source:'logistics',ref:r.code||String(r.id),id:'LOG:'+r.id,rawId:r.id,project:r.purpose,items:(r.logistics_requisition_items||[]).map(i=>({...i,material_name:i.item}))})));
    const dept=r=>r.source==='logistics'?'Logistics':'Marketing & Design';
    /* Design projects that Admin approved and Inventory still has to check */
    const dres = await sb.from('marketing_designs')
      .select('id, name, category, status, inventory_check, sent_to_purchasing, ' +
              'marketing_design_materials(sku, material_name, unit, qty)')
      .eq('status', 'Approved')
      .order('updated_at', { ascending: false });
    const designs = dres.error ? [] : (dres.data || []).map(d => ({ ...d, items: d.marketing_design_materials || [] }));

    const linked = r => state.purchases.filter(p => String(p.requisition_id) === String(r.id) && isOpenReq(p));
    const group = r => r.status === 'Rejected' ? 'declined' : r.status === 'Completed' ? 'complete' : linked(r).length || r.status === 'Partial' || r.inventory_confirmed ? 'progress' : 'review';
    const tabs = [['review','To Review'],['progress','In Progress'],['complete','Completed'],['declined','Declined']];
    const detail = r => r.status==='Rejected'?'Declined':r.status==='Completed'?'Fully fulfilled':linked(r).length?'Awaiting purchase / delivery':r.status==='Partial'?'Partially released':r.inventory_confirmed?'Ready to release':analyzeReq(r).totalShort>0?'Stock shortage':'Stock available';
    const wrap = document.createElement('div');
    wrap.innerHTML = `${head('Requisition','Review, fulfill and monitor departmental requisitions.')}
      <div class="tabs"><button data-stock-type="req">Departmental Requisitions</button><button data-stock-type="design">Project Materials (${designs.filter(d=>d.inventory_check==='Waiting').length})</button></div><section id="req-section"><div class="tabs rq-tabs">${tabs.map(([id,label]) => `<button data-rq-tab="${id}">${label} (${reqs.filter(r=>group(r)===id).length})</button>`).join('')}</div>
      <div class="card"><div class="tools"><input id="rq-search" type="search" placeholder="Search requisition" aria-label="Search requisitions"><select id="rq-filter" aria-label="Progress filter"><option value="">All statuses</option>${['Awaiting purchase / delivery','Partially released','Ready to release'].map(x=>`<option>${x}</option>`).join('')}</select></div><div id="rq-table"></div><div class="acts"><span id="rq-page-label" class="mut"></span><button data-prev>Previous</button><button data-next>Next</button></div></div>
      </section><section id="design-section"><div class="card"><h2>Project Materials</h2><p class="mut">Review approved projects and arrange missing materials. Availability is not a reservation.</p><div class="tools"><input id="ds-search" type="search" placeholder="Search project name or ID"><select id="ds-stage"><option value="review">To Review</option><option value="progress">In Progress</option><option value="available">Stock Available</option><option value="all">All approved projects</option></select></div><div id="ds-table"></div><div class="acts"><span id="ds-page" class="mut"></span><button data-dprev>Previous</button><button data-dnext>Next</button></div></div></section>`;
    root.replaceChildren(wrap);
    $('#rq-search',wrap).value=rq.q; $('#rq-filter',wrap).value=rq.filter;
    function draw() {
      wrap.querySelectorAll('[data-rq-tab]').forEach(b=>b.classList.toggle('on',b.dataset.rqTab===rq.status));
      $('#rq-filter',wrap).hidden=rq.status!=='progress';
      const list=reqs.filter(r=>group(r)===rq.status && (rq.status!=='progress'||!rq.filter||detail(r)===rq.filter) && [r.ref,dept(r),r.project,...r.items.map(i=>i.material_name)].join(' ').toLowerCase().includes(rq.q.toLowerCase()));
      const pages=Math.max(1,Math.ceil(list.length/10)); rq.page=Math.min(pages,rq.page);
      $('#rq-table',wrap).innerHTML=table(['Request','Department','Required date','Status','Action'],list.slice((rq.page-1)*10,rq.page*10).map(r=>`<tr><td><b>${esc(r.ref)}</b><small>${esc(r.project)}</small></td><td>${esc(dept(r))}</td><td>${fdate(r.needed_by)}</td><td>${pill(group(r)==='complete'?'ok':group(r)==='declined'?'bad':'warn',detail(r))}</td><td><button class="sm pri" data-open="${esc(r.id)}">${['complete','declined'].includes(group(r))?'View':'Review'}</button></td></tr>`).join(''),'No requests in this stage.');
      $('#rq-page-label',wrap).textContent=`${list.length} requests · Page ${rq.page} of ${pages}`; $('[data-prev]',wrap).disabled=rq.page<=1; $('[data-next]',wrap).disabled=rq.page>=pages;
    }
    draw();
    on(wrap,'click','[data-rq-tab]',el=>{rq.status=el.dataset.rqTab;rq.page=1;draw();});
    $('#rq-search',wrap).oninput=e=>{rq.q=e.target.value;rq.page=1;draw();}; $('#rq-filter',wrap).onchange=e=>{rq.filter=e.target.value;rq.page=1;draw();};
    $('[data-prev]',wrap).onclick=()=>{rq.page--;draw();}; $('[data-next]',wrap).onclick=()=>{rq.page++;draw();};

    function switchType(){
      $('#req-section',wrap).hidden=stockRequestType!=='req'; $('#design-section',wrap).hidden=stockRequestType!=='design';
      wrap.querySelectorAll('[data-stock-type]').forEach(b=>b.classList.toggle('on',b.dataset.stockType===stockRequestType));
    }
    on(wrap,'click','[data-stock-type]',el=>{stockRequestType=el.dataset.stockType;switchType();}); switchType();
    function designGroup(d){return d.inventory_check==='Available'?'available':d.inventory_check==='Waiting'?'review':'progress';}
    function drawDesigns(){
      const list=designs.filter(d=>(designStage==='all'||designGroup(d)===designStage)&&[d.id,d.name,d.category].join(' ').toLowerCase().includes(designSearch.toLowerCase()));
      const pages=Math.max(1,Math.ceil(list.length/10)); designPage=Math.min(designPage,pages);
      const rows=list.slice((designPage-1)*10,designPage*10).map(d=>{const a=analyzeDesign(d);const status=d.sent_to_purchasing?'Purchase requested':a.totalShort>0?'Stock shortage':'Stock available';return `<tr><td><b>${esc(d.name)}</b><small>${esc(d.id)} · ${esc(d.category)}</small></td><td>${d.items.length}</td><td>${pill(a.totalShort>0||d.sent_to_purchasing?'warn':'ok',status)}</td><td><button class="sm pri" data-dreview="${esc(d.id)}">Review</button></td></tr>`;}).join('');
      $('#ds-table',wrap).innerHTML=table(['Project','Material lines','Availability','Action'],rows,dres.error?'Design projects could not be loaded.':'No projects in this stage.');
      $('#ds-page',wrap).textContent=`${list.length} projects · Page ${designPage} of ${pages}`; $('[data-dprev]',wrap).disabled=designPage<=1; $('[data-dnext]',wrap).disabled=designPage>=pages;
    }
    $('#ds-search',wrap).value=designSearch; $('#ds-stage',wrap).value=designStage;
    $('#ds-search',wrap).oninput=e=>{designSearch=e.target.value;designPage=1;drawDesigns();}; $('#ds-stage',wrap).onchange=e=>{designStage=e.target.value;designPage=1;drawDesigns();};
    $('[data-dprev]',wrap).onclick=()=>{designPage--;drawDesigns();}; $('[data-dnext]',wrap).onclick=()=>{designPage++;drawDesigns();}; drawDesigns();
    const find = id => reqs.find(x => String(x.id) === String(id));
    on(wrap,'click','[data-open]',el=>{const r=find(el.dataset.open);if(r)openRequisition(r,root);});
    on(wrap,'click','[data-dreview]',el=>{
      const d=designs.find(x=>String(x.id)===el.dataset.dreview); if(!d)return;
      const a=analyzeDesign(d), short=a.totalShort>0;
      const m=modal(`<h2>Project Material Review</h2><p class="mut">${esc(d.id)} · ${esc(d.name)}</p><div class="card"><b>Project information</b><p>Marketing &amp; Design · Admin approved</p><p>Material check: ${esc(d.inventory_check)}</p></div>${a.lines.map(L=>`<div class="card"><b>${esc(L.it.material_name)}</b><div class="grid g3"><div><small>Required</small><div class="big">${num(L.it.qty)}</div></div><div><small>On hand</small><div class="big">${num(L.onHand)}</div></div><div><small>Shortage</small><div class="big">${num(L.shortage)}</div></div></div><small>${esc(L.it.unit)}</small></div>`).join('')}<div class="card"><b>Next action</b><p>${d.sent_to_purchasing?'A purchase request has already been submitted. Check Purchasing &amp; Deliveries.':short?'Request purchasing for missing materials. This does not reject the project.':'Confirm current material availability. This does not reserve or release stock.'}</p>${!d.sent_to_purchasing&&d.items.length&&short?'<button class="pri" data-project-buy>Request Shortage Purchasing</button>':''}${!short&&d.items.length&&d.inventory_check==='Waiting'?'<button class="pri" data-project-check>Confirm Materials Available</button>':''}</div><p class="mut">Physical release still requires a departmental requisition. Reservations are not yet implemented.</p><div class="acts"><button data-close>Close</button></div>`,true);
      const act=async(b,buy)=>{b.disabled=true;const ok=await actionDialog(buy?'Request shortage purchasing?':'Confirm materials available?',buy?'Create purchase requests for missing materials of '+d.id+'. No stock is deducted.':'Record current availability for '+d.id+'. No stock is reserved or deducted.',buy?'Submit Request':'Confirm Availability');if(!ok){b.disabled=false;return;}const done=await call(buy?'inventory_project_request_shortage':'inventory_design_check',buy?{p_design:String(d.id)}:{p_design:String(d.id),p_available:true});if(done){closeModal();await loadData();viewRequisition(root);}else b.disabled=false;};
      const buy=$('[data-project-buy]',m), check=$('[data-project-check]',m);if(buy)buy.onclick=()=>act(buy,true);if(check)check.onclick=()=>act(check,false);
    });
    if (openId) { const r = find(openId); if (r) openRequisition(r, root); }
  }

  /* Requisition action panel: validation is performed only when an action is confirmed. */
  function openRequisition(r, root) {
    let key = newKey();
    const log = r.source==='logistics', dept=log?'Logistics':'Marketing & Design';
    const canAct = ['Approved', 'Partial'].includes(r.status);
    const { lines } = analyzeReq(r);
    const purchases = state.purchases.filter(x => String(x.requisition_id) === String(r.id));
    const existing = L => purchases.find(x => String(x.item_name).toLowerCase() === String(L.it.material_name).toLowerCase() && isOpenReq(x));
    const fully = r.status === 'Completed';
    const partial = lines.some(L=>Number(L.it.released)>0);
    const shortage = lines.some(L=>L.shortage>0);
    const m = modal(`<div class="rq-detail">
      <div class="rq-panel-head"><div><h2>Requisition Details</h2><span class="mut">${esc(r.ref)} · ${esc(dept)}</span></div>${pill(fully?'ok':shortage?'warn':'ok',r.status==='Rejected'?'Declined':fully?'Fully Fulfilled':shortage?'Insufficient stock':'Stock available')}</div>
      <section class="rq-section"><h3>Request information</h3>${r.status==='Rejected'?`<p class="rq-bad">${esc(r.remarks||'Declined')}</p>`:''}<div class="kv"><span>Request title</span><span>${esc(r.project)}</span></div><div class="kv"><span>Purpose</span><span>${esc(r.reason)}</span></div><div class="kv"><span>Required date</span><span>${fdate(r.needed_by)}</span></div><div class="kv"><span>Admin approval</span><span>${r.status==='Rejected'?'Rejected':'Approved'}</span></div></section>
      ${lines.map(L=>{const id=esc(L.it.id), unit=esc(L.it.unit), pct=L.remaining>0?100*L.canRelease/L.remaining:100;return `<section class="rq-section"><h3>${esc(L.it.material_name)}</h3><span class="mut">${esc(L.it.sku||'')}</span><div class="rq-quantities"><div><small>Requested</small><strong>${num(L.it.qty)}</strong></div><div><small>Available stock</small><strong class="rq-ok">${num(L.onHand)}</strong></div><div><small>Stock shortage</small><strong class="rq-bad">${num(L.shortage)}</strong></div></div><div class="rq-progress"><i style="width:${pct}%"></i></div><p class="mut">${num(L.canRelease)} of ${num(L.remaining)} outstanding ${unit} currently available.</p><p class="rq-explanation">${L.remaining<=0?'This item is fully released.':L.shortage>0?'Partial fulfillment available. Release available stock now or wait until missing items arrive.':'Available stock can fulfill the remaining request.'}</p></section>
      <section class="rq-section" data-release-section="${id}"><h3>Stock release</h3>${canAct&&L.canRelease>0?`<label for="rq-qty-${id}">Quantity to release (maximum ${num(L.canRelease)} ${unit})</label><input id="rq-qty-${id}" type="number" class="rel" data-item="${id}" min="0" max="${L.canRelease}" step="any" value="${L.canRelease}">`:''}<div class="rq-summary"><div class="kv"><span>Previously released</span><span>${num(L.it.released)} ${unit}</span></div><div class="kv"><span>Release quantity</span><span data-preview="qty">0</span></div><div class="kv"><span>Remaining requisition</span><span data-preview="remaining">${num(L.remaining)}</span></div><div class="kv"><span>Stock after release</span><span data-preview="stock">${num(L.onHand)}</span></div><div class="kv"><span>Replenishment threshold</span><span>${num(L.minLevel)} ${unit}</span></div><p class="rq-warning" data-preview="warning" hidden>Stock will fall below the replenishment threshold. Release is still allowed.</p></div>${canAct&&L.canRelease>0?`<button class="pri rq-full" data-release="${id}">Release items</button>`:`<p class="mut">${L.remaining<=0?'Fully Released':'Release unavailable'}</p>`}</section>
      ${L.need>0||existing(L)?`<section class="rq-section"><h3>Shortage purchasing</h3>${existing(L)?`<p>${esc(existing(L).code)} · ${esc(stageOf(existing(L)).label)}</p>`:`<p>An additional ${num(L.need)} ${unit} are needed to fulfill this requisition.</p>${canAct?`<button class="rq-full rq-outline" data-fwd="${id}">Request Purchase — ${num(Math.ceil(L.need))} ${unit}</button><p class="mut">Forward the shortage to Procurement for purchasing arrangements.</p>`:''}`}</section>`:''}`;}).join('')}
      <section class="rq-section"><h3>Requisition progress</h3><ol class="rq-timeline"><li class="done">Requisition submitted</li><li class="done">Requisition approved</li><li class="${partial?'done':''}">${fully?'Stock fully released':partial?'Stock partially released':'Stock release pending'}</li><li class="${purchases.some(isOpenReq)?'current':''}">${purchases.some(isOpenReq)?'Awaiting purchasing / delivery':shortage?'Shortage purchasing needed':'No current stock shortage'}</li><li class="${fully?'done':''}">Fully fulfilled</li></ol></section>
      <div class="rq-panel-head">${canAct&&!log&&!purchases.some(isOpenReq)?`<button class="rq-decline" data-decline>${partial?'Decline Remaining Quantity':'Decline Requisition'}</button>`:'<span></span>'}<button data-close>Close</button></div></div>`, true);
    function updatePreview(){
      for(const L of lines){const section=[...m.querySelectorAll('[data-release-section]')].find(e=>e.dataset.releaseSection===String(L.it.id));const input=section.querySelector('input.rel');const raw=input?Number(input.value):0;const valid=Number.isFinite(raw)&&raw>0&&raw<=L.canRelease;const q=valid?raw:0;const unit=L.it.unit||'';for(const [name,value] of [['qty',q],['remaining',L.remaining-q],['stock',L.onHand-q]]) section.querySelector(`[data-preview="${name}"]`).textContent=`${num(value)} ${unit}`;section.querySelector('[data-preview="warning"]').hidden=!(L.onHand-q<L.minLevel);const btn=section.querySelector('[data-release]');if(btn){btn.disabled=!valid;btn.textContent=!valid?'Release unavailable':q<L.remaining?`Partially Release ${num(q)} ${unit}`:Number(L.it.released)>0?`Release Remaining ${num(q)} ${unit}`:`Release All ${num(q)} ${unit}`;}}
    }
    m.addEventListener('input',updatePreview); updatePreview();
    let busy = false;
    async function validate() {
      if (log || r.inventory_confirmed) return true;
      const ok = await call('rw_inventory_confirm', { p_req: r.id });
      if (ok) r.inventory_confirmed = true;
      return ok;
    }
    async function refresh() { closeModal(); await loadData(); await viewRequisition(root, r.id); }
    async function run(action) {
      if (busy) return;
      busy = true;
      m.querySelectorAll('button').forEach(b => b.disabled = true);
      try { await action(); } catch (e) { toast(e.message || String(e)); }
      finally { busy = false; m.querySelectorAll('button').forEach(b => b.disabled = false); updatePreview(); }
    }
    on(m, 'click', '[data-release]', el => run(async () => {
      const L = lines.find(x => String(x.it.id) === el.dataset.release);
      const input = [...m.querySelectorAll('input.rel')].find(i => i.dataset.item === el.dataset.release);
      const qty = Number(input?.value);
      if (!L || !Number.isFinite(qty) || qty <= 0 || qty > L.canRelease) return toast('Enter a valid available quantity.');
      if (!await actionDialog('Confirm stock release?', `Release ${num(qty)} ${L.it.unit} of ${L.it.material_name} to ${dept}. Remaining request: ${num(L.remaining-qty)}. Stock after release: ${num(L.onHand-qty)}.`, 'Confirm Release')) return;
      if (!await validate()) return;
      const { data, error } = await sb.rpc(log?'rw_release_logistics':'rw_release_items', { p_req: log?r.rawId:r.id, p_lines: [{item_id: Number(L.it.id), qty}], p_request_key: key });
      if (error) return toast(error.message);
      toast(data && data.duplicate ? 'Already released' : 'Stock released');
      await refresh();
    }));
    on(m, 'click', '[data-fwd]', el => run(async () => {
      const L = lines.find(x => String(x.it.id) === el.dataset.fwd);
      if (!L || L.need <= 0 || existing(L)) return;
      if (!await actionDialog('Request shortage purchasing?', `Forward ${num(Math.ceil(L.need))} ${L.it.unit} of ${L.it.material_name} for ${r.id}. This creates a purchase request, not a purchase order.`, 'Submit Request')) return;
      if (!await validate()) return;
      const done = await call('rw_forward_shortage', {p_source:r.source,p_req:String(log?r.rawId:r.id),p_item_id:Number(L.it.id),p_qty:Math.ceil(L.need)});
      if (done) { toast('Purchase request sent to Procurement'); await refresh(); }
    }));
    on(m, 'click', '[data-decline]', () => run(async () => {
      const reason = await actionDialog(partial?'Decline remaining quantity?':'Decline requisition?', `The requesting department will receive the reason. Previously released stock is preserved.`, 'Confirm Decline', true);
      if (!reason || !reason.trim()) return;
      if (await call('inventory_decline_requisition', {p_req:r.id, p_reason:reason.trim()})) { toast('Requisition declined; Marketing notified'); await refresh(); }
    }));
  }

  /* ---------------------------------------------------------------------
     PRODUCTS (edit, request purchasing, archive)
     --------------------------------------------------------------------- */
  const pf = { q: '', category: '', status: '', sort: 'name' };

  const SORTERS = {
    name: (a, b) => a.name.localeCompare(b.name),
    sku:  (a, b) => a.sku.localeCompare(b.sku),
    qty:  (a, b) => a.qty - b.qty,
    cost: (a, b) => b.unit_cost - a.unit_cost
  };

  function listProducts() {
    const needle = pf.q.trim().toLowerCase();
    return state.products
      .filter(p => !p.archived)
      .filter(p =>
        (p.name + p.sku + p.supplier).toLowerCase().includes(needle) &&
        (!pf.category || p.category === pf.category) &&
        (!pf.status || statusOf(p) === pf.status))
      .sort(SORTERS[pf.sort] || SORTERS.name);
  }

  function productRow(p) {
    const st = statusOf(p);
    const open = openPurchaseFor(p.sku);
    const actions = [`<button type="button" class="sm" data-act="edit" data-sku="${esc(p.sku)}">Edit</button>`];
    if (open) {
      actions.push(stagePill(open));
    } else {
      if (st !== 'In') actions.push(`<button type="button" class="sm" data-act="request" data-sku="${esc(p.sku)}">Request Purchasing</button>`);
      if (st === 'Out') actions.push(`<button type="button" class="sm" data-act="archive" data-sku="${esc(p.sku)}">Archive</button>`);
    }
    return `<tr>
      <td>${esc(p.sku)}</td>
      <td><b>${esc(p.name)}</b><small>${esc(p.supplier)}</small></td>
      <td>${esc(p.category)}</td>
      <td>${esc(p.location)}</td>
      <td class="r">${num(p.qty)} ${esc(p.unit)}</td>
      <td class="r">${num(p.min_level)}</td>
      <td class="r">${money(p.unit_cost)}</td>
      <td>${statusPill(p)}</td>
      <td><div class="acts">${actions.join('')}</div></td>
    </tr>`;
  }

  function archivedRow(p) {
    const open = openPurchaseFor(p.sku);
    return `<tr>
      <td>${esc(p.sku)}</td>
      <td><b>${esc(p.name)}</b><small>${esc(p.supplier)}</small></td>
      <td>${esc(p.category)}</td>
      <td>${esc(p.location)}</td>
      <td>${open ? stagePill(open) : pill('mut', 'Archived')}</td>
      <td><div class="acts">${open ? '' : `<button type="button" class="sm" data-act="request" data-sku="${esc(p.sku)}">Request Purchasing</button>`}</div></td>
    </tr>`;
  }

  function viewProducts(root) {
    const cats = [...new Set(state.products.filter(p => !p.archived).map(p => p.category))].sort();
    root.innerHTML = `
      ${head('Products', 'Master records of all products and materials. Stock quantities change through deliveries, requisition releases and manual adjustments.')}
      <div class="card">
        <div class="tools">
          <input class="grow" id="p-q" type="search" placeholder="Search name, SKU or supplier" value="${esc(pf.q)}" aria-label="Search">
          <select id="p-cat" aria-label="Category">
            <option value="">All categories</option>${options(cats.map(c => [c, c]), pf.category)}
          </select>
          <select id="p-status" aria-label="Status">
            ${options([['', 'All statuses'], ['In', 'In Stock'], ['Low', 'Low Stock'], ['Out', 'Out of Stock']], pf.status)}
          </select>
          <select id="p-sort" aria-label="Sort">
            ${options([['name', 'Sort: Name'], ['sku', 'Sort: SKU'], ['qty', 'Sort: Stock (low first)'], ['cost', 'Sort: Unit cost']], pf.sort)}
          </select>
        </div>
        <div id="p-table"></div>
        <p class="mut" id="p-count" style="margin:10px 0 0"></p>
      </div>
      <div class="card" id="p-archive">
        <h2>Archived Products</h2>
        <p class="hint" style="margin-top:0">
          The archive is for products that are out of stock and will not be restocked. Archived products are hidden from the product list, dashboard and reports.
          The only way to bring an archived product back is to send a purchasing request: once the purchased items are delivered and added to inventory, the product returns to the Products list.
        </p>
        <div id="p-archive-table"></div>
      </div>`;

    const box = $('#p-table', root);
    function draw() {
      const list = listProducts();
      box.innerHTML = table(['SKU', 'Product', 'Category', 'Location', '#On hand', '#Min. level', '#Unit cost', 'Status', ''],
        list.map(productRow).join(''), 'No products match your filters.');
      $('#p-count', root).textContent = list.length + ' product' + (list.length === 1 ? '' : 's') + ' shown';
      const archived = state.products.filter(p => p.archived).sort(SORTERS.name);
      $('#p-archive-table', root).innerHTML = table(['SKU', 'Product', 'Category', 'Location', 'Status', ''],
        archived.map(archivedRow).join(''), 'No archived products.');
    }
    draw();

    $('#p-q', root).addEventListener('input', e => { pf.q = e.target.value; draw(); });
    $('#p-cat', root).addEventListener('change', e => { pf.category = e.target.value; draw(); });
    $('#p-status', root).addEventListener('change', e => { pf.status = e.target.value; draw(); });
    $('#p-sort', root).addEventListener('change', e => { pf.sort = e.target.value; draw(); });

    on(root, 'click', '[data-act]', el => {
      const sku = el.dataset.sku;
      if (el.dataset.act === 'edit') productForm(sku);
      if (el.dataset.act === 'archive') setArchived(sku);
      if (el.dataset.act === 'request') purchaseForm(sku);
    });
  }

  /* Saves an edited product. Returns an error message, or null when saved.
     Uses the database function inventory_update_product; if the updated SQL was not run yet, falls back to direct updates. */
  async function saveProductEdit(p, row, newQty) {
    const { error } = await sb.rpc('inventory_update_product', {
      p_sku: p.sku, p_name: row.name, p_category: row.category, p_location: row.location,
      p_unit: row.unit, p_qty: newQty, p_min_level: row.min_level, p_unit_cost: row.unit_cost
    });
    return error ? error.message : null;
  }

  /* Edit an existing registered product only. */
  function productForm(sku) {
    const p = findProduct(sku);
    if (!sku || !p) return;
    const v = p;
    const categories = [...new Set([...PRODUCT_CATEGORIES, ...state.products.map(x => x.category), v.category])].filter(Boolean);
    const units = [...new Set(['pcs', 'meters', 'packs', 'liters', 'rolls', 'kg', ...state.products.map(x => x.unit), v.unit])].filter(Boolean);

    const m = modal(`
      <h2>Edit product</h2>
      <form id="pform" novalidate>
        <label for="f-sku">SKU</label>
        <input id="f-sku" value="${esc(v.sku)}" readonly>
        <label for="f-name">Product name *</label>
        <input id="f-name" name="name" value="${esc(v.name)}" required>
        <div class="two">
          <div><label for="f-cat">Category *</label>
            <select id="f-cat" name="category" required>${options(categories.map(c => [c, c]), v.category)}</select></div>
          <div><label for="f-unit">Unit *</label>
            <select id="f-unit" name="unit" required>${options(units.map(u => [u, u]), v.unit)}</select></div>
        </div>
        <div class="two">
          <div><label for="f-sup">Supplier</label><input id="f-sup" name="supplier" value="${esc(v.supplier)}" readonly></div>
          <div><label for="f-loc">Storage location</label><input id="f-loc" name="location" value="${esc(v.location)}"></div>
        </div>
        <div class="two">
          <div><label for="f-qty">On hand quantity</label><input id="f-qty" name="qty" type="number" min="0" step="any" value="${esc(v.qty)}"></div>
          <div><label for="f-min">Minimum stock level</label><input id="f-min" name="min_level" type="number" min="0" step="any" value="${esc(v.min_level)}"></div>
        </div>
        <label for="f-cost">Unit cost (${CFG.currency})</label>
        <input id="f-cost" name="unit_cost" type="number" min="0" step="any" value="${esc(v.unit_cost)}">
        <div class="hint">Changing the on hand quantity is saved as a stock adjustment in the movement history.</div>
        <p class="acts" style="margin-top:16px">
          <button type="button" data-close>Cancel</button>
          <button type="submit" class="pri" id="f-save">Save</button>
        </p>
      </form>`);

    $('#f-name', m).focus();

    $('#pform', m).addEventListener('submit', async ev => {
      ev.preventDefault();
      const d = Object.fromEntries(new FormData(ev.target));
      const row = {
        name: String(d.name || '').trim(),
        supplier: p.supplier,
        category: String(d.category || '').trim(),
        location: String(d.location || '').trim(),
        unit: String(d.unit || '').trim(),
        min_level: Number(d.min_level) || 0,
        unit_cost: Number(d.unit_cost) || 0
      };
      const newQty = Number(d.qty) || 0;

      if (!row.name) return toast('Product name is required');
      if (!categories.includes(row.category)) return toast('Select a valid category');
      if (!row.unit) return toast('Unit is required');
      if (row.min_level < 0 || row.unit_cost < 0 || newQty < 0) return toast('Numbers cannot be negative');

      const btn = $('#f-save', m);
      btn.disabled = true;

      /* Save changes to the existing product only. */
      try {
        const err = await saveProductEdit(p, row, newQty);
        if (err) { btn.disabled = false; return toast(err); }
        closeModal();
        toast('Product updated and saved to the database');
        refresh();
      } catch (err) {
        btn.disabled = false;
        toast(err.message || String(err));
      }
    });
  }

  /* Request purchasing for a low / out of stock product (goes to admin first) */
  function purchaseForm(sku) {
    const p = findProduct(sku);
    if (!p) return;
    if (openPurchaseFor(sku)) return toast('A purchasing request is already open for this product.');
    const suggest = Math.max(1, Math.ceil(Number(p.min_level) * 2 - Number(p.qty)));

    const m = modal(`
      <h2>Request purchasing</h2>
      <p class="mut">${esc(p.name)} (${esc(p.sku)}) · On hand ${num(p.qty)} ${esc(p.unit)} · Minimum ${num(p.min_level)}</p>
      <form id="prform" novalidate>
        <label for="pr-qty">Quantity to purchase (${esc(p.unit)}) *</label>
        <input id="pr-qty" type="number" min="0" step="any" value="${suggest}" required>
        <label for="pr-notes">Notes (optional)</label>
        <textarea id="pr-notes" rows="3"></textarea>
        <div class="hint">This request is from the Inventory Department. It is sent to Procurement for purchasing and Finance budget approval. Follow its status in the Delivery menu: Pending for purchase, Purchasing, Purchase completed.</div>
        <p class="acts" style="margin-top:16px">
          <button type="button" data-close>Cancel</button>
          <button type="submit" class="pri" id="pr-save">Send to Procurement</button>
        </p>
      </form>`);

    $('#pr-qty', m).focus();

    $('#prform', m).addEventListener('submit', async ev => {
      ev.preventDefault();
      const qty = Number($('#pr-qty', m).value);
      if (!(qty > 0)) return toast('Enter a quantity greater than zero.');
      const btn = $('#pr-save', m);
      btn.disabled = true;
      const done = await call('inventory_create_purchase_request', {
        p_source: 'inventory',
        p_sku: p.sku,
        p_item_name: p.name,
        p_unit: p.unit,
        p_qty: qty,
        p_origin_department: 'Inventory',
        p_requisition_id: null,
        p_inventory_decision: null,
        p_notes: $('#pr-notes', m).value.trim()
      });
      if (!done) { btn.disabled = false; return; }
      closeModal();
      toast('Request sent. Follow it in the Delivery menu.');
      refresh();
    });
  }

  async function setArchived(sku) {
    const p = findProduct(sku);
    if (!p) return;
    const ok = await confirmBox('Archive product?',
      `"${p.name}" will move to the Archived area below the products list and will be hidden from the dashboard and reports. It can only be brought back by sending a purchasing request.`,
      'Archive', false);
    if (!ok) return;
    const done = await call('inventory_archive_product', { p_sku: sku });
    if (done) { toast('Product archived'); refresh(); }
  }

  /* ---------------------------------------------------------------------
     DELIVERY
     Tab 1: status of every purchase request (Pending for purchase / Purchasing / Purchase completed)
     Tab 2: deliveries inspected by Logistics, added to Products automatically
     --------------------------------------------------------------------- */
  const dv = { tab: 'purchases', stage: 'all', q: '' };

  const STAGE_FILTERS = [
    ['all', 'All'],
    ['Pending for purchase', 'Pending for purchase'],
    ['Purchasing', 'Purchasing'],
    ['Purchase completed', 'Purchase completed'],
    ['closed', 'Rejected / Cancelled']
  ];

  const STOCKIN_MSG = {
    added: 'Delivery added to Inventory Products.',
    done: 'This delivery is already in Inventory Products.',
    'no-accepted': 'Enter the accepted quantity first.',
    'no-product': 'No product in Products matches this delivery. Ask Marketing to register the matching product first.',
    'not-inspected': 'Logistics has not finished inspecting this delivery yet.',
    missing: 'Delivery not found.'
  };

  /* Finds which deliveries already have a stock-in movement (asks the database in small batches) */
  async function recordedDeliveryRefs(dels) {
    const refs = dels.flatMap(d => [d.code, STOCKIN_PREFIX + d.code]);
    const found = new Set();
    for (let i = 0; i < refs.length; i += 100) {
      const { data, error } = await sb.from('inventory_movements')
        .select('reference')
        .in('reference', refs.slice(i, i + 100));
      if (error) throw error;
      (data || []).forEach(x => found.add(x.reference));
    }
    return found;
  }

  function viewDelivery(root) {
    const all = state.purchases;
    const count = label => all.filter(r => stageOf(r).label === label).length;

    root.innerHTML = `
      ${head('Delivery', 'Follow your purchase requests from approval to delivery. Accepted quantities from Logistics are added to Inventory Products automatically.')}
      <div class="grid g3">
        <div class="card"><div class="mut">Pending for purchase</div><div class="big">${count('Pending for purchase')}</div><div class="mut">Waiting for Admin or for Procurement to order</div></div>
        <div class="card"><div class="mut">Purchasing</div><div class="big">${count('Purchasing')}</div><div class="mut">Ordered, delivered or being inspected</div></div>
        <div class="card"><div class="mut">Purchase completed</div><div class="big">${count('Purchase completed')}</div><div class="mut">Added to Products</div></div>
      </div>
      <div class="card">
        <div class="tabs" id="dv-tabs">
          <button type="button" data-dvtab="purchases">Purchase status</button>
          <button type="button" data-dvtab="deliveries">Received deliveries</button>
        </div>
        <div id="dv-body"></div>
      </div>`;

    const body = $('#dv-body', root);

    function setTabs() {
      root.querySelectorAll('[data-dvtab]').forEach(b => b.classList.toggle('on', b.dataset.dvtab === dv.tab));
    }

    /* ----- Tab 1: purchase status ----- */
    function drawPurchaseTable() {
      const needle = dv.q.trim().toLowerCase();
      const list = all.filter(r => {
        const label = stageOf(r).label;
        const stageOk = dv.stage === 'all' ||
          (dv.stage === 'closed' ? CLOSED.includes(r.status) && r.status !== 'Stocked' : label === dv.stage);
        return stageOk && [r.code, r.item_name, r.sku, originLabel(r), r.requisition_id, r.design_id, r.po_code, r.delivery_code]
          .join(' ').toLowerCase().includes(needle);
      });

      const rows = list.map(r => {
        const st = stageOf(r);
        const adminBtns = isAdmin() && r.status === 'Pending Admin'
          ? `<button type="button" class="sm pri" data-pu="approve" data-id="${r.id}">Approve</button>
             <button type="button" class="sm dng" data-pu="reject" data-id="${r.id}">Reject</button>` : '';
        return `<tr>
          <td><b>${esc(r.code)}</b><small>${fstamp(r.created_at)}</small></td>
          <td><b>${esc(r.item_name)}</b><small>${esc(r.sku || 'Not yet registered')}</small></td>
          <td class="r">${num(r.qty)} ${esc(r.unit)}</td>
          <td>${esc(originLabel(r))}${r.requisition_id ? `<small>Requisition ${esc(r.requisition_id)}</small>` : ''}${r.design_id ? `<small>Design project ${esc(r.design_id)}</small>` : ''}</td>
          <td>${pill(st.tone, st.label)}<small>${esc(st.note)}</small></td>
          <td>${esc(r.po_code || '—')}<small>${r.delivery_code ? esc(r.delivery_code) + (r.expected_date ? ' · due ' + fdate(r.expected_date) : '') : ''}</small></td>
          <td><div class="acts">${adminBtns}<button type="button" class="sm" data-pu="view" data-id="${r.id}">View</button></div></td>
        </tr>`;
      }).join('');

      $('#dv-table', root).innerHTML = table(
        ['Reference', 'Product', '#Quantity', 'From', 'Status', 'PO / Delivery', ''],
        rows, 'No purchase requests here yet.');
    }

    function showPurchases() {
      body.innerHTML = `
        <div class="tabs" id="dv-stages">${STAGE_FILTERS.map(([id, label]) =>
          `<button type="button" class="${id === dv.stage ? 'on' : ''}" data-stage="${esc(id)}">${esc(label)}</button>`).join('')}</div>
        <div class="tools">
          <input class="grow" id="dv-q" type="search" placeholder="Search reference, product, PO or delivery" value="${esc(dv.q)}" aria-label="Search">
        </div>
        <div id="dv-table"></div>`;
      $('#dv-q', root).addEventListener('input', e => { dv.q = e.target.value; drawPurchaseTable(); });
      drawPurchaseTable();
    }

    /* ----- Tab 2: received deliveries ----- */
    let deliveryRows=[];
    async function showDeliveries() {
      body.innerHTML = '<p class="mut">Loading deliveries…</p>';

      const { data, error } = await sb.from('deliveries')
        .select('id, code, qty, status, accepted_qty, actual_received_qty, damaged_qty, missing_qty, inspection_notes, ' +
                'purchase_orders(item, code), suppliers(name)')
        .in('status', ['Received', 'Completed', 'With Issues'])
        .order('created_at', { ascending: false });

      if (dv.tab !== 'deliveries') return;
      if (error) { body.innerHTML = `<p>${esc(error.message)}</p>`; return; }

      const list = data || [];
      deliveryRows = list;
      let recorded = new Set();
      if (list.length) {
        try { recorded = await recordedDeliveryRefs(list); } catch (err) { console.warn(err); }
      }
      if (dv.tab !== 'deliveries') return;

      const rows = list.map(d => {
        const itemName = (d.purchase_orders && d.purchase_orders.item) || '';
        const poCode = (d.purchase_orders && d.purchase_orders.code) || '';
        const product = matchProduct(itemName);
        const linked = state.purchases.some(x => x.delivery_code === d.code || (poCode && x.po_code === poCode));
        const accepted = Number(d.accepted_qty) || 0;
        const done = recorded.has(d.code) || recorded.has(STOCKIN_PREFIX + d.code);

        const action = d.status==='Received' ? `<button class="sm pri" data-inspect="${esc(d.id)}">Inspect</button>` : done ? pill('ok','Added to inventory') : accepted===0 && d.accepted_qty!==null ? pill('warn','No accepted stock') : pill('warn','Verify movement record');

        return `<tr>
          <td><b>${esc(d.code)}</b></td>
          <td>${esc(poCode || '—')}</td>
          <td>${esc(itemName || '—')}</td>
          <td>${esc((d.suppliers && d.suppliers.name) || '—')}</td>
          <td class="r">${d.actual_received_qty==null?"—":num(d.actual_received_qty)}</td>
          <td class="r">${d.accepted_qty==null?"—":num(d.accepted_qty)}</td>
          <td class="r">${d.damaged_qty==null?"—":num(d.damaged_qty)}</td>
          <td class="r">${d.missing_qty==null?"—":num(d.missing_qty)}</td>
          <td>${pill(d.status === 'Completed' ? 'ok' : 'warn', d.status)}</td>
          <td>${action}</td>
        </tr>`;
      }).join('');

      body.innerHTML = `
        <p class="mut">
          Inventory inspects received deliveries. Only accepted quantities are recorded in stock; damaged and missing quantities are recorded as discrepancies.
        </p>
        ${table(
          ['Delivery', 'PO Number', 'Product', 'Supplier', '#Received', '#Accepted', '#Damaged', '#Missing', 'Status', 'Inventory'],
          rows, 'No received or inspected deliveries yet.')}`;
    }

    function showTab() {
      setTabs();
      if (dv.tab === 'deliveries') showDeliveries();
      else showPurchases();
    }
    showTab();

    on(root, 'click', '[data-dvtab]', el => { dv.tab = el.dataset.dvtab; showTab(); });

    on(root, 'click', '[data-stage]', el => {
      dv.stage = el.dataset.stage;
      root.querySelectorAll('#dv-stages button').forEach(b => b.classList.toggle('on', b.dataset.stage === dv.stage));
      drawPurchaseTable();
    });

    on(root, 'click', '[data-pu]', el => {
      const r = state.purchases.find(x => String(x.id) === el.dataset.id);
      if (!r) return;
      if (el.dataset.pu === 'view') purchaseDetail(r);
      if (el.dataset.pu === 'approve') decidePurchase(r, true);
      if (el.dataset.pu === 'reject') decidePurchase(r, false);
    });

    on(root,'click','[data-inspect]',el=>{
      const d=deliveryRows.find(x=>String(x.id)===el.dataset.inspect); if(!d)return;
      const m=modal(`<h2>Delivery Inspection</h2><p>${esc(d.code)} · ${esc(d.purchase_orders?.item||'')}</p><p>Ordered: ${num(d.qty)}</p><label>Actual received quantity</label><input id="ins-rec" type="number" min="0" max="${esc(d.qty)}" step="1" value="${esc(d.actual_received_qty??'')}"><label>Damaged quantity</label><input id="ins-dmg" type="number" min="0" step="1" value="0"><p id="ins-result"></p><label>Inspection remarks (required for discrepancies)</label><textarea id="ins-notes"></textarea><div class="acts"><button data-close>Cancel</button><button class="pri" id="ins-save">Confirm Inspection</button></div>`);
      const rec=$('#ins-rec',m), dmg=$('#ins-dmg',m), notes=$('#ins-notes',m), save=$('#ins-save',m); let busy=false;
      function check(){const r=Number(rec.value),x=Number(dmg.value),q=Number(d.qty);const valid=rec.value!==''&&dmg.value!==''&&Number.isInteger(r)&&Number.isInteger(x)&&r>=0&&r<=q&&x>=0&&x<=r;$('#ins-result',m).textContent=valid?`Accepted: ${r-x} · Missing: ${q-r}`:'Enter valid whole quantities.';save.disabled=busy||!valid||((x>0||r<q)&&notes.value.trim().length<3);return valid;}
      m.addEventListener('input',check);check();save.onclick=async()=>{if(busy||!check()||save.disabled)return;busy=true;check();try{const {error}=await sb.rpc('rw_inspect_delivery',{p_delivery_id:d.id,p_received:Number(rec.value),p_damaged:Number(dmg.value),p_notes:notes.value.trim()});if(error)throw error;closeModal();toast('Inspection recorded');await refresh();}catch(e){toast(e.message||String(e));}finally{busy=false;check();}};
    });
  }

  async function decidePurchase(r, approve) {
    const ok = await confirmBox(
      approve ? 'Approve request?' : 'Reject request?',
      approve
        ? `Approve ${num(r.qty)} ${r.unit} of ${r.item_name}? It will move to the Purchasing department.`
        : `Reject the purchase request for ${r.item_name}?`,
      approve ? 'Approve' : 'Reject', !approve);
    if (!ok) return;
    const done = await call('purchase_admin_decide', { p_id: r.id, p_approve: approve, p_note: '' });
    if (done) { toast(approve ? 'Approved and moved to Purchasing' : 'Request rejected'); refresh(); }
  }

  function purchaseDetail(r) {
    const adminLabel = r.source !== 'inventory' && !r.admin_at
      ? 'Approved with the ' + (r.source === 'design' ? 'design project' : 'requisition') : 'Admin decision: ' + r.admin_status;
    const timeline = [
      ['Requested', r.created_at],
      [adminLabel, r.source !== 'inventory' ? r.created_at : r.admin_at],
      ['Ordered by Purchasing', r.ordered_at],
      ['Delivered' + (r.delivered_qty != null ? ` (${num(r.delivered_qty)} ${r.unit})` : ''), r.delivered_at],
      ['Added to inventory', r.stocked_at]
    ].filter(t => t[1]);

    const admin = isAdmin();
    const st = stageOf(r);

    const m = modal(`
      <h2>${esc(r.code)}</h2>
      <div class="kv"><span>Product</span><span><b>${esc(r.item_name)}</b>${r.sku ? ` (${esc(r.sku)})` : ''}</span></div>
      <div class="kv"><span>Quantity</span><span>${num(r.qty)} ${esc(r.unit)}</span></div>
      <div class="kv"><span>Requested by</span><span>${esc(originLabel(r))}</span></div>
      ${r.requisition_id ? `<div class="kv"><span>Requisition</span><span>${esc(r.requisition_id)}</span></div>` : ''}
      ${r.design_id ? `<div class="kv"><span>Design project</span><span>${esc(r.design_id)}</span></div>` : ''}
      <div class="kv"><span>Admin</span><span>${pill(ADMIN_TONE[r.admin_status] || 'mut', r.admin_status)}</span></div>
      <div class="kv"><span>Inventory</span><span>${r.inventory_decision ? pill(INV_TONE[r.inventory_decision] || 'mut', r.inventory_decision) : '—'}</span></div>
      <div class="kv"><span>Status</span><span>${pill(st.tone, st.label)}</span></div>
      <div class="kv"><span>Details</span><span>${esc(st.note)}</span></div>
      ${r.po_code ? `<div class="kv"><span>Purchase order</span><span>${esc(r.po_code)}</span></div>` : ''}
      ${r.delivery_code ? `<div class="kv"><span>Delivery</span><span>${esc(r.delivery_code)}${r.expected_date ? ' · due ' + fdate(r.expected_date) : ''}</span></div>` : ''}
      ${r.notes ? `<div class="kv"><span>Notes</span><span>${esc(r.notes)}</span></div>` : ''}
      ${r.admin_note ? `<div class="kv"><span>Admin note</span><span>${esc(r.admin_note)}</span></div>` : ''}
      <h2 style="margin-top:18px">History</h2>
      ${timeline.map(([label, ts]) => `<div class="kv"><span>${esc(label)}</span><span>${fstamp(ts)}</span></div>`).join('')}
      <p class="acts" style="margin-top:16px">
        ${admin && r.status === 'Pending Admin' ? `
          <button type="button" class="dng" data-reject>Reject</button>
          <button type="button" class="pri" data-approve>Approve</button>` : ''}
        <button type="button" data-close>Close</button>
      </p>`);

    on(m, 'click', '[data-approve]', () => { closeModal(); decidePurchase(r, true); });
    on(m, 'click', '[data-reject]', () => { closeModal(); decidePurchase(r, false); });
  }

  /* ---------------------------------------------------------------------
     INVENTORY REPORTS
     --------------------------------------------------------------------- */
  const rep = { tab: 'summary', from: '', to: '' };

  const REP_TABS = [
    ['summary', 'Stock Summary'],
    ['in', 'Incoming Stock'],
    ['out', 'Outgoing Stock'],
    ['alerts', 'Low & Out of Stock'],
    ['movement', 'Movement Summary']
  ];

  const inRange = m => (!rep.from || m.movement_date >= rep.from) && (!rep.to || m.movement_date <= rep.to);

  /* Returns { headers, rows } — rows are plain values (used for both screen and CSV) */
  function reportData() {
    const act = activeProducts();
    const moves = state.movements;

    if (rep.tab === 'in') {
      return {
        headers: ['Date', 'Reference no.', 'SKU', 'Product', '#Quantity', 'Supplier / Source', 'Reference'],
        rows: moves.filter(m => m.type === 'in' && inRange(m)).map(m => [
          fdate(m.movement_date), m.ref_no, m.sku, productName(m.sku),
          num(m.qty) + ' ' + productUnit(m.sku), m.party || '—', m.reference || '—'])
      };
    }

    if (rep.tab === 'out') {
      return {
        headers: ['Date', 'Reference no.', 'SKU', 'Product', '#Quantity', 'Reason', 'Issued to', 'Reference'],
        rows: moves.filter(m => m.type === 'out' && inRange(m)).map(m => [
          fdate(m.movement_date), m.ref_no, m.sku, productName(m.sku),
          num(m.qty) + ' ' + productUnit(m.sku), m.reason || '—', m.party || '—', m.reference || '—'])
      };
    }

    if (rep.tab === 'alerts') {
      return {
        headers: ['SKU', 'Product', 'Category', '#On hand', '#Min. level', '#Shortfall', 'Status'],
        rows: act.filter(p => statusOf(p) !== 'In').sort((a, b) => a.qty - b.qty).map(p => [
          p.sku, p.name, p.category, num(p.qty) + ' ' + p.unit, num(p.min_level),
          num(Math.max(0, p.min_level - p.qty)), STATUS[statusOf(p)]])
      };
    }

    if (rep.tab === 'movement') {
      return {
        headers: ['SKU', 'Product', 'Category', '#Stock In', '#Stock Out', '#Current On Hand', 'Unit'],
        rows: state.products.map(p => {
          const mine = moves.filter(m => m.sku === p.sku && inRange(m));
          const rec = mine.filter(m => m.type === 'in').reduce((s, m) => s + Number(m.qty), 0);
          const rel = mine.filter(m => m.type === 'out').reduce((s, m) => s + Number(m.qty), 0);
          return [p.sku, p.name, p.category, num(rec), num(rel), num(p.qty), p.unit];
        })
      };
    }

    return {
      headers: ['SKU', 'Product', 'Category', '#On hand', '#Min. level', '#Unit cost', '#Value', 'Status'],
      rows: [...act].sort(SORTERS.name).map(p => [
        p.sku, p.name, p.category, num(p.qty) + ' ' + p.unit, num(p.min_level),
        money(p.unit_cost), money(p.qty * p.unit_cost), STATUS[statusOf(p)]])
    };
  }

  function viewReports(root) {
    root.innerHTML = `
      ${head('Inventory Reports', 'Stock levels, incoming and outgoing stock, and movement history.')}
      <div class="tabs noprint">${REP_TABS.map(([id, label]) =>
        `<button type="button" class="${id === rep.tab ? 'on' : ''}" data-tab="${id}">${esc(label)}</button>`).join('')}</div>
      <div class="tools noprint" id="r-filters">
        <label style="margin:0">From</label><input type="date" id="r-from" value="${esc(rep.from)}" aria-label="From date">
        <label style="margin:0">To</label><input type="date" id="r-to" value="${esc(rep.to)}" aria-label="To date">
        <button type="button" id="r-clear">Clear dates</button>
        <span class="sp"></span>
        <button type="button" id="r-print">Print</button>
        <button type="button" class="pri" id="r-csv">Export CSV</button>
      </div>
      <div id="r-cards"></div>
      <div class="card" id="r-table"></div>`;

    function draw() {
      const datedReport=['in','out','movement'].includes(rep.tab);
      for(const id of ['r-from','r-to','r-clear']) $('#'+id,root).disabled=!datedReport;
      const invalid=datedReport&&rep.from&&rep.to&&rep.from>rep.to;
      for(const id of ['r-print','r-csv']) $('#'+id,root).disabled=!!invalid;
      if(invalid){$('#r-cards',root).innerHTML='';$('#r-table',root).textContent='From date must not be later than To date.';return;}
      const data = reportData();
      const act = activeProducts();

      $('#r-cards', root).innerHTML = rep.tab === 'summary' ? `
        <div class="grid g4">
          <div class="card"><div class="mut">Total Products</div><div class="big">${act.length}</div></div>
          <div class="card"><div class="mut">Units on Hand (by unit)</div><div class="big">${Object.entries(act.reduce((a,p)=>(a[p.unit]=(a[p.unit]||0)+Number(p.qty),a),{})).map(([u,q])=>esc(num(q)+" "+u)).join(" / ")}</div></div>
          <div class="card"><div class="mut">Inventory Value</div><div class="big">${money(act.reduce((s, p) => s + p.qty * p.unit_cost, 0))}</div></div>
          <div class="card"><div class="mut">Low / Out of Stock</div><div class="big">${act.filter(p => statusOf(p) !== 'In').length}</div></div>
        </div>` : '';

      const rows = data.rows.map(r => `<tr>${r.map((c, i) =>
        `<td class="${data.headers[i][0] === '#' ? 'r' : ''}">${esc(c)}</td>`).join('')}</tr>`).join('');

      const dated = rep.tab === 'in' || rep.tab === 'out' || rep.tab === 'movement';
      const range = dated && (rep.from || rep.to)
        ? ` (${rep.from ? fdate(rep.from) : 'start'} – ${rep.to ? fdate(rep.to) : 'today'})` : '';

      $('#r-table', root).innerHTML =
        `<h2>${esc(REP_TABS.find(t => t[0] === rep.tab)[1])}${esc(range)}</h2>` +
        table(data.headers, rows, 'No records for this report.') + (dated?'<p class="mut">Movement history: up to 1,000 most recent records.</p>':'');
    }
    draw();

    on(root, 'click', '[data-tab]', el => { rep.tab = el.dataset.tab; viewReports(root); });
    $('#r-from', root).addEventListener('change', e => { rep.from = e.target.value; draw(); });
    $('#r-to', root).addEventListener('change', e => { rep.to = e.target.value; draw(); });
    $('#r-clear', root).addEventListener('click', () => { rep.from = ''; rep.to = ''; viewReports(root); });
    $('#r-print', root).addEventListener('click', () => window.print());
    $('#r-csv', root).addEventListener('click', () => {
      const data = reportData();
      if (!data.rows.length) return toast('Nothing to export for this report.');
      downloadCsv(`pynx-inventory-${rep.tab}-${today()}.csv`,
        [data.headers.map(h => h.replace('#', '')), ...data.rows]);
    });
  }

  /* ---------------------------------------------------------------------
     START-UP: sign-in check, then show the first screen
     --------------------------------------------------------------------- */
  async function init() {
    if (!sb) {
      $('#main').innerHTML = head('Supabase is not connected', 'Check that ../config/supabase.js loads before this page.');
      return;
    }

    const { data: sessionData } = await sb.auth.getSession();
    const session = sessionData && sessionData.session;
    if (!session) { window.location.replace(LOGIN_URL); return; }

    const { data: profile, error } = await sb.from('profiles')
      .select('username, department, role').eq('id', session.user.id).single();

    if (error || !profile || !ALLOWED_DEPARTMENTS.includes(String(profile.department).toLowerCase())) {
      window.location.replace(LOGIN_URL);
      return;
    }
    state.profile = profile;

    sb.auth.onAuthStateChange(event => {
      if (event === 'SIGNED_OUT') window.location.replace(LOGIN_URL);
    });

    const dept = String(profile.department);
    $('#who').innerHTML = `<b>${esc(dept.toLowerCase() === 'inventory' ? 'Inventory Staff' : profile.username)}</b>${esc(dept)}`;

    on($('#nav'), 'click', '[data-logout]', (el, ev) => { ev.preventDefault(); logout(); });
    addEventListener('hashchange', () => { const id = idFromHash(); if (id && id !== current) show(id); });

    startLive();
    show(idFromHash() || CFG.defaultView);
  }

  init();
})();