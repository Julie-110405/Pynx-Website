
const $ = s => document.querySelector(s);

const esc = s => String(s ?? '').replace(/[&<>"']/g, c => ({
    '&': '&amp;',
    '<': '&lt;',
    '>': '&gt;',
    '"': '&quot;',
    "'": '&#39;'
}[c]));

const peso = n => '₱' + Number(n || 0).toLocaleString('en-PH', {minimumFractionDigits:2, maximumFractionDigits:2});

const CLS = {
    Pending: 'Pen',
    Approved: 'All',
    Ordered: 'Part',
    Sent: 'Part',
    Confirmed: 'All',
    Received: 'Rel',
    Delayed: 'Out',
    Scheduled: 'Part',
    Rejected: 'Out',
    Active: 'In',
    Inactive: 'Out',
    Open: 'Pen',
    Resolved: 'Rel',
    'In Stock': 'In',
    'Low Stock': 'Low',
    'Out of Stock': 'Out', Completed:'Rel', Cancelled:'Out', 'With Issues':'Out', 'To Prepare':'Pen', 'Awaiting Finance':'Pen', 'Ready to Order':'All', 'Needs Revision':'Out', History:'Part'
};

const pill = s =>
    `<span class="pill ${CLS[s] || 'Pen'}">${esc(s)}</span>`;

const sb = window.supabaseClient;

const LOGIN_URL = '../Log_in/login.html';

let ME = null;
let view = 'dashboard';
let tab = 'Purchase Requests';
let q = '';
let curReq = null;
let prTab='To Prepare', prPage=1, prSource='All sources';

const D = {
    suppliers: [],
    reqs: [],
    prs: [],
    pos: [],
    inv: [],
    dels: [],
    disc: []
};

const fmt = d => d
    ? new Date(d + 'T00:00:00').toLocaleDateString('en-PH', {
        month: 'short',
        day: 'numeric',
        year: 'numeric'
    })
    : '';

const stockStatus = i =>
    i.stock === 0
        ? 'Out of Stock'
        : i.stock <= i.min
            ? 'Low Stock'
            : 'In Stock';

const pendDel = () =>
    D.dels.filter(d =>
        ['Pending', 'Scheduled', 'Delayed'].includes(d.status)
    ).length;

// DATABASE HELPER

const get = async (table, select, column, ascending) => {
    const result = await sb
        .from(table)
        .select(select)
        .order(column, { ascending: !!ascending });

    if (result.error) {
        console.error(table, result.error);
        return null;
    }

    return result.data;
};

// AUTHENTICATION

async function guard(allowed) {
    if (!sb) {
        alert('Supabase configuration was not loaded.');
        return false;
    }

    const { data: { session }, error } = await sb.auth.getSession();

    if (error || !session) {
        location.href = LOGIN_URL;
        return false;
    }

    const { data: profile, error: profileError } = await sb
        .from('profiles')
        .select('username,department,role')
        .eq('id', session.user.id)
        .single();

    if (
        profileError ||
        !profile ||
        !allowed.includes((profile.department || '').toLowerCase())
    ) {
        await sb.auth.signOut();
        location.href = LOGIN_URL;
        return false;
    }

    ME = {
        id: session.user.id,
        ...profile
    };

    return true;
}

function logout() {
    if (document.getElementById('logout-dialog')) return;

    const dialog = document.createElement('dialog');
    dialog.id = 'logout-dialog';

    dialog.innerHTML = `
        <h3>Log out?</h3>
        <p>You will be returned to the login page.</p>

        <div class="logout-actions">
            <button type="button" data-cancel>Cancel</button>
            <button type="button" data-confirm>Log out</button>
        </div>

        <p data-error hidden></p>
    `;

    document.body.appendChild(dialog);

    dialog.addEventListener('close', () => dialog.remove());

    dialog.querySelector('[data-cancel]').onclick = () => {
        dialog.close();
    };

    dialog.querySelector('[data-confirm]').onclick = async () => {
        const buttons = dialog.querySelectorAll('button');
        buttons.forEach(b => b.disabled = true);

        try {
            const { error } = await sb.auth.signOut();

            if (error) throw error;

            location.replace(LOGIN_URL);

        } catch (err) {
            const message = dialog.querySelector('[data-error]');
            message.hidden = false;
            message.textContent = 'Unable to log out. Please try again.';

            buttons.forEach(b => b.disabled = false);
        }
    };

    dialog.showModal();
}

