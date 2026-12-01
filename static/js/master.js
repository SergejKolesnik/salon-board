
const HOURS=(()=>{const s=[];for(let h=9;h<=18;h++){s.push(String(h).padStart(2,"0")+":00");if(h<18)s.push(String(h).padStart(2,"0")+":30");}return s;})();
const DAYS=["Нд","Пн","Вт","Ср","Чт","Пт","Сб"];
const MONTHS=["січня","лютого","березня","квітня","травня","червня","липня","серпня","вересня","жовтня","листопада","грудня"];
let appointments=[],breaks=[],masterId=null,services=[],selectedServiceIds=[];
let viewDays=7,periodStart=getMonday(new Date());
let weekStart=getMonday(new Date());
let editingId=null,editingBreakId=null,mobileDay=new Date();
let selectedClientId=null;
let saveInFlight=false;
let shouldSmartScrollDesktop=true;
let clientsDirectory=[];
let clientsDirectoryLoaded=false;
let contactPickerProperties=[];
let currentClientCard=null;
let currentClientHistory=[];
let didInitialMobileFastLoad=false;
let pendingMobileScrollIso=isoDate(new Date());
let scheduleStatusTimer=null;
let mobileScrollTimer=null;
let backgroundRefreshTimer=null;
let hasBackgroundRefreshed=false;
let hasLocalScheduleData=false;
let scheduleSyncInFlight=false;
let scheduleSyncRetryTimer=null;
const LOCAL_SCHEDULE_CACHE_KEY="salon-board-local-schedule-v1";
const PENDING_SCHEDULE_MUTATIONS_KEY="salon-board-pending-schedule-v1";
const mobileDaysAutoPositioned=new Set();
const APPT_STATUS_LABELS={
  scheduled:"\u0417\u0430\u043f\u043b\u0430\u043d\u043e\u0432\u0430\u043d\u043e",
  confirmed:"\u041f\u0456\u0434\u0442\u0432\u0435\u0440\u0434\u0436\u0435\u043d\u043e",
  completed:"\u0412\u0438\u043a\u043e\u043d\u0430\u043d\u043e",
  cancelled:"\u0421\u043a\u0430\u0441\u043e\u0432\u0430\u043d\u043e",
  no_show:"\u041d\u0435 \u043f\u0440\u0438\u0439\u0448\u043e\u0432"
};
const APPT_STATUS_CLASSES={
  scheduled:"status-scheduled",
  confirmed:"status-confirmed",
  completed:"status-completed",
  cancelled:"status-cancelled",
  no_show:"status-no-show"
};

let nativeRequestId=0;
const nativeRequests=new Map();
function nativeCall(action,data){
  return new Promise(function(resolve,reject){
    const id=++nativeRequestId;
    const timeout=action==="syncNow"?240000:15000;
    const timer=setTimeout(function(){nativeRequests.delete(id);reject(new Error("Телефон не відповів. Перевірте збереження та повторіть дію."));},timeout);
    nativeRequests.set(id,{resolve:function(value){clearTimeout(timer);resolve(value);},reject:function(error){clearTimeout(timer);reject(error);}});
    try{window.SalonNative.postMessage(JSON.stringify({id,action,data:data||{}}));}
    catch(error){clearTimeout(timer);nativeRequests.delete(id);reject(error);}
  });
}
window.salonNativeResolve=function(reply){
  const pending=nativeRequests.get(reply.id);
  if(!pending)return;
  nativeRequests.delete(reply.id);
  if(reply.error)pending.reject(new Error(reply.error));
  else pending.resolve(reply.result);
};
window.salonNativeRefresh=function(){loadWeek(true);};
window.salonNativeSyncStatus=async function(){
  try{
    const state=await nativeCall("syncStatus",{});
    let bar=document.getElementById("nativeSyncStatus");
    if(!bar){
      bar=document.createElement("div");
      bar.id="nativeSyncStatus";
      bar.className="native-sync-status";
      const topbar=document.querySelector(".topbar");
      if(topbar&&topbar.parentNode)topbar.insertAdjacentElement("afterend",bar);
      else document.body.appendChild(bar);
    }
    bar.classList.toggle("is-error",!!state.error||state.failedCount>0);
    bar.classList.toggle("is-syncing",!!state.isSyncing);
    bar.textContent=state.error?state.error:state.failedCount?"Потрібна увага: "+state.failedCount+" змін · відкрийте діагностику":state.isSyncing?"Синхронізуємо…":state.pendingCount?"Збережено на телефоні · очікує відправлення: "+state.pendingCount:state.message||"Синхронізовано";
    const saveState=state.error?"Запис збережено на телефоні. "+state.error:state.failedCount?"Збережено на телефоні. "+state.failedCount+" змін потребують уваги.":state.isSyncing?"Збережено на телефоні. Синхронізуємо…":state.pendingCount?"Збережено на телефоні. Очікує відправлення: "+state.pendingCount:"Синхронізовано з хмарою.";
    updateSaveConfirmationSync(saveState);
  }catch(_){ }
};

