(async()=>{
 const sb=window.supabaseClient;if(!sb)return;
 const {data:{session}}=await sb.auth.getSession();if(!session)return;
 const {data:p}=await sb.from('profiles').select('department').eq('id',session.user.id).single();
 if(!p||!['admin','inventory'].includes(String(p.department).toLowerCase()))return;
 const key='pynx-progress-'+session.user.id;
 const wrap=document.createElement('div');wrap.style.cssText='position:fixed;top:12px;right:20px;z-index:100;display:flex;flex-direction:column;align-items:flex-end;gap:6px';
 const b=document.createElement('button');b.type='button';b.textContent='Progress';b.setAttribute('aria-expanded','false');b.style.cssText='background:white;color:#222;border:1px solid #ddd;border-radius:8px;padding:8px 12px;cursor:pointer';
 const panel=document.createElement('section');panel.hidden=true;panel.style.cssText='width:min(380px,calc(100vw - 40px));max-height:65vh;overflow:auto;background:white;color:#222;border:1px solid #ddd;border-radius:12px;padding:16px;box-shadow:0 8px 24px #0002';wrap.append(b,panel);document.body.append(wrap);
 function close(){panel.hidden=true;b.setAttribute('aria-expanded','false');}
 async function load(open=false){const {data,error}=await sb.from('pynx_progress_notifications').select('id,message,created_at').order('id',{ascending:false}).limit(50);if(error){if(open)panel.textContent='Unable to load progress. Please try again.';return;}const rows=data||[];const seen=Number(localStorage.getItem(key)||0);b.textContent='Progress ('+rows.filter(r=>r.id>seen).length+')';if(!open)return;panel.replaceChildren();const h=document.createElement('h3');h.textContent='Request progress';panel.append(h);for(const r of rows){const item=document.createElement('p');item.textContent=r.message+' · '+new Date(r.created_at).toLocaleString();item.style.cssText='border-bottom:1px solid #ddd;padding:10px 0';panel.append(item);}if(!rows.length)panel.append('No notifications yet.');if(rows.length)localStorage.setItem(key,String(rows[0].id));b.textContent='Progress (0)';}
 b.onclick=()=>{if(!panel.hidden){close();return;}panel.hidden=false;b.setAttribute('aria-expanded','true');panel.textContent='Loading…';load(true);};document.addEventListener('click',e=>{if(!wrap.contains(e.target))close();});document.addEventListener('keydown',e=>{if(e.key==='Escape')close();});load();setInterval(()=>load(!panel.hidden),30000);
})();