// DATA LOADING

let loadWarning = false;
async function load() {
    const [
        su, pr, po, dl, dc, mr, lr, iv, ipr
    ] = await Promise.all([
        get('suppliers', '*', 'id', true),
        get('purchase_requests', '*, suppliers(name)', 'id', true),
        get('purchase_orders', '*, suppliers(name)', 'id', true),
        get('deliveries', '*, suppliers(name), purchase_orders(code)', 'expected_date', true),
        get('delivery_discrepancies', '*, deliveries(code, suppliers(name))', 'id', true),
        get('marketing_requisitions', '*', 'created_at', true),
        get('logistics_requisitions', '*', 'created_at', true),
        get('inventory_products', '*', 'name', true),
        get('inventory_purchase_requests', '*', 'id', true)
    ]);

    loadWarning = [su, pr, po, dl, dc, mr, lr, iv, ipr].includes(null);

    if (su !== null) D.suppliers = (su || []).map(x => ({
        id: x.code,
        _id: x.id,
        name: x.name,
        item: x.supplies || '',
        contact: x.contact || '',
        status: x.status
    }));

    if (pr !== null) D.prs = pr.map(x => ({
        id: x.code,
        _id: x.id,
        item: x.item,
        qty: x.qty,
        supplier: x.suppliers?.name || '',
        supplier_id: x.supplier_id,
        cost: x.est_cost,
        status: x.status, finance: x.finance_status, prepared: x.procurement_submitted_at, expected: x.procurement_expected_date, notes: x.procurement_notes, remarks: x.finance_remarks, sku: x.product_sku, ref: x.requisition_id || (x.logistics_requisition_id ? ((lr || []).find(r=>r.id===x.logistics_requisition_id)?.code || `Logistics #${x.logistics_requisition_id}`) : (ipr || []).find(i=>i.id===x.inventory_request_id)?.design_id || `Inventory #${x.inventory_request_id || "—"}`), source: x.requisition_id || x.logistics_requisition_id ? "Departmental requisition" : (ipr || []).find(i=>i.id===x.inventory_request_id)?.design_id ? "Project materials" : x.inventory_request_id ? "Stock replenishment" : "Unlinked / legacy"
    }));

    if (po !== null) D.pos = (po || []).map(x => ({
        id: x.code,
        _id: x.id,
        supplier: x.suppliers?.name || '',
        item: x.item,
        qty: x.qty,
        total: x.total,
        date: x.order_date,
        status: x.status
    }));

    if (dl !== null) D.dels = (dl || []).map(x => ({
        id: x.code,
        po: x.purchase_orders?.code || '',
        supplier: x.suppliers?.name || '',
        date: fmt(x.expected_date),
        status: x.status
    }));

    if (dc !== null) D.disc = (dc || []).map(x => ({
        id: x.code,
        _id: x.id,
        delId: x.delivery_id,
        del: x.deliveries?.code || '',
        issue: x.issue,
        supplier: x.deliveries?.suppliers?.name || '',
        status: x.status,
        res: x.resolution || '', pendingRefund: false
    }));

    const refunds = await sb.from('pynx_refunds').select('discrepancy_id,verified_at');
    if (!refunds.error) D.disc.forEach(d=>d.pendingRefund=refunds.data.some(r=>r.discrepancy_id===d._id&&!r.verified_at));
    if (mr !== null && lr !== null) D.reqs = [
        ...(mr || []).map(x => ({
            id: x.id,
            item: x.project,
            from: 'Marketing',
            needed: x.needed_by || '',
            status: x.status || ''
        })),

        ...(lr || []).map(x => ({
            id: x.code,
            item: x.item,
            from: 'Logistics',
            needed: x.needed_by || '',
            status: x.status,
            qty: x.qty
        }))
    ];

 if (iv !== null) D.inv = (iv || [])
    .filter(x => !x.archived)
    .map(x => ({
        id: x.sku,
        item: x.name,
        supplier: x.supplier || '',
        category: x.category || '',
        unit: x.unit || '',
        stock: Number(x.qty) || 0,
        min: Number(x.min_level) || 0,
        unitCost: Number(x.unit_cost) || 0
    }));
}

