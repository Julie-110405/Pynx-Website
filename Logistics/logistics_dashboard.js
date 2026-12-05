
    /* ==========================================
    PYNX LOGISTICS DASHBOARD
    SUPABASE INTEGRATION
    ========================================== */

    const $ = selector => document.querySelector(selector);
    const sb = window.supabaseClient;
    const LOGIN_URL = '../Log_in/login.html';

    let ME = null;

    const esc = value =>
        String(value ?? '').replace(/[&<>"']/g, char => ({
            '&': '&amp;',
            '<': '&lt;',
            '>': '&gt;',
            '"': '&quot;',
            "'": '&#39;'
        }[char]));

    const CLS = {
        Pending: 'Pen',
        Scheduled: 'Part',
        Received: 'Part',
        Completed: 'Rel',
        'With Issues': 'Out',
        Delayed: 'Out',
        Approved: 'All', Partial: 'Part', 'Partially Released': 'Part', Cancelled: 'Out',
        Rejected: 'Out',
        Open: 'Pen',
        Resolved: 'Rel'
    };

    const pill = status =>
        `<span class="pill ${CLS[status] || 'Pen'}">${esc(status)}</span>`;

    const fmt = date =>
        date ? new Date(String(date).slice(0,10) + 'T00:00:00').toLocaleDateString('en-PH', {
            month: 'short',
            day: 'numeric',
            year: 'numeric'
        }) : '';

    function generateCode(prefix) {
        return `${prefix}-${Date.now()}`;
    }

    function toast(message) {
        const element = document.createElement('div');
        element.className = 'toast';
        element.textContent = message;
        document.body.appendChild(element);
        setTimeout(() => element.remove(), 2500);
    }

    /* ==========================================
    AUTHENTICATION
    ========================================== */

    async function guard(allowedDepartments) {
        if (!sb) {
            alert('Supabase configuration was not loaded.');
            return false;
        }

        const {
            data: { session },
            error: sessionError
        } = await sb.auth.getSession();

        if (sessionError || !session) {
            window.location.href = LOGIN_URL + "?reason=signin";
            return false;
        }

        const { data: profile, error } = await sb
            .from('profiles')
            .select('username, department, role')
            .eq('id', session.user.id)
            .single();

        if (error || !profile) {
            console.error('Profile error:', error);
            
            await sb.auth.signOut();
            window.location.href = LOGIN_URL + "?reason=noprofile";
            return false;
        }

        const department = (profile.department || '').trim().toLowerCase();

        if (!allowedDepartments.includes(department)) {
            
            await sb.auth.signOut();
            window.location.href = LOGIN_URL + "?reason=denied";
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

    /* ==========================================
    DATABASE
    ========================================== */

    const D = {
        dels: [],
        disc: [],
        reqs: [],
        products: []
    };

    async function get(tableName, columns, orderColumn) {
        const { data, error } = await sb
            .from(tableName)
            .select(columns)
            .order(orderColumn, { ascending: true });

        if (error) {
            console.error(`Error loading ${tableName}:`, error);
            return null;
        }

        return data;
    }

    /* ==========================================
    LOAD RECORDS
    ========================================== */

    async function load() {
        const [
            deliveries,
            discrepancies,
            requisitions,
            products
        ] = await Promise.all([
            get(
                'deliveries',
                '*, suppliers(name), purchase_orders(code)',
                'expected_date'
            ),

            get(
                'delivery_discrepancies',
                '*, deliveries(code)',
                'id'
            ),

            get(
                'logistics_requisitions',
                '*, logistics_requisition_items(id,sku,item,unit,qty,released)',
                'created_at'
            ),

            get(
                'inventory_products',
                '*',
                'name'
            )
        ]);

        D.warning = [deliveries,discrepancies,requisitions,products].some(x=>x===null);
        if(D.warning) toast('Some records could not load. Previously loaded records are retained.');

    D.dels = deliveries === null ? D.dels : deliveries.map(row => ({
        id: row.code,
        _id: row.id,
        purchase_order_id: row.purchase_order_id,
        po: row.purchase_orders?.code || '',
        supplier: row.suppliers?.name || '',
        date: fmt(row.expected_date), expected: row.expected_date, receivedDate: row.received_date, receivedBy: row.received_by,
        items: row.items || '',
        qty: Number(row.qty) || 0,
        actualReceived: row.actual_received_qty,
        accepted: row.accepted_qty,
        damaged: row.damaged_qty,
        missing: row.missing_qty,
        inspectionNotes: row.inspection_notes || '',
        status: row.status
    }));

        D.disc = discrepancies === null ? D.disc : discrepancies.map(row => ({
            id: row.code,
            _id: row.id,
            delId: row.delivery_id,
            del: row.deliveries?.code || '',
            issue: row.issue,
            status: row.status,
            res: row.resolution || ''
        }));

        D.reqs = requisitions === null ? D.reqs : requisitions.map(row => ({
            id: row.code,
            _id: row.id,
            item: row.item,
            qty: row.qty,
            purpose: row.purpose || '',
            needed: row.needed_by || '',
            reason: row.reason || '', remarks: row.remarks, lines: row.logistics_requisition_items || [],
            status: row.status
        }));

        // Products from the real inventory table
        D.products = products === null ? D.products : products
            .filter(product =>
                !product.archived
            )
            .map(product => ({
                sku: product.sku,
                name: product.name,
                unit: product.unit || '',
                stock: Number(product.qty) || 0
            }));
    }

    /* ==========================================
    NAVIGATION
    ========================================== */

    const VIEWS = [
        ['dashboard', 'Dashboard'],
        ['requisition', 'Requisition'],
        ['delivery', 'Delivery']
    ];

    const TABS = [
        'Incoming Deliveries',
        'Awaiting Inspection',
        'Delivery Issues',
        'Delivery History',
        'Reports'
    ];

    const ICONS = {
        dashboard: `
            <svg viewBox="0 0 24 24">
                <rect x="3" y="3" width="8" height="8" rx="1"/>
                <rect x="13" y="3" width="8" height="5" rx="1"/>
                <rect x="13" y="10" width="8" height="11" rx="1"/>
                <rect x="3" y="13" width="8" height="8" rx="1"/>
            </svg>
        `,

        requisition: `
            <svg viewBox="0 0 24 24">
                <path d="M8 4h8l4 4v13H4V4z"/>
                <path d="M14 4v5h6"/>
                <path d="M8 13h8M8 17h8"/>
            </svg>
        `,

        delivery: `
            <svg viewBox="0 0 24 24">
                <path d="M3 6h11v12H3z"/>
                <path d="M14 10h4l3 4v4h-7z"/>
                <circle cx="7.5" cy="19" r="2"/>
                <circle cx="17.5" cy="19" r="2"/>
            </svg>
        `,

        logout: `
            <svg viewBox="0 0 24 24">
                <path d="M10 17l5-5-5-5"/>
                <path d="M15 12H3"/>
                <path d="M12 3h7a2 2 0 0 1 2 2v14a2 2 0 0 1-2 2h-7"/>
            </svg>
        `
    };

    let view = 'dashboard';
    let tab = TABS[0];
    let q = ''; let reqFilter='All', issueFilter='All', reportStatus='All', reportFrom='', reportTo=''; let busy=false;
    const todayPH=()=>{const parts=new Intl.DateTimeFormat('en-CA',{timeZone:'Asia/Manila',year:'numeric',month:'2-digit',day:'2-digit'}).formatToParts(new Date());return ['year','month','day'].map(k=>parts.find(p=>p.type===k).value).join('-');};
    const num=v=>v==null?'—':esc(v);
    const arg=v=>esc(JSON.stringify(String(v)));
    const act=(fn,id,label,primary=false)=>`<button class="sm ${primary?'pri':''}" onclick="${fn}(${arg(id)})">${label}</button>`;
    const options=(values,selected)=>values.map(v=>`<option ${v===selected?'selected':''}>${esc(v)}</option>`).join('');
    const metric=(label,value,action)=>`<button class="card metric" onclick="${action}"><span class="mut">${label}</span><span class="big">${value}</span></button>`;
    const overdue=d=>['Pending','Scheduled','Delayed'].includes(d.status)&&(d.status==='Delayed'||(d.expected&&d.expected<todayPH()));


    const by = statuses =>
        D.dels.filter(delivery => statuses.includes(delivery.status));

    const find = id =>
        D.dels.find(delivery => delivery.id === id);

    function go(newView, newTab) {
        view = newView;
        if (newTab) tab = newTab;
        q = '';
        render();
    }

    /* ==========================================
    MODAL HELPERS
    ========================================== */

    function modal(content) {
        $('#layer').innerHTML = `
            <div class="modal" onclick="if(event.target === this) closeM()">
                <div class="card" role="dialog" aria-modal="true"><button class="modal-close" aria-label="Close" onclick="closeM()">×</button>${content}</div>
            </div>
        `;
    }

    function closeM() {
        if(busy)return;
        $('#layer').innerHTML = '';
    }

    const cancel = `<button onclick="closeM()">Cancel</button>`;

    const btns = (...buttons) => `
        <div class="tools noprint"
            style="margin-top:16px;justify-content:flex-end">
            ${buttons.join('')}
        </div>
    `;

    const has = item =>
        !q || JSON.stringify(item).toLowerCase().includes(q.toLowerCase());

    const search = placeholder => `
        <input
            placeholder="${esc(placeholder)}"
            value="${esc(q)}"
            oninput="q=this.value;render(true)"
            aria-label="${esc(placeholder)}"
        >
    `;

    const table = (columns, rows) => `
        <div class="tw">
            <table>
                <thead>
                    <tr>
                        ${columns.map(column => `<th>${column}</th>`).join('')}
                    </tr>
                </thead>
                <tbody>
                    ${rows.join('') || `
                        <tr>
                            <td colspan="${columns.length}" class="mut">
                                Nothing here yet.
                            </td>
                        </tr>
                    `}
                </tbody>
            </table>
        </div>
    `;

    /* ==========================================
    DASHBOARD
    ========================================== */

    function dashboard(){
      const incoming=by(['Pending','Scheduled','Delayed']);
      return `<h1>Welcome to Logistics!</h1><p class="sub">Manage requisitions and incoming deliveries.</p><div class="grid g4">${metric('Incoming Deliveries',incoming.length,"go('delivery','Incoming Deliveries')")}${metric('Awaiting Inspection',by(['Received']).length,"go('delivery','Awaiting Inspection')")}${metric('Delayed Deliveries',incoming.filter(overdue).length,"go('delivery','Incoming Deliveries')")}${metric('Completed Deliveries',by(['Completed']).length,"go('delivery','Delivery History')")}</div>
      <div class="grid g2"><div class="card"><h2>Needs Your Attention</h2>${incoming.slice(0,5).map(d=>`<div class="row"><span><b>${esc(d.id)}</b><br><span class="mut">${esc(d.items)} · ${overdue(d)?'Overdue / delayed':esc(d.date)}</span></span>${act('receive',d.id,'Receive',true)}</div>`).join('')||'<p class="mut">No incoming deliveries.</p>'}<div class="row"><span>${D.disc.filter(d=>d.status==='Open').length} open supplier issues</span><button onclick="go('delivery','Delivery Issues')">View</button></div></div><div class="card"><h2>Requisition Overview</h2>${[['Pending',D.reqs.filter(r=>r.status==='Pending').length],['In Progress',D.reqs.filter(r=>['Approved','Partial'].includes(r.status)).length],['Completed',D.reqs.filter(r=>r.status==='Completed').length]].map(([k,v])=>`<div class="row"><span>${k}</span><b>${v}</b></div>`).join('')}<button onclick="go('requisition')">View requisitions</button></div></div><div class="card"><h2>Upcoming Deliveries</h2>${table(['Delivery','PO','Supplier','Expected','Status'],incoming.slice(0,5).map(d=>`<tr><td>${esc(d.id)}</td><td>${esc(d.po)}</td><td>${esc(d.supplier)}</td><td>${esc(d.date)}</td><td>${pill(d.status)}</td></tr>`))}</div>`;
    }

    /* ==========================================
    REQUISITION LIST
    ========================================== */

    function requisition(){
      const match=(r,k)=>k==='All'||(k==='In Progress'?['Approved','Partial'].includes(r.status):r.status===k);
      return `<h1>Requisition</h1><p class="sub">Request products for Logistics operations and track fulfillment.</p><div class="grid g4">${['Pending','In Progress','Completed','Rejected'].map(k=>metric(k,D.reqs.filter(r=>match(r,k)).length,`reqFilter='${k}';render()`)).join('')}</div><div class="card"><div class="tools">${search('Search requisitions')}<select aria-label="Status" onchange="reqFilter=this.value;render()">${options(['All','Pending','In Progress','Completed','Rejected'],reqFilter)}</select><button class="pri" onclick="newReq()">+ New Requisition</button></div>${table(['Reference','Purpose','Products','Needed by','Status','Action'],D.reqs.filter(r=>match(r,reqFilter)&&has(r)).map(r=>`<tr><td>${esc(r.id)}</td><td>${esc(r.purpose)}</td><td>${r.lines.length?r.lines.length+' product(s)':esc(r.item)}</td><td>${fmt(r.needed)}</td><td>${pill(r.status==='Partial'?'Partially Released':r.status)}</td><td>${act('viewReq',r.id,'View')}</td></tr>`))}</div>`;
    }
    function viewReq(id){const r=D.reqs.find(x=>x.id===id);if(!r)return;const lines=r.lines;const total=lines.reduce((a,x)=>a+Number(x.qty),0),released=lines.reduce((a,x)=>a+Number(x.released||0),0);modal(`<h2>Requisition Details</h2><p class="mut">${esc(r.id)} · Logistics</p>${pill(r.status)}<div class="summary"><div class="row"><span>Purpose</span><b>${esc(r.purpose)}</b></div><div class="row"><span>Needed by</span>${fmt(r.needed)}</div><p>${esc(r.reason)}</p>${r.remarks?`<p>Remarks: ${esc(r.remarks)}</p>`:''}</div>${lines.length?table(['Product / SKU','Requested','Released','Remaining'],lines.map(x=>`<tr><td>${esc(x.item)}<br><small>${esc(x.sku)}</small></td><td>${num(x.qty)} ${esc(x.unit)}</td><td>${num(x.released)}</td><td>${Math.max(0,Number(x.qty)-Number(x.released||0))}</td></tr>`)):'<p class="mut">No item-level records available. Legacy summary: '+esc(r.item)+' · '+num(r.qty)+'</p>'}${total?`<p>Fulfillment: ${Math.round(released/total*100)}%</p><progress max="${total}" value="${released}"></progress>`:''}<p class="mut">${r.status==='Completed'?'All requested quantities released.':r.status==='Pending'?'Awaiting Admin approval.':r.status==='Rejected'?'Request rejected.':'Inventory is processing fulfillment.'}</p>${btns('<button onclick="closeM()">Close</button>')}`);}

    /* ==========================================
    PRODUCT DROPDOWN ROWS
    ========================================== */

    let requisitionRowCount = 0;

    function productOptions() {
        if (!D.products.length) {
            return `<option value="">No available products</option>`;
        }

        return `
            <option value="">Select a product</option>
            ${D.products.map(product => `
                <option value="${esc(product.sku)}">
                    ${esc(product.name)} (${product.stock} ${esc(product.unit)})
                </option>
            `).join('')}
        `;
    }

    function addMaterialRow() {
        const container = $('#materialRows');
        if (!container) return;

        const rowId = ++requisitionRowCount;

        const row = document.createElement('div');
        row.className = 'material-row';
        row.dataset.row = rowId;

        

        row.innerHTML = `
            <div>
                <label>Product</label>
                <select class="material-product"
                    onchange="updateMaterialStock(${rowId})">
                    ${productOptions()}
                </select>
                <small class="mut stock-info" id="stock-${rowId}">
                    Select a product to see available stock.
                </small>
            </div>

            <div>
                <label>Quantity</label>
                <input class="material-qty"
                    type="number" min="1" step="1" value="1">
            </div>

            <button type="button" class="sm"
                onclick="removeMaterialRow(${rowId})">
                Remove
            </button>
        `;

        container.appendChild(row); row.querySelector('.material-qty').addEventListener('input',()=>updateMaterialStock(rowId));
    }

    function updateMaterialStock(rowId) {
        const row = document.querySelector(
            `.material-row[data-row="${rowId}"]`
        );

        if (!row) return;

        const sku = row.querySelector('.material-product').value;
        const product = D.products.find(item => item.sku === sku);
        const stockLabel = $(`#stock-${rowId}`);

        if (!product) {
            stockLabel.textContent =
                'Select a product to see available stock.';
            return;
        }

        stockLabel.textContent =
            `Available stock: ${product.stock} ${product.unit}` + (Number(row.querySelector('.material-qty').value)>product.stock ? ' · Possible shortage; Inventory will validate after approval.' : '');
    }

    function removeMaterialRow(rowId) {
        const row = document.querySelector(
            `.material-row[data-row="${rowId}"]`
        );

        if (row && document.querySelectorAll('.material-row').length>1) row.remove();
    }

    /* ==========================================
    NEW REQUISITION FORM
    ========================================== */

    function newReq() {
        if (D.warning) { toast('Refresh records before submitting.'); return; }
        if (!D.products.length) {
            toast('No available inventory products. Check Inventory first.');
            return;
        }

        requisitionRowCount = 0;

        modal(`
            <h2>New Requisition</h2>

            <label for="reqPurpose">Project / Purpose</label>
            <input id="reqPurpose"
                placeholder="Enter project or purpose">

            <label for="reqNeededBy">Needed by</label>
            <input id="reqNeededBy" type="date"
                min="${todayPH()}">

            <label for="reqReason">Reason for request</label>
            <textarea id="reqReason"
                rows="3"
                style="width:100%;font:inherit;padding:10px 12px;border:1px solid var(--line);border-radius:12px;"
                placeholder="Explain why these materials are needed"></textarea>

            <div style="margin-top:18px;">
                <h2>Products needed</h2>
                <div id="materialRows"></div>
                <button type="button" onclick="addMaterialRow()">
                    + Add product
                </button>
            </div>

            ${btns(
                cancel,
                '<button class="pri" onclick="saveReq()">Submit to Admin</button>'
            )}
        `);

        addMaterialRow();
    }

    /* ==========================================
    SAVE MULTI-ITEM REQUISITION
    ========================================== */

    async function saveReq(){
      const purpose=$('#reqPurpose').value.trim(),neededBy=$('#reqNeededBy').value,reason=$('#reqReason').value.trim();
      const materials=[...document.querySelectorAll('.material-row')].map(r=>({sku:r.querySelector('.material-product').value,qty:Number(r.querySelector('.material-qty').value)}));
      if(purpose.length<2||reason.length<10||!neededBy||neededBy<todayPH())return toast('Enter purpose, a reason of at least 10 characters and a valid needed-by date.');
      if(!materials.length||materials.some(m=>!D.products.some(p=>p.sku===m.sku)||!Number.isInteger(m.qty)||m.qty<1)||new Set(materials.map(m=>m.sku)).size!==materials.length)return toast('Choose unique products and positive whole quantities.');
      if(!confirm(`Submit ${materials.length} product line(s) to Admin?`))return;
      await commit('logistics_submit_requisition',{p_purpose:purpose,p_reason:reason,p_needed_by:neededBy,p_items:materials},'Requisition submitted to Admin.',()=>go('requisition'));
    }
    async function commit(name,args,message,next){if(busy)return;busy=true;const buttons=[...document.querySelectorAll('#layer button')];buttons.forEach(b=>b.disabled=true);try{const {error}=await sb.rpc(name,args);if(error)throw error;busy=false;closeM();toast(message);await load();next();}catch(e){toast('Could not complete operation: '+e.message);}finally{busy=false;buttons.forEach(b=>b.disabled=false);}}

    /* ==========================================
    DELIVERY PAGES
    ========================================== */

    function delivery(){
      let content='';const base=['Delivery','PO','Supplier','Product','Expected','Status','Action'];
      if(tab===TABS[0])content=table(base,by(['Pending','Scheduled','Delayed']).filter(has).map(d=>`<tr><td>${esc(d.id)}</td><td>${esc(d.po)}</td><td>${esc(d.supplier)}</td><td>${esc(d.items)} · ${d.qty}</td><td>${esc(d.date)}${overdue(d)?'<br><small class="warn-text">Overdue / delayed</small>':''}</td><td>${pill(d.status)}</td><td>${act('deliveryDetails',d.id,'View')} ${act('receive',d.id,'Receive',true)} ${act('schedule',d.id,'Schedule / delay')}</td></tr>`));
      if(tab===TABS[1])content='<p class="mut">Inventory will inspect received products before stock-in.</p>'+table(['Delivery','PO','Product','Ordered','Received','Action'],by(['Received']).filter(has).map(d=>`<tr><td>${esc(d.id)}</td><td>${esc(d.po)}</td><td>${esc(d.items)}</td><td>${d.qty}</td><td>${num(d.actualReceived)}</td><td>${act('receipt',d.id,'View Receipt')}</td></tr>`));
      if(tab===TABS[2])content=`<div class="tools"><select onchange="issueFilter=this.value;render()">${options(['All','Open','Resolved'],issueFilter)}</select></div>`+table(['Issue ID','Delivery','Issue','Resolution','Status','Action'],D.disc.filter(d=>(issueFilter==='All'||d.status===issueFilter)&&has(d)).map(d=>`<tr><td>${esc(d.id)}</td><td>${esc(d.del)}</td><td>${esc(d.issue)}</td><td>${esc(d.res||'Awaiting Procurement')}</td><td>${pill(d.status)}</td><td>${act('viewIssue',d.id,'View Issue')}</td></tr>`));
      if(tab===TABS[3])content=table(['Delivery','Product','Ordered','Received','Accepted','Status','Action'],by(['Completed','Cancelled','With Issues']).filter(has).map(d=>`<tr><td>${esc(d.id)}</td><td>${esc(d.items)}</td><td>${d.qty}</td><td>${num(d.actualReceived)}</td><td>${num(d.accepted)}</td><td>${pill(d.status)}</td><td>${act('deliveryDetails',d.id,'View Details')} ${d.receivedDate?act('receipt',d.id,'Receipt'):''}</td></tr>`));
      if(tab===TABS[4]){const rows=reportRows();content=`<div class="tools noprint"><label>Expected date from <input type="date" value="${esc(reportFrom)}" onchange="reportFrom=this.value;render()"></label><label>To <input type="date" value="${esc(reportTo)}" onchange="reportTo=this.value;render()"></label><select onchange="reportStatus=this.value;render()">${options(['All','Pending','Scheduled','Delayed','Received','Completed','With Issues','Cancelled'],reportStatus)}</select><button onclick="exportReport()">CSV</button><button class="pri" onclick="printReport()">Print Report</button></div><div id="report-content"><h2>Delivery Report</h2><p class="mut">Expected date: ${esc(reportFrom||'Any')} to ${esc(reportTo||'Any')} · ${esc(reportStatus)} · ${rows.length} records</p>${reportFrom&&reportTo&&reportFrom>reportTo?'<p class="warn-text">Start date must not exceed end date.</p>':''}${table(['Reference','PO','Ordered','Received','Accepted','Damaged','Missing','Status'],rows.map(d=>`<tr><td>${esc(d.id)}</td><td>${esc(d.po)}</td><td>${d.qty}</td><td>${num(d.actualReceived)}</td><td>${num(d.accepted)}</td><td>${num(d.damaged)}</td><td>${num(d.missing)}</td><td>${pill(d.status)}</td></tr>`))}</div>`;}
      return `<h1>Delivery</h1><p class="sub">Track supplier deliveries from arrival to completion.</p><div class="tabs">${TABS.map(t=>`<button class="${t===tab?'on':''}" onclick="go('delivery','${t}')">${t}</button>`).join('')}</div><div class="card">${tab!==TABS[4]?`<div class="tools">${search('Search records')}</div>`:''}${content}</div>`;
    }
    function details(d){return `<div class="summary"><b>${esc(d.items)}</b><div class="row"><span>PO</span>${esc(d.po)}</div><div class="row"><span>Supplier</span>${esc(d.supplier)}</div><div class="row"><span>Expected</span>${esc(d.date)}</div><div class="row"><span>Received on</span>${fmt(d.receivedDate)||'—'}</div></div><div class="grid g2">${[['Ordered',d.qty],['Actual received',d.actualReceived],['Accepted',d.accepted],['Damaged',d.damaged],['Missing',d.missing]].map(([k,v])=>`<div class="summary"><span class="mut">${k}</span><div class="big">${num(v)}</div></div>`).join('')}</div>${d.inspectionNotes?`<p>Inspection remarks: ${esc(d.inspectionNotes)}</p>`:''}`;}
    function deliveryDetails(id){const d=find(id);if(!d)return;modal(`<h2>Delivery Details</h2><p class="mut">${esc(d.id)}</p>${pill(d.status)}${details(d)}${btns('<button onclick="closeM()">Close</button>')}`);}
    function viewIssue(id){const x=D.disc.find(d=>d.id===id);if(!x)return;const d=D.dels.find(d=>d._id===x.delId);modal(`<h2>Delivery Issue Details</h2><p class="mut">${esc(x.id)} · ${esc(x.del)}</p>${pill(x.status)}${d?details(d):''}<p>${esc(x.issue)}</p><div class="summary">Assigned department: Procurement<br>Resolution: ${esc(x.res||'Awaiting Procurement')}</div>${btns('<button onclick="closeM()">Close</button>')}`);}
    function receive(id){if(D.warning)return toast('Refresh records before receiving.');const d=find(id);if(!d||!['Pending','Scheduled','Delayed'].includes(d.status))return;modal(`<h2>Receive Delivery</h2><p class="mut">${esc(d.id)} · ${esc(d.po)}</p><div class="summary"><b>${esc(d.items)}</b><p>${esc(d.supplier)} · Ordered: ${d.qty} pcs</p></div><label>Actual quantity received *</label><input id="receive-qty" type="number" min="0" max="${d.qty}" step="1" placeholder="Enter counted quantity" oninput="receivePreview(${d.qty})"><label>Receiving date *</label><input id="receive-date" type="date" value="${todayPH()}" max="${todayPH()}"><p id="receive-preview" class="mut"></p><p class="mut">Receiving records physical arrival only. Inventory will inspect before stock-in.</p>${btns(cancel,`<button class="pri" onclick="saveReceive(${arg(id)})">Confirm Receipt</button>`)}`);}
    function receivePreview(qty){const v=$('#receive-qty').value,n=Number(v);$('#receive-preview').textContent=v!==''&&Number.isInteger(n)&&n>=0&&n<=qty?`Quantity shortfall: ${qty-n} pcs`:'Enter a whole quantity between 0 and '+qty;}
    async function saveReceive(id){const d=find(id),raw=$('#receive-qty').value,n=Number(raw),date=$('#receive-date').value;if(!d||raw===''||!Number.isInteger(n)||n<0||n>d.qty||!date||date>todayPH())return toast('Enter a valid received quantity and date.');if(!confirm(`Confirm receiving ${n} of ${d.qty} products?`))return;await commit('rw_delivery_action',{p_delivery_id:d._id,p_action:'arrive',p_date:date,p_qty:n},'Delivery received. Awaiting Inventory inspection.',()=>{go('delivery','Awaiting Inspection');receipt(id);});}
    function schedule(id){if(D.warning)return toast('Refresh records before scheduling.');const d=find(id);if(!d)return;modal(`<h2>Update Delivery Schedule</h2><p>${esc(d.id)} · ${esc(d.items)}</p><label>Action</label><select id="schedule-action">${options(d.status==='Scheduled'?['delay']:d.status==='Delayed'?['schedule']:['schedule','delay'],'schedule')}</select><label>Expected date</label><input id="schedule-date" type="date" value="${esc(d.expected||todayPH())}">${btns(cancel,`<button class="pri" onclick="saveSchedule(${arg(id)})">Save Schedule</button>`)}`);}
    async function saveSchedule(id){const d=find(id),date=$('#schedule-date').value,action=$('#schedule-action').value;if(!d||!date||date<todayPH())return toast('Enter a current or future expected date.');await commit('rw_delivery_action',{p_delivery_id:d._id,p_action:action,p_date:date,p_qty:null},'Schedule updated.',()=>go('delivery','Incoming Deliveries'));}
    function receipt(id){const d=find(id);if(!d)return;modal(`<h2>Receiving Receipt</h2><div id="receipt-content" class="rc"><h1>PYNX</h1><h2>DELIVERY RECEIPT</h2><p>${esc(d.id)}</p>${pill(d.status)}<div class="row"><span>Purchase Order</span>${esc(d.po)}</div><div class="row"><span>Supplier</span>${esc(d.supplier)}</div><div class="row"><span>Received on</span>${fmt(d.receivedDate)||'Not recorded'}</div><div class="row"><span>Received by (account ID)</span>${esc(d.receivedBy||'Not recorded')}</div>${table(['Product','Ordered','Received'],[`<tr><td>${esc(d.items)}</td><td>${d.qty}</td><td>${num(d.actualReceived)}</td></tr>`])}<p>Quantity shortfall: ${d.actualReceived==null?'Not recorded':Math.max(0,d.qty-Number(d.actualReceived))}</p><p>Accepted: ${d.accepted==null?'Not yet recorded':num(d.accepted)}</p><p class="mut">Acknowledges physical receipt only, not proof of payment or quality acceptance.</p></div><label>Print remarks (optional)</label><textarea id="print-remarks" maxlength="500" rows="2"></textarea>${btns('<button onclick="closeM()">Close</button>','<button class="pri" onclick="printReceipt()">Print Receipt</button>')}`);}
    function printDoc(title,html){const w=window.open('','_blank','width=850,height=700');if(!w)return toast('Allow pop-ups to print.');w.document.write(`<!doctype html><html><head><title>${esc(title)}</title><style>@page{size:A4;margin:18mm}body{font:14px Arial;color:#111}h1,h2{font-weight:500}table{width:100%;border-collapse:collapse}td,th{padding:10px;border-bottom:1px solid #ddd;text-align:left}.row{display:flex;justify-content:space-between;padding:8px 0}.mut{color:#555}</style></head><body>${html}</body></html>`);w.document.close();w.focus();w.print();}
    function printReceipt(){printDoc('Receiving Receipt',$('#receipt-content').innerHTML+`<p>Print remarks: ${esc($('#print-remarks').value)}</p>`);}
    function reportRows(){if(reportFrom&&reportTo&&reportFrom>reportTo)return [];return D.dels.filter(d=>(reportStatus==='All'||d.status===reportStatus)&&(!reportFrom||d.expected&&d.expected>=reportFrom)&&(!reportTo||d.expected&&d.expected<=reportTo));}
    function printReport(){if(D.warning)return toast('Refresh data before exporting.');if(!reportRows().length)return toast('No matching records.');printDoc('Delivery Report',$('#report-content').innerHTML);}
    function exportReport(){if(D.warning)return toast('Refresh data before exporting.');const rows=reportRows();if(!rows.length)return toast('No matching records.');const csv=v=>'"'+String(v??'').replace(/^[=+@\-\t\r]/,"'$&").replace(/"/g,'""')+'"';const data=[['Reference','PO','Expected','Ordered','Received','Accepted','Damaged','Missing','Status'],...rows.map(d=>[d.id,d.po,d.expected,d.qty,d.actualReceived,d.accepted,d.damaged,d.missing,d.status])].map(r=>r.map(csv).join(',')).join('\r\n');const url=URL.createObjectURL(new Blob([data],{type:'text/csv;charset=utf-8'}));const a=document.createElement('a');a.href=url;a.download='PYNX-deliveries.csv';a.click();setTimeout(()=>URL.revokeObjectURL(url),1000);}

    /* ==========================================
    SIDEBAR AND PAGE RENDERING
    ========================================== */

    function render(keepSearch = false) {
        $('#nav').innerHTML = `
            ${VIEWS.map(([key, label]) => `
                <a
                    class="${key === view ? 'on' : ''}"
                    tabindex="0"
                    onclick="go('${key}')"
                    onkeydown="if(event.key === 'Enter') go('${key}')">

                    <span class="nav-icon">
                        ${ICONS[key]}
                    </span>

                    <span>${label}</span>
                </a>
            `).join('')}

            <a class="logout"
                tabindex="0"
                onclick="logout()"
                onkeydown="if(event.key === 'Enter') logout()">

                <span class="nav-icon">
                    ${ICONS.logout}
                </span>

                <span>Log out</span>
            </a>
        `;

        const scrollPosition = window.scrollY;

        $('#main').innerHTML = ({
            dashboard,
            requisition,
            delivery
        })[view]();
        if(D.warning) $('#main').insertAdjacentHTML('afterbegin','<p class="load-warning">Some data could not load. Counts may be incomplete. <button onclick="refreshData()">Retry</button></p>');

        if (keepSearch) {
            const input = document.querySelector('main input');

            if (input && input.type !== 'date') {
                input.focus();
                input.setSelectionRange(q.length, q.length);
            }

            window.scrollTo(0, scrollPosition);
        }
    }

    /* ==========================================
    INITIALIZE
    ========================================== */

    async function init() {
        $('#main').innerHTML = `
            <p class="mut">Loading Logistics dashboard...</p>
        `;

        if (!(await guard(['logistics']))) {
            return;
        }

        $('#userDepartment').textContent =
            ME.department + ' • ' + (ME.username || '');

        await load();
        render();
        setInterval(()=>{if(!busy&&!$('#layer').innerHTML&&!document.hidden)refreshData();},60000);
    }

    async function refreshData(){await load();render();}
    init();