function setView(n){
  shouldSmartScrollDesktop=true;
  viewDays=n;
  if(n===1) periodStart=new Date(mobileDay);
  else if(n===3){ const d=new Date(mobileDay); d.setDate(d.getDate()-1); periodStart=d; }
  else periodStart=getMonday(new Date());
  weekStart=new Date(periodStart);
  pendingMobileScrollIso=isoDate(mobileDay);
  ["v1","v3","v7"].forEach(id=>{
    const el=document.getElementById(id);
    if(el){el.style.background=id==="v"+n?"var(--accent)":"var(--surface)";el.style.color=id==="v"+n?"#121214":"var(--muted)";el.style.borderColor=id==="v"+n?"var(--accent)":"var(--border)";}
  });
  loadWeek();
}
function changePeriod(d){shouldSmartScrollDesktop=true;periodStart=addDays(periodStart,d*viewDays);weekStart=new Date(periodStart);mobileDay=new Date(periodStart);pendingMobileScrollIso=isoDate(periodStart);loadWeek();}
function isMobileViewport(){return window.innerWidth<=768||('ontouchstart' in window&&window.innerWidth<=1024);}
function getMonday(d){const r=new Date(d),day=r.getDay(),diff=r.getDate()-day+(day===0?-6:1);r.setDate(diff);r.setHours(0,0,0,0);return r;}
function isoDate(d){const y=d.getFullYear(),mo=String(d.getMonth()+1).padStart(2,"0"),dy=String(d.getDate()).padStart(2,"0");return y+"-"+mo+"-"+dy;}
function addDays(d,n){const r=new Date(d);r.setDate(r.getDate()+n);return r;}
function fmtDate(iso){const[y,m,day]=iso.split("-");return `${parseInt(day)} ${MONTHS[parseInt(m)-1]}`;}
function toMin(t){const[h,m]=t.split(":").map(Number);return h*60+m;}
function statusValue(status){return status||"scheduled";}
function statusLabel(status){return APPT_STATUS_LABELS[statusValue(status)]||APPT_STATUS_LABELS.scheduled;}
function statusBadgeHtml(status){
  const s=statusValue(status);
  return `<span class="status-badge ${APPT_STATUS_CLASSES[s]||APPT_STATUS_CLASSES.scheduled}">${statusLabel(s)}</span>`;
}
function ensureScheduleStatusUi(){
  let el=document.getElementById("scheduleStatus");
  if(el)return el;
  el=document.createElement("div");
  el.id="scheduleStatus";
  el.className="schedule-status hidden";
  el.textContent="Завантаження розкладу...";
  document.body.appendChild(el);
  return el;
}
function showScheduleStatus(msg,isError){
  const el=ensureScheduleStatusUi();
  el.textContent=msg;
  el.classList.toggle("error",!!isError);
  el.classList.remove("hidden");
}
function hideScheduleStatus(){
  if(scheduleStatusTimer){clearTimeout(scheduleStatusTimer);scheduleStatusTimer=null;}
  const el=document.getElementById("scheduleStatus");
  if(el)el.classList.add("hidden");
}
function startScheduleSlowTimer(){
  if(scheduleStatusTimer)clearTimeout(scheduleStatusTimer);
  scheduleStatusTimer=setTimeout(function(){
    showScheduleStatus("Очікуємо на відповідь сервера…");
  },3000);
}
function clearScheduleSlowTimer(){
  if(scheduleStatusTimer){clearTimeout(scheduleStatusTimer);scheduleStatusTimer=null;}
}
function fetchJson(url,fresh){
  if(window.SalonNative){
    if(url==="/api/me")return nativeCall("me");
    if(url==="/api/masters")return nativeCall("masters");
    if(url==="/api/services")return nativeCall("services");
    if(url==="/api/clients")return nativeCall("clients");
    if(url.startsWith("/api/clients/search?"))return nativeCall("clients",{query:new URLSearchParams(url.split("?")[1]).get("q")||""});
  }
  return fetch(url,{cache:fresh?"no-store":"default"}).then(function(r){
    if(!r.ok)throw new Error("fetch failed");
    return r.json();
  });
}
async function fetchScheduleRange(masterId,from,to,fresh){
  if(window.SalonNative){
    const local=await nativeCall("schedule",{master_id:masterId,from,to});
    return [local.appointments,local.breaks];
  }
  return Promise.all([
    fetchJson(`/api/appointments/range?master_id=${masterId}&from_date=${from}&to_date=${to}`,fresh),
    fetchJson(`/api/breaks/range?master_id=${masterId}&from_date=${from}&to_date=${to}`,fresh),
  ]);
}
if(window.SalonNative){
  window.addEventListener("online",function(){nativeCall("syncNow",{}).catch(function(){});});
  setTimeout(function(){nativeCall("syncNow",{}).catch(function(){});},0);
  setInterval(function(){window.salonNativeSyncStatus();},2500);
}
function renderScheduleData(ap,br){
  if(window.SalonNative){appointments=ap;breaks=br;}
  else{
    const pending=readPendingScheduleMutations();
    appointments=mergePendingScheduleRows(ap,pending,"appointment");
    breaks=mergePendingScheduleRows(br,pending,"break");
    persistLocalScheduleCache();
  }
  renderAll();
}
function readPendingScheduleMutations(){
  try{const rows=JSON.parse(localStorage.getItem(PENDING_SCHEDULE_MUTATIONS_KEY)||"[]");return Array.isArray(rows)?rows:[];}catch(error){return [];}
}
function writePendingScheduleMutations(rows){
  try{localStorage.setItem(PENDING_SCHEDULE_MUTATIONS_KEY,JSON.stringify(rows));}catch(error){console.warn("Could not save pending schedule changes locally",error);}
}
function persistLocalScheduleCache(){
  if(!masterId)return;
  try{localStorage.setItem(LOCAL_SCHEDULE_CACHE_KEY,JSON.stringify({masterId:masterId,appointments:appointments,breaks:breaks,updatedAt:Date.now()}));}catch(error){console.warn("Could not cache schedule locally",error);}
}
function mergePendingScheduleRows(rows,pending,type){
  const result=rows.slice();
  pending.filter(function(item){return item.entity===type;}).forEach(function(item){
    const localId=item.localId;
    let index=result.findIndex(function(row){return String(row.id)===String(localId)||String(row.id)===String(item.targetId);});
    const localRow=Object.assign({},item.localRow||{},item.body||{}, {id:localId});
    if(index>=0)result[index]=Object.assign({},result[index],localRow);
    else result.push(localRow);
  });
  return result;
}
function upsertLocalScheduleRow(entity,row){
  const list=entity==="appointment"?appointments:breaks;
  const index=list.findIndex(function(item){return String(item.id)===String(row.id);});
  if(index>=0)list[index]=Object.assign({},list[index],row);else list.push(row);
  persistLocalScheduleCache();
  renderAll();
}
function queueScheduleMutation(entity,method,url,body,targetId){
  const localId=targetId==null?"local-"+Date.now()+"-"+Math.random().toString(36).slice(2,8):String(targetId);
  const current=entity==="appointment"?appointments:breaks;
  const existing=current.find(function(row){return String(row.id)===String(targetId);});
  const localRow=Object.assign({},existing||{},body,{id:localId});
  const pending=readPendingScheduleMutations();
  const queuedCreate=targetId!=null&&pending.find(function(item){return item.entity===entity&&item.localId===String(targetId)&&item.method==="POST";});
  const prior=queuedCreate||pending.find(function(item){return item.entity===entity&&String(item.targetId)===String(targetId);});
  const mutation={entity:entity,method:prior&&prior.method==="POST"?"POST":method,url:prior&&prior.method==="POST"?prior.url:url,body:body,targetId:targetId==null?null:String(targetId),localId:prior?prior.localId:localId,localRow:localRow,createdAt:prior?prior.createdAt:Date.now()};
  const filtered=pending.filter(function(item){return item!==prior;});
  filtered.push(mutation);
  writePendingScheduleMutations(filtered);
  upsertLocalScheduleRow(entity,localRow);
  return mutation;
}
function showSaveConfirmation(isEdit){
  let overlay=document.getElementById("saveConfirmationOverlay");
  if(!overlay){
    overlay=document.createElement("div");
    overlay.id="saveConfirmationOverlay";
    overlay.innerHTML='<section class="save-confirmation-card" role="alertdialog" aria-modal="true" aria-labelledby="saveConfirmationTitle"><h2 id="saveConfirmationTitle"></h2><p class="save-confirmation-local">Запис збережено на телефоні.</p><p class="save-confirmation-sync">Синхронізація з сервером виконується у фоні…</p><button type="button" class="save-confirmation-close">Гаразд</button></section>';
    document.body.appendChild(overlay);
    const style=document.createElement("style");
    style.textContent='#saveConfirmationOverlay{position:fixed;inset:0;z-index:10000;display:flex;align-items:center;justify-content:center;padding:20px;background:rgba(0,0,0,.68)}.save-confirmation-card{width:min(100%,440px);padding:26px;border:1px solid var(--border);border-radius:20px;background:var(--surface);box-shadow:0 18px 55px rgba(0,0,0,.45);color:var(--text)}.save-confirmation-card h2{margin:0 0 14px;font-size:24px}.save-confirmation-card p{margin:8px 0;color:var(--muted);line-height:1.45}.save-confirmation-card .save-confirmation-local{color:var(--accent);font-weight:700}.save-confirmation-close{width:100%;margin-top:18px;padding:13px;border:0;border-radius:12px;background:var(--accent);color:#111;font-size:17px;font-weight:700}';
    document.head.appendChild(style);
    overlay.querySelector(".save-confirmation-close").onclick=function(){overlay.remove();};
    overlay.addEventListener("click",function(event){if(event.target===overlay)overlay.remove();});
  }
  overlay.querySelector("h2").textContent=isEdit?"Зміни збережено":"Запис збережено";
  overlay.querySelector(".save-confirmation-sync").textContent="Синхронізація з сервером виконується у фоні…";
}
function updateSaveConfirmationSync(message){
  const el=document.querySelector("#saveConfirmationOverlay .save-confirmation-sync");
  if(el)el.textContent=message;
}
async function syncPendingScheduleMutations(){
  if(window.SalonNative)return;
  if(scheduleSyncInFlight||!navigator.onLine)return;
  scheduleSyncInFlight=true;
  try{
    let pending=readPendingScheduleMutations();
    while(pending.length){
      const mutation=pending[0];
      let response;
      try{response=await fetch(mutation.url,{method:mutation.method,headers:{"Content-Type":"application/json"},body:JSON.stringify(mutation.body)});}catch(error){updateSaveConfirmationSync("Збережено на телефоні. Синхронізуємо, щойно з’явиться зв’язок.");if(navigator.onLine)retryPendingScheduleSync();return;}
      if(!response.ok){updateSaveConfirmationSync("Збережено на телефоні. Сервер тимчасово не прийняв зміни — повторимо спробу.");if(response.status>=500||response.status===429)retryPendingScheduleSync();return;}
      const payload=await response.json();
      const remote=payload&&typeof payload==="object"?(payload.appointment||payload.break||payload):null;
      const list=mutation.entity==="appointment"?appointments:breaks;
      const index=list.findIndex(function(row){return String(row.id)===String(mutation.localId)||String(row.id)===String(mutation.targetId);});
      if(remote&&remote.id!=null){
        if(index>=0)list[index]=Object.assign({},list[index],remote);
        else list.push(remote);
      }
      pending=pending.slice(1);
      writePendingScheduleMutations(pending);
      persistLocalScheduleCache();
      renderAll();
    }
    if(document.getElementById("saveConfirmationOverlay"))updateSaveConfirmationSync("Синхронізацію завершено.");
  }finally{scheduleSyncInFlight=false;}
}
window.addEventListener("online",syncPendingScheduleMutations);
function retryPendingScheduleSync(){
  if(scheduleSyncRetryTimer)clearTimeout(scheduleSyncRetryTimer);
  scheduleSyncRetryTimer=setTimeout(function(){scheduleSyncRetryTimer=null;syncPendingScheduleMutations();},15000);
}
async function loadExpandedMobileSchedule(){
  const loadStart=addDays(periodStart,-1);
  const days=Array.from({length:14},(_,i)=>isoDate(addDays(loadStart,i)));
  const from=days[0],to=days[days.length-1];
  try{
    startScheduleSlowTimer();
    const data=await fetchScheduleRange(masterId,from,to);
    renderScheduleData(data[0],data[1]);
    hideScheduleStatus();
  }catch(e){
    clearScheduleSlowTimer();
    showScheduleStatus("Не вдалося завантажити розклад. Спробуйте оновити.",true);
  }
}
function scheduleBackgroundRefresh(){
  if(hasBackgroundRefreshed||backgroundRefreshTimer)return;
  backgroundRefreshTimer=setTimeout(function(){
    backgroundRefreshTimer=null;
    hasBackgroundRefreshed=true;
    loadWeek(true);
  },450);
}
async function loadWeek(fresh){
  fresh=!!fresh;
  if(!fresh){showScheduleStatus("Завантаження розкладу...");startScheduleSlowTimer();}
  try{
    let localCache=null;
    try{localCache=JSON.parse(localStorage.getItem(LOCAL_SCHEDULE_CACHE_KEY)||"null");}catch(error){localCache=null;}
    if(!masterId&&localCache&&localCache.masterId)masterId=localCache.masterId;
    if(localCache&&String(localCache.masterId)===String(masterId)&&!hasLocalScheduleData){
      appointments=mergePendingScheduleRows(localCache.appointments||[],readPendingScheduleMutations(),"appointment");
      breaks=mergePendingScheduleRows(localCache.breaks||[],readPendingScheduleMutations(),"break");
      hasLocalScheduleData=true;
      clearScheduleSlowTimer();hideScheduleStatus();renderAll();
      if(readPendingScheduleMutations().length)setTimeout(syncPendingScheduleMutations,120);
    }
    if(!masterId){
      const me=await fetchJson("/api/me");
      if(me.master_id) masterId=me.master_id;
      else { const ms=await fetchJson("/api/masters");if(ms.length)masterId=ms[0].id; }
    }
    if(!masterId){hideScheduleStatus();return;}
    try{localStorage.setItem("salon-board-master-id",String(masterId));}catch(error){}
    if(!window._masterName){
      try{
        const me=await fetchJson("/api/me");
        if(me.name){window._masterName=me.name;const b=document.getElementById("masterNameBadge");if(b)b.textContent=me.name;try{localStorage.setItem("salon-board-master-name",me.name);}catch(error){}}
      }catch(error){
        try{window._masterName=localStorage.getItem("salon-board-master-name")||"";}catch(storageError){}
        if(!hasLocalScheduleData)throw error;
      }
    }
    (function(){
      const now=new Date();
      const days=["Нд","Пн","Вт","Ср","Чт","Пт","Сб"];
      const months=["січ","лют","бер","кві","тра","чер","лип","сер","вер","жов","лис","гру"];
      const btn=document.getElementById("todayBtn");
      if(btn) btn.innerHTML="&#128197; "+days[now.getDay()]+", "+now.getDate()+" "+months[now.getMonth()];
    })();
    if(!services.length){
      try{const cachedServices=JSON.parse(localStorage.getItem("salon-board-services-v1")||"[]");if(Array.isArray(cachedServices))services=cachedServices;}catch(error){}
      if(services.length)updateDatalist();
      try{services=await fetchJson("/api/services");updateDatalist();try{localStorage.setItem("salon-board-services-v1",JSON.stringify(services));}catch(error){}}
      catch(error){if(!services.length)console.warn("Using cached schedule without a refreshed service list",error);}
    }
    const isMobile=isMobileViewport();
    const useFastMobileLoad=isMobile&&!didInitialMobileFastLoad;
    const loadDays=useFastMobileLoad?3:(isMobile?14:viewDays);
    const loadStart=isMobile?addDays(periodStart,-1):periodStart;
    const days=Array.from({length:loadDays},(_,i)=>isoDate(addDays(loadStart,i)));
    const from=days[0],to=days[days.length-1];
    const data=await fetchScheduleRange(masterId,from,to,fresh);
    renderScheduleData(data[0],data[1]);
    hasLocalScheduleData=true;
    clearScheduleSlowTimer();
    if(useFastMobileLoad){
      didInitialMobileFastLoad=true;
      hideScheduleStatus();
      loadExpandedMobileSchedule();
    }else{
      hideScheduleStatus();
    }
    if(!fresh)scheduleBackgroundRefresh();
  }catch(e){
    clearScheduleSlowTimer();
    if(fresh||hasLocalScheduleData){hideScheduleStatus();return;}
    showScheduleStatus("Не вдалося завантажити розклад. Спробуйте оновити.",true);
  }
}
function updateDatalist(){
  const sel=document.getElementById("fService");
  if(sel&&services.length) sel.innerHTML=services.map(s=>`<option value="${s.name}">${s.name}</option>`).join("");
  renderServicePicker();
}
function renderAll(){
  const days=Array.from({length:viewDays},(_,i)=>addDays(periodStart,i));
  const today=isoDate(new Date());
  const f=fmtDate(isoDate(days[0])),t=viewDays>1?fmtDate(isoDate(days[days.length-1])):"";
  document.getElementById("weekLabel").textContent=viewDays===1?`${DAYS[days[0].getDay()]}, ${fmtDate(isoDate(days[0]))}`:(`${f} — ${t}`);
  renderGrid(days,today);
  renderScrollCalendar();
  if(pendingMobileScrollIso){
    const iso=pendingMobileScrollIso;
    pendingMobileScrollIso=null;
    setTimeout(()=>scrollMobileToRelevantTime(iso,true),80);
  }
}

function renderGrid(days,today){
  const g=document.getElementById("weekGrid");
  const columns=`52px repeat(${days.length},1fr)`;
  const wrap=document.querySelector(".week-wrap");
  let header=document.getElementById("desktopWeekHeader");
  if(!header&&wrap){
    header=document.createElement("div");
    header.id="desktopWeekHeader";
    header.className="desktop-week-header";
    wrap.insertBefore(header,g);
  }
  g.style.gridTemplateColumns=columns;
  if(header){
    header.style.gridTemplateColumns=columns;
    let headerHtml=`<div class="desktop-week-header-spacer"></div>`;
    days.forEach(d=>{
      const iso=isoDate(d);
      const iT=iso===today;
      headerHtml+=`<div class="wh${iT?" today":""}">
        <div class="wh-day">${DAYS[d.getDay()]}</div>
        <div class="wh-date">${d.getDate()}</div>
      </div>`;
    });
    header.innerHTML=headerHtml;
  }

  let h=``;

  const occupied={};

  appointments.forEach(a=>{
    const slotH=a.start_time.slice(0,5);
    occupied[a.appt_date+"_"+slotH]=a;
  });

  HOURS.forEach(hr=>{
    h+=`<div class="time-col">${hr.endsWith(":00")?hr:""}</div>`;

    days.forEach(d=>{
      const iso=isoDate(d);
      const key=iso+"_"+hr;
      const occ=occupied[key];

      const br=breaks.find(b=>
        b.break_date===iso &&
        toMin(b.start_time)<=toMin(hr) &&
        toMin(b.end_time)>toMin(hr)
      );

      if(br){
        const label=hr===br.start_time.slice(0,5)?escapeHtml(br.label||"Зайнято"):"";
        h+=`<div class="slot break-slot" onclick="event.stopPropagation();openBreakDetail(${br.id})">${label?`<div class="break-label">${label}</div>`:""}</div>`;
      }
      else if(occ && occ.id){
        const rows=Math.ceil(occ.duration_min/30);
        const px=(rows*55)+"px";

        h+=`<div class="slot slot-appt-wrap" onclick="openAddOnSlot('${iso}','${hr}')">
          <div class="appt" style="height:${px};z-index:2" onclick="event.stopPropagation();openDetail(${occ.id})">
            <div class="an">${occ.client_name}</div>
            <div class="as">${occ.service}</div>
            <div class="ad">${occ.duration_min} хв</div>
          </div>
        </div>`;
      }
      else{
        h+=`<div class="slot" onclick="openAddOnSlot('${iso}','${hr}')"></div>`;
      }
    });
  });

  g.innerHTML=h;
  scrollDesktopToRelevantTime(days);

  if(viewDays===7){
    if(wrap)wrap.scrollLeft=0;
  }
}
function scrollDesktopToRelevantTime(days){
  if(!shouldSmartScrollDesktop||isMobileViewport())return;
  const wrap=document.querySelector(".week-wrap");
  if(!wrap)return;
  const visibleDates=days.map(d=>isoDate(d));
  const dayAppointments=appointments.filter(a=>visibleDates.includes(a.appt_date));
  let targetMin=12*60;
  if(dayAppointments.length){
    const minStart=Math.min(...dayAppointments.map(a=>toMin(a.start_time)));
    targetMin=Math.max(9*60,minStart-60);
  }
  const slotHeight=55;
  const headerHeight=58;
  const startMin=9*60;
  const slotIndex=Math.max(0,Math.floor((targetMin-startMin)/30));
  wrap.scrollTop=headerHeight+slotIndex*slotHeight;
  shouldSmartScrollDesktop=false;
}
function renderMobileDays(days,today){}
function renderMobileList(){}