// NAVIGATION

const VIEWS = [
    ['dashboard', '▦', 'Dashboard'],
    ['requisition', '▤', 'Purchase Requests'],
    ['purchasing', '▥', 'Purchase Orders'],
    ['inventory', '▣', 'Stock Reference'],
    ['suppliers', '▤', 'Suppliers'],
    ['delivery', '▧', 'Delivery Tracking']
];

function go(v, t) {
    view = v;
    if(v==='purchasing') t='Purchase Orders';
    if(v==='suppliers') t='Suppliers';

    if (t) {
        tab = t;
    }

    q = '';
    if (v === 'requisition') { prPage = 1; prSource = 'All sources'; }
    render();
    refreshProcurement();
}

// NOTIFICATIONS

function toast(message) {
    const t = document.createElement('div');
    t.className = 'toast';
    t.textContent = message;

    document.body.appendChild(t);

    setTimeout(() => t.remove(), 2200);
}

// MODALS

function modal(html) {
    $('#layer').innerHTML = `
        <div class="modal" onclick="if(event.target===this&&!document.querySelector('#prConfirm:disabled'))closeM()">
            <div class="card" role="dialog" aria-modal="true"><button class="modal-close" aria-label="Close dialog" onclick="closeM()">×</button>${html}</div>
        </div>
    `;
}

function closeM() {
    if ($('#prConfirm:disabled') || $('#saveSupplier:disabled')) return;
    $('#layer').innerHTML = '';
}

// TABLE HELPERS

function table(cols, rows) {
    return `
        <div class="tw">
            <table>
                <thead>
                    <tr>${cols.map(c => `<th class="${['Estimated cost','Total'].includes(c)?'r':c===''?'action-head':''}">${c || 'Actions'}</th>`).join('')}</tr>
                </thead>
                <tbody>
                    ${rows.join('') ||
                    `<tr><td colspan="${cols.length}" class="mut">Nothing here yet.</td></tr>`}
                </tbody>
            </table>
        </div>
    `;
}

const has = o =>
    !q || JSON.stringify(o).toLowerCase().includes(q.toLowerCase());

const search = placeholder => `
    <input
        placeholder="${placeholder}"
        value="${esc(q)}"
        oninput="q=this.value;prPage=1;render(true)"
        aria-label="Search"
    >
`;

// DASHBOARD

