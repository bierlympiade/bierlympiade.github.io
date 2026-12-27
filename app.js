(() => {
'use strict';
const $ = s => document.querySelector(s);
const app = $('#app'), sheet = $('#sheet'), beer = $('#beer'), toastEl = $('#toast'), root = document.documentElement;
const esc = s => String(s ?? '').replace(/[&<>"']/g, c => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));
const nf = new Intl.NumberFormat('de-DE');
const sec = ms => (ms / 1000).toFixed(1).replace('.', ',') + ' s';
const store = {
  get(k) { try { return JSON.parse(localStorage.getItem('bq_' + k)); } catch { return null; } },
  set(k, v) { try { v == null ? localStorage.removeItem('bq_' + k) : localStorage.setItem('bq_' + k, JSON.stringify(v)); } catch { } }
};
const sb = supabase.createClient(BQ.url, BQ.key, { auth: { persistSession: false, autoRefreshToken: false } });
async function rpc(fn, args = {}) {
  const { data, error } = await sb.rpc('bq_' + fn, args);
  if (error) throw new Error(/fetch|network|load failed/i.test(error.message) ? 'Keine Verbindung. Prüft das Internet auf diesem Gerät.' : error.message);
  return data;
}

let sess = store.get('session');       // { code, token|null }
let S = null, offset = 0, bestRtt = Infinity, rttAge = 0, chan = null, pollT = 0, busy = false, again = false;
let full = null, sig = '', localPick = null, lost = 0, renaming = false;
let pin = store.get('pin'), pool = null, mgr = { q: '', cat: '', edit: null }, pausedByMe = false;
const now = () => Date.now() + offset;

/* ---------- Kronkorken mit 21 Zacken ---------- */
const capPath = (() => {
  let p = ''; const n = 21;
  for (let i = 0; i < n * 2; i++) { const a = Math.PI * i / n, r = i % 2 ? 43 : 49; p += (i ? 'L' : 'M') + (50 + r * Math.sin(a)).toFixed(1) + ' ' + (50 - r * Math.cos(a)).toFixed(1); }
  return p + 'Z';
})();
const cap = (txt, cls = '', id = '') => `<div class="cap ${cls}"><svg viewBox="0 0 100 100" aria-hidden="true"><path d="${capPath}" fill="#FFFDF4" stroke="#2B1406" stroke-width="3" stroke-linejoin="round"/><circle cx="50" cy="50" r="35" fill="none" stroke="#2B1406" stroke-width="2"/></svg><span ${id ? `id="${id}"` : ''}>${txt}</span></div>`;
const svgUrl = s => `url("data:image/svg+xml,${encodeURIComponent(s)}")`;
root.style.setProperty('--foam', svgUrl(`<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 180 62" width="180" height="62"><g fill="#FFFDF4"><rect y="30" width="180" height="18"/><circle cx="0" cy="30" r="20"/><circle cx="34" cy="26" r="22"/><circle cx="72" cy="30" r="25"/><circle cx="112" cy="25" r="21"/><circle cx="148" cy="30" r="23"/><circle cx="180" cy="30" r="20"/><circle cx="18" cy="46" r="12"/><circle cx="52" cy="48" r="13"/><circle cx="95" cy="46" r="14"/><circle cx="130" cy="48" r="12"/><circle cx="165" cy="46" r="13"/></g></svg>`));
root.style.setProperty('--drip', svgUrl(`<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 180 62" width="180" height="62"><path fill="#FFFDF4" d="M0 0H180V20c0 14-22 14-22 0c0 24-30 24-30 2c0 14-20 14-20 0V44c0 16-24 16-24 0V20c0 18-32 18-32 0c0 14-24 14-24 0c0 18-28 18-28 0Z"/></svg>`));
if (!matchMedia('(prefers-reduced-motion: reduce)').matches)
  $('.bubbles').innerHTML = Array.from({ length: 14 }, (_, i) => { const s = 4 + (i * 7) % 11; return `<i style="left:${(i * 37 + 9) % 100}%;width:${s}px;height:${s}px;animation-duration:${7 + (i * 5) % 9}s;animation-delay:-${i * 1.7}s"></i>`; }).join('');

/* ---------- Ton ---------- */
let ac = null, sound = store.get('sound') !== false;
const beep = (f, d = .12, at = 0, type = 'triangle', v = .16) => {
  if (!sound || !ac) return;
  const o = ac.createOscillator(), g = ac.createGain(), t = ac.currentTime + at;
  o.type = type; o.frequency.value = f; g.gain.setValueAtTime(v, t); g.gain.exponentialRampToValueAtTime(.001, t + d);
  o.connect(g).connect(ac.destination); o.start(t); o.stop(t + d);
};
const tune = { ok: () => [523, 659, 784].forEach((f, i) => beep(f, .18, i * .09)), bad: () => [220, 165].forEach((f, i) => beep(f, .25, i * .16, 'sawtooth', .08)), win: () => [523, 659, 784, 1047, 784, 1047].forEach((f, i) => beep(f, .25, i * .14)) };
addEventListener('pointerdown', () => { try { ac = ac || new (window.AudioContext || window.webkitAudioContext)(); ac.resume(); } catch { } wake(); }, { passive: true });
let wl = null;
async function wake() { if (wl || !sess || !navigator.wakeLock) return; try { wl = await navigator.wakeLock.request('screen'); wl.addEventListener('release', () => { wl = null; }); } catch { } }

/* ---------- Hinweise ---------- */
let toastT;
function toast(msg, label, fn) {
  toastEl.innerHTML = `<span>${esc(msg)}</span>${label ? `<button>${esc(label)}</button>` : ''}`;
  if (label) toastEl.querySelector('button').onclick = () => { toastEl.classList.remove('on'); fn(); };
  toastEl.classList.add('on'); clearTimeout(toastT); toastT = setTimeout(() => toastEl.classList.remove('on'), label ? 7000 : 3800);
}
const attempt = async (fn, el) => { if (el) el.disabled = true; try { return await fn(); } catch (e) { toast(e.message); } finally { if (el) el.disabled = false; } };

/* ---------- Synchronisierung ----------
   Der Server gibt absolute Zeitpunkte vor, beide Geräte rechnen ihre Uhr darauf um.
   Broadcasts melden Änderungen sofort, die Abfrage jede Sekunde ist das Netz darunter. */
async function sync() {
  if (!sess) return;
  if (busy) { again = true; return; }
  busy = true; clearTimeout(pollT);
  const cur = sess;
  try {
    const t0 = Date.now(), d = await rpc('state', { p_code: cur.code, p_token: cur.token }), t1 = Date.now();
    if (cur !== sess) return;
    const rtt = t1 - t0;
    if (rtt <= bestRtt || ++rttAge > 30) { bestRtt = rtt; rttAge = 0; offset = d.now + rtt / 2 - t1; }
    if (cur.token && !d.me) { leave(); toast('Dieses Team wurde auf einem anderen Gerät übernommen.'); return; }
    const old = S; S = d; lost = 0;
    if (!old || old.idx !== d.idx || old.qid !== d.qid || old.phase === 'lobby') localPick = null;
    if (old && old.phase !== d.phase) onPhase(d);
    render();
  } catch (e) {
    lost++;
    if (/gibt es nicht/.test(e.message)) { leave(); toast('Dieses Match ist abgelaufen.'); return; }
    if (lost === 3) toast('Verbindung unterbrochen, ich versuche es weiter.');
  } finally {
    busy = false;
    if (again) { again = false; sync(); } else plan();
  }
}
function plan() {
  clearTimeout(pollT); if (!sess) return;
  let wait = document.hidden ? 4000 : 1000;
  if (S && !lost) for (const t of [S.phase === 'question' && S.q_end + 740, S.phase === 'reveal' && !S.paused && S.reveal_end + 40]) if (t && t > now()) wait = Math.min(wait, t - now());
  pollT = setTimeout(sync, Math.max(120, wait));
}
function connect() {
  if (chan) sb.removeChannel(chan);
  chan = sb.channel('bq-' + sess.code, { config: { broadcast: { self: false } } }).on('broadcast', { event: 'x' }, () => sync()).subscribe();
  bestRtt = Infinity; S = null; sig = ''; sync();
}
const ping = () => { try { chan && chan.send({ type: 'broadcast', event: 'x', payload: {} }); } catch { } };
const act = (fn, args) => rpc(fn, args).then(r => { ping(); sync(); return r; });
document.addEventListener('visibilitychange', () => { if (!document.hidden) { wake(); sync(); } });
addEventListener('online', sync);

function enter(r) { sess = { code: r.code, token: r.token || null }; store.set('session', sess); full = null; history.replaceState(null, '', location.pathname); connect(); wake(); }
function leave() { sess = null; S = null; sig = ''; store.set('session', null); if (chan) { sb.removeChannel(chan); chan = null; } clearTimeout(pollT); render(); }

/* ---------- Ansichten ---------- */
const team = n => S.teams.find(t => t.slot === n);
const stage = () => !sess ? 'home' : !S ? 'load' : S.phase === 'question' ? (now() < S.q_start ? 'lead' : 'ask') : S.phase;

function onPhase(d) {
  const me = d.teams.find(t => t.slot === d.me);
  if (d.phase === 'reveal' && me) me.ok ? tune.ok() : tune.bad();
  if (d.phase === 'final') setTimeout(tune.win, 600);
}
function render(force) {
  const st = stage(), pick = localPick ?? (S && team(S.me)?.choice) ?? null;
  const s = JSON.stringify([st, full, S && [S.idx, S.qid, S.total, S.paused, S.me, pick, S.pool && st === 'lobby' ? S.pool : 0, S.teams.map(t => [t.name, t.online, t.ready, t.answered, t.score, t.points])]]);
  if (s === sig && !force) return;
  if (st === 'lobby' && renaming && !force) return;
  const same = sig && JSON.parse(sig)[0] === st;
  sig = s;
  document.body.className = st;
  beer.classList.toggle('ease', st !== 'ask');
  if (st !== 'ask') root.style.setProperty('--level', { home: 1, load: .9, lobby: .9, lead: .97, reveal: .97, final: .16 }[st]);
  if (st === 'final' && same) return;
  app.innerHTML = { home, load: () => `<div class="stage"><p class="q">Zapfe Match ${esc(sess?.code)} …</p><button class="link" data-act="leave">Zur Startseite</button></div>`, lobby, lead: play, ask: play, reveal: play, final }[st](pick);
  if (st === 'final') countUp();
}

function home() {
  const c = new URLSearchParams(location.search).get('c') || '';
  return `<div class="foamhead"><h1>Bierlympiade</h1><p>20 Fragen, 20 Sekunden, zwei Teams</p></div><div class="foamedge"></div>
  <form class="start" data-form="${c ? 'join' : 'create'}">
    <label class="field">Teamname<input name="name" maxlength="24" autocomplete="off" placeholder="z. B. Hopfen und Malz" value="${esc(store.get('name') || '')}"></label>
    ${c ? '' : '<button class="btn" data-act="create" type="submit">Neues Match eröffnen</button>'}
    <div class="or"><label class="field code">Spielcode<input name="code" inputmode="numeric" maxlength="4" autocomplete="off" placeholder="1234" value="${esc(c)}"></label>
    <button class="btn ${c ? '' : 'light'}" type="button" data-act="join">Beitreten</button></div>
    ${full ? `<div class="takeover"><b>Match ${esc(full.code)} ist voll.</b>${full.teams.map(t => t.online ? `<span>${esc(t.name)} ist verbunden.</span>` : `<button type="button" class="btn small" data-act="takeover" data-slot="${t.slot}">${esc(t.name)} auf diesem Gerät weiterspielen</button>`).join('')}</div>` : ''}
    <div class="foot"><button type="button" class="link" data-act="watch">Nur zuschauen</button><button type="button" class="link" data-act="manage">Fragen verwalten</button></div>
  </form>`;
}

function lobby() {
  const url = location.origin + location.pathname + '?c=' + S.code;
  const q = qrcode(0, 'M'); q.addData(url); q.make();
  const box = n => { const t = team(n); return t ? `<div class="team t${n}"><strong lang="de">${esc(t.name)}</strong>${S.me === n ? '<button class="link" data-act="rename">Namen ändern</button>' : `<span>${t.online ? 'Verbunden' : 'Gerade offline'}</span>`}</div>` : `<div class="team empty"><strong>Platz frei</strong><span>Code eingeben oder QR scannen</span></div>`; };
  const ready = S.teams.length === 2;
  return `<div class="lobby">
    <div class="top"><div><b>Spielcode</b><div class="num">${S.code}</div></div><div class="qr" role="img" aria-label="QR-Code zum Beitreten">${q.createSvgTag({ cellSize: 4, margin: 0, scalable: true })}</div></div>
    <div class="versus">${box(1)}${box(2)}</div>
    <div class="actions">
      ${S.me ? `<button class="btn main" data-act="start" ${ready ? '' : 'disabled'}>${ready ? 'Match starten' : 'Warte auf das zweite Team'}</button>` : '<b>Ihr schaut zu. Ein Team startet das Match.</b>'}
      <div class="foot"><button class="link" data-act="manage">Fragen verwalten (${S.pool})</button><button class="link" data-act="sound">Ton ${sound ? 'aus' : 'an'}</button><button class="link" data-act="leave">Verlassen</button></div>
    </div></div>`;
}

function play(pick) {
  const st = stage(), rev = st === 'reveal', me = S.me && team(S.me), opp = S.me && team(3 - S.me);
  const chip = n => { const t = team(n); return `<div class="chip t${n} ${n === 2 ? 'right' : ''} ${t.online ? '' : 'off'} ${st === 'ask' && t.answered ? 'done' : ''}"><b>${esc(t.name)}</b><span>${nf.format(t.score)}</span></div>`; };
  const bar = `<div class="bar">${chip(1)}<div class="mid">${S.idx + 1} von ${S.total}</div>${chip(2)}</div>`;
  if (st === 'lead') return `${bar}<div class="stage"><p class="cat">${esc(S.category)}</p><h2 class="q" style="font-family:inherit" lang="de">${esc(S.question)}</h2>${cap('', '', 'lead')}</div><div class="status">Gleich kommen die Antworten</div>`;
  const tiles = `<div class="tiles">${S.answers.map((a, i) => {
    const cls = rev ? (i === S.correct ? 'right' : 'dim') : pick == null ? '' : pick === i ? 'mine' : 'dim';
    const marks = rev ? S.teams.filter(t => t.choice === i).map(t => `<span class="mark t${t.slot}">${esc(t.name)}</span>`).join('') : '';
    return `<button class="tile k${i} ${cls}" data-act="answer" data-i="${i}" ${rev || !S.me || pick != null ? 'disabled' : ''}>${cap('ABCD'[i])}<span class="txt" lang="de">${esc(a)}</span>${marks ? `<span class="marks">${marks}</span>` : ''}</button>`;
  }).join('')}</div>`;
  if (!rev) {
    const msg = !S.me ? 'Ihr schaut zu' : pick != null ? (opp.answered ? 'Beide haben geantwortet' : `Eingeloggt. ${esc(opp.name)} grübelt noch.`) : opp.answered ? `${esc(opp.name)} hat schon geantwortet!` : '';
    return `${bar}<div class="stage">${cap('20', '', 'clock')}<h2 class="q" style="font-family:inherit" lang="de">${esc(S.question)}</h2></div>${tiles}<div class="status">${msg}</div>`;
  }
  const gain = t => `<div class="t${t.slot}"><b>${t.points ? '+' + nf.format(t.points) : '0'}</b><span>${!t.answered ? 'Keine Antwort' : (t.ok ? 'Richtig' : 'Falsch') + ' nach ' + sec(t.ms)}</span></div>`;
  const last = S.idx + 1 >= S.total;
  return `${bar}<div class="stage"><h2 class="q" style="font-family:inherit;font-size:clamp(22px,5vw,38px)" lang="de">${esc(S.question)}</h2><div class="gain">${S.teams.map(gain).join('')}</div></div>${tiles}
    <div class="next">${S.paused ? `<span class="paused">Pause</span>${S.me || pin ? '<button class="btn main" data-act="resume">Weiterspielen</button>' : ''}`
      : `${S.me ? `<button class="btn main" data-act="ready" ${me.ready ? 'disabled' : ''}>${me.ready ? 'Warte auf ' + esc(opp.name) : last ? 'Zum Endstand' : 'Nächste Frage'} <span id="auto"></span></button><button class="btn light small" data-act="pause">Pause</button>` : '<b>Weiter in <span id="auto"></span></b>'}`}
      <button class="btn light small" data-act="manage">Fragen</button><button class="btn light small" data-act="strike">Frage streichen</button></div>`;
}

function final() {
  const [a, b] = S.teams, max = Math.max(a.score, b.score, 1), R = S.rounds || [];
  const st = k => { const x = R.map(r => r[k]).filter(Boolean), ok = x.filter(r => r.ok); return { ok: ok.length, avg: x.length ? x.reduce((s, r) => s + r.ms, 0) / x.length : null, best: ok.length ? Math.min(...ok.map(r => r.ms)) : null }; };
  const A = st('a'), B = st('b');
  const mug = (t, col) => {
    const h = 190 * t.score / max, y = 224 - h, flip = t.slot === 1;
    return `<div class="mug m${t.slot}"><svg viewBox="0 0 200 240" role="img" aria-label="${esc(t.name)}: ${nf.format(t.score)} Punkte"><g ${flip ? 'transform="matrix(-1 0 0 1 200 0)"' : ''}>
      <path d="M150 78h16a22 22 0 0 1 22 22v62a22 22 0 0 1-22 22h-16" fill="none" stroke="#2B1406" stroke-width="22"/><path d="M150 78h16a22 22 0 0 1 22 22v62a22 22 0 0 1-22 22h-16" fill="none" stroke="#EAF4F5" stroke-width="12"/>
      <clipPath id="cl${t.slot}"><path d="M30 20h120v196a10 10 0 0 1-10 10H40a10 10 0 0 1-10-10z"/></clipPath>
      <path d="M30 20h120v196a10 10 0 0 1-10 10H40a10 10 0 0 1-10-10z" fill="#EAF4F5"/>
      <g clip-path="url(#cl${t.slot})"><g class="fill" data-y="${y}" style="transform:translateY(${230 - y}px)"><rect x="30" y="${y}" width="120" height="240" fill="${col}"/><g fill="#FFFDF4"><rect x="30" y="${y - 4}" width="120" height="12"/>${[38, 60, 84, 108, 130, 146].map((x, i) => `<circle cx="${x}" cy="${y + (i % 2 ? 0 : 3)}" r="${i % 2 ? 14 : 12}"/>`).join('')}</g></g>
      <g stroke="#fff" stroke-opacity=".45" stroke-width="7" stroke-linecap="round"><path d="M58 60v140M90 60v140M122 60v140"/></g></g>
      <path d="M30 20h120v196a10 10 0 0 1-10 10H40a10 10 0 0 1-10-10z" fill="none" stroke="#2B1406" stroke-width="6" stroke-linejoin="round"/></g></svg>
      <div class="pts" data-to="${t.score}">0</div><div class="nm t${t.slot}">${esc(t.name)}</div></div>`;
  };
  const row = (label, x, y, w) => `<tr><td class="${w === 1 ? 'win1' : ''}">${x}</td><th scope="row">${label}</th><td class="${w === 2 ? 'win2' : ''}">${y}</td></tr>`;
  const hi = (x, y) => x === y ? 0 : x > y ? 1 : 2, lo = (x, y) => x == null || y == null || x === y ? 0 : x < y ? 1 : 2;
  const res = (r, t) => `<span class="r${t.slot}">${esc(t.name)}: ${r ? `${r.ok ? 'richtig' : esc(r.text)}, ${sec(r.ms)}, ${nf.format(r.points)} P.` : 'keine Antwort'}</span>`;
  const diff = Math.abs(a.score - b.score);
  return `<div class="final"><h1>${diff ? esc((a.score > b.score ? a : b).name) + ' gewinnt!' : 'Unentschieden!'}</h1>
    <p style="font-size:21px;font-weight:700">${diff ? nf.format(diff) + ' Punkte Vorsprung' : 'Gleich viele Punkte. Das schreit nach Revanche.'}</p>
    <div class="mugs">${mug(a, '#CF1450')}${mug(b, '#2F7D12')}</div>
    <table class="compare"><caption class="gone">Vergleich der Teams</caption><tbody>${row('Punkte', nf.format(a.score), nf.format(b.score), hi(a.score, b.score))}${row('Richtig', `${A.ok} von ${S.total}`, `${B.ok} von ${S.total}`, hi(A.ok, B.ok))}${row('Zeit im Schnitt', A.avg == null ? '–' : sec(A.avg), B.avg == null ? '–' : sec(B.avg), lo(A.avg, B.avg))}${row('Schnellste richtige', A.best == null ? '–' : sec(A.best), B.best == null ? '–' : sec(B.best), lo(A.best, B.best))}</tbody></table>
    ${S.me ? '<div class="actions"><button class="btn main" data-act="rematch">Nächstes Match</button></div>' : ''}
    <details class="rounds"><summary>Alle Fragen im Vergleich</summary><ol>${R.map((r, i) => `<li><p lang="de">${i + 1}. ${esc(r.question)}</p><div>${esc(r.answer)}</div><div class="res">${res(r.a, a)}${res(r.b, b)}</div></li>`).join('')}</ol></details>
    <div class="foot"><button class="link" data-act="manage">Fragen verwalten</button><button class="link" data-act="leave">Zur Startseite</button></div></div>`;
}
function countUp() {
  const t0 = performance.now(), els = [...document.querySelectorAll('.pts')], fills = [...document.querySelectorAll('.fill')];
  const step = t => {
    const k = Math.max(0, Math.min(1, (t - t0) / 2200)), e = 1 - (1 - k) ** 3;
    els.forEach(el => el.textContent = nf.format(Math.round(el.dataset.to * e)));
    fills.forEach(f => f.style.transform = `translateY(${(230 - f.dataset.y) * (1 - e)}px)`);
    if (k < 1 && els[0]?.isConnected) requestAnimationFrame(step);
  };
  requestAnimationFrame(step);
}

/* ---------- Uhr ---------- */
let lastTick = '';
function frame() {
  requestAnimationFrame(frame);
  if (!S || !sess) return;
  if (S.phase === 'question') {
    const n = now(), left = S.q_end - n;
    if (n < S.q_start) {
      const v = Math.ceil((S.q_start - n) / 1000), el = $('#lead');
      if (el && el.textContent !== String(v)) { el.textContent = v; if (v <= 3) beep(440, .1); }
    } else {
      if (document.body.className !== 'ask') { render(); beep(880, .25); }
      root.style.setProperty('--level', Math.max(0, Math.min(1, left / 20000)));
      const v = Math.max(0, Math.ceil(left / 1000)), el = $('#clock');
      if (el && el.textContent !== String(v)) {
        el.textContent = v; el.parentNode.classList.toggle('late', v <= 5 && v > 0);
        const key = S.qid + ':' + v; if (v <= 5 && v > 0 && key !== lastTick) { lastTick = key; beep(660, .07); }
      }
      if (left <= 0) document.querySelectorAll('.tile:not(:disabled)').forEach(b => b.disabled = true);
    }
  } else if (S.phase === 'reveal' && !S.paused) {
    const el = $('#auto'), v = Math.max(0, Math.ceil((S.reveal_end - now()) / 1000)) + ' s';
    if (el && el.textContent !== v) el.textContent = v;
  }
}
requestAnimationFrame(frame);

/* ---------- Aktionen ---------- */
const val = n => app.querySelector(`[name=${n}]`)?.value.trim() || '';
const needCode = () => { const c = val('code'); if (!/^\d{4}$/.test(c)) { toast('Der Spielcode hat vier Ziffern.'); app.querySelector('[name=code]').focus(); return null; } return c; };
const A = {
  create: el => attempt(async () => { const n = val('name'); if (!n) { toast('Gebt eurem Team zuerst einen Namen.'); app.querySelector('[name=name]').focus(); return; } store.set('name', n); enter(await rpc('create', { p_name: n })); }, el),
  join: el => attempt(async () => {
    const c = needCode(); if (!c) return; const n = val('name'); if (!n) { toast('Gebt eurem Team zuerst einen Namen.'); app.querySelector('[name=name]').focus(); return; } store.set('name', n);
    const r = await rpc('join', { p_code: c, p_name: n });
    if (r.full) { full = { code: c, teams: r.teams }; history.replaceState(null, '', '?c=' + c); render(true); } else { enter(r); setTimeout(ping, 900); }
  }, el),
  takeover: el => attempt(async () => enter(await rpc('join', { p_code: full.code, p_name: '', p_takeover: +el.dataset.slot })), el),
  watch: el => attempt(async () => { const c = needCode(); if (!c) return; await rpc('state', { p_code: c }); enter({ code: c }); }, el),
  leave: () => { if (S && S.me && ['question', 'reveal'].includes(S.phase) && !confirm('Match wirklich verlassen?')) return; leave(); },
  sound: () => { sound = !sound; store.set('sound', sound); render(true); },
  rename: () => {
    renaming = true; const box = app.querySelector('.t' + S.me);
    box.innerHTML = `<form data-form="rename" style="display:grid;gap:8px;color:var(--malz)"><label class="gone" for="nn">Neuer Teamname</label><input id="nn" name="nn" maxlength="24" value="${esc(team(S.me).name)}" style="width:100%;min-height:48px;border:0;border-radius:10px;padding:8px 12px;font-weight:800;font-size:20px"><button class="btn small">Speichern</button></form>`;
    const i = box.querySelector('input'); i.focus(); i.select();
  },
  start: el => attempt(() => act('start', { p_code: S.code, p_token: sess.token }), el),
  answer: el => {
    if (localPick != null || !S || stage() !== 'ask') return;
    const i = +el.dataset.i, ms = Math.round(now() - S.q_start), idx = S.idx; localPick = i; beep(520, .08); render();
    const go = n => rpc('answer', { p_code: S.code, p_token: sess.token, p_idx: idx, p_choice: i, p_ms: ms }).then(() => { ping(); sync(); }).catch(e => n ? setTimeout(go, 400, n - 1) : toast(e.message));
    go(4);
  },
  ready: el => attempt(() => act('ready', { p_code: S.code, p_token: sess.token, p_idx: S.idx }), el),
  pause: el => attempt(() => act('pause', pauseArgs(true)), el),
  resume: el => attempt(() => act('pause', pauseArgs(false)), el),
  rematch: el => attempt(() => act('rematch', { p_code: S.code, p_token: sess.token }), el),
  strike: () => withPin(async () => { const idx = S.idx; if (!confirm('Diese Frage aus dem Pool löschen und durch eine neue ersetzen? Die Punkte für diese Frage verfallen.')) return; await attempt(() => act('strike', { p_pin: pin, p_code: S.code, p_idx: idx })); closeSheet(); }),
  manage: () => withPin(openManager)
};
const pauseArgs = p => ({ p_code: S.code, p_paused: p, p_token: sess.token, p_pin: sess.token ? null : pin });
app.addEventListener('click', e => { const el = e.target.closest('[data-act]'); if (!el || el.disabled) return; e.preventDefault(); A[el.dataset.act](el); });
app.addEventListener('submit', e => {
  e.preventDefault(); const f = e.target.dataset.form;
  if (f === 'rename') { const n = e.target.nn.value.trim(); renaming = false; if (n) { store.set('name', n); attempt(() => act('rename', { p_code: S.code, p_token: sess.token, p_name: n })); } render(true); }
  else A[val('code') ? 'join' : f](null);
});
addEventListener('keydown', e => {
  if (!sheet.hidden || e.repeat || e.metaKey || e.ctrlKey) return;
  if (e.key === 'Enter' && stage() === 'reveal' && document.activeElement === document.body) { app.querySelector('[data-act=ready]:not(:disabled)')?.click(); return; }
  if (stage() !== 'ask') return;
  const i = '1234'.indexOf(e.key) >= 0 ? '1234'.indexOf(e.key) : 'abcd'.indexOf(e.key.toLowerCase());
  if (i >= 0 && e.key.length === 1) app.querySelector(`.tile[data-i="${i}"]:not(:disabled)`)?.click();
});

/* ---------- Fragen verwalten ---------- */
const live = () => S && ['question', 'reveal'].includes(S.phase);
async function withPin(fn) {
  if (pin) { try { await loadPool(); return fn(); } catch (e) { if (!/PIN/.test(e.message)) return toast(e.message); pin = null; store.set('pin', null); } }
  showSheet(`<form class="pinbox" data-form="pin"><h2>Fragen verwalten</h2><p>Hier stehen auch die Lösungen, deshalb die PIN der Spielleitung.</p><label class="field">PIN<input name="pin" inputmode="numeric" autocomplete="off" maxlength="8"></label><button class="btn">Öffnen</button><button type="button" class="link" data-m="close">Abbrechen</button></form>`);
  sheet.querySelector('input').focus();
  sheet.querySelector('form').onsubmit = e => { e.preventDefault(); attempt(async () => { pin = e.target.pin.value.trim(); try { await loadPool(); } catch (x) { pin = null; throw x; } store.set('pin', pin); toastEl.classList.remove('on'); closeSheet(); fn(); }, e.target.querySelector('.btn')); };
}
const loadPool = async () => { pool = await rpc('questions', { p_pin: pin }); };
function showSheet(h) { sheet.innerHTML = h; sheet.hidden = false; sheet.scrollTop = 0; document.body.style.overflow = 'hidden'; }
function closeSheet() {
  sheet.hidden = true; sheet.innerHTML = ''; document.body.style.overflow = '';
  if (pausedByMe) { pausedByMe = false; if (S && S.paused) attempt(() => act('pause', pauseArgs(false))); }
}
function openManager() {
  mgr = { q: '', cat: '', edit: null };
  if (live() && !S.paused) { pausedByMe = true; attempt(() => act('pause', pauseArgs(true))); }
  drawManager();
}
function drawManager() {
  const cats = [...new Set(pool.map(q => q.category))].sort((a, b) => a.localeCompare(b, 'de')), on = pool.filter(q => q.active).length;
  showSheet(`<div class="sheet"><header><h2>Fragen</h2><button class="btn small" data-m="close">${live() ? 'Zurück ins Match' : 'Fertig'}</button></header>
    <p class="note"><span id="cnt">${on}</span> Fragen im Pool.${live() ? ' Das Match hält nach der laufenden Frage an, bis ihr zurück seid.' : ''}</p>
    <div id="formslot"></div>
    <div class="tools"><button class="btn small" data-m="new">Neue Frage hinzufügen</button>
      <input id="mq" type="search" placeholder="Suchen" aria-label="Fragen durchsuchen" value="${esc(mgr.q)}">
      <select id="mc" aria-label="Kategorie"><option value="">Alle Kategorien</option>${cats.map(c => `<option ${c === mgr.cat ? 'selected' : ''}>${esc(c)}</option>`).join('')}<option value="#weg" ${mgr.cat === '#weg' ? 'selected' : ''}>Gelöschte Fragen</option></select></div>
    <ul class="qs" id="list"></ul>
    <p style="padding-top:20px"><button class="link" data-m="reset">Alle Fragen wieder als ungespielt markieren</button></p></div>`);
  sheet.querySelector('#mq').oninput = e => { mgr.q = e.target.value; drawList(); };
  sheet.querySelector('#mc').onchange = e => { mgr.cat = e.target.value; drawList(); };
  drawList();
}
function drawList() {
  const n = mgr.q.trim().toLowerCase();
  const L = pool.filter(q => (mgr.cat === '#weg' ? !q.active : q.active && (!mgr.cat || q.category === mgr.cat)) && (!n || (q.question + ' ' + q.answers.join(' ')).toLowerCase().includes(n)));
  sheet.querySelector('#cnt').textContent = pool.filter(q => q.active).length;
  sheet.querySelector('#list').innerHTML = L.map(q => `<li><p lang="de">${esc(q.question)}</p><div class="opts">${q.answers.map((a, i) => i === q.correct ? `<b>${esc(a)}</b>` : `<span>${esc(a)}</span>`).join('')}</div><div class="meta">${esc(q.category)}${q.played ? ', schon gespielt' : ''}</div>
    <div class="row">${q.active ? `<button class="link" data-m="edit" data-id="${q.id}">Bearbeiten</button><button class="link" data-m="del" data-id="${q.id}">Löschen</button>` : `<button class="link" data-m="undo" data-id="${q.id}">Wiederherstellen</button>`}</div></li>`).join('') || `<li><p>${mgr.cat === '#weg' ? 'Noch nichts gelöscht.' : 'Keine Frage gefunden. Ändert die Suche oder fügt eine neue hinzu.'}</p></li>`;
}
function drawForm(q) {
  const cats = [...new Set(pool.map(x => x.category))], more = live() && S.idx + 1 < S.total;
  sheet.querySelector('#formslot').innerHTML = `<form class="form"><label class="field">Frage<textarea name="q" rows="2" maxlength="240">${esc(q?.question)}</textarea></label>
    <fieldset style="border:0;padding:0;display:grid;gap:8px"><legend style="font-weight:700;padding-bottom:6px">Antworten, links die richtige markieren</legend>${[0, 1, 2, 3].map(i => `<div class="ans"><input type="radio" name="ok" value="${i}" aria-label="Antwort ${'ABCD'[i]} ist richtig" ${q?.correct === i ? 'checked' : ''}><input type="text" name="a${i}" maxlength="80" placeholder="Antwort ${'ABCD'[i]}" aria-label="Antwort ${'ABCD'[i]}" value="${esc(q?.answers[i])}"></div>`).join('')}</fieldset>
    <label class="field">Kategorie<input name="cat" list="cats" maxlength="60" value="${esc(q?.category || (mgr.cat[0] !== '#' && mgr.cat) || 'Eigene Fragen')}"><datalist id="cats">${cats.map(c => `<option value="${esc(c)}">`).join('')}</datalist></label>
    ${!q && more ? '<label class="check"><input type="checkbox" name="now" checked> Noch in diesem Match drannehmen</label>' : ''}
    <div class="foot" style="justify-content:start"><button class="btn small">${q ? 'Änderung speichern' : 'Frage speichern'}</button><button type="button" class="link" data-m="cancel">Abbrechen</button></div></form>`;
  const f = sheet.querySelector('.form'); sheet.scrollTop = 0; f.q.focus();
  f.onsubmit = e => {
    e.preventDefault();
    attempt(async () => {
      const ok = f.ok.value; if (ok === '') throw new Error('Markiert die richtige Antwort.');
      await rpc('question_save', { p_pin: pin, p_category: f.cat.value, p_question: f.q.value, p_answers: [0, 1, 2, 3].map(i => f['a' + i].value), p_correct: +ok, p_id: q?.id ?? null, p_code: f.now?.checked ? S.code : null });
      await loadPool(); sheet.querySelector('#formslot').innerHTML = ''; drawList(); toast(q ? 'Änderung gespeichert' : f.now?.checked ? 'Frage gespeichert, sie kommt noch in diesem Match' : 'Frage gespeichert'); ping();
    }, f.querySelector('.btn'));
  };
}
sheet.addEventListener('click', e => {
  const el = e.target.closest('[data-m]'); if (!el) return;
  const id = +el.dataset.id, q = pool && pool.find(x => x.id === id);
  ({
    close: closeSheet, new: () => drawForm(null), edit: () => drawForm(q), cancel: () => { sheet.querySelector('#formslot').innerHTML = ''; },
    del: () => attempt(async () => { await rpc('question_delete', { p_pin: pin, p_id: id }); q.active = false; drawList(); ping(); toast('Frage gelöscht', 'Rückgängig', () => restore(id)); }, el),
    undo: () => restore(id),
    reset: () => attempt(async () => { await rpc('reset_played', { p_pin: pin }); await loadPool(); drawList(); toast('Alle Fragen gelten wieder als ungespielt'); }, el)
  })[el.dataset.m]();
});
const restore = id => attempt(async () => { await rpc('question_restore', { p_pin: pin, p_id: id }); const q = pool.find(x => x.id === id); if (q) q.active = true; if (sheet.querySelector('#list')) drawList(); toast('Frage ist wieder im Pool'); });

/* ---------- Los ---------- */
const urlCode = new URLSearchParams(location.search).get('c');
if (sess && urlCode && urlCode !== sess.code) { sess = null; store.set('session', null); }
render(); if (sess) connect();
})();