function renderScrollCalendar(){
  const cal=document.getElementById("scrollCal");
  if(!cal)return;
  let keepMobileIso=null,keepMobileTop=0;
  if(!pendingMobileScrollIso){
    const calRect=cal.getBoundingClientRect();
    let best=null,bestDist=Infinity;
    cal.querySelectorAll(".cal-day-col[data-date]").forEach(col=>{
      const dist=Math.abs(col.getBoundingClientRect().left-calRect.left);
      if(dist<bestDist){best=col;bestDist=dist;}
    });
    if(best){
      keepMobileIso=best.dataset.date;
      const slots=best.querySelector(".cal-slots");
      keepMobileTop=slots?slots.scrollTop:0;
    }
  }
  const today=isoDate(new Date());
  // Show 14 days starting from periodStart - 1 (so current day is in middle column)
  const startDay=addDays(periodStart,-1);
  const numDays=14;
  const hours=[];for(let h=9;h<=18;h++){hours.push(String(h).padStart(2,"0")+":00");if(h<18)hours.push(String(h).padStart(2,"0")+":30");}

  // Remove old fab if exists
  const oldFab=document.getElementById("calFab");
  if(oldFab)oldFab.remove();

  cal.innerHTML=Array.from({length:numDays},(_,di)=>{
    const d=addDays(startDay,di);
    const iso=isoDate(d);
    const isToday=iso===today;
    const da=appointments.filter(a=>a.appt_date===iso);
    const db=breaks.filter(b=>b.break_date===iso);
    const slots=hours.map(hr=>{
      const br=db.find(b=>toMin(b.start_time)<=toMin(hr)&&toMin(b.end_time)>toMin(hr));
      const ap=da.find(a=>a.start_time===hr);
      let inner="";
      if(br) inner=`<div class="cal-break" onclick="event.stopPropagation();openBreakDetail(${br.id})">${escapeHtml(br.label||"Зайнято")}</div>`;
      else if(ap){
        const rows=Math.ceil(ap.duration_min/30);
        const px=rows*52-8;
        inner=`<div class="cal-appt" style="position:absolute;left:40px;right:4px;top:4px;height:${px}px;z-index:5" onclick="event.stopPropagation();openDetail(${ap.id})"><div class="cal-appt-name">${ap.client_name}</div><div class="cal-appt-svc">${ap.service}</div><div class="cal-appt-dur">${ap.duration_min}хв</div></div>`;
      }
      return `<div class="cal-slot" onclick="openAddOnSlot('${iso}','${hr}')"><div class="cal-slot-time">${hr}</div><div class="cal-slot-content">${inner}</div></div>`;
    }).join("");
    const countBadge=da.length?`<div class="cal-day-count">${appointmentCountLabel(da.length)}</div>`:"";
    return `<div class="cal-day-col${isToday?" today":""}" data-date="${iso}">
      <div class="cal-day-header"><div class="cal-day-name">${DAYS[d.getDay()]}</div><div class="cal-day-num">${d.getDate()}</div>${countBadge}</div>
      <div class="cal-slots">${slots}</div>
    </div>`;
  }).join("");

  cal.onscroll=function(){
    clearTimeout(mobileScrollTimer);
    mobileScrollTimer=setTimeout(()=>autoPositionVisibleMobileDay(),140);
  };

  // Compact mobile action menu: keep the calendar visible until the user asks
  // for an action.
  const fab=document.createElement("button");
  fab.id="calFab";
  fab.className="cal-fab";
  fab.type="button";
  fab.setAttribute("aria-label","Додати");
  fab.textContent="+";
  fab.onclick=toggleMobileQuickActions;
  document.querySelector(".mobile-wrap").appendChild(fab);
  ensureMobileQuickActions();
  if(keepMobileIso){
    setTimeout(()=>{
      const col=cal.querySelector(`.cal-day-col[data-date="${keepMobileIso}"]`);
      if(!col)return;
      const calRect=cal.getBoundingClientRect();
      const colRect=col.getBoundingClientRect();
      cal.scrollTo({left:cal.scrollLeft+colRect.left-calRect.left,behavior:"instant"});
      const slots=col.querySelector(".cal-slots");
      if(slots)slots.scrollTop=keepMobileTop;
    },50);
  }
}
function appointmentCountLabel(count){
  const mod10=count%10,mod100=count%100;
  const word=mod10===1&&mod100!==11?"запис":(mod10>=2&&mod10<=4&&(mod100<12||mod100>14)?"записи":"записів");
  return `${count} ${word}`;
}
function ensureMobileQuickActions(){
  if(document.getElementById("calQuickActions"))return;
  const actions=document.createElement("div");
  actions.id="calQuickActions";
  actions.className="cal-quick-actions hidden";
  actions.innerHTML='<button class="cal-quick-action primary" type="button">+ Новий запис</button><button class="cal-quick-action" type="button">⚖ Вимірювання</button>';
  document.querySelector(".mobile-wrap").appendChild(actions);
  actions.querySelector(".primary").onclick=function(){actions.classList.add("hidden");openAddModal(isoDate(periodStart),"10:00");};
  actions.querySelectorAll(".cal-quick-action")[1].onclick=function(){window.location.href="/body";};
}
function toggleMobileQuickActions(){
  const actions=document.getElementById("calQuickActions");
  if(actions)actions.classList.toggle("hidden");
}
function autoPositionVisibleMobileDay(){
  if(!isMobileViewport())return;
  const cal=document.getElementById("scrollCal");
  if(!cal)return;
  const calRect=cal.getBoundingClientRect();
  let closest=null,closestDistance=Infinity;
  cal.querySelectorAll(".cal-day-col[data-date]").forEach(function(col){
    const distance=Math.abs(col.getBoundingClientRect().left-calRect.left);
    if(distance<closestDistance){closest=col;closestDistance=distance;}
  });
  if(closest)scrollMobileToRelevantTime(closest.dataset.date,false,false);
}
function scrollMobileToRelevantTime(targetIso,force,alignHorizontal){
  if(!isMobileViewport())return;
  if(!force&&mobileDaysAutoPositioned.has(targetIso))return;
  const cal=document.getElementById("scrollCal");
  if(!cal||!targetIso)return;
  const col=cal.querySelector(`.cal-day-col[data-date="${targetIso}"]`);
  if(!col)return;
  if(alignHorizontal!==false){
    const calRect=cal.getBoundingClientRect();
    const colRect=col.getBoundingClientRect();
    cal.scrollTo({left:cal.scrollLeft+colRect.left-calRect.left,behavior:"instant"});
  }
  const calSlots=col.querySelector(".cal-slots");
  if(!calSlots)return;
  const dayAppointments=appointments.filter(a=>a.appt_date===targetIso);
  const dayBreaks=breaks.filter(b=>b.break_date===targetIso);
  const todayIso=isoDate(new Date());
  const now=new Date();
  const nowMin=now.getHours()*60+now.getMinutes();
  let targetMin=targetIso===todayIso?Math.max(9*60,nowMin-60):9*60;
  const starts=[];
  dayAppointments.forEach(a=>starts.push(toMin(a.start_time)));
  dayBreaks.forEach(b=>starts.push(toMin(b.start_time)));
  if(starts.length){
    const relevant=targetIso===todayIso?starts.filter(value=>value>=nowMin):starts;
    const selectedStart=Math.min(...(relevant.length?relevant:starts));
    targetMin=Math.max(9*60,selectedStart-60);
  }
  const slotHeight=52;
  const startMin=9*60;
  const slotIndex=Math.max(0,Math.floor((targetMin-startMin)/30));
  calSlots.scrollTop=slotIndex*slotHeight;
  mobileDaysAutoPositioned.add(targetIso);
}
function changeWeek(d){shouldSmartScrollDesktop=true;weekStart=addDays(weekStart,d*7);periodStart=new Date(weekStart);mobileDay=new Date(periodStart);pendingMobileScrollIso=isoDate(periodStart);loadWeek();}
function goToday(){
  shouldSmartScrollDesktop=true;
  periodStart=viewDays===7?getMonday(new Date()):new Date();
  weekStart=new Date(periodStart);
  mobileDay=new Date();
  pendingMobileScrollIso=isoDate(mobileDay);
  loadWeek();
}
function openDatePicker(){
  ensureDateCalendarPicker();
  const selected=new Date(periodStart);
  dateCalendarMonth=new Date(selected.getFullYear(),selected.getMonth(),1);
  document.getElementById("dateCalendarOverlay").classList.remove("hidden");
  renderDateCalendarPicker();
}
function disableNativeCalendarInput(){const input=document.getElementById("datePicker");if(input){input.style.display="none";input.tabIndex=-1;input.disabled=true;}}
let dateCalendarMonth=new Date();
function ensureDateCalendarPicker(){
  if(document.getElementById("dateCalendarOverlay"))return;
  const overlay=document.createElement("div");
  overlay.id="dateCalendarOverlay";
  overlay.className="hidden";
  overlay.innerHTML='<section class="date-calendar-card" role="dialog" aria-modal="true" aria-labelledby="dateCalendarTitle"><header class="date-calendar-header"><button type="button" class="date-calendar-nav" data-month="-1" aria-label="Попередній місяць">‹</button><h2 id="dateCalendarTitle"></h2><button type="button" class="date-calendar-nav" data-month="1" aria-label="Наступний місяць">›</button></header><div class="date-calendar-weekdays"><span>Пн</span><span>Вт</span><span>Ср</span><span>Чт</span><span>Пт</span><span>Сб</span><span>Нд</span></div><div class="date-calendar-days"></div><footer class="date-calendar-footer"><button type="button" class="date-calendar-today">Сьогодні</button><button type="button" class="date-calendar-close">Закрити</button></footer></section>';
  const style=document.createElement("style");
  style.textContent='#dateCalendarOverlay{position:fixed;inset:0;z-index:10000;display:flex;align-items:center;justify-content:center;padding:18px;background:rgba(0,0,0,.68)}#dateCalendarOverlay.hidden{display:none}.date-calendar-card{width:min(100%,390px);padding:18px;border:1px solid var(--border);border-radius:18px;background:var(--surface);color:var(--text);box-shadow:0 18px 55px rgba(0,0,0,.45)}.date-calendar-header{display:grid;grid-template-columns:44px 1fr 44px;align-items:center;gap:8px;margin-bottom:16px}.date-calendar-header h2{margin:0;text-align:center;text-transform:capitalize;font-size:21px}.date-calendar-nav,.date-calendar-footer button{min-height:42px;border:1px solid var(--border);border-radius:10px;background:var(--surface2);color:var(--text);font-size:22px;cursor:pointer}.date-calendar-weekdays,.date-calendar-days{display:grid;grid-template-columns:repeat(7,minmax(0,1fr));gap:4px;text-align:center}.date-calendar-weekdays{margin-bottom:6px;color:var(--muted);font-size:13px;font-weight:700}.date-calendar-weekdays span{padding:7px 0}.date-calendar-day{aspect-ratio:1;border:0;border-radius:50%;background:transparent;color:var(--text);font-size:16px;cursor:pointer}.date-calendar-day.outside{color:var(--muted);opacity:.55}.date-calendar-day.today{outline:1px solid var(--accent)}.date-calendar-day.selected{background:var(--accent);color:#111;font-weight:800}.date-calendar-footer{display:grid;grid-template-columns:1fr 1fr;gap:10px;margin-top:16px}.date-calendar-footer button{font-size:15px;font-weight:700}.date-calendar-footer .date-calendar-today{border-color:var(--accent);color:var(--accent)}';
  document.head.appendChild(style);
  document.body.appendChild(overlay);
  overlay.querySelectorAll("[data-month]").forEach(function(button){button.onclick=function(){dateCalendarMonth.setMonth(dateCalendarMonth.getMonth()+Number(button.dataset.month));renderDateCalendarPicker();};});
  overlay.querySelector(".date-calendar-today").onclick=function(){closeDateCalendarPicker();goToDate(isoDate(new Date()));};
  overlay.querySelector(".date-calendar-close").onclick=closeDateCalendarPicker;
  overlay.addEventListener("click",function(event){if(event.target===overlay)closeDateCalendarPicker();});
  overlay.querySelector(".date-calendar-days").onclick=function(event){const button=event.target.closest("[data-date]");if(!button)return;const date=button.dataset.date;closeDateCalendarPicker();goToDate(date);};
  document.addEventListener("keydown",function(event){if(event.key==="Escape")closeDateCalendarPicker();});
}
function renderDateCalendarPicker(){
  const overlay=document.getElementById("dateCalendarOverlay");
  if(!overlay)return;
  const year=dateCalendarMonth.getFullYear(),month=dateCalendarMonth.getMonth();
  overlay.querySelector("#dateCalendarTitle").textContent=new Intl.DateTimeFormat("uk-UA",{month:"long",year:"numeric"}).format(dateCalendarMonth);
  const first=new Date(year,month,1);
  const offset=(first.getDay()+6)%7;
  const start=new Date(year,month,1-offset);
  const selected=isoDate(periodStart),today=isoDate(new Date());
  overlay.querySelector(".date-calendar-days").innerHTML=Array.from({length:42},function(_,index){
    const date=new Date(start);date.setDate(start.getDate()+index);
    const iso=isoDate(date);
    const classes=["date-calendar-day"];
    if(date.getMonth()!==month)classes.push("outside");
    if(iso===today)classes.push("today");
    if(iso===selected)classes.push("selected");
    return '<button type="button" class="'+classes.join(" ")+'" data-date="'+iso+'" aria-label="'+iso+'">'+date.getDate()+'</button>';
  }).join("");
}
function closeDateCalendarPicker(){const overlay=document.getElementById("dateCalendarOverlay");if(overlay)overlay.classList.add("hidden");}
function goToDate(iso){
  if(!iso)return;
  shouldSmartScrollDesktop=true;
  periodStart=new Date(iso+"T12:00:00");
  weekStart=new Date(periodStart);
  mobileDay=new Date(periodStart);
  pendingMobileScrollIso=iso;
  loadWeek();
}
function setMobileDay(iso){mobileDay=new Date(iso+"T12:00:00");}
function rowOf(id){const el=document.getElementById(id);return el?el.closest(".form-row"):null;}
function toggleEventType(){updateEventTypeUi();}
function ensureEventTypeUi(){
  const existingType=document.getElementById("fEventType");
  if(existingType){
    existingType.onchange=toggleEventType;
    const existingRow=existingType.closest(".form-row");
    if(existingRow){
      existingRow.id="eventTypeRow";
      existingRow.classList.remove("hidden");
      existingRow.style.display="";
    }
    ensureClientCreatorUi(rowOf("fClient"));
    ensureServicePickerUi(rowOf("fService"));
    return;
  }
  const clientRow=rowOf("fClient");
  if(clientRow){
    ensureClientCreatorUi(clientRow);
    const typeRow=document.createElement("div");
    typeRow.className="form-row";
    typeRow.id="eventTypeRow";
    typeRow.innerHTML='<label>Тип події</label><select id="fEventType" onchange="toggleEventType()"><option value="appointment">Запис клієнта</option><option value="break">Зайнятий час</option></select>';
    clientRow.parentNode.insertBefore(typeRow,clientRow);
    document.getElementById("fEventType").addEventListener("change",toggleEventType);
  }
  const serviceRow=rowOf("fService");
  if(serviceRow){
    ensureServicePickerUi(serviceRow);
    const reasonRow=document.createElement("div");
    reasonRow.className="form-row hidden";
    reasonRow.id="breakReasonRow";
    reasonRow.innerHTML='<label>Назва / причина</label><input id="fBreakLabel" type="text" placeholder="Зайнято">';
    serviceRow.parentNode.insertBefore(reasonRow,serviceRow.nextSibling);
  }
}
function updateEventTypeUi(){
  const type=(document.getElementById("fEventType")||{value:"appointment"}).value;
  const isBreak=type==="break";
  ["fClient","fPhone","fService","fStatus"].forEach(id=>{const row=rowOf(id);if(row)row.classList.toggle("hidden",isBreak);});
  const reason=document.getElementById("breakReasonRow");if(reason)reason.classList.toggle("hidden",!isBreak);
  hideClientSuggestions();
}
function breakEndTime(start,duration){
  const mins=toMin(start)+parseInt(duration||60);
  return String(Math.floor(mins/60)).padStart(2,"0")+":"+String(mins%60).padStart(2,"0");
}
function ensureAppointmentModalActions(){
  const overlay=document.getElementById("modalOverlay");
  const modal=overlay&&overlay.querySelector(".modal");
  if(!modal)return;
  let footer=modal.querySelector(".modal-footer");
  if(!footer){
    footer=document.createElement("div");
    footer.className="modal-footer appointment-actions";
    modal.appendChild(footer);
  }else{
    footer.classList.add("appointment-actions");
  }
  let save=footer.querySelector('[data-role="save-appointment"], [onclick*="saveAppt"]');
  if(!save){
    save=document.createElement("button");
    save.type="button";
    save.className="btn btn-primary";
    save.dataset.role="save-appointment";
    save.textContent="Зберегти";
    save.onclick=saveAppt;
    footer.appendChild(save);
  }else{
    save.dataset.role="save-appointment";
    save.textContent="Зберегти";
    save.type="button";
    save.removeAttribute("onclick");
    save.onclick=saveAppt;
  }
  let cancel=footer.querySelector('[data-role="cancel-appointment"], [onclick*="closeModal"]');
  if(!cancel){
    cancel=document.createElement("button");
    cancel.type="button";
    cancel.className="btn";
    cancel.dataset.role="cancel-appointment";
    cancel.textContent="Скасувати";
    cancel.onclick=closeModal;
    footer.insertBefore(cancel,save);
  }else{
    cancel.dataset.role="cancel-appointment";
    cancel.textContent="Скасувати";
  }
}
function openAddModal(date,time){
  editingId=null;
  editingBreakId=null;
  selectedClientId=null;hideClientSuggestions();
  selectedServiceIds=[];
  ensureEventTypeUi();
  ensureAppointmentModalActions();
  document.getElementById("modalTitle").textContent="Новий запис";
  document.getElementById("deleteBtn").classList.add("hidden");
  var et=document.getElementById("fEventType");if(et)et.value="appointment";
  var bl=document.getElementById("fBreakLabel");if(bl)bl.value="";
  document.getElementById("fClient").value="";
  var ph=document.getElementById("fPhone");if(ph)ph.value="";
  document.getElementById("fService").value="";
  renderServicePicker();
  document.getElementById("fDate").value=date||isoDate(mobileDay||new Date());
  document.getElementById("fTime").value=(time||"10:00").slice(0,5);
  document.getElementById("fDuration").value="60";
  document.getElementById("fNotes").value="";
  var fs=document.getElementById("fStatus");if(fs)fs.value="scheduled";
  updateEventTypeUi();
  buildTimeGrid();updateTimeBtns();
  setDur(60);
  document.getElementById("modalOverlay").classList.remove("hidden");
  // Auto-focus makes mobile browsers scroll a fixed dialog beneath the status
  // bar and opens the client picker immediately. Let the user tap the field.
  if(!isMobileViewport()){
    setTimeout(()=>document.getElementById("fClient").focus(),100);
  }
}
function openAddOnSlot(date,time){openAddModal(date,time);}
function closeModal(){document.getElementById("modalOverlay").classList.add("hidden");}
async function openDetail(id){
editingBreakId=null;
const a=appointments.find(x=>x.id==id);if(!a)return;
const editBtn=document.getElementById("detailEditBtn");if(editBtn){editBtn.textContent="Редагувати";editBtn.classList.remove("btn-danger");editBtn.classList.add("btn-primary");}
document.getElementById("detailName").textContent=a.client_name;
document.getElementById("detailBody").innerHTML=
'<div class="detail-row"><span class="dl">\u0421\u0442\u0430\u0442\u0443\u0441</span><span class="dv">'+statusBadgeHtml(a.status)+'</span></div>'
+'<div class="detail-row"><span class="dl">\u041f\u043e\u0441\u043b\u0443\u0433\u0430</span><span class="dv">'+a.service+'</span></div>'
+'<div class="detail-row"><span class="dl">\u0414\u0430\u0442\u0430</span><span class="dv">'+fmtDate(a.appt_date)+'</span></div>'
+'<div class="detail-row"><span class="dl">\u0427\u0430\u0441</span><span class="dv">'+a.start_time+', '+a.duration_min+' \u0445\u0432</span></div>'
+(a.notes?'<div class="detail-row"><span class="dl">\u041d\u043e\u0442\u0430\u0442\u043a\u0438</span><span class="dv">'+a.notes+'</span></div>':'');
if(a.has_server_conflict){
  const warning=document.createElement("div");warning.className="detail-row";warning.style.color="#f0a3a3";warning.textContent="Конфлікт синхронізації: "+(a.sync_error||"запис змінено на іншому пристрої");document.getElementById("detailBody").appendChild(warning);
  document.getElementById("detailEditBtn").textContent="Вирішити конфлікт";
}
document.getElementById("detailEditBtn").onclick=function(){
if(a.has_server_conflict){resolveNativeConflict("appointments",a);return;}
editingId=a.id;
editingBreakId=null;
ensureEventTypeUi();
ensureAppointmentModalActions();
document.getElementById("modalTitle").textContent="\u0420\u0435\u0434\u0430\u0433\u0443\u0432\u0430\u0442\u0438";
document.getElementById("deleteBtn").classList.remove("hidden");
var et=document.getElementById("fEventType");if(et)et.value="appointment";
document.getElementById("fClient").value=a.client_name;
document.getElementById("fService").value=a.service;
selectedServiceIds=(a.service_ids||[]).map(Number);
if(!selectedServiceIds.length){const legacy=services.find(function(s){return s.name===a.service;});if(legacy)selectedServiceIds=[Number(legacy.id)];}
renderServicePicker();
document.getElementById("fDate").value=a.appt_date;
document.getElementById("fTime").value=a.start_time;
buildTimeGrid();updateTimeBtns();
document.getElementById("fDuration").value=a.duration_min;
document.getElementById("fNotes").value=a.notes||"";
var fs=document.getElementById("fStatus");if(fs)fs.value=statusValue(a.status);
updateEventTypeUi();
closeDetail();
document.getElementById("modalOverlay").classList.remove("hidden");
};
// CRM \u0415\u0442\u0430\u043f 2: \u0431\u043b\u043e\u043a \u043a\u043b\u0456\u0454\u043d\u0442\u0430
var clientBlock=document.getElementById("detailClientBlock");
if(!clientBlock){document.getElementById("detailOverlay").classList.remove("hidden");return;}
if(a.client_id){
fetch("/api/client/"+a.client_id)
.then(function(r){return r.json();})
.then(function(clientData){
return fetch("/api/client/"+a.client_id+"/history")
.then(function(r){return r.json();})
.then(function(historyData){
var dob=clientData.birthday?"<div class=\"detail-row\"><span class=\"dl\">\u0414\u0430\u0442\u0430 \u043d\u0430\u0440\u043e\u0434\u0436\u0435\u043d\u043d\u044f</span><span class=\"dv\">"+clientData.birthday+"</span></div>":"";
var notes2=clientData.notes?"<div class=\"detail-row\"><span class=\"dl\">\u041d\u043e\u0442\u0430\u0442\u043a\u0438</span><span class=\"dv\">"+clientData.notes+"</span></div>":"";
var fullName=(clientData.first_name||"")+" "+(clientData.last_name||"");fullName=fullName.trim()||a.client_name;
var phone=formatPhoneDisplay(clientData.phone||"")||"\u2014";
var visits="<div class=\"crm-no-visits\">\u041f\u043e\u043f\u0435\u0440\u0435\u0434\u043d\u0456\u0445 \u0432\u0456\u0437\u0438\u0442\u0456\u0432 \u043d\u0435\u043c\u0430\u0454</div>";
if(Array.isArray(historyData)&&historyData.length>0){
visits=historyData.slice(0,5).map(function(v){return "<div class=\"crm-visit\">"+v.appt_date+" \u2014 "+v.service+" \u2014 "+v.duration_min+" \u0445\u0432</div>";}).join("");
}
clientBlock.innerHTML=
"<div class=\"crm-section-title\">\u041a\u043b\u0456\u0454\u043d\u0442</div>"
+"<div class=\"detail-row\"><span class=\"dl\">\u0406\u043c'\u044f</span><span class=\"dv\">"+fullName+"</span></div>"
+"<div class=\"detail-row\"><span class=\"dl\">\u0422\u0435\u043b\u0435\u0444\u043e\u043d</span><span class=\"dv\">"+phone+"</span></div>"
+dob+notes2
+"<div class=\"crm-section-title crm-history-title\">\u0406\u0441\u0442\u043e\u0440\u0456\u044f \u0432\u0456\u0437\u0438\u0442\u0456\u0432</div>"
+"<div class=\"crm-history-list\">"+visits+"</div>";
clientBlock.style.display="";
document.getElementById("detailOverlay").classList.remove("hidden");
});
})
.catch(function(){
clientBlock.innerHTML="<div class=\"crm-section-title\">\u041a\u043b\u0456\u0454\u043d\u0442</div><div class=\"crm-no-visits\">\u041d\u0435 \u0432\u0434\u0430\u043b\u043e\u0441\u044f \u0437\u0430\u0432\u0430\u043d\u0442\u0430\u0436\u0438\u0442\u0438 \u0434\u0430\u043d\u0456 \u043a\u043b\u0456\u0454\u043d\u0442\u0430</div>";
clientBlock.style.display="";
document.getElementById("detailOverlay").classList.remove("hidden");
});
}else{
clientBlock.innerHTML="<div class=\"crm-no-client\">\u041a\u043b\u0456\u0454\u043d\u0442 \u0449\u0435 \u043d\u0435 \u043f\u0440\u0438\u0432'\u044f\u0437\u0430\u043d\u0438\u0439 \u0434\u043e \u0431\u0430\u0437\u0438.</div>";
clientBlock.style.display="";
document.getElementById("detailOverlay").classList.remove("hidden");
}
}