const stage = p => p.status==='Pending' ? (p.prepared?'Awaiting Finance':'To Prepare') : p.status==='Approved' && p.finance==='Approved' ? 'Ready to Order' : p.status==='Rejected' ? 'Needs Revision' : 'History';
const actionLabel=p=>({'To Prepare':'Prepare','Ready to Order':'Create PO','Needs Revision':'Revise'}[stage(p)]||'View');
const stages=['To Prepare','Awaiting Finance','Ready to Order','Needs Revision','History'];
const unit = p => D.inv.find(i=>i.id===p.sku)?.unit || 'units';
function openQueue(t){prTab=t;prPage=1;go('requisition');}
function dashboard(){
 const tasks=D.prs.filter(p=>['To Prepare','Ready to Order','Needs Revision'].includes(stage(p)));
 return `<h1>Procurement Dashboard</h1><p class="sub">Manage purchasing requirements and supplier orders.</p><div class="grid g4">${stages.slice(0,4).map(t=>`<div class="card"><div class="mut">${t}</div><div class="big">${D.prs.filter(p=>stage(p)===t).length}</div><button class="sm" onclick="openQueue('${t}')">View details</button></div>`).join('')}</div><div class="grid g2"><div class="card"><h2>Needs Your Attention</h2>${tasks.slice(0,5).map(p=>`<div class="row"><span><b>${esc(p.id)} · ${esc(p.item)}</b><br><span class="mut">${p.qty} ${esc(unit(p))} · ${esc(p.ref)} · ${stage(p)}</span></span><button class="sm pri" onclick="reviewPR(${p._id})">${actionLabel(p)}</button></div>`).join('')||'<p class="mut">No requests need action.</p>'}</div><div class="card"><h2>Purchasing Overview</h2><div class="row">Awaiting Finance <b>${peso(D.prs.filter(p=>stage(p)==='Awaiting Finance').reduce((a,p)=>a+Number(p.cost||0),0))}</b></div><div class="row">Ready to order <b>${peso(D.prs.filter(p=>stage(p)==='Ready to Order').reduce((a,p)=>a+Number(p.cost||0),0))}</b></div><div class="row">Pending deliveries <b>${pendDel()}</b></div><div class="row">Open delivery issues <button class="sm" onclick="go('delivery','Discrepancies')">${D.disc.filter(d=>d.status==='Open').length} · View</button></div></div></div><div class="card"><h2>Recent Purchase Requests</h2>${table(['Reference','Item','Status'],D.prs.slice().reverse().slice(0,5).map(p=>`<tr><td>${esc(p.id)}</td><td>${esc(p.item)}</td><td>${pill(stage(p))}</td></tr>`))}</div>`;
}
function requisition(){
 const all=D.prs.filter(p=>stage(p)===prTab && has(p) && (prSource==='All sources'||p.source===prSource));
 const pages=Math.max(1,Math.ceil(all.length/10));prPage=Math.min(prPage,pages);
 return `<h1>Purchase Requests</h1><button onclick="refreshProcurement(true)">Refresh Requests</button><p class="sub">Review purchasing requirements forwarded by Inventory.</p><div class="grid g4">${stages.slice(0,3).map(t=>`<div class="card"><div class="mut">${t}</div><div class="big">${D.prs.filter(p=>stage(p)===t).length}</div></div>`).join('')}</div><div class="tabs">${stages.map(t=>`<button class="${t===prTab?'on':''}" onclick="prTab='${t}';prPage=1;render()">${t} (${D.prs.filter(p=>stage(p)===t).length})</button>`).join('')}</div><div class="card"><div class="tools">${search('Search purchase requests')}<select aria-label="Source" onchange="prSource=this.value;prPage=1;render()">${['All sources','Departmental requisition','Project materials','Stock replenishment','Unlinked / legacy'].map(t=>`<option ${t===prSource?'selected':''}>${t}</option>`).join('')}</select></div>${table(['Reference','Item','Quantity','Estimated cost','Status',''],all.slice((prPage-1)*10,prPage*10).map(p=>`<tr><td><b>${esc(p.id)}</b><br><span class="mut">${esc(p.ref)} · ${esc(p.source)}</span></td><td>${esc(p.item)}</td><td>${p.qty} ${esc(unit(p))}</td><td class="r">${peso(p.cost)}</td><td>${pill(stage(p))}</td><td><button class="sm pri" onclick="reviewPR(${p._id})">${actionLabel(p)}</button></td></tr>`))}<div class="row"><span class="mut">${all.length} requests · Page ${prPage} of ${pages}</span><span><button class="sm" ${prPage===1?'disabled':''} onclick="prPage--;render()">Previous</button> <button class="sm" ${prPage===pages?'disabled':''} onclick="prPage++;render()">Next</button></span></div></div>`;
}
function reviewPR(id){
 const p=D.prs.find(x=>x._id===id);if(!p)return;const t=stage(p), edit=['To Prepare','Needs Revision'].includes(t);
 modal(`<h2>${edit?(t==='Needs Revision'?'Revise Purchase Request':'Prepare Purchase Request'):t==='Ready to Order'?'Create Purchase Order':'Purchase Request Details'} · ${esc(p.id)}</h2><p class="sub">${esc(p.source)} · ${esc(p.ref)}</p><div class="pr-summary"><b>${esc(p.item)}</b><div class="row">Quantity to purchase <b>${p.qty} ${esc(unit(p))}</b></div><div class="row">Status <b>${t}</b></div></div>${p.remarks?`<p class="pr-warning">Finance remarks: ${esc(p.remarks)}</p>`:''}${edit?`<label>Supplier *</label><select id="prepSupplier"><option value="">Choose supplier</option>${D.suppliers.filter(x=>x.status==='Active').map(x=>`<option value="${x._id}" ${x._id===p.supplier_id?'selected':''}>${esc(x.name)}</option>`).join('')}</select><label>Estimated unit price (₱) *</label><input id="prepPrice" type="number" min="0.01" step="0.01" value="${Number(p.cost||0)/Number(p.qty||1)}" oninput="document.getElementById('prepTotal').textContent=peso(Number(this.value)*${Number(p.qty)})"><label>Expected delivery date *</label><input id="prepDate" type="date" value="${esc(p.expected||'')}"><label>Quotation reference / Notes</label><textarea id="prepNotes" rows="3">${esc(p.notes||'')}</textarea><div class="row">Estimated total <b id="prepTotal">${peso(p.cost)}</b></div>`:`${t==='Ready to Order'?'<p class="pr-summary">Finance approved. Supplier and amount are locked; no further approval is needed.</p>':''}<div class="row">Supplier <b>${esc(p.supplier)}</b></div><div class="row">Estimated total <b>${peso(p.cost)}</b></div><div class="row">Expected delivery <b>${esc(p.expected||'Not recorded')}</b></div><p class="mut">${esc(p.notes||'')}</p>`}<div class="pr-actions"><button onclick="closeM()">Close</button>${edit?`<button onclick="preparePR(${id},false)">Save Draft</button><button class="pri" onclick="preparePR(${id},true)">Submit to Finance</button>`:t==='Ready to Order'?`<button class="pri" onclick="confirmPO(${id})">Create Purchase Order</button>`:''}</div>`);
}
function preparePR(id,submit){const p=D.prs.find(x=>x._id===id), supplier=Number($('#prepSupplier').value), price=Number($('#prepPrice').value), expected=$('#prepDate').value, notes=$('#prepNotes').value.trim();if(!p||!D.suppliers.some(x=>Number(x._id)===supplier&&x.status==='Active')||!Number.isFinite(price)||price<=0||!expected)return toast('Choose supplier, positive price and expected delivery date.');const total=Math.round(price*Number(p.qty)*100)/100;if(!Number.isFinite(total)||total<=0)return toast('Invalid estimated total.'); const back=()=>{reviewPR(id);$('#prepSupplier').value=String(supplier);$('#prepPrice').value=String(price);$('#prepDate').value=expected;$('#prepNotes').value=notes;$('#prepTotal').textContent=peso(total);}; const run=async()=>{const {error}=await sb.rpc('procurement_prepare_request',{p_id:id,p_supplier:supplier,p_total:total,p_expected:expected,p_notes:notes,p_submit:submit});if(error)throw Error(error.message);await load();render();toast(submit?'Submitted to Finance.':'Draft saved.');};if(submit)prConfirm('Submit for Finance approval?',`${p.id} · ${p.qty} ${unit(p)} · ${peso(total)}`,run,back);else prConfirm('Save purchasing draft?',`${p.id} · ${peso(total)}`,run,back);}
function prConfirm(title,detail,run,back=closeM){modal(`<h2>${esc(title)}</h2><div class="pr-summary">${esc(detail)}</div><div class="pr-actions"><button id="prCancel">Cancel</button><button class="pri" id="prConfirm">Confirm</button></div>`);$('#prCancel').onclick=back;$('#prConfirm').onclick=async()=>{const b=$('#prConfirm');b.disabled=true;$('#prCancel').disabled=true;try{await run();$('#layer').innerHTML='';}catch(e){toast(e.message);if(b.isConnected){b.disabled=false;$('#prCancel').disabled=false;}}};}
function confirmPO(id){const p=D.prs.find(x=>x._id===id);if(!p||stage(p)!=='Ready to Order'||!p.supplier_id||!(Number(p.cost)>0))return toast('Valid Finance approval and purchasing details are required.');prConfirm('Issue purchase order?',`${p.id} · ${p.qty} ${unit(p)} · ${peso(p.cost)}`,async()=>{const {error}=await sb.rpc('rw_create_po',{p_pr_id:id,p_supplier_id:p.supplier_id,p_total:Number(p.cost),p_expected:p.expected||null});if(error)throw Error(error.message);await load();go('purchasing');toast('Purchase order created.');},()=>reviewPR(id));}

