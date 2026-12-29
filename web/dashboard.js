'use strict';
(function(){
var QS = new URLSearchParams(location.search);
var MOCK = QS.get('mock') === '1';
var WV = (window.chrome && window.chrome.webview && window.chrome.webview.postMessage) ? window.chrome.webview : null;
var FF = "'Segoe UI Variable Text','Segoe UI Variable','Segoe UI',sans-serif";
var C = {text:'#e9ecf4',muted:'#98a0b4',grid:'#2f3446',border:'#3a3f54',hover:'#2a2e40',
  green:'#48e28c',blue:'#66a6ff',amber:'#fbbf42',violet:'#ac93ff',pink:'#f77abe',cyan:'#2dd4f0',
  red:'#f45252',darkred:'#be262a'};
var CHIP = {green:['#1c6c4e','#e0fbef','HEALTHY'], yellow:['#926a14','#fef3cd','DEGRADED'], red:['#962a30','#fee2e2','DOWN']};

function $(id){ return document.getElementById(id); }
function fN(v,d){ if(v===null||v===undefined||isNaN(v)) return '-'; return (+v).toFixed(d===undefined?1:d); }
function fG(v){ if(v===null||v===undefined||isNaN(v)) return '-'; return ''+(Math.round(v*100)/100); }
function hhmm(t){ var d=new Date(t*1000); return ('0'+d.getHours()).slice(-2)+':'+('0'+d.getMinutes()).slice(-2); }
function hhmmss(t){ return hhmm(t)+':'+('0'+new Date(t*1000).getSeconds()).slice(-2); }
function glab(v){ return ''+(Math.round(v*100)/100); }
function rr(x,a,b,w,h,r){ if(x.roundRect){x.beginPath();x.roundRect(a,b,w,h,r);return;}
  x.beginPath();x.moveTo(a+r,b);x.arcTo(a+w,b,a+w,b+h,r);x.arcTo(a+w,b+h,a,b+h,r);x.arcTo(a,b+h,a,b,r);x.arcTo(a,b,a+w,b,r);x.closePath(); }
function hexA(hex,a){ var n=parseInt(hex.slice(1),16); return 'rgba('+(n>>16)+','+((n>>8)&255)+','+(n&255)+','+a+')'; }

/* ============ commands ============ */
function cmd(c){ if(WV && !MOCK){ try{ WV.postMessage({type:'cmd',cmd:c}); }catch(e){} } }
$('hBtns').addEventListener('click',function(e){
  var b=e.target.closest('button'); if(!b) return;
  cmd(b.getAttribute('data-cmd'));
  if(!WV||MOCK){ b.classList.add('flash'); setTimeout(function(){b.classList.remove('flash');},280); }
});

/* ============ charts ============ */
var CFG = [
 {field:'decode', title:'decode tok/s',             unit:'t/s',  color:C.green},
 {field:'prefill',title:'prefill tok/s',            unit:'t/s',  color:C.blue},
 {field:'acc',    title:'draft acceptance',         unit:'%',    color:C.amber,  fix:100},
 {field:'hit',    title:'conversation cache hit',   unit:'%',    color:C.violet, fix:100},
 {field:'ram',    title:'RAM used',                 unit:'GiB',  color:C.pink,   total:'ramTotal', fb:64},
 {field:'vram',   title:'VRAM used',                unit:'GiB',  color:C.cyan,   total:'vramTotal',fb:16}
];
var charts=[];
(function buildCharts(){
  var g=$('grid');
  CFG.forEach(function(cfg){
    var p=document.createElement('div'); p.className='panel cp';
    p.innerHTML='<div class="ch"><span class="ct">'+cfg.title+'</span>'+
      '<span class="cc"><b style="color:'+cfg.color+'">-</b><span class="u"></span></span></div>'+
      '<canvas class="cv"></canvas>';
    g.appendChild(p);
    var st={cfg:cfg, canvas:p.querySelector('canvas'), ctx:p.querySelector('canvas').getContext('2d'),
      val:p.querySelector('.cc b'), unit:p.querySelector('.cc .u'), titleEl:p.querySelector('.ct'), mx:-1, my:-1, pts:[], box:null};
    charts.push(st);
    st.canvas.addEventListener('mousemove',function(e){ st.mx=e.offsetX; st.my=e.offsetY; drawChart(st); });
    st.canvas.addEventListener('mouseleave',function(){ st.mx=-1; st.my=-1; drawChart(st); });
    new ResizeObserver(function(){ drawChart(st); }).observe(st.canvas);
  });
})();

function catmull(x,pts){
  x.moveTo(pts[0][0],pts[0][1]);
  if(pts.length===1) return;
  for(var i=0;i<pts.length-1;i++){
    var p0=pts[i>0?i-1:0], p1=pts[i], p2=pts[i+1], p3=pts[i+2<pts.length?i+2:pts.length-1];
    x.bezierCurveTo(p1[0]+(p2[0]-p0[0])/6, p1[1]+(p2[1]-p0[1])/6,
                    p2[0]-(p3[0]-p1[0])/6, p2[1]-(p3[1]-p1[1])/6, p2[0], p2[1]);
  }
}

function drawChart(st){
  var cv=st.canvas, dpr=window.devicePixelRatio||1;
  var W=cv.clientWidth, H=cv.clientHeight; if(W<8||H<8) return;
  cv.width=Math.round(W*dpr); cv.height=Math.round(H*dpr);
  var x=st.ctx; x.setTransform(dpr,0,0,dpr,0,0); x.clearRect(0,0,W,H);
  var S=window.__S;
  var cfg=st.cfg, field=cfg.field;
  if(S && cfg.field==='hit') st.titleEl.textContent = (S.mode==='strata') ? 'expert cache hit' : 'conversation cache hit';

  var x0=34, x1=W-10, y0=8, y1=H-15;
  // baseline
  x.strokeStyle=C.grid; x.lineWidth=1;
  x.beginPath(); x.moveTo(x0,y1+.5); x.lineTo(x1,y1+.5); x.stroke();

  // window = last 60 min of sample time
  var ss=(S&&S.samples)||[];
  var lastTs=ss.length?ss[ss.length-1].ts:0;
  var cut=lastTs-3600;
  var w=ss.filter(function(s){return s.ts>cut;});
  var pts=[],i,s,v;
  for(i=0;i<w.length;i++){ s=w[i]; v=s[field]; if(v!==null&&v!==undefined&&!isNaN(v)) pts.push({ts:s.ts,v:+v,s:s}); }

  // current-value chip
  if(pts.length){ st.val.textContent=fG(pts[pts.length-1].v); st.unit.textContent=cfg.unit; }
  else { st.val.textContent='no data'; st.val.style.color=C.muted; st.unit.textContent=''; }
  if(pts.length) st.val.style.color=cfg.color;

  if(pts.length<2){
    x.fillStyle=C.muted; x.font='11px '+FF; x.textAlign='left'; x.textBaseline='middle';
    x.fillText('waiting for traffic...', x0+6, (y0+y1)/2);
    st.pts=pts; st.geom=null; return;
  }
  // y max
  var maxV=0, tmax=0;
  for(i=0;i<pts.length;i++){ if(pts[i].v>maxV)maxV=pts[i].v;
    var tv=cfg.total?pts[i].s[cfg.total]:null; if(tv!==null&&tv!==undefined&&!isNaN(tv)&&tv>tmax)tmax=tv; }
  var ymax;
  if(cfg.fix) ymax=cfg.fix;
  else if(cfg.total) ymax=(tmax||cfg.fb||maxV)*1.02;
  else ymax=Math.max(maxV*1.15,50);

  // gridlines + labels
  x.font='8px '+FF; x.textBaseline='middle';
  [0.25,0.5,0.75].forEach(function(fr){
    var gy=Math.round(y1-(y1-y0)*fr)+.5;
    x.strokeStyle=C.grid; x.beginPath(); x.moveTo(x0,gy); x.lineTo(x1,gy); x.stroke();
    x.fillStyle=C.muted; x.textAlign='right'; x.fillText(glab(ymax*fr), x0-5, gy);
  });

  var t0=pts[0].ts, span=Math.max(pts[pts.length-1].ts-t0,1);
  function px(t){ return x0+(x1-x0)*((t-t0)/span); }
  function py(v){ return y1-(y1-y0)*Math.min(v/ymax,1); }
  // split on nulls: group consecutive samples (gap in presence between neighbours)
  var runs=[],cur=[];
  for(i=0;i<w.length;i++){ s=w[i]; v=s[field];
    if(v!==null&&v!==undefined&&!isNaN(v)) cur.push([px(s.ts),py(+v)]);
    else { if(cur.length){runs.push(cur);cur=[];} } }
  if(cur.length)runs.push(cur);
  var stPts=[]; for(i=0;i<runs.length;i++) for(var j=0;j<runs[i].length;j++) stPts.push(runs[i][j]);
  st.pts=pts; st.geom={x0:x0,x1:x1,y0:y0,y1:y1,px:px,py:py,runs:runs};

  var grad=x.createLinearGradient(0,y0,0,y1);
  grad.addColorStop(0,hexA(cfg.color,0.22)); grad.addColorStop(1,hexA(cfg.color,0.02));
  x.lineJoin='round'; x.lineCap='round';
  runs.forEach(function(run){
    if(run.length===1){ x.fillStyle=cfg.color; x.beginPath(); x.arc(run[0][0],run[0][1],2.6,0,6.2832); x.fill(); return; }
    x.beginPath(); catmull(x,run);
    x.lineTo(run[run.length-1][0],y1); x.lineTo(run[0][0],y1); x.closePath();
    x.fillStyle=grad; x.fill();
    x.beginPath(); catmull(x,run);
    x.strokeStyle=cfg.color; x.lineWidth=2; x.stroke();
  });

  // x labels
  x.fillStyle=C.muted; x.font='8px '+FF; x.textBaseline='top'; x.textAlign='left';
  x.fillText('-60m', x0, y1+3);
  x.textAlign='right'; x.fillText('now', x1, y1+3);

  // hover crosshair + callout
  if(st.mx>=x0-6 && st.mx<=x1+6 && runs.length){
    var best=-1,bd=1e9,bx=0,bi=0,ri;
    for(ri=0;ri<runs.length;ri++) for(var k=0;k<runs[ri].length;k++){
      var d=Math.abs(runs[ri][k][0]-st.mx); if(d<bd){bd=d;best=ri;bi=k;} }
    if(best>=0){
      var hx=runs[best][bi][0], hy=runs[best][bi][1];
      var tpt=ptsFromRun(st,best,bi); // ts + value
      x.strokeStyle='rgba(152,160,180,0.45)'; x.lineWidth=1;
      x.beginPath(); x.moveTo(hx+.5,y0); x.lineTo(hx+.5,y1); x.stroke();
      x.fillStyle=cfg.color; x.beginPath(); x.arc(hx,hy,3,0,6.2832); x.fill();
      var tm=hhmm(tpt.ts), vs=fG(tpt.v)+' '+cfg.unit;
      x.font='600 10px '+FF; var w1=x.measureText(tm).width;
      x.font='700 11px '+FF; var w2=x.measureText(vs).width;
      var bw=Math.max(w1,w2)+20, bh=38;
      var bxx=st.mx+14; if(bxx+bw>x1) bxx=st.mx-bw-14; if(bxx<x0) bxx=x0;
      var byy=Math.max(y0,Math.min((st.my>0?st.my:(y0+y1)/2)-bh/2, y1-bh));
      rr(x,bxx,byy,bw,bh,6); x.fillStyle=C.hover; x.fill();
      x.strokeStyle=C.border; x.lineWidth=1; x.stroke();
      x.textAlign='left'; x.textBaseline='alphabetic';
      x.font='600 10px '+FF; x.fillStyle=C.muted; x.fillText(tm,bxx+10,byy+15);
      x.font='700 11px '+FF; x.fillStyle=cfg.color; x.fillText(vs,bxx+10,byy+31);
    }
  }
}
function ptsFromRun(st,runIdx,idx){
  // map a run point back to its sample {ts,v}: rebuild runs from st.pts order
  var w=window.__S.samples.filter(function(s){return s.ts>window.__S.samples[window.__S.samples.length-1].ts-3600;});
  var field=st.cfg.field, runs=[],cur=[];
  for(var i=0;i<w.length;i++){ var v=w[i][field];
    if(v!==null&&v!==undefined&&!isNaN(v)) cur.push({ts:w[i].ts,v:+v});
    else { if(cur.length){runs.push(cur);cur=[];} } }
  if(cur.length)runs.push(cur);
  var r=runs[runIdx]||[]; return r[idx]||{ts:0,v:0};
}

/* ============ timeline ============ */
var tl={cv:$('tlCv'), ctx:$('tlCv').getContext('2d'), tip:$('tlTip'), bins:null, geom:null};
tl.cv.addEventListener('mousemove',function(e){ tlHover(e.offsetX,e.offsetY); });
tl.cv.addEventListener('mouseleave',function(){ tl.tip.style.display='none'; });
new ResizeObserver(function(){ drawTimeline(); }).observe(tl.cv);

function tlNowMid(S){
  var nowMs=Date.now();
  if(S&&S.ts){ var d=new Date(S.ts.replace(' ','T')); if(!isNaN(d)) nowMs=d.getTime(); }
  else if(S&&S.samples&&S.samples.length) nowMs=S.samples[S.samples.length-1].ts*1000;
  var mid=new Date(nowMs); mid.setHours(0,0,0,0);
  return [nowMs, mid.getTime()];
}
function binEvents(evs,a,b){ var r=[]; if(!evs)return r; for(var i=0;i<evs.length;i++){ var t=evs[i]; if(t>=a&&t<b) r.push(t);} return r; }

function drawTimeline(){
  var cv=tl.cv, dpr=window.devicePixelRatio||1, W=cv.clientWidth, H=cv.clientHeight;
  if(W<8||H<8) return;
  cv.width=Math.round(W*dpr); cv.height=Math.round(H*dpr);
  var x=tl.ctx; x.setTransform(dpr,0,0,dpr,0,0); x.clearRect(0,0,W,H);
  var S=window.__S; if(!S){ tl.bins=null; return; }
  var nm=tlNowMid(S), nowMs=nm[0], mid=nm[1];
  var spanMs=Math.max(nowMs-mid,60*60*1000); // avoid degenerate span just after midnight
  var x0=8, x1=W-8;
  var yA0=14, yA1=46, yB0=62, yB1=84;   // gap lane, ram lane
  function X(tms){ return x0+(x1-x0)*((tms-mid)/spanMs); }
  // gridlines every 3 h (densify label step when narrow)
  var per3=(x1-x0)*(3*3600*1000/spanMs), stepH=3;
  if(per3<46) stepH=6; if(per3<24) stepH=12;
  x.font='8px '+FF; x.textBaseline='top'; x.strokeStyle=C.grid; x.lineWidth=1;
  var nBins=Math.max(1,Math.ceil(spanMs/(15*60*1000))), binW=(x1-x0)/nBins, i;
  var bins=[];
  var gapEv=S.gapEvents||[], ramEv=S.ramEvents||[];
  for(i=0;i<nBins;i++){
    var a=mid+i*900000, b=Math.min(mid+(i+1)*900000, nowMs);
    var bS=Math.floor(b/1000)+(b>=nowMs?1:0);   // half-open [a,b); last bin includes "now"
    bins.push({a:a,b:b,g:binEvents(gapEv,Math.floor(a/1000),bS),r:binEvents(ramEv,Math.floor(a/1000),bS)});
  }
  tl.bins=bins;
  var maxG=1,maxR=1;
  for(i=0;i<nBins;i++){ if(bins[i].g.length>maxG)maxG=bins[i].g.length; if(bins[i].r.length>maxR)maxR=bins[i].r.length; }

  for(var t=mid; t<=nowMs; t+=stepH*3600*1000){
    var gx=Math.round(X(t))+.5;
    x.beginPath(); x.moveTo(gx,yA0-2); x.lineTo(gx,yB1+2); x.stroke();
    x.fillStyle=C.muted; x.textAlign=(t===mid)?'left':'center';
    var hd=new Date(t); x.fillText(('0'+hd.getHours()).slice(-2)+':00', (t===mid)?gx+2:gx, yB1+6);
  }
  // lane labels + baselines
  x.textAlign='left'; x.font='9px '+FF; x.fillStyle=C.muted;
  x.fillText('gap warnings', x0, 2);
  x.fillText('RAM alerts', x0, yB0-12);
  x.strokeStyle=C.grid;
  x.beginPath(); x.moveTo(x0,yA1+.5); x.lineTo(x1,yA1+.5); x.stroke();
  x.beginPath(); x.moveTo(x0,yB1+.5); x.lineTo(x1,yB1+.5); x.stroke();
  // bars with glow fade at the top
  function lane(list,maxv,yT,yBv,color){
    for(var k=0;k<nBins;k++){
      var n=list[k]; if(!n) continue;
      var hgt=Math.max(3,(n/maxv)*(yBv-yT-1));
      var bx=X(bins[k].a)+Math.min(1.5,binW*0.12), bw=Math.max(1.5,binW-Math.min(3,binW*0.24));
      var top=yBv-hgt;
      var g=x.createLinearGradient(0,top,0,yBv);
      g.addColorStop(0,hexA(color,0.95)); g.addColorStop(0.35,hexA(color,0.8)); g.addColorStop(1,hexA(color,0.28));
      x.fillStyle=g; x.fillRect(bx,top,bw,hgt);
    }
    if(nBins&&list.every(function(n){return n===0;})){
      x.fillStyle='rgba(152,160,180,.55)'; x.font='10px '+FF; x.textAlign='left';
      x.fillText('none today', x0+4, (yT+yBv)/2-6);
    }
  }
  lane(bins.map(function(b){return b.g.length;}),maxG,yA0,yA1,C.red);
  lane(bins.map(function(b){return b.r.length;}),maxR,yB0,yB1,C.darkred);
  // right edge: now
  x.fillStyle=C.muted; x.font='8px '+FF; x.textAlign='right'; x.fillText('now', x1, yB1+6);
  tl.geom={x0:x0,x1:x1,binW:binW,nBins:nBins,yA0:yA0,yA1:yA1,yB0:yB0,yB1:yB1};
}
function tlHover(mx,my){
  var g=tl.geom,bins=tl.bins,tip=tl.tip;
  if(!g||!bins||mx<g.x0||mx>g.x1+g.binW){ tip.style.display='none'; return; }
  var k=Math.min(g.nBins-1,Math.max(0,Math.floor((mx-g.x0)/g.binW)));
  var laneName=null;
  if(my>=g.yA0-6&&my<=g.yA1) laneName='g';
  else if(my>=g.yB0-6&&my<=g.yB1) laneName='r';
  if(!laneName){ tip.style.display='none'; return; }
  var b=bins[k], list=laneName==='g'?b.g:b.r;
  var label=laneName==='g'?(list.length+' gap warning'+(list.length===1?'':'s'))
    :(list.length+' RAM alert'+(list.length===1?'':'s'));
  var html='<span class="tt">'+hhmm(Math.floor(b.a/1000))+' - '+hhmm(Math.floor(b.b/1000))+'</span><br>'+
    '<span class="'+(laneName==='g'?'gap':'ram')+'">'+ (list.length?label:'none') +'</span>'+
    (list.length?' <span class="tt">(first '+hhmmss(list[0])+', last '+hhmmss(list[list.length-1])+')</span>':'');
  tip.innerHTML=html; tip.style.display='block';
  var pw=tl.cv.parentElement.clientWidth, tw=tip.offsetWidth;
  var left=mx+14; if(left+tw>pw-4) left=Math.max(4,mx-tw-14);
  tip.style.left=left+'px';
  tip.style.top=(laneName==='g'?g.yA0:g.yB0)+'px';
}

/* ============ header + daily ============ */
function renderHead(S){
  var ok=S.health!=='red', why=S.healthWhy||'';
  var chip=$('hChip');
  var cp=CHIP[S.health]||CHIP.green;
  chip.textContent=cp[2]; chip.style.background=cp[0]; chip.style.color=cp[1]; chip.title=why||cp[2];
  var whyEl=$('hWhy'); whyEl.textContent=why; whyEl.title=why;
  var T=$('hTitle'), L1=$('hL1'), L2=$('hL2');
  T.style.color='';
  if(S.op){
    var info=S.opInfo||{}, kind=S.op.kind||S.op, dir=info.direction?(' ('+info.direction+')'):'';
    var cap={handoff:'Handoff',restart:'Restart',stop:'Stop'}[kind]||kind;
    if(!ok){
      T.textContent=cap+' in progress'+dir+' - the server is switching; this can take several minutes';
      T.style.color=C.amber;
    } else {
      T.textContent=cap+' in progress'+dir+(info.sinceAgo?(' - since '+info.sinceAgo):'');
      T.style.color=C.amber;
    }
    L1.textContent=info.phase||info.lastLine||'';   // M8: milestone/progress phase wins over the raw last line
    L2.textContent='Charts keep sampling; they resume when the new backend answers on port 8081.';
    // Wave B S6: remote/local in-flight split during a handoff. GC's worker publishes
    // remoteSplit.remote when the engine's in_flight can be split by origin; otherwise
    // the TOTAL + today's remote volume is the context (absent until the first probe).
    if(info.remoteSplit){
      var rs=info.remoteSplit, t='in flight '+(rs.total!=null?rs.total:'-');
      if(rs.remote!=null) t+=' (remote '+rs.remote+')';
      else if(rs.remoteToday!=null) t+=' (remote today '+rs.remoteToday+')';
      L2.textContent+='  -  '+t;
    }
    return;
  }
  if(!ok){
    T.textContent='Server is NOT RESPONDING (127.0.0.1:8081, last mode: '+(S.mode||'?')+')';
    T.style.color=C.red;
    L1.textContent='Use the tray menu to start it, or check the launcher terminal.';
    L2.textContent='';
    return;
  }
  T.textContent='Basalt '+(S.engine||'?')+'  -  '+(S.model||'?')+'  -  '+(S.loaded?'loaded':'not loaded')+
    (S.mode==='strata'?'  -  Strata variant':'');
  var r=S.rates||{}, m=S.mem||{}, a=S.act||{}, ct=S.counts||{};
  var l1='decode '+fN(r.decode)+' t/s  -  prefill '+fN(r.prefill)+' t/s  -  acc '+fN(r.acc)+'%  -  cache hit '+fN(r.hit)+'%  -  '+
    'RAM '+fN(m.ramUsed)+'/'+fN(m.ramTotal)+' GiB  -  VRAM '+fN(m.vramUsed)+'/'+fN(m.vramTotal)+' GiB';
  if(r.expertHit!=null) l1+='  -  expert cache '+fN(r.expertHit)+'%';
  var th=S.thermal||null;   // M10: GPU temp/power (null on GPU-less hosts)
  if(th){ if(th.gpuTempC!=null) l1+='  -  GPU '+fN(th.gpuTempC)+' C'; if(th.gpuPowerW!=null) l1+=' / '+fN(th.gpuPowerW)+' W'; }
  L1.textContent=l1;
  L2.textContent='requests '+(a.requests!=null?a.requests:'-')+'  -  last request '+(a.lastRequestAgo||'-')+
    '  -  serving '+(a.serving!=null?a.serving:'-')+', queued '+(a.queued!=null?a.queued:'-')+
    '  -  gaps today '+(ct.gapToday!=null?ct.gapToday:'-')+'  -  RAM alerts '+(ct.ramToday!=null?ct.ramToday:'-');
}
function renderDaily(S){
  var row=$('dlRow'); row.innerHTML='';
  /* the daily shape can arrive as a bare object when the history holds ONE day
     (a 1-element array unrolls through the host's pipeline) - normalize first. */
  var raw=(S&&S.daily)||[];
  var d=(Array.isArray(raw)?raw:[raw]).slice(0,7).reverse();   // contract: newest-first; show oldest left
  if(!d.length){ row.innerHTML='<span style="font-size:11px;color:var(--muted)">no daily history yet</span>'; return; }
  var max=1,i; for(i=0;i<d.length;i++) if((d[i].gaps||0)>max) max=d[i].gaps;
  var dte=new Date(), tstr=dte.getFullYear()+'-'+('0'+(dte.getMonth()+1)).slice(-2)+'-'+('0'+dte.getDate()).slice(-2);
  for(i=0;i<d.length;i++){
    var e=d[i], isToday=e.date===tstr;
    var h=Math.max(3,Math.round(26*(e.gaps||0)/max));
    var el=document.createElement('div'); el.className='dc'+(isToday?' today':'');
    var mmdd=(e.date||'').slice(5).replace('-','/');
    el.innerHTML='<div class="dbw"><div class="db" style="height:'+h+'px;opacity:'+(isToday?1:(0.45+0.5*(i+1)/d.length))+'"></div></div>'+
      '<div class="dd">'+(isToday?'today':mmdd)+'</div>'+
      '<div class="dn">'+(e.gaps!=null?e.gaps:'-')+'</div>'+
      (e.decodeAvg!=null?'<div class="da">'+fN(e.decodeAvg)+' t/s</div>':'')+
      /* per-day spend/save (2026-12-16): local energy cost + the saved figure against
         the selected hosted model; the cloud equivalent rides the tooltip. '-' per
         null field, never 0. */
      ((e.localEur!=null||e.cloudEur!=null)?'<div class="ds">spend '+(e.localEur!=null?eur(e.localEur):'-')+'</div>':'')+
      (e.savedEur!=null?'<div class="dv '+(e.savedEur>=0?'pos':'neg')+'">'+(e.savedEur>=0?'save ':'')+eur(e.savedEur)+'</div>':'');
    el.title=(e.cloudEur!=null)?('cloud equivalent '+eur(e.cloudEur)+' ('+(e.tokOutM!=null?e.tokOutM:'-')+'M completion tokens estimated at the selected model\'s rates) - local '+eur(e.localEur)):'per-day cost pending';
    row.appendChild(el);
  }
}
/* ============ daily digest (quickwins W3 #26) ============ */
/* The worker composes YESTERDAY's digest once daily after 00:30 (marker-latched,
   survives restarts) and it arrives as its OWN message type ({type:'digest'} -
   the state push enumerates its fields explicitly; web\CONTRACT.md). null =
   pending before the first composition: render the pending line, never throw.
   Every field may individually be null (a day without data) -> '-' per field. */
function renderDigest(){
  var el=$('dlDigest'); if(!el) return;
  var g=window.__digest||null;
  if(!g){
    el.className='dld pending';
    el.textContent='yesterday: digest pending - the worker composes it once daily after 00:30';
    return;
  }
  var b=['yesterday '+(g.date||'?')];
  b.push('uptime '+(g.uptimePct!=null?(+g.uptimePct).toFixed(1)+'%':'-'));
  b.push('gaps '+(g.gaps!=null?g.gaps:'-'));
  if(g.decodeAvg!=null) b.push('decode '+g.decodeAvg+' t/s');
  if(g.prefillAvg!=null) b.push('prefill '+g.prefillAvg+' t/s');
  if(g.tokOutM!=null) b.push(g.tokOutM+'M tokens');
  if(g.energyWh!=null) b.push('GPU '+(+g.energyWh).toFixed(0)+' Wh'+(g.energyEur!=null?' ('+eur(g.energyEur)+')':''));
  if(g.savedEur!=null) b.push('saved '+eur(g.savedEur)+(g.cloudEur!=null?' vs cloud '+eur(g.cloudEur):' vs cloud -'));
  b.push('alerts '+(g.alerts!=null?g.alerts:'-'));
  b.push('gates '+(g.gates!=null?g.gates:'-'));
  if(g.bursts!=null&&g.bursts>0) b.push('bursts '+g.bursts);
  if(g.engineUpdate&&g.engineUpdate.latest) b.push('engine '+g.engineUpdate.latest+(g.engineUpdate.available?' available':''));
  el.className='dld';
  el.textContent=b.join('  \u00b7  ');
}
function renderCounts(S){
  var ct=(S&&S.counts)||{};
  $('tlCounts').innerHTML='decode-gap warnings today: <strong>'+(ct.gapToday!=null?ct.gapToday:'-')+
    '</strong>&nbsp;&nbsp;&nbsp;RAM alerts today: <strong>'+(ct.ramToday!=null?ct.ramToday:'-')+'</strong>';
}

/* ============ remote access (Wave A) ============ */
var GWCHIP={working:['#1c6c4e','#e0fbef','WORKING'],degraded:['#926a14','#fef3cd','DEGRADED'],
  down:['#962a30','#fee2e2','DOWN'],off:['#2a2e40','#98a0b4','OFF']};
function gwFlag(v,okTxt,badTxt,unkTxt){
  if(v===null||v===undefined) return unkTxt||'?';
  return v?okTxt:badTxt;
}
function renderGateway(S){
  var g=(S&&S.gateway)||null;
  var chip=$('gwChip'), addr=$('gwAddr'), sub=$('gwSub');
  if(!g||!g.verdict){
    /* null until the worker's first gateway probe - never throw, render pending */
    chip.textContent='PENDING'; chip.style.background='#2a2e40'; chip.style.color='#98a0b4';
    chip.title='waiting for the first gateway probe';
    addr.textContent='';
    sub.textContent='waiting for the first gateway probe (worker slow cadence)';
    return;
  }
  var cp=GWCHIP[g.verdict]||GWCHIP.off;
  chip.textContent=cp[2]; chip.style.background=cp[0]; chip.style.color=cp[1];
  chip.title=g.detail||cp[2];
  var ga=g.ip||g.liveIp; addr.textContent=(ga?ga+':'+(g.port||8443):'');
  var parts=[
    'caddy '+gwFlag(g.caddyUp,'up','DOWN'),
    'tailscale '+gwFlag(g.tailscaleUp,'up','DOWN'),
    'token '+gwFlag(g.tokenOk,'ok','MISSING'),
    'scope '+gwFlag(g.scopeOk,'tailscale-only','BROAD/WRONG'),
    'backend '+gwFlag(g.backendOk,'ok','DOWN')];
  if(g.ipDrift) parts.push('IP DRIFT');
  sub.textContent=parts.join('  -  ')+(g.detail?('  |  '+g.detail):'');
}
$('gwRestart').addEventListener('click',function(){
  cmd('restartGateway');
  if(!WV||MOCK){ var b=$('gwRestart'); b.classList.add('flash'); setTimeout(function(){b.classList.remove('flash');},280); }
});
$('gwToggle').addEventListener('click',function(){
  cmd('toggleRemote');
  if(!WV||MOCK){ var b=$('gwToggle'); b.classList.add('flash'); setTimeout(function(){b.classList.remove('flash');},280); }
});

/* Wave B (S1+S2+S4+S5): the analytics/peers sub-line, the sustained-alert line and
   the remote on/off toggle. Runs independently of the verdict chip: gatewayAccess/
   gatewayPeers/gatewayAlert are null until the worker's first probe, and the toggle
   label comes from remoteWanted (always a bool). Never throws, renders '-'. */
function renderGatewayExtras(S){
  S=S||{};
  var stats=$('gwStats'), bits=[];
  var ga=S.gatewayAccess||null;
  if(ga){
    var l='today: remote '+(ga.remoteToday!=null?ga.remoteToday:'-')+'  -  local '+(ga.localToday!=null?ga.localToday:'-')+
      '  -  unauth 401s '+(ga.unauth401!=null?ga.unauth401:'-');
    if(ga.lastRemoteAgo) l+='  -  last remote '+ga.lastRemoteAgo;
    bits.push(l);
    if(ga.remoteInFlight!=null) bits.push('in flight (remote) '+ga.remoteInFlight);
  } else bits.push('today: - (analytics pending)');
  var gp=S.gatewayPeers;
  if(gp&&gp.length){
    var ps=[];
    for(var i=0;i<gp.length;i++){ var p=gp[i]||{}; var dn=(''+(p.dnsName||'?')).split('.')[0];
      ps.push(dn+' '+(p.online?'online':(p.online===false?'offline':'?'))); }
    bits.push('peers: '+ps.join(', '));
  } else if(gp) bits.push('peers: none');
  else bits.push('peers: -');
  var txt=bits.join('   |   ');
  var al=S.gatewayAlert||null;
  if(al){ stats.className='rlsub alert'; stats.textContent='ALERT: '+al+'   |   '+txt; }
  else { stats.className='rlsub'; stats.textContent=txt; }
  /* S4: the toggle button mirrors the intent flag (remoteWanted, always a bool) */
  var tb=$('gwToggle');
  if(S.remoteWanted===false){
    tb.textContent='Remote access: on';
    tb.title='Start caddy via autostart.vbs (the only supported start path)';
  } else {
    tb.textContent='Remote access: off';
    tb.title='Stop caddy on purpose - the gateway probe then reports OFF (a first-class state)';
  }
}

/* ============ suspend / resume memory (2026-12-29) ============ */
/* The host owns the op (modules\suspend.ps1): the button only mirrors the
   state + sends toggleSuspend. suspend = {active, at, mode, engineWasUp,
   voiceWasUp, overlayWasVisible, reclaimedGiB} - the host ALWAYS sends a
   normalized hashtable, but the null guard keeps a pre-first-push render
   honest ('···' pending, never throws). */
function renderSuspend(S){
  var sp=(S&&S.suspend)||null;
  var chip=$('susChip'), sub=$('susSub'), btn=$('susToggle');
  if(!chip||!sub||!btn) return;
  if(!sp){
    chip.textContent='···'; chip.style.background='#2a2e40'; chip.style.color='#98a0b4';
    chip.title=''; sub.textContent='waiting for the first state push';
    btn.textContent='Suspend memory';
    btn.title='stop the engine + the voice sidecar and reclaim their RAM/VRAM - resume restores the last state';
    return;
  }
  if(sp.active){
    chip.textContent='SUSPENDED'; chip.style.background='#926a14'; chip.style.color='#fef3cd';
    chip.title='engine + voice sidecar stopped on purpose - memory reclaimed';
    var what=[];
    if(sp.engineWasUp) what.push((sp.mode==='strata'?'Strata':'the engine')+' was running');
    if(sp.voiceWasUp) what.push('the voice sidecar was running');
    if(sp.overlayWasVisible) what.push('the overlay was visible');
    var bits=[];
    if(sp.at) bits.push('suspended '+sp.at);
    bits.push(what.length?what.join('  -  '):'nothing was running at suspend');
    if(sp.reclaimedGiB!=null) bits.push('~'+sp.reclaimedGiB+' GiB reclaimed');
    bits.push('resume restores the last state');
    sub.textContent=bits.join('  -  ');
    btn.textContent='Resume - restore last state';
    btn.title='restart what was running when you suspended';
  } else {
    chip.textContent='ACTIVE'; chip.style.background='#1c6c4e'; chip.style.color='#e0fbef';
    chip.title='engine + voice memory is in use';
    var mem=(S&&S.mem)||null;
    var use=(mem&&mem.ramUsed!=null)?(' ('+mem.ramUsed+' GiB RAM in use now)'):'';
    sub.textContent='Suspend stops the engine + the voice sidecar and reclaims their RAM/VRAM'+use+
      '. The companion itself keeps running; resume restores the last state.';
    btn.textContent='Suspend memory';
    btn.title='stop the engine + the voice sidecar and reclaim their RAM/VRAM - resume restores the last state';
  }
}
$('susToggle').addEventListener('click',function(){
  cmd('toggleSuspend');
  if(!WV||MOCK){ var b=$('susToggle'); b.classList.add('flash'); setTimeout(function(){b.classList.remove('flash');},280); }
});

/* ============ cloud vs local cost (2026-12-16) ============ */
/* The host composes the comparison (modules\cost.ps1 pure functions + the worker's
   today-GPU-energy integration); this only renders + sends the two cmds back.
   c = S.cost is null until the first successful composition -> pending state. */
var costSelKey = null;   /* rebuild the <select> only when the model list changes */
function cmdObj(o){ if(WV && !MOCK){ try{ WV.postMessage(o); }catch(e){} } }
function eur(v,d){ if(v===null||v===undefined||isNaN(v)) return '-'; return '\u20ac'+(+v).toFixed(d===undefined?2:d); }
function renderCost(S){
  var c=(S&&S.cost)||null;
  var bench=$('costBench');
  var ids=['costCloud','costLocal','costSaved'];
  if(!c||!c.selectedModel){
    bench.textContent='waiting for the first state push (the host composes the comparison)…';
    ids.forEach(function(id){ var el=$(id); el.textContent='-'; el.className='clv'; });
    $('costCloudX').textContent=''; $('costLocalX').textContent=''; $('costSavedX').textContent='';
    $('costSrc').textContent='';
    return;
  }
  var m=c.selectedModel, st=c.settings||{};
  /* selector: rebuild only when the model list changes; never steal the user's focus */
  var sel=$('costModel');
  var key=(c.models||[]).map(function(x){return x.id;}).join(',');
  if(key!==costSelKey){
    costSelKey=key;
    sel.innerHTML='';
    (c.models||[]).forEach(function(x){
      var o=document.createElement('option');
      o.value=x.id;
      o.textContent=x.provider+' \u2014 '+x.name+'  ($'+x.inUsd+' / $'+x.outUsd+' per 1M)';
      sel.appendChild(o);
    });
  }
  if(document.activeElement!==sel) sel.value=m.id;
  bench.textContent=m.name+' \u2014 '+m.benchmark+' ('+m.source+', '+m.asOf+') \u2014 $'+m.inUsd+' in / $'+m.outUsd+' out per 1M tokens';
  /* cloud cell */
  var cloudEl=$('costCloud');
  cloudEl.textContent=eur(c.cloudDailyEur); cloudEl.className='clv';
  $('costCloudX').textContent=(st.dailyTokensM!=null?st.dailyTokensM:'-')+'M tok/day assumed \u00b7 '+
    Math.round((st.mixInShare||0)*100)+'% in / '+Math.round((1-(st.mixInShare||0))*100)+'% out \u00b7 '+
    (c.cloudDailyUsd!=null?('$'+(+c.cloudDailyUsd).toFixed(2)+'/day'):'')+(st.fxUsdEur!=null?(' \u00b7 USD\u2192EUR '+st.fxUsdEur):'');
  /* local cell (GPU energy: measured today + 24 h projection) */
  var localEl=$('costLocal');
  if(c.localDailyEur!=null){
    localEl.textContent=eur(c.localDailyEur); localEl.className='clv';
    var lx='24 h @ avg '+(c.avgGpuW!=null?(+c.avgGpuW).toFixed(1):'-')+' W';
    if(c.energyTodayWh!=null) lx+=' \u00b7 measured today '+(+c.energyTodayWh).toFixed(0)+' Wh ('+eur(c.energyTodayEur)+')';
    if(c.currentGpuW!=null) lx+=' \u00b7 now '+(+c.currentGpuW).toFixed(0)+' W';
    $('costLocalX').textContent=lx;
  } else {
    localEl.textContent='-'; localEl.className='clv';
    $('costLocalX').textContent='power measurement pending (worker slow cadence ~60 s)';
  }
  /* saved cell */
  var savedEl=$('costSaved');
  if(c.savedDailyEur!=null){
    savedEl.textContent=eur(c.savedDailyEur);
    savedEl.className='clv '+(c.savedDailyEur>=0?'pos':'neg');
    $('costSavedX').textContent=(c.savedDailyEur>=0)
      ? ('\u2248 '+eur(c.savedMonthlyEur!=null?c.savedMonthlyEur:c.savedDailyEur*30.4,0)+' /month (30.4 d)')
      : ('the hosted API costs '+eur(-c.savedDailyEur)+'/day LESS at these assumptions');
  } else {
    savedEl.textContent='-'; savedEl.className='clv';
    $('costSavedX').textContent='';
  }
  /* assumption inputs: mirror state, never overwrite while focused */
  var t=$('costTokens'), k=$('costKwh'), fx=$('costFx');
  if(document.activeElement!==t && st.dailyTokensM!=null) t.value=st.dailyTokensM;
  if(document.activeElement!==k && st.kwhRateEur!=null) k.value=st.kwhRateEur;
  if(document.activeElement!==fx && st.fxUsdEur!=null) fx.value=st.fxUsdEur;
  $('costSrc').textContent='curated 2026-12 from the providers\u2019 pricing pages + the SWE-bench leaderboards '+
    '(swebench.com, llm-stats.com, benchlm.ai, alye.ai) \u2014 refresh modules\\cost.ps1. Local side: GPU energy only '+
    '(nvidia-smi), NL default tariff incl. energy tax + VAT.';
}
$('costModel').addEventListener('change',function(){
  var sel=$('costModel');
  if(sel.value) cmdObj({type:'cmd',cmd:'setCloudModel',model:sel.value});
});
[['costTokens','dailyTokensM'],['costKwh','kwhRateEur'],['costFx','fxUsdEur']].forEach(function(pair){
  $(pair[0]).addEventListener('change',function(){
    var v=parseFloat(this.value);
    if(isNaN(v)) return;
    var payload={type:'cmd',cmd:'setCost'};
    payload[pair[1]]=v;
    cmdObj(payload);
  });
});

/* ============ state plumbing ============ */
window.__S=null;
window.__digest=null;
function renderAll(){
  var S=window.__S;
  renderHead(S); renderCounts(S); renderDaily(S); renderDigest(); renderGateway(S); renderGatewayExtras(S); renderSuspend(S); renderCost(S);
  charts.forEach(drawChart);
  drawTimeline();
}
if(WV && !MOCK){
  WV.addEventListener('message',function(e){
    var s=e.data; if(!s) return;
    if(s.type==='state'){ window.__S=s; renderAll(); }
    else if(s.type==='digest'){ window.__digest=(s.digest||null); renderDigest(); }
  });
  cmd('refresh');
}

/* ============ mock feed ============ */
/* Virtual clock: if the page is opened just after midnight, "today" would have
   no history; offset the mock clock so the day always looks realistically aged. */
var mid0D=new Date(); mid0D.setHours(0,0,0,0);
var MID0=Math.floor(mid0D.getTime()/1000);
var OFF=Math.max(0, MID0+5*3600+720-Math.floor(Date.now()/1000));
function vnow(){ return Math.floor(Date.now()/1000)+OFF; }
function preAt(i){ var m=i%17;
  return m===1?381.2:m===2?450.2:m===3?441.4:m===4?419.8:m===5?372.6:null; }
function mockState(){
  var now=vnow();
  var mid=MID0;
  var samples=[], i, iv;
  for(i=0;i<400;i++){
    iv=i-(400-1);
    var dec=238+30*Math.sin((i)*0.045)+9*Math.sin(i*0.16)+(Math.random()*8-4);
    if(Math.random()<0.035) dec*=0.7; dec=Math.max(60,dec);
    samples.push({ts:now+iv*10,
      decode:+dec.toFixed(1), prefill:preAt(i),
      acc:+Math.min(100,Math.max(0,66+4*Math.sin(i*0.033)+Math.random()*3-1.5)).toFixed(1),
      hit:+Math.min(100,92.6+2.6*Math.sin(i*0.024)+Math.random()*2-1).toFixed(1),
      ram:+(40.6+1.2*Math.sin(i*0.0105)+Math.random()*0.5-0.25).toFixed(1),
      ramTotal:63.8,
      vram:+(14.22+0.13*Math.sin(i*0.077)+Math.random()*0.04).toFixed(2),
      vramTotal:15.9, gpu:0});
  }
  // gap events: burst A ~3 h ago, burst B ~20 min ago, plus scatter (~90 total)
  var gap=[];
  var bA=Math.max(mid+600, now-3*3600), bB=Math.max(mid+300, now-20*60), k;
  for(k=0;k<35;k++) gap.push(Math.floor(bA+Math.random()*1300));
  for(k=0;k<33;k++) gap.push(Math.floor(bB+Math.random()*700));
  for(k=0;k<22;k++) gap.push(Math.floor(mid+300+Math.random()*(now-mid-600>0?now-mid-600:3600)));
  gap.sort(function(a,b){return a-b;});
  var ramEv=[Math.min(Math.max(mid+400,now-7*3600),now-60), Math.max(mid+300,now-3*3600+650)];
  ramEv.sort(function(a,b){return a-b;});
  var daily=[], dd;
  var hist=[412,203,588,64,301,394];
  for(i=6;i>=0;i--){
    dd=new Date(mid*1000-i*86400000);
    var ds=dd.getFullYear()+'-'+('0'+(dd.getMonth()+1)).slice(-2)+'-'+('0'+dd.getDate()).slice(-2);
    /* per-day cost fields (2026-12-16): same composition the host does -
       local = energy x 0.34/kWh; cloud = (tokOut/0.15) x 6.4 x 0.85 (Opus 5.5);
       saved = cloud - local (the today cell is a partial day). */
    var mWh=(i===0)?520:(880+((i*377)%520));
    var mTok=(i===0)?0.42:(1.1+((i*131)%80)/100);
    var mLoc=Math.round(mWh/1000*0.34*10000)/10000;
    var mClo=Math.round((mTok/0.15)*6.4*0.85*10000)/10000;
    daily.unshift({date:ds, gaps:i===0?gap.length:hist[6-i], ram:(i===3?1:0),
      decodeAvg:(i===1||i===4)?null:+(235+Math.random()*14).toFixed(1),
      energyWh:mWh, tokOutM:mTok, localEur:mLoc, cloudEur:mClo,
      savedEur:Math.round((mClo-mLoc)*10000)/10000});
  }
  var lastS=samples[samples.length-1];
  /* cost comparison (2026-12-16): realistic synthetic block - the same numbers the
     host composes (73.5 W avg over 11.05 covered h = 812 Wh today; 24 h projection
     1764 Wh = EUR 0.60 at EUR 0.34/kWh; Claude Opus 5.5 at 20M tok/day = $128 = EUR 108.80) */
  var cost={
    models:[
      {id:'claude-opus-5.5', provider:'Anthropic', name:'Claude Opus 5.5', benchmark:'SWE-bench Verified leader (~96%)', source:'swebench.com', asOf:'2026-12', inUsd:4, outUsd:20},
      {id:'gemini-4-carbon', provider:'Google', name:'Gemini 4 Carbon', benchmark:'Gemini 4 flagship tier', source:'ai.google.dev', asOf:'2026-12', inUsd:4, outUsd:20},
      {id:'gpt-5.5', provider:'OpenAI', name:'GPT-5.5', benchmark:'OpenAI flagship', source:'developers.openai.com', asOf:'2026-12', inUsd:5, outUsd:30},
      {id:'grok-4.7', provider:'xAI', name:'Grok 4.7', benchmark:'xAI flagship', source:'docs.x.ai', asOf:'2026-12', inUsd:2, outUsd:6}],
    selectedModel:{id:'claude-opus-5.5', provider:'Anthropic', name:'Claude Opus 5.5', benchmark:'SWE-bench Verified leader (~96%)', source:'swebench.com', asOf:'2026-12', inUsd:4, outUsd:20},
    settings:{selectedModel:'claude-opus-5.5', kwhRateEur:0.34, fxUsdEur:0.85, dailyTokensM:20, mixInShare:0.85},
    cloudDailyUsd:128, cloudDailyEur:108.8,
    energyTodayWh:812.18, energyTodayEur:0.2761, avgGpuW:73.5, coveredHours:11.05, powerSamples:3978,
    proj24Wh:1764, localDailyEur:0.5998, savedDailyEur:108.2002, savedMonthlyEur:3289.29,
    currentGpuW:lastS?214.7:null};
  return {type:'state', seq:1, ts:vts(),
    health:'yellow', healthWhy:'engine gaps: 33 in last 10 min (last 118.4 ms, cause cpu_offload)',
    mode:'basalt', backend:'Basalt', engine:'0.7.3', model:'Qwen4-35B-A3B',
    loaded:true, loading:false, op:null, opInfo:null,
    rates:{decode:lastS.decode, prefill:450.2, acc:lastS.acc, hit:lastS.hit, expertHit:lastS.hit},
    mem:{ramUsed:lastS.ram, ramTotal:63.8, vramUsed:lastS.vram, vramTotal:15.9, gpu:0},
    thermal:{gpuTempC:66.4, gpuPowerW:214.7},
    act:{requests:2774, serving:4, queued:0, inFlight:0, lastRequestAgo:'4m ago'},
    counts:{gapToday:gap.length, ramToday:ramEv.length},
    kv:{backend:'basalt',modelLabel:'Qwen4-35B-A3B abliterated (NVFP4, uncensored)',kv:'int8',ctx:'1048576',resident:'auto'},
    gateway:{verdict:'working',detail:'caddy up, tailscale up, token ok, bind 100.x.y.z:8443',
      caddyUp:true,scopeOk:true,tokenOk:true,tailscaleUp:true,ipDrift:false,backendOk:true,
      ip:'100.x.y.z',port:8443},
    gatewayAccess:{remoteToday:36, localToday:128, unauth401:2, lastRemoteAgo:'12m ago', remoteInFlight:null},
    gatewayPeers:[{dnsName:'peer-01.example.ts.net.', online:true, lastSeen:null}],
    gatewayAlert:null,
    remoteWanted:true,
    suspend:{active:false,at:null,mode:'basalt',engineWasUp:true,voiceWasUp:false,overlayWasVisible:false,reclaimedGiB:null},
    cost:cost,
    samples:samples, gapEvents:gap, ramEvents:ramEv, daily:daily};
}
function vts(){ return new Date(vnow()*1000).toLocaleString('sv-SE'); }
function mockTick(S){
  var i=S.seq;
  var last=S.samples[S.samples.length-1];
  var dec=238+30*Math.sin(i*0.045)+9*Math.sin(i*0.16)+(Math.random()*8-4);
  if(Math.random()<0.03) dec*=0.7; dec=Math.max(60,dec);
  S.samples.push({ts:vnow(),
    decode:+dec.toFixed(1), prefill:preAt(i),
    acc:+Math.min(100,66+4*Math.sin(i*0.033)+Math.random()*3-1.5).toFixed(1),
    hit:+Math.min(100,92.6+2.6*Math.sin(i*0.024)+Math.random()*2-1).toFixed(1),
    ram:+(40.6+1.2*Math.sin(i*0.0105)+Math.random()*0.5-0.25).toFixed(1),
    ramTotal:63.8, vram:+(14.22+0.13*Math.sin(i*0.077)+Math.random()*0.04).toFixed(2),
    vramTotal:15.9, gpu:0});
  if(S.samples.length>400) S.samples=S.samples.slice(-400);
  if(Math.random()<0.06){ S.gapEvents.push(vnow()); S.counts.gapToday++; S.daily[S.daily.length-1].gaps++; }
  if(Math.random()<0.02) S.act.requests++;
  S.rates.decode=+dec.toFixed(1);
  S.seq++;
  S.ts=vts();
}

if(MOCK){
  var MS=mockState();
  // debug overrides for branch checks: ?mock=1&health=red&op=handoff&mode=strata&gw=down
  if(QS.get('health')) MS.health=QS.get('health');
  if(QS.get('mode')) { MS.mode=QS.get('mode'); MS.backend=MS.mode==='strata'?'Strata':'Basalt'; }
  if(QS.get('op')) { MS.op={kind:QS.get('op')}; MS.opInfo={kind:QS.get('op'),direction:'ToStrata',
      phase:'strata engine load', lastLine:'llama_engine: offloading 40/96 expert tensors to CPU (cpu_offload=auto)', sinceAgo:'3m'}; }
  if(QS.get('gw')) { MS.gateway.verdict=QS.get('gw'); MS.gateway.detail='(mock '+QS.get('gw')+' branch)'; }
  if(QS.get('gw')==='pending') MS.gateway=null;
  // Wave B branch checks: ?gwalert=<text>, ?peers=none|offline, ?nowanted=1, ?ga=pending
  if(QS.get('gwalert')) MS.gatewayAlert=QS.get('gwalert');
  if(QS.get('peers')==='none') MS.gatewayPeers=[];
  if(QS.get('peers')==='offline'&&MS.gatewayPeers.length) MS.gatewayPeers[0].online=false;
  if(QS.get('nowanted')) MS.remoteWanted=false;
  if(QS.get('ga')==='pending'){ MS.gatewayAccess=null; MS.gatewayPeers=null; MS.remoteWanted=true; }
  if(QS.get('op')) { MS.opInfo.remoteSplit={total:1,remote:null,remoteToday:36}; }
  window.__S=MS; renderAll();
  /* daily digest (quickwins W3 #26): a realistic synthetic block - the same
     fields the worker composes; ?digest=pending shows the pre-first-
     composition state. The mock arrives via window.__digest exactly like the
     {type:'digest'} host message does. */
  var yd=new Date(); yd.setDate(yd.getDate()-1);
  window.__digest={date:yd.getFullYear()+'-'+('0'+(yd.getMonth()+1)).slice(-2)+'-'+('0'+yd.getDate()).slice(-2),
    composedAt:vts(), uptimePct:96.4, gaps:394, decodeAvg:241.3, prefillAvg:452.8,
    tokOutM:1.42, energyWh:880.4, energyEur:0.2993, cloudEur:54.4, savedEur:54.1007,
    alerts:1, gates:2, bursts:1,
    engineUpdate:{installed:'0.11.0', latest:'0.12.0', available:true},
    savedLine:'Yesterday: saved EUR 54.1, 394 gaps, 1 alert, 2 gate holds, 1 burst'};
  if(QS.get('digest')==='pending') window.__digest=null;
  if(QS.get('digest')==='nulls'&&window.__digest){
    /* the null-field tolerance branch: a data-less day leaves every data
       field null - the renderer must show '-' per field, never throw. */
    window.__digest.uptimePct=null; window.__digest.gaps=null; window.__digest.decodeAvg=null;
    window.__digest.prefillAvg=null; window.__digest.tokOutM=null; window.__digest.energyWh=null;
    window.__digest.energyEur=null; window.__digest.savedEur=null; window.__digest.cloudEur=null;
    window.__digest.alerts=null; window.__digest.gates=null; window.__digest.engineUpdate=null;
  }
  renderDigest();
  if(QS.get('hx')){ charts[0].mx=+QS.get('hx'); charts[0].my=40; drawChart(charts[0]); }
  if(QS.get('tx')) tlHover(+QS.get('tx'), +(QS.get('ty')||30));
  setInterval(function(){ mockTick(MS); renderAll(); },1000);
} else if(!WV){
  // plain browser without mock: graceful idle state
  $('hTitle').textContent='Basalt companion  -  waiting for state…';
  renderHead({health:'green'}); renderCounts({}); renderGateway({}); renderGatewayExtras({}); renderCost({}); charts.forEach(drawChart); drawTimeline();
}
})();