function openBreakDetail(id){
const b=breaks.find(x=>x.id==id);if(!b)return;
editingBreakId=b.id;
editingId=null;
const duration=toMin(b.end_time)-toMin(b.start_time);
document.getElementById("detailName").textContent=b.label||"Зайнято";
document.getElementById("detailBody").innerHTML=
'<div class="detail-row"><span class="dl">Тип</span><span class="dv">Зайнятий час</span></div>'
+'<div class="detail-row"><span class="dl">Дата</span><span class="dv">'+fmtDate(b.break_date)+'</span></div>'
+'<div class="detail-row"><span class="dl">Час</span><span class="dv">'+b.start_time+', '+duration+' хв</span></div>';
const clientBlock=document.getElementById("detailClientBlock");if(clientBlock){clientBlock.innerHTML="";clientBlock.style.display="none";}
const editBtn=document.getElementById("detailEditBtn");
if(editBtn){
  editBtn.textContent=b.has_server_conflict?"Вирішити конфлікт":"Видалити";
  editBtn.classList.remove("btn-primary");
  editBtn.classList.add("btn-danger");
  editBtn.onclick=function(){if(b.has_server_conflict)resolveNativeConflict("breaks",b);else deleteBreak(b.id);};
}
if(b.has_server_conflict){const warning=document.createElement("div");warning.className="detail-row";warning.style.color="#f0a3a3";warning.textContent="Конфлікт синхронізації: "+(b.sync_error||"блокування змінено на іншому пристрої");document.getElementById("detailBody").appendChild(warning);}
document.getElementById("detailOverlay").classList.remove("hidden");
}