// INVENTORY

let stockFilter="All statuses";
function inventory() {
    const rows = D.inv
        .filter(i=>has(i)&&(stockFilter==="All statuses"||stockStatus(i)===stockFilter))
        .map(i => {
            const status = stockStatus(i);

            return `
                <tr>
                    <td>${esc(i.id)}</td>
                    <td>${esc(i.item)}</td>
                    <td>${i.stock} ${esc(i.unit)}</td>
                    <td>${i.min}</td>
                    <td>${pill(status)}</td>
                    <td class="r">
                        <span class="mut">Inventory manages replenishment</span>
                    </td>
                </tr>
            `;
        });

    return `
        <h1>Stock Reference</h1>
        <p class="sub">View-only stock levels. Procurement acts as Purchasing Coordinator.</p>

        <div class="card">
            <div class="tools">${search('Search products')}<select aria-label="Stock status" onchange="stockFilter=this.value;render()">${['All statuses','In Stock','Low Stock','Out of Stock'].map(t=>`<option ${t===stockFilter?'selected':''}>${t}</option>`).join('')}</select></div>
            ${table(['ID', 'Product', 'In stock', 'Minimum', 'Status', ''], rows)}
        </div>
    `;
}

// PURCHASING

function purchasing() {
    const T = [view==='suppliers'?'Suppliers':'Purchase Orders'];
    tab=T[0];

    let body = '';

    if (tab === 'Purchase Orders') {
        body = `
            <div class="tools">${search('Search purchase orders')}</div>
        ` + table(
            ['PO number', 'Supplier', 'Item', 'Qty', 'Total', 'Date', 'Status', ''],
            D.pos.filter(has).map(o => `
                <tr>
                    <td>${esc(o.id)}</td>
                    <td>${esc(o.supplier)}</td>
                    <td>${esc(o.item)}</td>
                    <td>${o.qty}</td>
                    <td class="r">${peso(o.total)}</td>
                    <td>${esc(o.date)}</td>
                    <td>${pill(o.status)}</td>
                    <td class="r">
                        <button class="sm" onclick="receipt('${esc(o.id)}')">View PO</button>
                    </td>
                </tr>
            `)
        );
    }

    if (tab === 'Suppliers') {
        body = `
            <div class="tools">
                ${search('Search suppliers')}
                <button class="pri" onclick="newSup()">Add supplier</button>
            </div>
        ` + table(
            ['ID', 'Supplier', 'Supplies', 'Contact', 'Status'],
            D.suppliers.filter(has).map(s => `
                <tr>
                    <td>${esc(s.id)}</td>
                    <td>${esc(s.name)}</td>
                    <td>${esc(s.item)}</td>
                    <td>${esc(s.contact)}</td>
                    <td>${pill(s.status)}</td>
                </tr>
            `)
        );
    }

    return `
        <h1>${tab}</h1>
        <p class="sub">Manage official supplier orders and supplier records.</p>

        <div class="tabs">
            
        </div>

        <div class="card">${body}</div>
    `;
}

