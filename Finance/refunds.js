(()=>{
 const sb=window.supabaseClient,root=document.getElementById('refund-list'),refresh=document.getElementById('refund-refresh');
 if(!sb||!root||!refresh)return;
 const el=(tag,text='',cls='')=>{const n=document.createElement(tag);n.textContent=text;if(cls)n.className=cls;return n};
 function state(title,message){const n=el('div','','refund-state');n.append(el('strong',title),el('p',message));root.replaceChildren(n)}
 function field(label,input){const n=el('label',label);n.append(input);return n}
 async function load(){
  refresh.disabled=true;state('Loading adjustments','Please wait while refund records are retrieved.');
  try{
   const {data,error}=await sb.from('pynx_refunds').select('*').order('requested_at',{ascending:false});
   if(error)throw error;
   if(!data?.length){state('No supplier adjustments','Supplier refunds and adjustments will appear here when available.');return}
   root.replaceChildren();
   for(const r of data){
    const row=el('div','','refund-record');
    const amount=new Intl.NumberFormat('en-PH',{style:'currency',currency:'PHP'}).format(Number(r.amount));
    row.append(el('strong',`PO #${r.po_id} | ${r.kind} | ${amount}`),el('p',r.remarks||'No remarks'),el('p',r.verified_at?`Verified: ${r.mode} | ${r.reference}`:'Awaiting Finance verification','refund-status'));
    if(!r.verified_at){
     const form=el('div','','refund-form'),mode=el('select');
     for(const m of (r.kind==='Credit note'?['Unpaid reduction']:['Unpaid reduction','Cash received']))mode.append(el('option',m));
     const date=el('input');date.type='date';const ref=el('input');ref.placeholder='Receipt / reference no.';
     const btn=el('button','Verify adjustment','button button-dark');btn.type='button';
     btn.onclick=async()=>{if(!date.value||ref.value.trim().length<3)return alert('Enter date and evidence reference.');if(!confirm('Confirm verified supplier adjustment?'))return;btn.disabled=true;try{const {error}=await sb.rpc('pynx_verify_refund',{p_id:r.discrepancy_id,p_mode:mode.value,p_date:date.value,p_reference:ref.value});if(error)throw error;location.reload()}catch(error){console.error('Refund verification:',error);alert('Unable to verify adjustment. Please check the database configuration or contact your administrator.');btn.disabled=false}};
     form.append(field('Adjustment mode',mode),field('Verification date',date),field('Evidence reference',ref),btn);row.append(form);
    }root.append(row);
   }
  }catch(error){console.error('Refund records:',error);state('Unable to load adjustments','Refund records are currently unavailable. Please check the database configuration and try again.')}finally{refresh.disabled=false}
 }
 refresh.onclick=load;window.addEventListener('hashchange',()=>{if(location.hash==='#expenses')load()});if(location.hash==='#expenses')load();
})();