function closeDetail(){document.getElementById("detailOverlay").classList.add("hidden");}
async function resolveNativeConflict(entityType,item){
  const keepLocal=confirm("Запис змінено на іншому пристрої. Натисніть OK, щоб залишити версію з телефона, або Скасувати — щоб взяти версію з хмари.");
  try{
    await nativeCall("resolveConflict",{entity_type:entityType,local_id:item.local_id||item.uuid,choice:keepLocal?"local":"server"});
    closeDetail();
    showToast(keepLocal?"Залишили версію з телефона":"Оновили запис із хмари");
    await loadWeek(true);
  }catch(error){showToast(error&&error.message?error.message:"Не вдалося вирішити конфлікт");}
}
document.getElementById("modalOverlay").addEventListener("click",e=>{if(e.target===e.currentTarget)closeModal();});
document.getElementById("detailOverlay").addEventListener("click",e=>{if(e.target===e.currentTarget)closeDetail();});
async function saveAppt(){
  if(saveInFlight)return;
  const eventType=(document.getElementById("fEventType")||{value:"appointment"}).value;
  const saveButton=document.querySelector('[data-role="save-appointment"]');
  saveInFlight=true;
  if(saveButton){saveButton.disabled=true;saveButton.setAttribute("aria-busy","true");}
  try{
  if(eventType==="break"){
    const start=document.getElementById("fTime").value.slice(0,5);
    const body={master_id:masterId,break_date:document.getElementById("fDate").value,start_time:start,end_time:breakEndTime(start,document.getElementById("fDuration").value),label:(document.getElementById("fBreakLabel")||{value:""}).value.trim()||"Зайнято"};
    const url=editingBreakId?`/api/breaks/${editingBreakId}`:"/api/breaks";
    const wasEdit=editingBreakId!=null;
    if(window.SalonNative){
      const existing=editingBreakId?breaks.find(x=>String(x.id)===String(editingBreakId)):null;
      const savedBreak=await nativeCall("saveBreak",{body,existing});
      if(savedBreak&&savedBreak.id!=null){
        const index=breaks.findIndex(x=>String(x.id)===String(savedBreak.id));
        if(index>=0)breaks[index]={...breaks[index],...savedBreak};else breaks.push(savedBreak);
      }
    }else queueScheduleMutation("break",wasEdit?"PUT":"POST",url,body,editingBreakId);
    closeModal();showSaveConfirmation(wasEdit);
    mobileDay=new Date(body.break_date+"T12:00:00");
    if(isMobileViewport()){
      periodStart=new Date(body.break_date+"T12:00:00");
      weekStart=new Date(periodStart);
      pendingMobileScrollIso=body.break_date;
    }
    renderAll();
    shouldSmartScrollDesktop=false;
    if(!window.SalonNative)setTimeout(syncPendingScheduleMutations,80);
    return;
  }
  const body={master_id:masterId,client_name:document.getElementById("fClient").value.trim(),phone:(document.getElementById("fPhone")||{value:""}).value.trim(),service:selectedServiceIds.map(function(id){var service=services.find(function(item){return Number(item.id)===Number(id);});return service?service.name:"";}).filter(Boolean).join(" + ")||document.getElementById("fService").value.trim(),appt_date:document.getElementById("fDate").value,start_time:document.getElementById("fTime").value.slice(0,5),duration_min:parseInt(document.getElementById("fDuration").value),notes:document.getElementById("fNotes").value.trim(),client_id:selectedClientId||null,status:(document.getElementById("fStatus")||{value:"scheduled"}).value||"scheduled"};
  body.service_ids=selectedServiceIds.slice();
  if(!body.client_name||!body.service){alert("Вкажіть ім\u0027я клієнта та хоча б одну процедуру");return;}
  if(window.SalonNative){
    const existing=editingId?appointments.find(x=>String(x.id)===String(editingId)):null;
    const savedAppointment=await nativeCall("saveAppointment",{body,existing});
    if(savedAppointment&&savedAppointment.id!=null){
      const index=appointments.findIndex(x=>String(x.id)===String(savedAppointment.id));
      if(index>=0)appointments[index]={...appointments[index],...savedAppointment};else appointments.push(savedAppointment);
    }
  }else{
    const url=editingId?`/api/appointments/${editingId}`:"/api/appointments";
    queueScheduleMutation("appointment",editingId?"PUT":"POST",url,body,editingId);
  }
  closeModal();showSaveConfirmation(editingId!=null);
  mobileDay=new Date(body.appt_date+"T12:00:00");
  if(isMobileViewport()){
    periodStart=new Date(body.appt_date+"T12:00:00");
    weekStart=new Date(periodStart);
    pendingMobileScrollIso=body.appt_date;
  }
  renderAll();
  shouldSmartScrollDesktop=false;
  if(!window.SalonNative)setTimeout(syncPendingScheduleMutations,80);
  }catch(error){
    const message=error&&error.message?error.message:"Не вдалося зберегти запис";
    if(window.SalonNative)showToast(message);
    else alert(message);
  }finally{
    saveInFlight=false;
    if(saveButton){saveButton.disabled=false;saveButton.removeAttribute("aria-busy");}
  }
}
async function deleteAppt(){
  if(!editingId||!confirm("Видалити запис?"))return;
  if(window.SalonNative){
    const existing=appointments.find(x=>String(x.id)===String(editingId));
    if(!existing)return;
    await nativeCall("deleteAppointment",{existing});
  }else await fetch(`/api/appointments/${editingId}`,{method:"DELETE"});
  shouldSmartScrollDesktop=false;
  closeModal();showToast("Видалено");await loadWeek();
}
async function deleteBreak(id){
  const breakId=id||editingBreakId;
  if(!breakId||!confirm("Видалити блокування?"))return;
  if(window.SalonNative){
    const existing=breaks.find(x=>String(x.id)===String(breakId));
    if(!existing)return;
    await nativeCall("deleteBreak",{existing});
  }else{
    const res=await fetch(`/api/breaks/${breakId}`,{method:"DELETE"});
    if(!res.ok){const e=await res.json();alert(e.detail||"Помилка");return;}
  }
  editingBreakId=null;
  shouldSmartScrollDesktop=false;
  closeDetail();closeModal();showToast("Видалено");await loadWeek();
}
function showToast(msg){const t=document.getElementById("toast");t.textContent=msg;t.classList.add("show");setTimeout(()=>t.classList.remove("show"),2500);}
// Force mobile layout check
function applyLayout(){
  const isMobile=isMobileViewport();
  document.querySelector(".content").style.display=isMobile?"none":"";
  document.querySelector(".mobile-wrap").style.display=isMobile?"flex":"none";
}
applyLayout();
window.addEventListener("resize",applyLayout);



// Time quick-pick buttons
function buildTimeGrid(){
  var grid=document.getElementById("timeGrid");
  if(!grid)return;
  var times=[];
  for(var minutes=9*60;minutes<=18*60;minutes+=15){
    times.push(String(Math.floor(minutes/60)).padStart(2,"0")+":"+String(minutes%60).padStart(2,"0"));
  }
  grid.innerHTML=times.map(function(t){return '<button type="button" class="time-btn" onclick="selectTime(\'' + t + '\')">'+t+'</button>';}).join("");
}
function selectTime(t){
  document.getElementById("fTime").value=t;
  updateTimeBtns();
}
function updateTimeBtns(){
  var cur=document.getElementById("fTime").value;
  document.querySelectorAll(".time-btn").forEach(function(b){
    b.classList.toggle("active",b.textContent===cur);
  });
}
// Init overlay handlers and load grid
function safeOn(id,evt,fn){var el=document.getElementById(id);if(el)el.addEventListener(evt,fn);}
function safeClick(id,fn){var el=document.getElementById(id);if(el)el.onclick=fn;}
safeOn("modalOverlay","click",function(e){if(e.target===this)closeModal();});
safeOn("detailOverlay","click",function(e){if(e.target===this)closeDetail();});
safeClick("detailEditBtn",function(){
  var a=window._curAppt;if(!a)return;
  editingId=a.id;
  document.getElementById("modalTitle").textContent="Редагувати";
  document.getElementById("deleteBtn").classList.remove("hidden");
  document.getElementById("fClient").value=a.client_name;
  document.getElementById("fService").value=a.service;
  selectedServiceIds=(a.service_ids||[]).map(Number);
  if(!selectedServiceIds.length){const legacy=services.find(function(s){return s.name===a.service;});if(legacy)selectedServiceIds=[Number(legacy.id)];}
  renderServicePicker();
  document.getElementById("fDate").value=a.appt_date;
  document.getElementById("fTime").value=a.start_time;
  buildTimeGrid();updateTimeBtns();
  document.getElementById("fDuration").value=a.duration_min;
  document.getElementById("fNotes").value=a.notes||"";
  var fs=document.getElementById("fStatus");if(fs)fs.value=statusValue(a.status);
  closeDetail();
  document.getElementById("modalOverlay").classList.remove("hidden");
});
function ensureClientsDirectoryUi(){
  if(!document.getElementById("clientsOverlay")){
    const overlay=document.createElement("div");
    overlay.id="clientsOverlay";
    overlay.className="overlay hidden";
    overlay.innerHTML=
      '<div class="modal clients-modal">'
      +'<h2>Клієнти</h2>'
      +'<input id="clientsSearch" class="clients-search" type="search" placeholder="Пошук за ім&#39;ям, прізвищем або телефоном">'
      +'<div class="clients-table-wrap"><table class="clients-table">'
      +'<thead><tr><th>Прізвище</th><th>Ім&#39;я</th><th>Телефон</th><th>Візитів</th><th>Останній візит</th></tr></thead>'
      +'<tbody id="clientsTableBody"><tr><td colspan="5" class="clients-empty">Немає даних</td></tr></tbody>'
      +'</table></div>'
      +'<div class="modal-footer"><button class="btn" onclick="closeClientsModal()">Закрити</button></div>'
      +'</div>';
    document.body.appendChild(overlay);
    overlay.addEventListener("click",function(e){if(e.target===this)closeClientsModal();});
    const search=overlay.querySelector("#clientsSearch");
    if(search)search.addEventListener("input",renderClientsTable);
  }
  if(!document.getElementById("clientCardOverlay")){
    const cardOverlay=document.createElement("div");
    cardOverlay.id="clientCardOverlay";
    cardOverlay.className="overlay hidden";
    cardOverlay.innerHTML=
      '<div class="modal client-card-modal">'
      +'<h2 id="clientCardTitle">Картка клієнта</h2>'
      +'<div id="clientCardBody"></div>'
      +'<div class="crm-section-title crm-history-title">Останні 10 візитів</div>'
      +'<div id="clientCardHistory" class="client-card-history"></div>'
      +'<div class="modal-footer">'
      +'<button class="btn" onclick="closeClientCardModal()">Закрити</button>'
      +'<button class="btn btn-primary" id="clientCardEditBtn" onclick="editClientCard()">Редагувати</button>'
      +'<button class="btn btn-primary hidden" id="clientCardSaveBtn" onclick="saveClientCard()">Зберегти</button>'
      +'</div>'
      +'</div>';
    document.body.appendChild(cardOverlay);
    cardOverlay.addEventListener("click",function(e){if(e.target===this)closeClientCardModal();});
  }
  if(!document.getElementById("newClientOverlay")){
    const createOverlay=document.createElement("div");
    createOverlay.id="newClientOverlay";
    createOverlay.className="overlay hidden new-client-overlay";
    createOverlay.innerHTML=
      '<div class="modal new-client-modal">'
      +'<h2>Новий клієнт</h2>'
      +'<div class="new-client-hint">Телефон і дата народження бажані для повної картки, але клієнта можна зберегти й без них.</div>'
      +'<button class="contact-picker-btn" id="contactPickerBtn" type="button" onclick="pickPhoneContact()">📇 Обрати з контактів телефону</button>'
      +'<div class="client-card-grid">'
      +clientCardInput("new_first_name","Ім\'я","")
      +clientCardInput("new_last_name","Прізвище","")
      +clientCardInput("new_phone","Телефон","")
      +clientCardInput("new_birthday","Дата народження","")
      +'<label class="client-card-field client-card-notes"><span>Нотатки</span><textarea id="cc_new_notes" rows="3"></textarea></label>'
      +'</div>'
      +'<div class="modal-footer">'
      +'<button class="btn" type="button" onclick="closeNewClientModal()">Скасувати</button>'
      +'<button class="btn btn-primary" id="newClientSaveBtn" type="button" onclick="saveNewClient()">Додати клієнта</button>'
      +'</div>'
      +'</div>';
    document.body.appendChild(createOverlay);
    createOverlay.addEventListener("click",function(e){if(e.target===this)closeNewClientModal();});
    prepareContactPicker();
  }
}