// DELIVERY

function delivery() {
    const T = ['Incoming Deliveries', 'Discrepancies', 'History'];

    if (!T.includes(tab)) {
        tab = T[0];
    }

    const body = tab !== T[1]
        ? table(
            ['Delivery ID', 'PO number', 'Supplier', 'Expected', 'Status'],
            D.dels.filter(d=>tab==='History' ? ['Completed','Cancelled'].includes(d.status) : !['Completed','Cancelled'].includes(d.status)).map(d => `
                <tr>
                    <td>${esc(d.id)}</td>
                    <td>${esc(d.po)}</td>
                    <td>${esc(d.supplier)}</td>
                    <td>${esc(d.date)}</td>
                    <td>${pill(d.status)}</td>
                </tr>
            `)
        )
        : table(
            ['ID', 'Delivery', 'Issue', 'Supplier', 'Status', ''],
            D.disc.map(d => `
                <tr>
                    <td>${esc(d.id)}</td>
                    <td>${esc(d.del)}</td>
                    <td>${esc(d.issue)}</td>
                    <td>${esc(d.supplier)}</td>
                    <td>${pill(d.pendingRefund?'Awaiting Finance':d.status)}</td>
                    <td class="r">
                        ${d.status === 'Open' && !d.pendingRefund
                            ? `<button class="sm" onclick="resolveD('${esc(d.id)}')">Resolve Issue</button>`
                            : ''}
                    </td>
                </tr>
            `)
        );

    return `
        <h1>Delivery Tracking</h1>
        <p class="sub">Follow up suppliers on incoming deliveries and discrepancies. Procurement acts as Supplier Coordinator.</p>

        <div class="tabs">
            ${T.map(t => `
                <button
                    class="${t === tab ? 'on' : ''}"
                    onclick="tab='${t}';render()"
                >${t}</button>
            `).join('')}
        </div>

        <div class="card">${body}</div>
    `;
}

