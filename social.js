// Locked In shared helpers for signed-in pages: client, sign-in guard that keeps your link, friendly errors,
// unread badge, live invite banner + reminders, share sheet, calendar file, India-time week maths.
(function () {
  var LI = window.LI = {};
  var PAGES = ['app.html', 'friends.html', 'couple.html', 'leaderboard.html'];

  LI.esc = function (s) { var d = document.createElement('div'); d.textContent = s == null ? '' : String(s); return d.innerHTML };
  LI.ea = function (s) { return LI.esc(s).replace(/"/g, '&quot;') };

  // only same-site app pages can be a "next" target, so a crafted link can't bounce people elsewhere
  LI.safeNext = function (n) {
    try { var u = new URL(n, location.href); if (u.origin !== location.origin) return null;
      var p = u.pathname.split('/').pop(); return PAGES.indexOf(p) < 0 ? null : p + u.search + u.hash } catch (e) { return null }
  };
  LI.here = function () { return location.pathname.split('/').pop() + location.search };
  LI.client = function () { return LI.sb || (LI.sb = supabase.createClient(SUPABASE_URL, SUPABASE_ANON_KEY)) };
  LI.requireUser = async function () {
    var sb = LI.client(), s = (await sb.auth.getSession()).data.session;
    if (!s) { location.replace('login.html?next=' + encodeURIComponent(LI.here())); return new Promise(function () {}) }
    LI.me = s.user;
    sb.auth.onAuthStateChange(function (ev) { if (ev === 'SIGNED_OUT') location.replace('login.html') });
    return s.user;
  };
  LI.friendly = function (e) {
    var m = (e && e.message) || String(e);
    if (/Failed to fetch|NetworkError|Load failed/i.test(m)) return 'Can\'t reach the server. Check your connection and try again.';
    if (/Could not find the function|schema cache/i.test(m)) return 'This feature isn\'t set up on the server yet.';
    return m;
  };
  LI.rpc = async function (fn, args) { var r = await LI.client().rpc(fn, args); if (r.error) throw new Error(LI.friendly(r.error)); return r.data };

  // ---- time ----
  LI.when = function (ts, opt) {
    return new Date(ts).toLocaleString([], Object.assign({ weekday: 'short', day: 'numeric', month: 'short', hour: 'numeric', minute: '2-digit' }, opt || {}));
  };
  LI.tz = function () { try { return Intl.DateTimeFormat().resolvedOptions().timeZone || 'Asia/Kolkata' } catch (e) { return 'Asia/Kolkata' } };
  // weekly reset: Monday 00:00 Asia/Kolkata (UTC+5:30, no daylight saving)
  LI.weekStart = function (now) {
    var IST = 330 * 60000, t = new Date((now || Date.now()) + IST), dow = (t.getUTCDay() + 6) % 7;
    return Date.UTC(t.getUTCFullYear(), t.getUTCMonth(), t.getUTCDate() - dow) - IST;
  };
  LI.weekEnd = function (now) { return LI.weekStart(now) + 7 * 864e5 };
  LI.PRESETS = [[25, 5], [30, 10], [50, 10], [60, 15], [90, 20], [120, 20]];  // [focus, break] minutes
  LI.hm = function (min) { min = Math.round(min || 0); var h = Math.floor(min / 60), m = min % 60; return h ? h + 'h' + (m ? ' ' + m + 'm' : '') : m + 'm' };

  // ---- sharing ----
  LI.share = async function (url, text, btn) {
    if (navigator.share) { try { await navigator.share({ title: 'Locked In', text: text, url: url }); return } catch (e) { if (e && e.name === 'AbortError') return } }
    LI.copy(url, btn);
  };
  LI.whatsapp = function (url, text) { return 'https://wa.me/?text=' + encodeURIComponent(text + ' ' + url) };
  LI.copy = async function (text, btn) {
    try { await navigator.clipboard.writeText(text); if (window.toast) toast('Link copied') } catch (e) { if (btn) btn.textContent = text; if (window.toast) toast('Copy this link: ' + text) }
  };

  // ---- calendar file (.ics) ----
  LI.ics = function (inv, title) {
    var f = function (t) { return new Date(t).toISOString().replace(/[-:]/g, '').replace(/\.\d{3}/, '') };
    var esc = function (s) { return String(s || '').replace(/[\\;,]/g, '\\$&').replace(/\n/g, '\\n') };
    var url = new URL('couple.html?invite=' + inv.id, location.href).href;
    var body = ['BEGIN:VCALENDAR', 'VERSION:2.0', 'PRODID:-//Locked In//Study session//EN', 'CALSCALE:GREGORIAN', 'METHOD:PUBLISH', 'BEGIN:VEVENT',
      'UID:' + inv.id + '@locked-in', 'DTSTAMP:' + f(Date.now()), 'DTSTART:' + f(inv.starts_at), 'DTEND:' + f(new Date(inv.starts_at).getTime() + 40 * 60000),
      'SUMMARY:' + esc(title), 'DESCRIPTION:' + esc((inv.note ? inv.note + '\n' : '') + 'Join: ' + url), 'URL:' + url,
      'BEGIN:VALARM', 'TRIGGER:-PT10M', 'ACTION:DISPLAY', 'DESCRIPTION:' + esc(title), 'END:VALARM', 'END:VEVENT', 'END:VCALENDAR'];
    var a = document.createElement('a');
    a.href = URL.createObjectURL(new Blob([body.join('\r\n')], { type: 'text/calendar' }));
    a.download = 'locked-in-session.ics'; document.body.appendChild(a); a.click(); a.remove();
  };

  // ---- inbox: unread badge, invite banner, reminders (Realtime + 60 s refresh fallback) ----
  var seen = {}; try { seen = JSON.parse(localStorage.getItem('li-seen') || '{}') } catch (e) {}
  function mark(k) { seen[k] = Date.now(); try { localStorage.setItem('li-seen', JSON.stringify(seen)) } catch (e) {} }
  LI.counts = { requests: 0, invites: 0, challenges: 0, starting: 0 };
  LI.invites = [];
  var listeners = [], chan = null, timer = null;
  LI.onInbox = function (fn) { listeners.push(fn) };
  LI.badge = function (el) {
    var n = LI.counts.requests + LI.counts.invites + LI.counts.challenges;
    if (!el) return; var b = el.querySelector('.nbadge');
    if (!n) { if (b) b.remove(); el.removeAttribute('aria-describedby'); return }
    if (!b) { b = document.createElement('span'); b.className = 'nbadge'; el.appendChild(b) }
    b.textContent = n > 9 ? '9+' : n; b.setAttribute('aria-label', n + ' unread');
  };
  LI.refreshInbox = async function () {
    try {
      var r = await Promise.all([LI.rpc('inbox_counts'), LI.rpc('my_invites')]);
      LI.counts = r[0]; LI.invites = r[1];
    } catch (e) { return }
    document.querySelectorAll('[data-inbox]').forEach(LI.badge);
    banner(); listeners.forEach(function (fn) { try { fn() } catch (e) {} });
  };
  // ---- progress: streak, XP, level, achievements (computed on the server) ----
  LI.progress = null;
  var progressListeners = [];
  LI.onProgress = function (fn) { progressListeners.push(fn); if (LI.progress) fn(LI.progress) };
  LI.loadProgress = async function () {
    var p; try { p = await LI.rpc('my_progress') } catch (e) { return }
    if (!p) return;
    var key = 'li-ach:' + LI.me.id, old = null;
    try { old = JSON.parse(localStorage.getItem(key) || 'null') } catch (e) {}
    var done = p.achievements.filter(function (a) { return a.done }).map(function (a) { return a.id });
    if (old && window.toast) {  // first load on a device only records what's already unlocked, so nothing old pops up
      p.achievements.forEach(function (a) { if (a.done && old.a.indexOf(a.id) < 0) toast(a.icon + ' Achievement unlocked: ' + a.name + ' · +' + a.xp + ' XP', 'gold') });
      if (p.level > old.l) toast('⭐ Level up! You reached level ' + p.level, 'gold');
    }
    try { localStorage.setItem(key, JSON.stringify({ a: done, l: p.level })) } catch (e) {}
    LI.progress = p;
    var s = document.getElementById('sb-streak'), l = document.getElementById('sb-level');
    if (s) { s.hidden = false; s.textContent = (p.streak.today_done ? '🔥 ' : '🕯️ ') + p.streak.streak; s.title = p.streak.streak + '-day streak' + (p.streak.today_done ? '' : ' · study today to keep it going') }
    if (l) { l.hidden = false; l.textContent = '⭐ Lv ' + p.level; l.title = p.xp + ' XP · ' + done.length + ' of ' + p.achievements.length + ' achievements' }
    progressListeners.forEach(function (fn) { try { fn(p) } catch (e) {} });
  };

  function notify(key, title, body) {
    if (seen['n:' + key]) return; mark('n:' + key);
    try { if ('Notification' in window && Notification.permission === 'granted') new Notification(title, { body: body, tag: key }) } catch (e) {}
  }
  function banner() {
    var page = location.pathname.split('/').pop(), now = Date.now(), items = [];
    LI.invites.forEach(function (i) {
      if (seen['x:' + i.id]) return;
      var go = 'couple.html?invite=' + i.id, start = new Date(i.starts_at).getTime();
      if (i.status === 'pending' && i.incoming && i.kind === 'now') {
        items.push({ id: i.id, text: '<b>' + LI.esc(i.from_name) + '</b> wants to study ' + (i.group ? 'in their group room' : 'with you') + ' now' + (i.note ? ': “' + LI.esc(i.note) + '”' : ''),
          acts: '<a class="btn" href="' + go + '&accept=1">Accept</a><button class="g" data-decline="' + i.id + '">Decline</button>' });
        notify('inv:' + i.id, 'Study invite', i.from_name + ' wants to study now');
      } else if (i.status === 'accepted' && i.kind === 'now' && !i.incoming && i.room_code && !i.joined && page !== 'couple.html') {
        items.push({ id: i.id, text: '<b>' + LI.esc(i.to_name) + '</b> accepted. Your room is ready.', acts: '<a class="btn" href="' + go + '">Join room</a>' });
        notify('acc:' + i.id, 'Invite accepted', i.to_name + ' is ready to study');
      } else if (i.status === 'accepted' && i.kind === 'scheduled' && now >= start - 10 * 60000 && now < new Date(i.expires_at).getTime()) {
        var who = i.incoming ? i.from_name : i.to_name;
        items.push({ id: i.id, text: 'Study session with <b>' + LI.esc(who) + '</b> ' + (now < start ? 'starts at ' + LI.when(start, { weekday: undefined, day: undefined, month: undefined }) : 'has started'),
          acts: '<a class="btn" href="' + go + '">Join</a>' });
        notify('rem:' + i.id, 'Study session', 'With ' + who + (now < start ? ' at ' + new Date(start).toLocaleTimeString([], { hour: 'numeric', minute: '2-digit' }) : ' now'));
      }
    });
    var box = document.getElementById('li-banner');
    if (!items.length || page === 'couple.html' && /invite=/.test(location.search)) { if (box) box.remove(); return }
    if (!box) { box = document.createElement('div'); box.id = 'li-banner'; box.setAttribute('role', 'region'); box.setAttribute('aria-label', 'Study invites'); document.body.appendChild(box) }
    box.innerHTML = items.slice(0, 3).map(function (x) {
      return '<div class="li-b"><span>' + x.text + '</span><span class="row">' + x.acts + '<button class="g x" aria-label="Dismiss" data-dismiss="' + x.id + '">✕</button></span></div>' }).join('');
    box.querySelectorAll('[data-dismiss]').forEach(function (b) { b.onclick = function () { mark('x:' + b.dataset.dismiss); banner() } });
    box.querySelectorAll('[data-decline]').forEach(function (b) { b.onclick = async function () {
      b.disabled = true; try { await LI.rpc('respond_invite', { p_id: b.dataset.decline, p_accept: false }); toast('Invite declined') } catch (e) { toast(e.message, true) } LI.refreshInbox() } });
  }
  LI.startInbox = function () {
    if (chan) return;
    var sb = LI.client(), id = LI.me.id, again = function () { clearTimeout(timer); timer = setTimeout(LI.refreshInbox, 400) };
    chan = sb.channel('inbox-' + id)
      .on('postgres_changes', { event: '*', schema: 'public', table: 'study_invites', filter: 'to_user=eq.' + id }, again)
      .on('postgres_changes', { event: '*', schema: 'public', table: 'study_invites', filter: 'from_user=eq.' + id }, again)
      .on('postgres_changes', { event: '*', schema: 'public', table: 'friendships', filter: 'addressee=eq.' + id }, again)
      .on('postgres_changes', { event: '*', schema: 'public', table: 'friendships', filter: 'requester=eq.' + id }, again)
      .on('postgres_changes', { event: '*', schema: 'public', table: 'challenge_members', filter: 'user_id=eq.' + id }, again)
      .subscribe(function (st) { if (st === 'SUBSCRIBED') again() });
    setInterval(function () { if (document.visibilityState === 'visible') LI.refreshInbox() }, 60000);
    setInterval(banner, 30000);  // reminders appear on time even without a server change
    document.addEventListener('visibilitychange', function () { if (document.visibilityState === 'visible') again() });
    window.addEventListener('online', again);
    LI.refreshInbox(); LI.loadProgress();
    // keep the server's idea of "your day" (for streaks) in step with this device
    if (!sessionStorage.getItem('li-tz')) { sessionStorage.setItem('li-tz', '1'); LI.rpc('my_profile').then(function (p) { if (p && p.tz !== LI.tz()) LI.rpc('update_profile', { p_tz: LI.tz() }).catch(function () {}) }).catch(function () {}) }
  };

  var css = document.createElement('style');
  css.textContent = '.nbadge{display:inline-grid;place-items:center;min-width:20px;height:20px;padding:0 6px;margin-left:6px;border-radius:99px;background:var(--red,#F87272);color:#fff;font-size:.75rem;font-weight:800;line-height:1}' +
    '#li-banner{position:fixed;left:50%;transform:translateX(-50%);bottom:max(14px,env(safe-area-inset-bottom));z-index:40;display:grid;gap:8px;width:min(640px,calc(100% - 24px))}' +
    '.li-b{display:flex;gap:10px;align-items:center;justify-content:space-between;flex-wrap:wrap;background:var(--card);color:var(--fg);border:2px solid var(--ac);border-radius:14px;padding:10px 12px;box-shadow:0 10px 30px rgba(0,0,0,.35)}' +
    '.li-b .row{display:flex;gap:6px;align-items:center}.li-b .btn,.li-b button{min-height:40px;padding:8px 14px}.li-b .x{padding:8px 10px}';
  document.head.appendChild(css);

  // self-check of the weekly reset maths (Monday 00:00 IST = Sunday 18:30 UTC)
  console.assert(LI.weekStart(Date.UTC(2026, 11, 13, 18, 29)) === Date.UTC(2026, 11, 6, 18, 30) && LI.weekStart(Date.UTC(2026, 11, 13, 18, 30)) === Date.UTC(2026, 11, 13, 18, 30), 'weekStart self-check');
  console.assert(LI.safeNext('friends.html?add=abc') === 'friends.html?add=abc' && LI.safeNext('https://evil.example/app.html') === null && LI.safeNext('login.html') === null, 'safeNext self-check');
})();