function contactPickerSupported(){
  return window.isSecureContext&&"contacts" in navigator&&typeof navigator.contacts.select==="function";
}
async function prepareContactPicker(){
  const buttons=Array.from(document.querySelectorAll("#contactPickerBtn,#appointmentContactBtn"));
  if(!buttons.length)return;
  contactPickerProperties=["name","tel"];
  if(!contactPickerSupported()){
    buttons.forEach(function(button){button.title="Для вибору контактів відкрийте Body Balance у Google Chrome на Android";});
    return;
  }
  try{
    const supported=typeof navigator.contacts.getProperties==="function"
      ?await navigator.contacts.getProperties()
      :["name","tel"];
    contactPickerProperties=["name","tel"].filter(function(property){return supported.includes(property);});
    const title=contactPickerProperties.includes("tel")?"Вибрати ім'я та номер із телефонної книги":"Браузер не дозволяє передати номер контакту";
    buttons.forEach(function(button){button.title=title;});
  }catch(error){
    // Some Android browsers expose select() but fail getProperties().
    // Keep the common name/tel request available and let the native picker decide.
    contactPickerProperties=["name","tel"];
  }
}
function firstContactValue(value){
  return Array.isArray(value)?String(value[0]||"").trim():String(value||"").trim();
}
async function requestPhoneContact(){
  if(window.SalonNative){
    try{return await nativeCall("pickContact",{});}
    catch(error){alert(error&&error.message?error.message:"Не вдалося відкрити контакти телефону");return null;}
  }
  if(!contactPickerSupported()){
    alert("Телефонна книга недоступна в цьому браузері. Відкрийте сайт salon-board.onrender.com у Google Chrome на Android.");
    return null;
  }
  if(!contactPickerProperties.includes("tel")){
    alert("Цей браузер не дозволяє передати номер із телефонної книги.");
    return null;
  }
  try{
    const contacts=await navigator.contacts.select(contactPickerProperties,{multiple:false});
    return contacts&&contacts[0]||null;
  }catch(error){
    if(error&&error.name!=="AbortError")alert("Не вдалося відкрити контакти телефону");
    return null;
  }
}
function contactValues(contact){
  const fullName=firstContactValue(contact&&contact.name);
  const nameParts=fullName.split(/\s+/).filter(Boolean);
  return {
    fullName,
    firstName:nameParts.shift()||"",
    lastName:nameParts.join(" "),
    phone:firstContactValue(contact&&contact.tel)
  };
}
async function pickPhoneContact(){
  const contact=await requestPhoneContact();
  if(!contact)return;
  const values=contactValues(contact);
  const firstName=document.getElementById("cc_new_first_name");
  const lastName=document.getElementById("cc_new_last_name");
  const phone=document.getElementById("cc_new_phone");
  if(firstName&&values.fullName)firstName.value=values.firstName;
  if(lastName&&values.fullName)lastName.value=values.lastName;
  if(phone){phone.value=values.phone;fmtPhone(phone);}
  showToast("Контакт підставлено. Перевірте дані перед збереженням");
}
async function pickAppointmentContact(){
  const contact=await requestPhoneContact();
  if(!contact)return;
  const values=contactValues(contact);
  const clientInput=document.getElementById("fClient");
  const phoneInput=document.getElementById("fPhone");
  if(clientInput&&values.fullName)clientInput.value=values.fullName;
  if(phoneInput){phoneInput.value=values.phone;fmtPhone(phoneInput);}
  hideClientSuggestions();
  if(!values.phone){
    selectedClientId=null;
    alert("Контакт не передав номер телефону. Оберіть номер у телефонній книзі або введіть його вручну.");
    return;
  }
  const existing=values.phone?await findClientByExactPhone(values.phone):null;
  if(existing){
    const existingName=((existing.first_name||"")+" "+(existing.last_name||"")).trim();
    selectClient(Number(existing.id),existingName,existing.phone||values.phone);
    showToast("Клієнта знайдено в базі та додано до запису");
    return;
  }
  if(!values.firstName){
    selectedClientId=null;
    alert("У контакті немає імені. Вкажіть ім'я, щоб додати клієнта до бази.");
    return;
  }
  if(window.SalonNative){
    selectedClientId=null;
    showToast("Контакт додано до запису. Клієнта збережемо разом із ним");
    return;
  }
  const button=document.getElementById("appointmentContactBtn");
  if(button)button.disabled=true;
  try{
    const payload={first_name:values.firstName,last_name:values.lastName,phone:values.phone,birthday:"",notes:""};
    const response=await fetch("/api/clients",{method:"POST",headers:{"Content-Type":"application/json"},body:JSON.stringify(payload)});
    if(response.status===409&&values.phone){
      const duplicate=await findClientByExactPhone(values.phone);
      if(duplicate){
        const duplicateName=((duplicate.first_name||"")+" "+(duplicate.last_name||"")).trim();
        selectClient(Number(duplicate.id),duplicateName,duplicate.phone||values.phone);
        showToast("Клієнта знайдено в базі та додано до запису");
        return;
      }
    }
    if(!response.ok)throw new Error("client_create_failed");
    const client=await response.json();
    const fullName=((client.first_name||"")+" "+(client.last_name||"")).trim();
    selectClient(Number(client.id),fullName,client.phone||values.phone);
    clientsDirectory.unshift({...client,visits_count:0,last_visit:""});
    showToast("Клієнта додано до бази й поточного запису. Дату народження можна додати пізніше");
  }catch(error){
    selectedClientId=null;
    alert("Контакт підставлено, але не вдалося додати клієнта до бази. Спробуйте ще раз.");
  }finally{
    if(button)button.disabled=false;
  }
}

function ensureClientCreatorUi(clientRow){
  if(!clientRow||document.getElementById("addClientBtn"))return;
  const actions=document.createElement("div");
  actions.className="client-entry-actions";
  const button=document.createElement("button");
  button.id="addClientBtn";
  button.type="button";
  button.className="add-client-btn";
  button.textContent="+ Додати клієнта";
  button.onclick=openNewClientModal;
  const contactButton=document.createElement("button");
  contactButton.id="appointmentContactBtn";
  contactButton.type="button";
  contactButton.className="add-client-btn appointment-contact-btn";
  contactButton.textContent="📇 З контактів";
  contactButton.onclick=pickAppointmentContact;
  actions.appendChild(button);
  actions.appendChild(contactButton);
  clientRow.appendChild(actions);
  prepareContactPicker();
}