// CREATE PURCHASE REQUEST


// CREATE PURCHASE REQUEST

// PURCHASE ORDER RECEIPT

function receipt(id) {
    const o = D.pos.find(x => String(x.id) === String(id));

    if (!o) return;

    modal(`
        <h2>Purchase Order Details</h2><p class="sub">Official supplier order — not proof of payment.</p>

        <div class="rc"><h2>PYNX · PURCHASE ORDER</h2><div class="row"><span>Status</span>${pill(o.status)}</div>
            <div class="row"><span>PO number</span><b>${esc(o.id)}</b></div>
            <div class="row"><span>Date</span><span>${esc(o.date)}</span></div>
            <div class="row"><span>Supplier</span><span>${esc(o.supplier)}</span></div>
            <div class="row"><span>Item</span><span>${esc(o.item)}</span></div>
            <div class="row"><span>Quantity</span><span>${o.qty}</span></div>
            <div class="row"><span>Unit cost</span><span>${Number(o.qty)>0?peso(Number(o.total)/Number(o.qty)):"—"}</span></div><div class="row"><span>Total</span><b>${peso(o.total)}</b></div><div id="printNote" style="white-space:pre-wrap"></div>
        </div>

        <div class="noprint"><label for="poNote">Print remarks (optional)</label><textarea id="poNote" maxlength="500" rows="2" oninput="document.getElementById('printNote').textContent=this.value"></textarea></div><div class="tools noprint" style="margin-top:16px;justify-content:flex-end">
            <button onclick="closeM()">Close</button>
            <button class="pri" onclick="printReceipt()">Print PO</button>
        </div>
    `);
}

function printReceipt(){document.body.classList.add("printing-receipt");try{window.print();}finally{document.body.classList.remove("printing-receipt");}}

// SUPPLIERS

function newSup() {
    modal(`
        <h2>Add Supplier</h2><p class="sub">Register a supplier for future purchases.</p>

        <label for="s1">Supplier name *</label>
        <input id="s1">

        <label for="s2">Supplies</label>
        <input id="s2">

        <label for="s3">Contact</label>
        <input id="s3">

        <div class="tools" style="margin-top:16px;justify-content:flex-end">
            <button onclick="closeM()">Cancel</button>
            <button id="saveSupplier" class="pri" onclick="saveSup()">Save supplier</button>
        </div>
    `);
}

async function saveSup() {
    const name = $('#s1').value.trim();

    if (!name) {
        toast('Enter the supplier name');
        return;
    }

    const btn=$('#saveSupplier');if(btn.disabled)return;btn.disabled=true;
    const { error } = await sb
        .from('suppliers')
        .insert({
            name,
            supplies: $('#s2').value.trim(),
            contact: $('#s3').value.trim()
        });

    if (error) {
        toast('Could not save: ' + error.message);btn.disabled=false;
        return;
    }

    $('#layer').innerHTML='';
    await load();
    render();

    toast('Supplier saved');
}

// DISCREPANCY RESOLUTION

