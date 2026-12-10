// Study Buddy shared chrome: theme switch, floating header, feedback tab, scroll reveals, toasts.
(function(){
  var root=document.documentElement;
  try{if(localStorage.getItem('sb-theme')==='light')root.dataset.theme='light'}catch(e){}
  var MASCOT='<svg viewBox="0 0 64 64" aria-hidden="true"><path d="M32 30c-2-9-9-15-18-14 1 9 8 15 18 14z" fill="#05C26A"/><path d="M32 30c2-11 10-17 20-16-1 10-9 17-20 16z" fill="#34D88A"/><path d="M32 31v-7" stroke="#05C26A" stroke-width="3" stroke-linecap="round"/><path d="M15 32h34l-4 24a4 4 0 0 1-4 3H23a4 4 0 0 1-4-3z" fill="#D9936A"/><rect x="13" y="29" width="38" height="7" rx="3.5" fill="#E8A47C"/><circle cx="26" cy="44" r="2.3" fill="#2A303C"/><circle cx="38" cy="44" r="2.3" fill="#2A303C"/><path d="M28 49q4 3.5 8 0" stroke="#2A303C" stroke-width="2.2" fill="none" stroke-linecap="round"/><circle cx="21.5" cy="48" r="2.2" fill="#F4A3A3" opacity=".7"/><circle cx="42.5" cy="48" r="2.2" fill="#F4A3A3" opacity=".7"/></svg>';
  var SUN='<svg width="22" height="22" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" aria-hidden="true"><circle cx="12" cy="12" r="4.5"/><path d="M12 2v2M12 20v2M4.9 4.9l1.4 1.4M17.7 17.7l1.4 1.4M2 12h2M20 12h2M4.9 19.1l1.4-1.4M17.7 6.3l1.4-1.4"/></svg>';
  var MOON='<svg width="22" height="22" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M21 12.8A9 9 0 1 1 11.2 3a7 7 0 0 0 9.8 9.8z"/></svg>';
  window.SB_MASCOT=MASCOT;
  function icon(b){var l=root.dataset.theme==='light';b.innerHTML=l?MOON:SUN;b.setAttribute('aria-label',l?'Switch to dark mode':'Switch to light mode')}
  function mount(){
    if(!document.querySelector('.sb-hdr'))document.body.insertAdjacentHTML('afterbegin','<header class="sb-hdr"><a class="logo bob" href="index.html" aria-label="Study Buddy home">'+MASCOT+'</a><b>Study Buddy</b><button class="sb-theme" type="button"></button></header><a class="sb-feedback" href="https://github.com/aaslinsam/study-tracker/issues" target="_blank" rel="noopener">Feedback</a><div class="sb-toasts" aria-live="polite"></div>');
    var b=document.querySelector('.sb-theme');icon(b);
    b.onclick=function(){if(root.dataset.theme==='light')delete root.dataset.theme;else root.dataset.theme='light';try{localStorage.setItem('sb-theme',root.dataset.theme||'dark')}catch(e){}icon(b)};
    var io='IntersectionObserver' in window?new IntersectionObserver(function(es){es.forEach(function(e){if(e.isIntersecting){e.target.classList.add('in');io.unobserve(e.target)}})},{threshold:.12}):null;
    document.querySelectorAll('.reveal').forEach(function(el){io?io.observe(el):el.classList.add('in')})}
  window.toast=function(msg,err){var box=document.querySelector('.sb-toasts');if(!box)return;var t=document.createElement('div');t.className='sb-toast'+(err?' err':'');t.textContent=msg;box.appendChild(t);setTimeout(function(){t.remove()},4200)};
  if(document.readyState==='loading')document.addEventListener('DOMContentLoaded',mount);else mount();
})();