function openNewClientModal(){
  ensureClientsDirectoryUi();
  hideClientSuggestions();
  const name=(document.getElementById("fClient")||{value:""}).value.trim().split(/\s+/,2);
  const values={
    cc_new_first_name:name[0]||"",
    cc_new_last_name:name[1]||"",
    cc_new_phone:(document.getElementById("fPhone")||{value:""}).value.trim(),
    cc_new_birthday:"",
    cc_new_notes:""
  };
  Object.keys(values).forEach(function(id){const el=document.getElementById(id);if(el)el.value=values[id];});
  document.getElementById("newClientOverlay").classList.remove("hidden");
  if(!isMobileViewport()){
    setTimeout(function(){const first=document.getElementById("cc_new_first_name");if(first)first.focus();},50);
  }
}
function closeNewClientModal(){
  const overlay=document.getElementById("newClientOverlay");
  if(overlay)overlay.classList.add("hidden");
}
async function saveNewClient(){
  const payload={
    first_name:(document.getElementById("cc_new_first_name")||{value:""}).value.trim(),
    last_name:(document.getElementById("cc_new_last_name")||{value:""}).value.trim(),
    phone:(document.getElementById("cc_new_phone")||{value:""}).value.trim(),
    birthday:(document.getElementById("cc_new_birthday")||{value:""}).value.trim(),
    notes:(document.getElementById("cc_new_notes")||{value:""}).value.trim()
  };
  if(!payload.first_name){alert("Вкажіть ім'я клієнта");return;}
  const missingDetails=[];
  if(!payload.phone)missingDetails.push("телефон");
  if(!payload.birthday)missingDetails.push("дату народження");
  const saveButton=document.getElementById("newClientSaveBtn");
  if(saveButton){saveButton.disabled=true;saveButton.textContent="Збереження...";}
  try{
    const res=await fetch("/api/clients",{method:"POST",headers:{"Content-Type":"application/json"},body:JSON.stringify(payload)});
    if(res.status===409&&payload.phone){
      const existing=await findClientByExactPhone(payload.phone);
      if(existing){
        const fullName=((existing.first_name||"")+" "+(existing.last_name||"")).trim();
        selectClient(Number(existing.id),fullName,existing.phone||"");
        closeNewClientModal();
        showToast("Цей номер уже є в базі — вибрано наявного клієнта");
        return;
      }
    }
    if(!res.ok){const error=await res.json();alert(error.detail||"Не вдалося додати клієнта");return;}
    const client=await res.json();
    const fullName=((client.first_name||"")+" "+(client.last_name||"")).trim();
    selectClient(Number(client.id),fullName,client.phone||"");
    clientsDirectory.unshift({...client,visits_count:0,last_visit:""});
    closeNewClientModal();
    showToast(missingDetails.length?"Клієнта додано. Пізніше додайте "+missingDetails.join(" і "):"Клієнта додано до запису");
  }catch(error){
    alert("Не вдалося додати клієнта. Перевірте з'єднання та спробуйте ще раз.");
  }finally{
    if(saveButton){saveButton.disabled=false;saveButton.textContent="Додати клієнта";}
  }
}
function phoneMatchKey(value){
  const digits=String(value||"").replace(/\D/g,"");
  return digits.length>=10?digits.slice(-10):digits;
}
async function findClientByExactPhone(phone){
  const key=phoneMatchKey(phone);
  if(!key)return null;
  try{
    const list=await fetch("/api/clients/search?q="+encodeURIComponent(phone)).then(function(response){return response.json();});
    return (Array.isArray(list)?list:[]).find(function(client){return phoneMatchKey(client.phone)===key;})||null;
  }catch(error){
    return null;
  }
}
async function openClientsModal(){
  ensureClientsDirectoryUi();
  const overlay=document.getElementById("clientsOverlay");
  const search=document.getElementById("clientsSearch");
  if(search)search.value="";
  overlay.classList.remove("hidden");
  const body=document.getElementById("clientsTableBody");
  if(body)body.innerHTML='<tr><td colspan="5" class="clients-empty">Завантаження...</td></tr>';
  try{
    clientsDirectory=await fetch("/api/clients").then(r=>r.json());
    clientsDirectoryLoaded=true;
  }catch(e){
    clientsDirectory=[];
    clientsDirectoryLoaded=false;
    if(body)body.innerHTML='<tr><td colspan="5" class="clients-empty">Не вдалося завантажити клієнтів</td></tr>';
    return;
  }
  renderClientsTable();
  setTimeout(()=>{if(search)search.focus();},50);
}
function closeClientsModal(){
  const overlay=document.getElementById("clientsOverlay");
  if(overlay)overlay.classList.add("hidden");
}
function renderClientsTable(){
  const body=document.getElementById("clientsTableBody");
  if(!body)return;
  const q=(document.getElementById("clientsSearch")||{value:""}).value.trim().toLowerCase();
  const list=clientsDirectory.filter(c=>{
    const hay=[c.first_name||"",c.last_name||"",c.phone||""].join(" ").toLowerCase();
    return !q||hay.includes(q);
  });
  if(!list.length){
    body.innerHTML='<tr><td colspan="5" class="clients-empty">Клієнтів не знайдено</td></tr>';
    return;
  }
  body.innerHTML=list.map(c=>
    '<tr onclick="openClientCardModal('+c.id+')">'
    +'<td>'+escapeHtml(c.last_name||"")+'</td>'
    +'<td>'+escapeHtml(c.first_name||"")+'</td>'
    +'<td>'+escapeHtml(formatPhoneDisplay(c.phone||""))+'</td>'
    +'<td>'+Number(c.visits_count||0)+'</td>'
    +'<td>'+escapeHtml(c.last_visit||"—")+'</td>'
    +'</tr>'
  ).join("");
}
async function openClientCardModal(id){
  ensureClientsDirectoryUi();
  const overlay=document.getElementById("clientCardOverlay");
  const body=document.getElementById("clientCardBody");
  const history=document.getElementById("clientCardHistory");
  if(body)body.innerHTML='<div class="clients-empty">Завантаження...</div>';
  if(history)history.innerHTML="";
  overlay.classList.remove("hidden");
  try{
    const data=await Promise.all([
      fetch("/api/client/"+id).then(r=>r.json()),
      fetch("/api/client/"+id+"/history").then(r=>r.json())
    ]);
    currentClientCard=data[0];
    currentClientHistory=Array.isArray(data[1])?data[1]:[];
    renderClientCard(false);
  }catch(e){
    currentClientCard=null;
    currentClientHistory=[];
    if(body)body.innerHTML='<div class="clients-empty">Не вдалося завантажити картку клієнта</div>';
  }
}
function closeClientCardModal(){
  const overlay=document.getElementById("clientCardOverlay");
  if(overlay)overlay.classList.add("hidden");
}
function renderClientCard(editing){
  if(!currentClientCard)return;
  const c=currentClientCard;
  const title=document.getElementById("clientCardTitle");
  const body=document.getElementById("clientCardBody");
  const history=document.getElementById("clientCardHistory");
  const editBtn=document.getElementById("clientCardEditBtn");
  const saveBtn=document.getElementById("clientCardSaveBtn");
  const fullName=((c.first_name||"")+" "+(c.last_name||"")).trim()||"Картка клієнта";
  if(title)title.textContent=fullName;
  if(editBtn)editBtn.classList.toggle("hidden",editing);
  if(saveBtn)saveBtn.classList.toggle("hidden",!editing);
  if(body){
    if(editing){
      body.innerHTML=
        '<div class="client-card-grid">'
        +clientCardInput("first_name","Ім'я",c.first_name||"")
        +clientCardInput("last_name","Прізвище",c.last_name||"")
        +clientCardInput("phone","Телефон",formatPhoneDisplay(c.phone||""))
        +clientCardInput("birthday","Дата народження",c.birthday||"")
        +'<label class="client-card-field client-card-notes"><span>Нотатки</span><textarea id="cc_notes" rows="4">'+escapeHtml(c.notes||"")+'</textarea></label>'
        +'</div>';
    }else{
      body.innerHTML=
        '<div class="detail-row"><span class="dl">Ім&#39;я</span><span class="dv">'+escapeHtml(c.first_name||"")+'</span></div>'
        +'<div class="detail-row"><span class="dl">Прізвище</span><span class="dv">'+escapeHtml(c.last_name||"")+'</span></div>'
        +'<div class="detail-row"><span class="dl">Телефон</span><span class="dv">'+escapeHtml(formatPhoneDisplay(c.phone||""))+'</span></div>'
        +'<div class="detail-row"><span class="dl">Дата народження</span><span class="dv">'+escapeHtml(c.birthday||"Не вказано")+'</span></div>'
        +'<div class="detail-row"><span class="dl">Нотатки</span><span class="dv">'+escapeHtml(c.notes||"")+'</span></div>';
    }
  }
  if(history){
    const visits=currentClientHistory.slice(0,10);
    if(!visits.length){
      history.innerHTML='<div class="crm-no-visits">Попередніх візитів немає</div>';
    }else{
      history.innerHTML='<table class="client-history-table"><thead><tr><th>Дата</th><th>Послуга</th><th>Тривалість</th></tr></thead><tbody>'
        +visits.map(v=>'<tr><td>'+escapeHtml(v.appt_date||"")+'</td><td>'+escapeHtml(v.service||"")+'</td><td>'+Number(v.duration_min||0)+' хв</td></tr>').join("")
        +'</tbody></table>';
    }
  }
}
function clientCardInput(id,label,value){
  const phoneAttrs=id.endsWith("phone")?' inputmode="tel" oninput="fmtPhone(this)"':'';
  return '<label class="client-card-field"><span>'+label+'</span><input id="cc_'+id+'" value="'+escapeHtml(value)+'"'+phoneAttrs+'></label>';
}
function editClientCard(){renderClientCard(true);}
async function saveClientCard(){
  if(!currentClientCard)return;
  const payload={
    first_name:(document.getElementById("cc_first_name")||{value:""}).value.trim(),
    last_name:(document.getElementById("cc_last_name")||{value:""}).value.trim(),
    phone:(document.getElementById("cc_phone")||{value:""}).value.trim(),
    birthday:(document.getElementById("cc_birthday")||{value:""}).value.trim(),
    notes:(document.getElementById("cc_notes")||{value:""}).value.trim()
  };
  const res=await fetch("/api/client/"+currentClientCard.id,{method:"PUT",headers:{"Content-Type":"application/json"},body:JSON.stringify(payload)});
  if(!res.ok){alert("Не вдалося зберегти клієнта");return;}
  currentClientCard={...currentClientCard,...payload};
  clientsDirectory=clientsDirectory.map(c=>c.id===currentClientCard.id?{...c,...payload}:c);
  renderClientsTable();
  renderClientCard(false);
}
function escapeHtml(v){
  return String(v).replace(/[&<>"']/g,function(ch){
    return {"&":"&amp;","<":"&lt;",">":"&gt;","\"":"&quot;","'":"&#39;"}[ch];
  });
}
function ensureAboutAppUi(){
  if(document.getElementById("aboutAppOverlay"))return;
  const dialog=document.createElement("div");
  dialog.id="aboutAppOverlay";
  dialog.className="about-app-overlay hidden";
  dialog.innerHTML=`<section class="about-app-card" role="dialog" aria-modal="true" aria-labelledby="aboutAppTitle">
    <h2 id="aboutAppTitle">Про програму</h2>
    <p>Salon Board — робочий розклад і записи Body Balance.</p>
    <p class="about-app-version">Android-версія: перевіряємо…</p>
    <p>Дані зберігаються на пристрої для швидкого запуску та оновлюються з інтернету у фоні.</p>
    <button class="about-app-close" type="button">Гаразд</button>
  </section>`;
  document.body.appendChild(dialog);
  function close(){dialog.classList.add("hidden");}
  dialog.addEventListener("click",function(event){if(event.target===dialog)close();});
  dialog.querySelector(".about-app-close").onclick=close;
}
async function openAboutApp(){
  const dialog=document.getElementById("aboutAppOverlay");
  if(!dialog)return;
  dialog.classList.remove("hidden");
  const versionLabel=dialog.querySelector(".about-app-version");
  if(!versionLabel)return;
  if(!window.SalonNative){
    versionLabel.textContent="Вебверсія";
    return;
  }
  versionLabel.textContent="Android-версія: перевіряємо…";
  try{
    const info=await nativeCall("appVersion",{});
    versionLabel.textContent="Android-версія "+(info&&info.version?info.version:"невідома");
  }catch(_){
    versionLabel.textContent="Android-версія недоступна";
  }
}
function applyBrandAssets(){
  const logo=document.querySelector(".topbar img");
  if(!logo)return;
  logo.src="/static/branding/body-balance-wordmark-crop.png";
  logo.alt="Body Balance";
  logo.classList.add("brand-wordmark");
}
function prepareWebViewTimeInput(){
  if(!window.SalonContacts)return;
  const input=document.getElementById("fTime");
  if(!input)return;
  input.type="text";
  input.readOnly=true;
  input.inputMode="none";
  input.setAttribute("aria-label","Оберіть час зі списку нижче");
  input.title="Оберіть один із доступних часів у списку нижче";
}
applyBrandAssets();
disableNativeCalendarInput();
prepareWebViewTimeInput();
ensureAboutAppUi();
ensureClientsDirectoryUi();
if("serviceWorker" in navigator){
  window.addEventListener("load",function(){
    navigator.serviceWorker.register("/static/sw.js",{scope:"/"}).catch(function(){});
  });
}
// On phones, begin the horizontally scrolling calendar at today's date. The
// desktop week view continues to start on Monday.
if(isMobileViewport()){
  periodStart=new Date();
  periodStart.setHours(0,0,0,0);
  mobileDay=new Date(periodStart);
  pendingMobileScrollIso=isoDate(periodStart);
}
loadWeek();
// ─── CRM Stage 3: client autocomplete ─────────────────────────────────────
let _clientSearchTimer=null;
let _clientRequestSequence=0;
function onClientInput(){
  selectedClientId=null;
  const q=document.getElementById("fClient").value.trim();
  clearTimeout(_clientSearchTimer);
  if(q.length<2){hideClientSuggestions();return;}
  _clientSearchTimer=setTimeout(function(){searchClients(q);},250);
}
function onPhoneInput(){
  selectedClientId=null;
  const q=document.getElementById("fPhone")?document.getElementById("fPhone").value.trim():"";
  clearTimeout(_clientSearchTimer);
  if(q.length<2){hideClientSuggestions();return;}
  _clientSearchTimer=setTimeout(function(){searchClients(q);},250);
}
function searchClients(q){
  const requestSequence=++_clientRequestSequence;
  fetch("/api/clients/search?q="+encodeURIComponent(q))
  .then(function(r){return r.json();})
  .then(function(list){if(requestSequence===_clientRequestSequence)showClientSuggestions(list);})
  .catch(function(){if(requestSequence===_clientRequestSequence)hideClientSuggestions();});
}
function showRecentClients(){
  const input=document.getElementById("fClient");
  const q=input?input.value.trim():"";
  if(q.length>=2){searchClients(q);return;}
  const requestSequence=++_clientRequestSequence;
  const useCached=clientsDirectoryLoaded;
  const request=useCached?Promise.resolve(clientsDirectory):fetch("/api/clients").then(function(r){return r.json();});
  request.then(function(list){
    if(requestSequence!==_clientRequestSequence)return;
    clientsDirectory=Array.isArray(list)?list:[];
    clientsDirectoryLoaded=true;
    showClientSuggestions(clientsDirectory.slice(0,15));
  }).catch(function(){if(requestSequence===_clientRequestSequence)hideClientSuggestions();});
}
function showClientSuggestions(list){
  var wrap=document.getElementById("clientSuggestWrap");
  if(!wrap)return;
  if(!list||list.length===0){hideClientSuggestions();return;}
  wrap.innerHTML=list.map(function(c,index){
    var fullName=((c.first_name||"")+" "+(c.last_name||"")).trim();
    var phone=formatPhoneDisplay(c.phone||"");
    return '<button type="button" class="client-suggest-item" data-client-index="'+index+'">'
      +'<span class="cs-name">'+escapeHtml(fullName)+'</span>'
      +(phone?'<span class="cs-phone">'+escapeHtml(phone)+'</span>':'')
      +'</button>';
  }).join("");
  wrap.querySelectorAll(".client-suggest-item").forEach(function(item){
    item.addEventListener("click",function(){
      const client=list[Number(item.dataset.clientIndex)];
      if(!client)return;
      const fullName=((client.first_name||"")+" "+(client.last_name||"")).trim();
      selectClient(Number(client.id),fullName,client.phone||"");
    });
  });
  wrap.style.display="block";
}
function hideClientSuggestions(){
  var wrap=document.getElementById("clientSuggestWrap");
  if(wrap)wrap.style.display="none";
}
function selectClient(id,name,phone){
  _clientRequestSequence++;
  selectedClientId=id;
  var fc=document.getElementById("fClient");
  if(fc)fc.value=name;
  var fp=document.getElementById("fPhone");
  if(fp)fp.value=formatPhoneDisplay(phone);
  hideClientSuggestions();
}
document.addEventListener("click",function(e){
  var wrap=document.getElementById("clientSuggestWrap");
  if(wrap&&!wrap.contains(e.target)&&e.target.id!=="fClient"&&e.target.id!=="fPhone"){
    hideClientSuggestions();
  }
});
safeOn("fClient","input",onClientInput);
safeOn("fClient","focus",showRecentClients);
safeOn("fPhone","input",onPhoneInput);
// ──────────────────────────────────────────────────────────────────────────────