function resolutionHelp(v){return v==='Replacement'?'Replacement products must be received and inspected before stock is added.':v==='Refund'?'Finance must verify the actual refund; this action does not record payment.':'Finance must verify the supplier credit arrangement.';}
function resolveD(id) {
    const d = D.disc.find(x => String(x.id) === String(id));

    if (!d) return;

    modal(`
        <h2>Resolve Delivery Issue</h2><p class="sub">${esc(id)} · ${esc(d.del)}</p><div class="pr-summary">${esc(d.issue)}<br>${esc(d.supplier)}</div>

        <label for="v1">Resolution agreed with supplier</label>

        <select id="v1" onchange="document.getElementById('resHelp').textContent=resolutionHelp(this.value);document.getElementById('refundFields').hidden=this.value==='Replacement'">
            <option>Replacement</option>
            <option>Refund</option>
            <option>Credit note</option>
        </select><p id="resHelp" class="pr-summary">${resolutionHelp("Replacement")}</p>

        <div id="refundFields" hidden><label>Agreed amount (PHP)</label><input id="refundAmount" type="number" min="0.01" step="0.01"><label>Supplier agreement remarks</label><textarea id="refundRemarks"></textarea></div><div class="tools" style="margin-top:16px;justify-content:flex-end">
            <button onclick="closeM()">Cancel</button>
            <button class="pri" onclick="saveRes('${esc(id)}')">Confirm Resolution</button>
        </div>
    `);
}

function saveRes(id){const x=D.disc.find(d=>String(d.id)===String(id));if(!x)return;const resolution=$('#v1').value;const amount=Number($('#refundAmount').value),remarks=$('#refundRemarks').value;prConfirm('Confirm supplier resolution?',`${id} · ${resolution}`,async()=>{const {error}=await (resolution==='Replacement'?sb.rpc('rw_resolve_discrepancy',{p_id:x._id,p_resolution:resolution}):sb.rpc('pynx_request_refund',{p_id:x._id,p_kind:resolution,p_amount:amount,p_remarks:remarks}));if(error)throw Error(error.message);await load();render();toast(resolution==='Replacement'?'Replacement requested.':'Sent to Finance for verification.');},()=>resolveD(id));}

// RENDER DASHBOARD

function render(keep) {
    $('#nav').innerHTML = VIEWS.map(([key, icon, label]) => `
        <a
            class="${key === view ? 'on' : ''}"
            tabindex="0"
            onclick="go('${key}')"
            onkeydown="if(event.key==='Enter')go('${key}')"
        >
            <span class="nav-icon">${icon}</span>
            ${label}
        </a>
    `).join('') + `
        <a class="logout" href="#" onclick="event.preventDefault();logout()">
            <span class="nav-icon">⇥</span>
            Log out
        </a>
    `;

    const y = window.scrollY;

    const pages = {
        dashboard,
        requisition,
        inventory,
        purchasing,
        suppliers: purchasing,
        delivery
    };

    $('#main').innerHTML = (loadWarning ? '<p class="load-warning" role="alert">Some records could not load. Figures may be incomplete or outdated. Refresh to retry.</p>' : '') + pages[view]();

    if (keep) {
        const el = document.querySelector('main input');

        if (el) {
            el.focus();
            el.setSelectionRange(q.length, q.length);
        }

        window.scrollTo(0, y);
    }
}

// INITIALIZATION

async function init() {
    $('#main').innerHTML = '<p class="mut">Loading...</p>';

    if (!(await guard(['procurement']))) {
        return;
    }

    $('.who').innerHTML = `
        <b>${esc(ME.department)} Department</b>
        ${esc(ME.username || '')}
    `;

    await load();
    render();
    setInterval(() => refreshProcurement(), 15000);
    document.addEventListener("visibilitychange", () => { if (!document.hidden) refreshProcurement(); });
    window.addEventListener("focus", () => refreshProcurement());
}

let refreshing = false;
async function refreshProcurement(manual = false) {
    if (!ME || refreshing || document.hidden || $("#layer").children.length) return;
    if (!manual && /^(INPUT|SELECT|TEXTAREA)$/.test(document.activeElement?.tagName || "")) return;
    refreshing = true;
    try {
        await load();
        if (!$("#layer").children.length && !/^(INPUT|SELECT|TEXTAREA)$/.test(document.activeElement?.tagName || "")) render();
    } catch (error) { console.error("Procurement refresh", error); toast("Unable to refresh purchasing records."); }
    finally { refreshing = false; }
}

init();
