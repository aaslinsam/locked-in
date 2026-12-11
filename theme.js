// Locked In shared chrome: theme switch, app bar (icon nav + streak/level chips on signed-in pages), feedback tab, scroll reveals, toasts.
(function(){
  var root=document.documentElement;
  try{if(localStorage.getItem('sb-theme')==='dark')root.dataset.theme='dark'}catch(e){}
  var MASCOT='<svg viewBox="0 0 64 64" aria-hidden="true"><path d="M32 30c-2-9-9-15-18-14 1 9 8 15 18 14z" fill="#0FB866"/><path d="M32 30c2-11 10-17 20-16-1 10-9 17-20 16z" fill="#4BD893"/><path d="M32 31v-7" stroke="#0FB866" stroke-width="3" stroke-linecap="round"/><path d="M15 32h34l-4 24a4 4 0 0 1-4 3H23a4 4 0 0 1-4-3z" fill="#E08A5E"/><rect x="13" y="29" width="38" height="7" rx="3.5" fill="#F0A57C"/><circle cx="26" cy="44" r="2.3" fill="#2A303C"/><circle cx="38" cy="44" r="2.3" fill="#2A303C"/><path d="M28 49q4 3.5 8 0" stroke="#2A303C" stroke-width="2.2" fill="none" stroke-linecap="round"/><circle cx="21.5" cy="48" r="2.2" fill="#F4A3A3" opacity=".75"/><circle cx="42.5" cy="48" r="2.2" fill="#F4A3A3" opacity=".75"/></svg>';
  var I=function(d){return '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">'+d+'</svg>'};
  var SUN=I('<circle cx="12" cy="12" r="4.5"/><path d="M12 2v2M12 20v2M4.9 4.9l1.4 1.4M17.7 17.7l1.4 1.4M2 12h2M20 12h2M4.9 19.1l1.4-1.4M17.7 6.3l1.4-1.4"/>');
  var MOON=I('<path d="M21 12.8A9 9 0 1 1 11.2 3a7 7 0 0 0 9.8 9.8z"/>');
  var NAV=[['app.html','Home',I('<path d="M3 11l9-7 9 7"/><path d="M5 10v10h14V10"/><path d="M10 20v-6h4v6"/>')],
    ['couple.html','Together',I('<circle cx="8" cy="8" r="3"/><circle cx="16.5" cy="8" r="3"/><path d="M2.5 20c.5-3.5 2.8-5.5 5.5-5.5s5 2 5.5 5.5M11 20c.5-3.5 2.8-5.5 5.5-5.5s5 2 5.5 5.5"/>')],
    ['friends.html','Friends',I('<circle cx="12" cy="8" r="4"/><path d="M4 21c.8-4 4-6.5 8-6.5s7.2 2.5 8 6.5"/><path d="M19 3v4M17 5h4"/>')],
    ['leaderboard.html','Ranking',I('<path d="M8 21h8M12 17v4M7 4h10v5a5 5 0 0 1-10 0z"/><path d="M7 6H4a3 3 0 0 0 3 4M17 6h3a3 3 0 0 1-3 4"/>')],
    ['settings.html','Settings',I('<circle cx="12" cy="12" r="3"/><path d="M19.4 15a1.7 1.7 0 0 0 .3 1.8l.1.1a2 2 0 1 1-2.8 2.8l-.1-.1a1.7 1.7 0 0 0-1.8-.3 1.7 1.7 0 0 0-1 1.5V21a2 2 0 1 1-4 0v-.1a1.7 1.7 0 0 0-1.1-1.5 1.7 1.7 0 0 0-1.8.3l-.1.1a2 2 0 1 1-2.8-2.8l.1-.1a1.7 1.7 0 0 0 .3-1.8 1.7 1.7 0 0 0-1.5-1H3a2 2 0 1 1 0-4h.1a1.7 1.7 0 0 0 1.5-1.1 1.7 1.7 0 0 0-.3-1.8l-.1-.1a2 2 0 1 1 2.8-2.8l.1.1a1.7 1.7 0 0 0 1.8.3H9a1.7 1.7 0 0 0 1-1.5V3a2 2 0 1 1 4 0v.1a1.7 1.7 0 0 0 1 1.5 1.7 1.7 0 0 0 1.8-.3l.1-.1a2 2 0 1 1 2.8 2.8l-.1.1a1.7 1.7 0 0 0-.3 1.8V9a1.7 1.7 0 0 0 1.5 1H21a2 2 0 1 1 0 4h-.1a1.7 1.7 0 0 0-1.5 1z"/>')]];
  window.SB_MASCOT=MASCOT;
  function icon(b){var d=root.dataset.theme==='dark';b.innerHTML=d?SUN:MOON;b.setAttribute('aria-label',d?'Switch to light mode':'Switch to dark mode')}
  function mount(){
    var page=location.pathname.split('/').pop()||'index.html',app=NAV.some(function(n){return n[0]===page});
    if(!document.querySelector('.sb-hdr'))document.body.insertAdjacentHTML('afterbegin',
      '<header class="sb-hdr'+(app?'':' simple')+'"><a class="sb-brand" href="'+(app?'app.html':'index.html')+'" aria-label="Locked In home"><span class="bob" style="display:grid">'+MASCOT+'</span><span><b>Locked In</b><small>study together</small></span></a>'+
      (app?'<nav class="sb-nav" aria-label="Main">'+NAV.map(function(n){return '<a href="'+n[0]+'"'+(n[0]===page?' aria-current="page"':'')+(n[0]==='friends.html'?' data-inbox':'')+' title="'+n[1]+'">'+n[2]+'<span>'+n[1]+'</span></a>'}).join('')+'</nav>':'')+
      '<div class="sb-right">'+(app?'<a class="sb-chip" id="sb-streak" href="app.html#streak" hidden title="Day streak"></a><a class="sb-chip" id="sb-level" href="app.html#badges" hidden title="Level and achievements"></a>':'')+'<button class="sb-theme" type="button"></button></div></header>'+
      '<a class="sb-feedback" href="https://github.com/aaslinsam/locked-in/issues" target="_blank" rel="noopener">Feedback</a><div class="sb-toasts" aria-live="polite"></div>');
    var b=document.querySelector('.sb-theme');icon(b);
    b.onclick=function(){if(root.dataset.theme==='dark')delete root.dataset.theme;else root.dataset.theme='dark';try{localStorage.setItem('sb-theme',root.dataset.theme||'light')}catch(e){}icon(b)};
    var io='IntersectionObserver' in window?new IntersectionObserver(function(es){es.forEach(function(e){if(e.isIntersecting){e.target.classList.add('in');io.unobserve(e.target)}})},{threshold:.12}):null;
    document.querySelectorAll('.reveal').forEach(function(el){io?io.observe(el):el.classList.add('in')})}
  // kind: true = error, 'gold' = reward
  window.toast=function(msg,kind){var box=document.querySelector('.sb-toasts');if(!box)return;var t=document.createElement('div');t.className='sb-toast'+(kind===true?' err':kind?' '+kind:'');t.textContent=msg;box.appendChild(t);setTimeout(function(){t.remove()},kind==='gold'?6000:4200)};
  if(document.readyState==='loading')document.addEventListener('DOMContentLoaded',mount);else mount();
})();