function setDur(min){
  document.getElementById("fDuration").value=min;
  document.querySelectorAll(".dur-btn").forEach(b=>{
    b.classList.toggle("active",parseInt(b.textContent)===min||(min===60&&b.textContent==="1 год")||(min===90&&b.textContent==="1.5 год")||(min===120&&b.textContent==="2 год"));
  });
}
function fmtPhone(el){
  el.value=formatPhoneDisplay(el.value);
}
function formatPhoneDisplay(value){
  var original=String(value||"").trim();
  var raw=original.replace(/\D/g,"");
  if(original.startsWith("+")&&!raw.startsWith("38"))return original;
  if(raw.startsWith("380")) raw=raw.slice(2);
  else if(raw.startsWith("38")) raw=raw.slice(2);
  else if(raw.startsWith("80")&&raw.length>=11) raw=raw.slice(1);
  else if(raw.length===9) raw="0"+raw;
  raw=raw.slice(0,10);
  var res="";
  if(raw.length>0) res="+38 ("+raw.slice(0,3);
  if(raw.length>3) res+=") "+raw.slice(3,6);
  if(raw.length>6) res+="-"+raw.slice(6,8);
  if(raw.length>8) res+="-"+raw.slice(8,10);
  return res;
}

// Multi-service appointment picker and catalog management for masters.
function ensureServicePickerUi(serviceRow){
  if(!serviceRow||document.getElementById("servicePicker"))return;
  const select=document.getElementById("fService");
  if(!select)return;
  select.style.display="none";
  const picker=document.createElement("div");
  picker.id="servicePicker";
  picker.className="service-picker";
  picker.innerHTML='<select id="servicePickerSelect" multiple size="4" aria-label="Оберіть процедури"></select><button type="button" class="service-add-btn" onclick="addSelectedService()">+ Додати вибрані</button><button type="button" class="service-manage-btn" onclick="openServiceManager()">⚙ Процедури</button>';
  select.parentNode.insertBefore(picker,select);
  const chips=document.createElement("div");
  chips.id="serviceChips";
  chips.className="service-chips";
  picker.appendChild(chips);
  renderServicePicker();
}

function renderServicePicker(){
  const picker=document.getElementById("servicePicker");
  if(!picker)return;
  const selected=new Set(selectedServiceIds.map(Number));
  const select=document.getElementById("servicePickerSelect");
  if(select){
    const available=services.filter(function(s){return !selected.has(Number(s.id));}).sort(function(a,b){return a.name.localeCompare(b.name,"uk",{sensitivity:"base"});});
    select.innerHTML=available.length?available.map(function(s){return '<option value="'+s.id+'">'+escapeHtml(s.name)+'</option>';}).join(""):'<option value="" disabled>Усі процедури вже вибрані</option>';
  }
  const chips=document.getElementById("serviceChips");
  if(chips){
    chips.innerHTML=selectedServiceIds.map(function(id){
      const service=services.find(function(s){return Number(s.id)===Number(id);});
      if(!service)return "";
      return '<span class="service-chip">'+escapeHtml(service.name)+'<button type="button" aria-label="Видалити '+escapeHtml(service.name)+'" onclick="removeSelectedService('+Number(id)+')">×</button></span>';
    }).join("");
  }
  const hidden=document.getElementById("fService");
  if(hidden){hidden.value=selectedServiceIds.map(function(id){const s=services.find(function(x){return Number(x.id)===Number(id);});return s?s.name:"";}).filter(Boolean).join(" + ");}
}

function addSelectedService(){
  const select=document.getElementById("servicePickerSelect");
  if(!select)return;
  Array.from(select.selectedOptions).forEach(function(option){
    const id=Number(option.value);
    if(id&&selectedServiceIds.indexOf(id)===-1)selectedServiceIds.push(id);
  });
  renderServicePicker();
}
function removeSelectedService(id){
  selectedServiceIds=selectedServiceIds.filter(function(value){return Number(value)!==Number(id);});
  renderServicePicker();
}

function ensureMasterServiceUi(){
  if(!document.getElementById("serviceManagerOverlay")){
    const overlay=document.createElement("div");
    overlay.id="serviceManagerOverlay";overlay.className="overlay hidden";
    overlay.innerHTML='<div class="modal"><h2>Керування послугами</h2><div id="serviceManagerList" class="service-manager-list"></div><div class="service-picker"><input id="newMasterServiceName" type="text" placeholder="Нова процедура..."><button type="button" class="service-add-btn" onclick="createMasterService()">+ Додати</button></div><div class="modal-footer"><button class="btn" type="button" onclick="closeServiceManager()">Закрити</button></div></div>';
    document.body.appendChild(overlay);
    overlay.addEventListener("click",function(e){if(e.target===overlay)closeServiceManager();});
  }
}
async function openServiceManager(){
  ensureMasterServiceUi();
  document.getElementById("serviceManagerOverlay").classList.remove("hidden");
  await refreshMasterServices();
}
function closeServiceManager(){const el=document.getElementById("serviceManagerOverlay");if(el)el.classList.add("hidden");}
async function refreshMasterServices(){
  const res=await fetch("/api/services");
  if(!res.ok){alert("Не вдалося завантажити послуги");return;}
  services=await res.json();
  updateDatalist();
  const list=document.getElementById("serviceManagerList");
  if(!list)return;
  const sortedServices=services.slice().sort(function(a,b){return a.name.localeCompare(b.name,"uk",{sensitivity:"base"});});
  list.innerHTML=sortedServices.length?sortedServices.map(function(s){return '<div class="service-manager-row"><span>'+escapeHtml(s.name)+'</span><button type="button" onclick="renameMasterService('+s.id+')">✎</button><button type="button" onclick="deleteMasterService('+s.id+')">×</button></div>';}).join(""): '<div style="padding:12px;color:var(--hint)">Послуг ще немає</div>';
}
async function createMasterService(){
  const input=document.getElementById("newMasterServiceName");
  const name=input.value.trim();if(!name)return;
  const res=await fetch("/api/services",{method:"POST",headers:{"Content-Type":"application/json"},body:JSON.stringify({name,sort_order:services.length})});
  if(!res.ok){const e=await res.json();alert(e.detail||"Не вдалося додати послугу");return;}
  input.value="";showToast("Послугу додано");await refreshMasterServices();
}
async function renameMasterService(id){
  const service=services.find(function(s){return Number(s.id)===Number(id);});if(!service)return;
  const name=prompt("Нова назва:",service.name);if(!name||name.trim()===service.name)return;
  const res=await fetch("/api/services/"+id,{method:"PUT",headers:{"Content-Type":"application/json"},body:JSON.stringify({name:name.trim(),sort_order:service.sort_order,price_cents:service.price_cents,duration_min:service.duration_min})});
  if(!res.ok){const e=await res.json();alert(e.detail||"Не вдалося перейменувати послугу");return;}
  showToast("Послугу оновлено");await refreshMasterServices();
}
async function deleteMasterService(id){
  if(!confirm("Видалити послугу з каталогу? Старі записи збережуть її назву."))return;
  const res=await fetch("/api/services/"+id,{method:"DELETE"});
  if(!res.ok){const e=await res.json();alert(e.detail||"Не вдалося видалити послугу");return;}
  removeSelectedService(id);showToast("Послугу видалено");await refreshMasterServices();
}

ensureMasterServiceUi();

function ensureMasterMenuUi(){
  const topbar=document.querySelector(".topbar");
  const name=document.getElementById("masterNameBadge");
  if(!topbar||!name||document.getElementById("masterMenuToggle"))return;
  document.querySelectorAll("#clientsBtn,#servicesBtn,#appVersionBadge,.body-station-shortcut").forEach(function(el){el.remove();});
  const toggle=document.createElement("button");
  toggle.id="masterMenuToggle";
  toggle.className="master-menu-toggle";
  toggle.type="button";
  toggle.title="Меню майстра";
  name.classList.add("master-menu-name");
  toggle.appendChild(name);
  topbar.appendChild(toggle);
  const overlay=document.createElement("div");
  overlay.id="masterMenuOverlay";
  overlay.className="master-menu-overlay hidden";
  overlay.innerHTML='<section class="master-menu-sheet" role="dialog" aria-modal="true" aria-label="Меню майстра"><p class="master-menu-title">Меню</p><button class="master-menu-item" data-action="clients"><span>👥</span>Клієнти</button><button class="master-menu-item" data-action="services"><span>⚙</span>Послуги</button><button class="master-menu-item" data-action="body"><span>⚖</span>Вимірювання</button><button class="master-menu-item" data-action="about"><span>ⓘ</span>Про програму</button><button class="master-menu-item" data-action="refresh"><span>↻</span>Оновити застосунок</button></section>';
  const currentName=document.createElement("p");
  currentName.className="master-menu-current-name";
  currentName.textContent=name.textContent.trim();
  overlay.querySelector(".master-menu-sheet").insertBefore(currentName,overlay.querySelector(".master-menu-sheet").children[1]);
  document.body.appendChild(overlay);
  if(window.SalonNative){const diagnostics=document.createElement("button");diagnostics.className="master-menu-item";diagnostics.dataset.action="diagnostics";diagnostics.textContent="♡ Діагностика синхронізації";overlay.querySelector(".master-menu-sheet").appendChild(diagnostics);}
  function close(){overlay.classList.add("hidden");}
  toggle.onclick=function(){overlay.classList.remove("hidden");};
  overlay.addEventListener("click",function(event){if(event.target===overlay)close();});
  overlay.querySelector('[data-action="clients"]').onclick=function(){close();openClientsModal();};
  overlay.querySelector('[data-action="services"]').onclick=function(){close();openServiceManager();};
  overlay.querySelector('[data-action="body"]').onclick=function(){window.location.href="/body";};
  overlay.querySelector('[data-action="about"]').onclick=function(){close();openAboutApp();};
  overlay.querySelector('[data-action="refresh"]').onclick=function(){close();refreshMasterApp();};
  const diagnostics=overlay.querySelector('[data-action="diagnostics"]');
  if(diagnostics)diagnostics.onclick=function(){close();nativeCall("showDiagnostics",{}).catch(function(error){showToast(error.message||"Не вдалося відкрити діагностику");});};
}
async function refreshMasterApp(){
  showToast("Перевіряю оновлення…");
  try{
    if("serviceWorker" in navigator){
      const registration=await navigator.serviceWorker.getRegistration("/");
      if(registration){
        await registration.update();
        const worker=registration.installing||registration.waiting;
        if(worker&&worker.state!=="activated"){
          await new Promise(function(resolve){
            let settled=false;
            const finish=function(){if(settled)return;settled=true;clearTimeout(timeout);worker.removeEventListener("statechange",onStateChange);resolve();};
            const onStateChange=function(){if(worker.state==="activated"||worker.state==="redundant")finish();};
            const timeout=setTimeout(finish,8000);
            worker.addEventListener("statechange",onStateChange);
            onStateChange();
          });
        }
      }
    }
  }catch(error){
    console.warn("Не вдалося перевірити оновлення застосунку",error);
  }
  showToast("Перезавантажую застосунок…");
  setTimeout(function(){window.location.reload();},350);
}
ensureMasterMenuUi();


(function(){var originalSaveAppt=window.saveAppt;window.saveAppt=async function(){var serviceField=document.getElementById("fService");var chips=Array.from(document.querySelectorAll("#serviceChips .service-chip")).map(function(chip){return chip.firstChild?chip.firstChild.textContent.trim():"";}).filter(Boolean);if(serviceField&&chips.length&&!serviceField.value.trim())serviceField.value=chips.join(" + ");return originalSaveAppt.apply(this,arguments);};})();


(function(){function syncVisibleServicesBeforeSave(){var serviceField=document.getElementById("fService");var chips=Array.from(document.querySelectorAll("#serviceChips .service-chip")).map(function(chip){return chip.firstChild?chip.firstChild.textContent.trim():"";}).filter(Boolean);if(serviceField&&chips.length)serviceField.value=chips.join(" + ");}document.addEventListener("click",function(event){var button=event.target.closest('button[onclick*="saveAppt"]');if(button)syncVisibleServicesBeforeSave();},true);})();

(function(){function syncServiceSelectOption(){var field=document.getElementById("fService");var names=Array.from(document.querySelectorAll("#serviceChips .service-chip")).map(function(chip){return chip.firstChild?chip.firstChild.textContent.trim():"";}).filter(Boolean);if(!field||!names.length)return;var value=names.join(" + ");var option=Array.from(field.options||[]).find(function(item){return item.value===value;});if(!option){option=document.createElement("option");option.value=value;option.textContent=value;field.appendChild(option);}field.value=value;}document.addEventListener("click",function(event){if(event.target.closest('button[onclick*="saveAppt"],button[data-role="save-appointment"]'))syncServiceSelectOption();},true);})();
