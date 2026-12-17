// Glide Remote: watch your Mac, talk to Glide, approve, stop. Plain JS, no frameworks.
'use strict';

const $ = (s) => document.querySelector(s);
const app = $('#app');
const now = () => performance.now();

const S = {
  token: localStorage.getItem('glide.token') || '',
  speak: localStorage.getItem('glide.speak') !== '0',
  voice: localStorage.getItem('glide.voice') === '1',   // keep voice on between launches
  awaiting: null,   // asked something: hide the old reply until the new one arrives
  ws: null, connected: false, everConnected: false, attempt: 0, retryTimer: null, retryAt: 0,
  hud: {}, info: {}, items: [], font: 'Bradley Hand', cur: null, screenW: 1512,
  fw: 0, fh: 0, decoding: false, pendingFrame: null,
  stats: { bytes: 0, frames: 0, lat: [], rtt: 0, fps: 0, kbps: 0, lastAt: now() },
  rec: false, micOn: false, lastReply: null, lastHeardAt: 0, localHeard: '',
  screen: null, wakeLock: null,
};

// ---------------------------------------------------------------- screens

function showScreen(name) {
  S.screen = name;
  document.querySelectorAll('#screens .screen').forEach((el) => el.classList.toggle('on', el.dataset.screen === name));
  app.classList.remove('booting');
}

function toast(text, ms = 2600) {
  const t = $('#toast');
  t.textContent = text; t.hidden = false;
  clearTimeout(toast.timer);
  toast.timer = setTimeout(() => { t.hidden = true; }, ms);
}

function banner(text) {
  const b = $('#banner');
  if (!text) { b.hidden = true; return; }
  b.textContent = text; b.hidden = false;
}

const isIOS = /iPhone|iPad|iPod/.test(navigator.userAgent) || (navigator.platform === 'MacIntel' && navigator.maxTouchPoints > 1);
const standalone = navigator.standalone === true || matchMedia('(display-mode: standalone)').matches;

function deviceName() {
  if (/iPad/.test(navigator.userAgent)) return 'iPad';
  if (isIOS) return 'iPhone';
  if (/Android/.test(navigator.userAgent)) return 'Android phone';
  return 'Browser';
}

// ---------------------------------------------------------------- pairing

async function pair(code) {
  const err = $('#pair-error');
  err.textContent = '';
  $('#pair-btn').disabled = true;
  showScreen('connecting');
  $('#connecting-text').textContent = 'Pairing with your Mac…';
  try {
    const r = await fetch('/api/pair', {
      method: 'POST', cache: 'no-store',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ code: code.replace(/[^a-z0-9]/gi, ''), name: deviceName() }),
    });
    let j = {};
    try { j = await r.json(); } catch (_) { /* plain 401 from the identity check */ }
    if (r.ok && j.token) {
      S.token = j.token;
      localStorage.setItem('glide.token', j.token);
      history.replaceState(null, '', '/');
      toast('Paired. Welcome to Glide.');
      connect();
      return;
    }
    showScreen('pair');
    err.textContent = j.error || (r.status === 401
      ? 'Open this page through Tailscale, signed in to the same account as your Mac.'
      : r.status >= 500 ? "Glide isn't answering on your Mac." : "Couldn't pair. Make a new code on your Mac.");
  } catch (_) {
    showScreen('pair');
    err.textContent = "Can't reach your Mac. Check that Tailscale is connected on this iPhone.";
  } finally {
    $('#pair-btn').disabled = false;
  }
}

$('#pair-form').addEventListener('submit', (e) => {
  e.preventDefault();
  const code = $('#pair-code').value.trim();
  if (code.replace(/[^a-z0-9]/gi, '').length < 8) { $('#pair-error').textContent = 'The code has 8 letters and numbers.'; return; }
  $('#pair-code').blur();
  pair(code);
});
$('#pair-code').addEventListener('input', (e) => {
  let v = e.target.value.toUpperCase().replace(/[^A-Z0-9]/g, '').slice(0, 8);
  if (v.length > 4) v = v.slice(0, 4) + '-' + v.slice(4);
  e.target.value = v;
});

function forgetToken(message) {
  S.token = '';
  localStorage.removeItem('glide.token');
  closeWS();
  showScreen('pair');
  $('#pair-error').textContent = message || '';
}

// ---------------------------------------------------------------- connection

const BACKOFF = [0.5, 1, 2, 4, 8, 15];

async function connect() {
  clearTimeout(S.retryTimer);
  if (!S.token) { showScreen('pair'); return; }
  if (!navigator.onLine) { fail('offline'); return; }
  if (!S.everConnected) { showScreen('connecting'); $('#connecting-text').textContent = 'Finding your Mac…'; }
  let r;
  try {
    r = await fetch('/api/ping', { headers: { Authorization: 'Bearer ' + S.token }, cache: 'no-store' });
  } catch (_) { fail('unreachable'); return; }
  if (r.status === 401) { forgetToken('This iPhone isn\'t paired with Glide any more. Pair it again.'); return; }
  if (!r.ok) { fail('glideoff'); return; }
  try { const j = await r.json(); if (j.mac) $('#mac-name').textContent = j.mac; } catch (_) { /* ignore */ }
  openWS();
}

function fail(kind) {
  S.connected = false;
  setDot();
  const wait = BACKOFF[Math.min(S.attempt, BACKOFF.length - 1)];
  S.attempt++;
  S.retryAt = Date.now() + wait * 1000;
  // Keep the last picture up for the first few quick retries; then show what's wrong.
  if (S.everConnected && S.attempt <= 3 && kind !== 'offline') {
    banner('Reconnecting…');
    showScreen(null);
  } else {
    banner(null);
    showScreen(kind);
  }
  S.retryTimer = setTimeout(connect, wait * 1000);
}

setInterval(() => {
  const secs = Math.max(0, Math.ceil((S.retryAt - Date.now()) / 1000));
  const txt = secs > 0 ? `Trying again in ${secs} s` : 'Trying again…';
  $('#retry-text').textContent = txt;
  $('#glideoff-retry').textContent = txt;
}, 250);
document.querySelectorAll('.retry').forEach((b) => b.addEventListener('click', () => { S.attempt = 0; connect(); }));

function openWS() {
  closeWS();
  const url = (location.protocol === 'https:' ? 'wss://' : 'ws://') + location.host + '/ws';
  let ws;
  try { ws = new WebSocket(url, ['glide.v1', 'tok.' + S.token]); } catch (_) { fail('unreachable'); return; }
  ws.binaryType = 'arraybuffer';
  S.ws = ws;
  ws.onopen = () => {
    S.connected = true; S.everConnected = true; S.attempt = 0;
    if (S.voice && !S.micOn) setTimeout(() => { if (S.voice && !S.micOn) micOn(true); }, 300);
    banner(null); showScreen(null); setDot();
    sendView();
    send({ t: 'mic', on: S.micOn });
    keepAwake();
  };
  ws.onmessage = (e) => (typeof e.data === 'string' ? onText(e.data) : onFrame(e.data));
  ws.onclose = () => {
    if (S.ws !== ws) return;
    S.ws = null;
    if (S.connected) { S.connected = false; setDot(); }
    if (S.rec) endUtterance(false);
    micOff();
    fail('unreachable'); // the ping in connect() works out which screen is right
  };
}

function closeWS() {
  if (S.ws) { const w = S.ws; S.ws = null; try { w.close(); } catch (_) { /* ignore */ } }
  S.connected = false;
}

function send(o) {
  if (S.ws && S.ws.readyState === 1) { S.ws.send(JSON.stringify(o)); return true; }
  return false;
}

function sendView() {
  const r = $('#stage').getBoundingClientRect();
  send({ t: 'view', w: Math.round(Math.max(r.width, r.height * 1.5)), dpr: Math.min(3, devicePixelRatio || 2), visible: !document.hidden });
}

document.addEventListener('visibilitychange', () => {
  sendView();
  if (!document.hidden) {
    if (!S.ws && S.token) { S.attempt = 0; connect(); }
    keepAwake();
  } else { if (S.rec) endUtterance(false); micOff(); }
});
window.addEventListener('online', () => { S.attempt = 0; connect(); });
window.addEventListener('offline', () => fail('offline'));

async function keepAwake() {
  try { if ('wakeLock' in navigator && !document.hidden && !S.wakeLock) { S.wakeLock = await navigator.wakeLock.request('screen'); S.wakeLock.onrelease = () => { S.wakeLock = null; }; } } catch (_) { /* optional */ }
}

// ---------------------------------------------------------------- messages

function onText(raw) {
  let m;
  try { m = JSON.parse(raw); } catch (_) { return; }
  switch (m.t) {
    case 'hello': S.screenW = m.w || S.screenW; $('#mac-name').textContent = m.mac || 'Mac'; S.stream = !!m.stream; break;
    case 'mode': S.stream = !!m.stream; break;   // the Mac can't hear the stream: back to sentence by sentence
    case 'hud': renderHUD(m); break;
    case 'info': renderInfo(m); break;
    case 'draw': S.items = m.items || []; S.font = m.font || S.font; inkDirty = true; break;
    case 'cur': S.cur = m; inkDirty = true; break;
    case 'pong': S.stats.rtt = now() - m.c; setDot(); break;
    case 'notice': toast(m.text, 3500); break;
    case 'say': if (S.speak) say(m.text); break;            // no recorded voice: the phone speaks it
    case 'hush': stopSpeech(); break;
    case 'transcribing': setHint('Understanding…'); break;
    case 'heard':
      setHint();
      if (m.empty && !S.micOn) toast("Didn't catch that. Try again.");
      break;
  }
}

const LABELS = { idle: 'Ready', listening: 'Listening', thinking: 'Thinking', acting: 'Acting', confirming: 'Needs you', paused: 'Paused', error: 'Problem' };

function renderHUD(h) {
  const first = S.lastReply === null;
  S.hud = h;
  updatePill();
  $('#activity').textContent = h.state === 'acting' || talking() ? '' : (h.activity || '');   // never "Thinking" while you talk
  if (!S.rec) {
    const heard = $('#heard');
    heard.classList.remove('live');
    heard.textContent = h.heard || '';
  }
  // Never show the last answer while you're talking or waiting on a new one: only a fresh reply appears.
  if (S.awaiting) {
    if (!h.reply) S.awaiting.cleared = true;
    else if (S.awaiting.cleared || h.reply !== S.awaiting.old) S.awaiting = null;
    // Finished with nothing to say (or stopped): stop waiting.
    else if (!['thinking', 'acting', 'confirming'].includes(h.state) && now() - S.awaiting.at > 4000) S.awaiting = null;
  }
  if (S.awaiting && !['thinking', 'acting', 'confirming'].includes(h.state) && S.awaiting.cleared && now() - S.awaiting.at > 4000) S.awaiting = null;
  // Talking into the Mac's mic: same as the phone's, old reply out, wait for the new one.
  if (h.hearing && !S.rec && !S.awaiting) S.awaiting = { old: h.reply || '', cleared: false, at: now() };
  $('#reply').textContent = talking() || S.awaiting ? '' : (h.reply || '');
  renderWait();
  updateTalk();
  $('#m-req').textContent = money(h.requestCost || 0);
  const busy = h.state === 'thinking' || h.state === 'acting' || h.state === 'confirming';
  $('#stop').classList.toggle('live', busy);
  if (S.micOn && !S.rec) setHint(busy ? '' : undefined);
  const c = $('#confirm');
  if (h.confirm) { $('#confirm-text').textContent = h.confirm; if (c.hidden) { c.hidden = false; buzz(); } }
  else c.hidden = true;
  $('#paused').hidden = h.state !== 'paused';
  if (first) { S.lastReply = h.reply || ''; return; }
  if (h.reply && h.reply !== S.lastReply) {
    S.lastReply = h.reply;
    // Spoken replies arrive from the Mac (its voice, or a 'say') when this phone's mic is on.
  } else if (!h.reply) S.lastReply = '';
}

function renderInfo(i) {
  S.info = i;
  $('#m-mac').textContent = i.mac || '–';
  $('#m-model').textContent = i.modelName || i.model || '–';
  $('#m-today').textContent = money(i.today || 0);
  const locked = $('#locked');
  if (i.locked || i.screensaver) {
    $('#locked-title').textContent = 'Your Mac is locked';
    $('#locked-text').textContent = 'Unlock it to continue. Glide never unlocks your Mac or types your password.';
    locked.hidden = false;
  } else if (i.asleep) {
    $('#locked-title').textContent = "Your Mac's display is asleep";
    $('#locked-text').textContent = 'Wake it (press a key or move the mouse) to see the screen.';
    locked.hidden = false;
  } else locked.hidden = true;
}

function money(v) { return v >= 0.1 ? '$' + v.toFixed(2) : v > 0 ? '$' + v.toFixed(3) : '$0'; }
function buzz() { if (navigator.vibrate) navigator.vibrate(18); }
function setHint(t) {
  $('#mic-hint').textContent = t !== undefined ? t
    : S.micOn ? 'Just talk. Glide sends when you pause.' : 'Tap the cloud to talk, or type below';
}
function awaitReply() { S.awaiting = { old: (S.hud && S.hud.reply) || '', cleared: false, at: now() }; $('#reply').textContent = ''; renderWait(); updateTalk(); }
function talking() { return S.rec || !!(S.hud && S.hud.hearing); }   // you're speaking (phone mic or Mac mic)
function renderWait() {
  const busy = ['thinking', 'acting'].includes(S.hud && S.hud.state);
  $('#wait').hidden = !(S.awaiting && !talking() && (busy || now() - S.awaiting.at < 8000));
  $('#bars').hidden = !talking();
}
function updateTalk() {
  const empty = !$('#heard').textContent && !$('#reply').textContent && $('#wait').hidden && $('#bars').hidden;
  $('#talk').classList.toggle('empty', empty);
}

// The pill under the cloud: what the phone's mic is doing, unless Glide itself is busy.
function updatePill() {
  const h = S.hud.state;
  let st, label;
  if (S.rec || S.hud.hearing) { st = 'hearing'; label = 'Listening…'; }
  else if (['thinking', 'acting', 'confirming', 'paused', 'error'].includes(h)) {
    st = h; label = h === 'acting' && S.hud.activity ? S.hud.activity : LABELS[h];
  } else if (S.micOn) { st = 'listening'; label = 'Listening'; }
  else { st = 'off'; label = 'Tap to talk'; }
  const pill = $('#pill');
  pill.dataset.state = st;
  if ($('#pill-label').textContent !== label) $('#pill-label').textContent = label;
}

// ---------------------------------------------------------------- video

const video = $('#video'), vctx = video.getContext('2d', { alpha: false });
const ink = $('#ink'), ictx = ink.getContext('2d');
const viewport = $('#viewport'), stage = $('#stage');

function onFrame(buf) {
  const dv = new DataView(buf);
  if (dv.getUint8(0) === 3) { if (S.speak) playSpeech(buf.slice(1)); return; }   // Glide's voice
  if (dv.getUint8(0) !== 1) return;
  const f = { t: dv.getFloat64(1, true), seq: dv.getUint32(9, true), w: dv.getUint16(13, true), h: dv.getUint16(15, true), jpeg: new Blob([new Uint8Array(buf, 17)], { type: 'image/jpeg' }), bytes: buf.byteLength };
  S.stats.bytes += buf.byteLength;
  if (S.decoding) { if (S.pendingFrame) ack(S.pendingFrame, true); S.pendingFrame = f; return; }
  draw(f);
}

async function draw(f) {
  S.decoding = true;
  try {
    const bmp = await createImageBitmap(f.jpeg);
    if (video.width !== bmp.width || video.height !== bmp.height || !S.fw) {
      video.width = ink.width = bmp.width; video.height = ink.height = bmp.height;
      S.fw = bmp.width; S.fh = bmp.height; layout(); inkDirty = true;
    }
    vctx.drawImage(bmp, 0, 0);
    bmp.close && bmp.close();
    app.classList.add('has-frame');
    S.stats.frames++;
    ack(f, false);
  } catch (_) { ack(f, true); }
  S.decoding = false;
  if (S.pendingFrame) { const p = S.pendingFrame; S.pendingFrame = null; draw(p); }
}

function ack(f, dropped) {
  const lat = Date.now() - f.t;     // capture -> on screen (same clock only when testing on the Mac itself)
  if (!dropped) { S.stats.lat.push(lat); if (S.stats.lat.length > 60) S.stats.lat.shift(); }
  send({ t: 'ack', seq: f.seq, lat: dropped ? undefined : Math.round(lat) });
}

// Fit, pinch-zoom, pan, double-tap.
const Z = { s: 1, x: 0, y: 0 };
let fit = { s: 1, ox: 0, oy: 0, w: 0, h: 0 };

function layout() {
  if (!S.fw) return;
  const r = stage.getBoundingClientRect();
  const landscape = innerWidth > innerHeight && innerHeight < 600;
  const head = landscape ? 0 : $('#top').getBoundingClientRect().bottom - r.top + 8;
  const availH = r.height - head - (landscape ? 0 : 4);
  const s = Math.min(r.width / S.fw, availH / S.fh);
  // Portrait: pin the screen right under the header so a growing sheet never covers it. Landscape: centred.
  fit = { s, w: S.fw * s, h: S.fh * s, ox: (r.width - S.fw * s) / 2, oy: landscape ? (availH - S.fh * s) / 2 : head };
  viewport.style.width = fit.w + 'px';
  viewport.style.height = fit.h + 'px';
  clampZ(); applyZ();
}

function applyZ() { viewport.style.transform = `translate(${fit.ox + Z.x}px, ${fit.oy + Z.y}px) scale(${Z.s})`; }
function clampZ() {
  Z.s = Math.min(6, Math.max(1, Z.s));
  const r = stage.getBoundingClientRect();
  const w = fit.w * Z.s, h = fit.h * Z.s;
  const minX = Math.min(0, r.width - w - fit.ox) , maxX = Math.max(0, -fit.ox);
  const minY = Math.min(0, r.height - h - fit.oy), maxY = Math.max(0, -fit.oy);
  if (Z.s === 1) { Z.x = 0; Z.y = 0; return; }
  Z.x = Math.min(maxX, Math.max(minX, Z.x));
  Z.y = Math.min(maxY, Math.max(minY, Z.y));
}
function animateZ(s, x, y) {
  viewport.style.transition = 'transform .28s cubic-bezier(.2,.8,.2,1)';
  Z.s = s; Z.x = x; Z.y = y; clampZ(); applyZ();
  setTimeout(() => { viewport.style.transition = ''; }, 300);
}

const pts = new Map();
let gesture = null, lastTap = { t: 0, x: 0, y: 0 }, moved = 0;

stage.addEventListener('pointerdown', (e) => {
  stage.setPointerCapture(e.pointerId);
  pts.set(e.pointerId, { x: e.clientX, y: e.clientY });
  moved = pts.size > 1 ? 99 : 0;
  startGesture();
});
stage.addEventListener('pointermove', (e) => {
  if (!pts.has(e.pointerId)) return;
  const p = pts.get(e.pointerId);
  moved += Math.abs(e.clientX - p.x) + Math.abs(e.clientY - p.y);
  pts.set(e.pointerId, { x: e.clientX, y: e.clientY });
  if (!gesture) return;
  const r = stage.getBoundingClientRect();
  const c = centroid(), d = spread();
  if (pts.size >= 2 && gesture.d > 0) {
    const s = Math.min(6, Math.max(1, gesture.s * d / gesture.d));
    // keep the content under the fingers in place
    const px = (gesture.c.x - r.left - fit.ox - gesture.x) / gesture.s;
    const py = (gesture.c.y - r.top - fit.oy - gesture.y) / gesture.s;
    Z.s = s; Z.x = c.x - r.left - fit.ox - px * s; Z.y = c.y - r.top - fit.oy - py * s;
  } else if (Z.s > 1) {
    Z.x = gesture.x + (c.x - gesture.c.x); Z.y = gesture.y + (c.y - gesture.c.y);
  }
  clampZ(); applyZ();
});
const end = (e) => {
  if (!pts.has(e.pointerId)) return;
  pts.delete(e.pointerId);
  if (pts.size === 0 && moved < 10 && e.type === 'pointerup') {
    const t = now();
    if (t - lastTap.t < 320 && Math.hypot(e.clientX - lastTap.x, e.clientY - lastTap.y) < 40) {
      lastTap.t = 0;
      if (Z.s > 1.05) animateZ(1, 0, 0);
      else {
        const r = stage.getBoundingClientRect(), s = 2.5;
        const px = (e.clientX - r.left - fit.ox) / 1, py = (e.clientY - r.top - fit.oy) / 1;
        animateZ(s, px - px * s, py - py * s);
      }
    } else lastTap = { t, x: e.clientX, y: e.clientY };
  }
  startGesture();
};
stage.addEventListener('pointerup', end);
stage.addEventListener('pointercancel', end);
function centroid() { let x = 0, y = 0; pts.forEach((p) => { x += p.x; y += p.y; }); return { x: x / pts.size, y: y / pts.size }; }
function spread() { if (pts.size < 2) return 0; const a = [...pts.values()]; return Math.hypot(a[0].x - a[1].x, a[0].y - a[1].y); }
function startGesture() { gesture = pts.size ? { c: centroid(), d: spread(), s: Z.s, x: Z.x, y: Z.y } : null; }
addEventListener('resize', () => { layout(); sendView(); });
addEventListener('orientationchange', () => setTimeout(() => { layout(); sendView(); }, 250));

// ---------------------------------------------------------------- Glide's drawings + cursor halo over the video

let inkDirty = true;
function renderInk(t) {
  const halo = S.cur && S.cur.halo;
  if (!inkDirty && !halo && !renderInk.wasHalo) return;
  renderInk.wasHalo = halo;
  inkDirty = false;
  const W = ink.width, H = ink.height;
  if (!W) return;
  ictx.clearRect(0, 0, W, H);
  const k = W / S.screenW;          // canvas pixels per Mac point
  for (const d of S.items) drawItem(d, W, H, k);
  if (halo) {
    // Glide's own cursor, the same arrow as on the Mac, gliding smoothly between the 12-a-second position updates.
    const tx = S.cur.x * W, ty = S.cur.y * H;
    const c = renderInk.pos && renderInk.wasHaloAt && t - renderInk.wasHaloAt < 400 ? renderInk.pos : { x: tx, y: ty };
    c.x += (tx - c.x) * 0.35; c.y += (ty - c.y) * 0.35;
    renderInk.pos = c; renderInk.wasHaloAt = t;
    drawGlideCursor(c.x, c.y, Math.max(44 * k, 26 * (window.devicePixelRatio || 2)));
  }
}

/** The arrow (tip up-left, rounded) with a thick white outline and a soft blue glow; tip at x,y; u = size. */
function drawGlideCursor(x, y, u) {
  const P = (px, py) => [x + (px + 0.34) * u, y + (py + 0.36) * u];
  const shape = (s) => {
    const cx = x + 0.3825 * u, cy = y + 0.385 * u;
    const Q = (p) => [cx + (p[0] - cx) * s, cy + (p[1] - cy) * s];
    const A = Q(P(-0.34, -0.36)), B = Q(P(0.40, -0.06)), D = Q(P(0.15, 0.11)), C = Q(P(-0.04, 0.41)), R = u / 1.2 * s;
    const p = new Path2D();
    p.moveTo((C[0] + A[0]) / 2, (C[1] + A[1]) / 2);
    p.arcTo(A[0], A[1], B[0], B[1], R * 0.13); p.arcTo(B[0], B[1], D[0], D[1], R * 0.09);
    p.arcTo(D[0], D[1], C[0], C[1], R * 0.06); p.arcTo(C[0], C[1], A[0], A[1], R * 0.09);
    p.closePath(); return p;
  };
  ictx.save();
  ictx.shadowColor = 'rgba(115,199,255,0.9)'; ictx.shadowBlur = u * 0.3;
  ictx.fillStyle = '#fff'; ictx.fill(shape(1));
  ictx.shadowColor = 'rgba(0,0,0,0.4)'; ictx.shadowBlur = u * 0.12; ictx.shadowOffsetY = u * 0.04;
  ictx.fill(shape(1));
  ictx.shadowColor = 'transparent';
  const g = ictx.createLinearGradient(0, y, 0, y + u * 0.8);
  g.addColorStop(0, '#142b42'); g.addColorStop(1, '#080f21');
  ictx.fillStyle = g; ictx.fill(shape(0.8));
  ictx.restore();
}

function inkStroke(path, color, lw) {
  ictx.lineCap = 'round'; ictx.lineJoin = 'round';
  ictx.shadowColor = hexA(color, 0.45); ictx.shadowBlur = lw * 2;
  ictx.strokeStyle = 'rgba(255,255,255,0.9)'; ictx.lineWidth = lw + Math.max(2, lw * 0.9); ictx.stroke(path);
  ictx.shadowBlur = 0;
  ictx.strokeStyle = color; ictx.lineWidth = lw; ictx.stroke(path);
}

function drawItem(d, W, H, k) {
  const P = (p) => [p[0] * W, p[1] * H];
  const lw = Math.max(2, (d.lw || 4 / S.screenW) * W);
  const color = d.color || '#2980ff';
  const p0 = d.pts && d.pts[0] ? P(d.pts[0]) : null;
  if (!p0) return;
  const path = new Path2D();
  switch (d.kind) {
    case 'arrow': case 'line': {
      if (d.pts.length < 2) return;
      const p1 = P(d.pts[1]);
      path.moveTo(...p0); path.lineTo(...p1);
      if (d.kind === 'arrow') {
        const a = Math.atan2(p1[1] - p0[1], p1[0] - p0[0]), L = Math.max(14 * k, lw * 4);
        path.moveTo(p1[0] - L * Math.cos(a - 0.45), p1[1] - L * Math.sin(a - 0.45)); path.lineTo(...p1);
        path.lineTo(p1[0] - L * Math.cos(a + 0.45), p1[1] - L * Math.sin(a + 0.45));
      }
      inkStroke(path, color, lw); break;
    }
    case 'circle': {
      const rx = d.w > 0 ? d.w * W / 2 : d.r * W, ry = d.h > 0 ? d.h * H / 2 : d.r * W;
      path.ellipse(p0[0], p0[1], Math.max(4, rx), Math.max(4, ry), -0.04, 0, Math.PI * 2.08);
      inkStroke(path, color, lw); break;
    }
    case 'rect': {
      roundRect(path, p0[0], p0[1], d.w * W, d.h * H, 6 * k);
      inkStroke(path, color, lw); break;
    }
    case 'highlight': {
      ictx.fillStyle = hexA(color, 0.32);
      ictx.fillRect(p0[0], p0[1], d.w * W, d.h * H); break;
    }
    case 'freehand': {
      d.pts.forEach((p, i) => (i ? path.lineTo(...P(p)) : path.moveTo(...P(p))));
      inkStroke(path, color, lw); break;
    }
    case 'text': case 'note': {
      if (!d.text) return;
      const fs = Math.max(10, (d.fs || 28 / S.screenW) * W);
      ictx.font = `${fs}px "${S.font}", "Bradley Hand", "Noteworthy", cursive`;
      ictx.textBaseline = 'top';
      if (d.kind === 'text') {
        const lines = d.text.split('\n');
        lines.forEach((l, i) => {
          const y = p0[1] + i * fs * 1.15;
          ictx.lineJoin = 'round'; ictx.strokeStyle = 'white'; ictx.lineWidth = fs * 0.22; ictx.strokeText(l, p0[0], y);
          ictx.fillStyle = color; ictx.fillText(l, p0[0], y);
        });
      } else {
        const maxW = Math.max(160, d.w > 0 ? d.w * S.screenW : 360) * k, pad = 18 * k;
        const lines = wrap(d.text, maxW);
        const tw = Math.max(...lines.map((l) => ictx.measureText(l).width));
        const cw = tw + pad * 2, ch = lines.length * fs * 1.2 + pad * 2;
        ictx.save();
        ictx.translate(p0[0] + cw / 2, p0[1] + ch / 2); ictx.rotate(-0.012); ictx.translate(-cw / 2, -ch / 2);
        ictx.shadowColor = 'rgba(0,0,0,0.28)'; ictx.shadowBlur = 14 * k; ictx.shadowOffsetY = 4 * k;
        const card = new Path2D(); roundRect(card, 0, 0, cw, ch, 6 * k);
        ictx.fillStyle = 'rgba(255,253,242,0.96)'; ictx.fill(card);
        ictx.shadowColor = 'transparent';
        ictx.strokeStyle = hexA(color, 0.7); ictx.lineWidth = 2 * k; ictx.stroke(card);
        ictx.fillStyle = color;
        lines.forEach((l, i) => ictx.fillText(l, pad, pad + i * fs * 1.2));
        ictx.restore();
      }
      break;
    }
  }
}

function wrap(text, maxW) {
  const out = [];
  for (const para of text.split('\n')) {
    let line = '';
    for (const w of para.split(' ')) {
      const t = line ? line + ' ' + w : w;
      if (ictx.measureText(t).width > maxW && line) { out.push(line); line = w; } else line = t;
    }
    out.push(line);
  }
  return out;
}
function roundRect(p, x, y, w, h, r) { p.moveTo(x + r, y); p.arcTo(x + w, y, x + w, y + h, r); p.arcTo(x + w, y + h, x, y + h, r); p.arcTo(x, y + h, x, y, r); p.arcTo(x, y, x + w, y, r); p.closePath(); }
function hexA(hex, a) { const v = parseInt((hex || '#2980ff').slice(1), 16); return `rgba(${v >> 16 & 255},${v >> 8 & 255},${v & 255},${a})`; }

// ---------------------------------------------------------------- voice

const SR = window.SpeechRecognition || window.webkitSpeechRecognition;
const A = { ctx: null, stream: null, node: null, src: null, analyser: null, level: 0, idleTimer: null, sr: null, srBroken: false, srText: '', srFinal: '', liveSent: '', liveAt: 0, maxTimer: null };

async function ensureAudio() {
  if (!A.ctx) {
    A.ctx = new (window.AudioContext || window.webkitAudioContext)();
    await A.ctx.audioWorklet.addModule('audio-worklet.js');
  }
  if (A.ctx.state === 'suspended') await A.ctx.resume();
  if (!A.stream || A.stream.getAudioTracks().every((t) => t.readyState === 'ended')) {
    A.stream = await navigator.mediaDevices.getUserMedia({ audio: { channelCount: 1, echoCancellation: true, noiseSuppression: true, autoGainControl: true } });
    A.src = A.ctx.createMediaStreamSource(A.stream);
    A.node = new AudioWorkletNode(A.ctx, 'glide-pcm');
    A.node.port.onmessage = (e) => {
      if (e.data instanceof ArrayBuffer) onPCM(e.data);
      else if (e.data && typeof e.data.level === 'number') {
        A.lastLevelAt = now();
        A.level = A.level * 0.6 + Math.min(1, e.data.level * 6) * 0.4;
        vadTick();
      }
    };
    A.src.connect(A.node);
    // iOS only runs an audio node that leads to the speakers: route it there silently, or it stalls.
    const mute = A.ctx.createGain(); mute.gain.value = 0; A.node.connect(mute); mute.connect(A.ctx.destination);
    A.lastLevelAt = now();
    A.stream.getAudioTracks().forEach((t) => { t.onended = () => diag('mic track ended'); });
  }
  if (!A.ctx.onstatechange) A.ctx.onstatechange = () => { if (A.ctx.state !== 'running') diag('audio ' + A.ctx.state); };
}

// Tell the Mac what happened to the mic, so its log shows why the phone stopped hearing.
function diag(what) { send({ t: 'diag', text: what }); }

// iOS cuts the phone's mic without warning: when Glide talks back, when live speech recognition ends,
// after Siri, a call or the app going to the background. While the mic is on, check twice a second
// that sound is still arriving, and bring it back if not, so it really is always listening.
A.lastLevelAt = 0; A.fixing = false; A.fixes = 0;
setInterval(async () => {
  if (!S.micOn || A.fixing || document.hidden || !S.connected) return;
  const tr = A.stream && A.stream.getAudioTracks()[0];
  // A real stall is long; brief gaps in level updates are normal on iOS and restarting then breaks the recording.
  const stalled = now() - A.lastLevelAt > 4000;
  const dead = !A.ctx || A.ctx.state !== 'running' || !tr || tr.readyState === 'ended' || stalled;
  if (!dead) { A.fixes = 0; return; }
  A.fixing = true;
  // A sentence in progress ends here: what was heard so far still goes to Glide.
  if (S.rec) endUtterance(A.loudMs > 350 || !!A.srText);
  const why = !A.ctx ? 'no audio' : A.ctx.state !== 'running' ? 'audio ' + A.ctx.state : !tr || tr.readyState === 'ended' ? 'mic track ended' : 'no sound for 4 s';
  try {
    if (A.ctx && A.ctx.state !== 'running') await A.ctx.resume();
    const tr2 = A.stream && A.stream.getAudioTracks()[0];
    if (!tr2 || tr2.readyState === 'ended' || now() - A.lastLevelAt > 4000) {
      // Rebuild the mic from scratch.
      if (A.stream) A.stream.getTracks().forEach((t) => t.stop());
      try { A.src && A.src.disconnect(); } catch (_) { /* ignore */ }
      A.stream = null; A.src = null; A.node = null;
      await ensureAudio();
    }
    A.fixes++;
    diag('mic restarted (' + why + ')');
  } catch (err) {
    diag('mic restart failed (' + why + '): ' + (err && err.name));
    // iOS wants a tap before the mic can come back: say so, and the next tap anywhere turns it on.
    S.micOn = false; renderMic();
    setHint('Tap anywhere to keep listening');
  }
  A.fixing = false;
}, 500);
document.addEventListener('visibilitychange', () => {
  if (!document.hidden && S.micOn && A.ctx && A.ctx.state !== 'running') A.ctx.resume().catch(() => {});
});

// Hands-free: the mic stays on until you turn it off. Each time you speak and then pause,
// that sentence goes to Glide (same Whisper path as before), like the Mac's always-on mic.
const PREROLL = 8;            // 100 ms chunks kept from just before you start talking (0.8 s: first words aren't cut)
A.pre = []; A.floor = 0; A.loudSince = 0; A.lastLoud = 0; A.uttStart = 0; A.loudMs = 0; A.lastTick = 0; A.quietUntil = 0;

function onPCM(buf) {
  if (S.stream && S.micOn && !S.rec && !A.flushing) {
    // The Mac hears the phone exactly like its own mic: every word, from the first, by the same engine.
    // Not while Glide is talking, so it doesn't hear itself.
    const glideTalking = ('speechSynthesis' in window && speechSynthesis.speaking) || now() < A.playingUntil;
    if (glideTalking || document.hidden || S.info.locked || S.info.screensaver) return;
    const out = new Uint8Array(buf.byteLength + 1);
    out[0] = 2; out.set(new Uint8Array(buf), 1);
    if (S.ws && S.ws.readyState === 1) S.ws.send(out.buffer);
    return;
  }
  if (S.rec || A.flushing) {
    const out = new Uint8Array(buf.byteLength + 1);
    out[0] = 2; out.set(new Uint8Array(buf), 1);
    if (S.ws && S.ws.readyState === 1) S.ws.send(out.buffer);
  } else if (S.micOn) {
    A.pre.push(buf); if (A.pre.length > PREROLL) A.pre.shift();
  }
}

// Called ~60 times a second with the smoothed loudness. Finds where a sentence starts and ends.
function vadTick() {
  if (!S.micOn) return;
  const t = now(), lvl = A.level, dt = A.lastTick ? Math.min(100, t - A.lastTick) : 16;
  A.lastTick = t;
  if (!S.rec) A.floor = !A.floor ? lvl : lvl < A.floor ? A.floor * 0.9 + lvl * 0.1 : A.floor * 0.997 + lvl * 0.003;
  // Low enough for a whisper: anything clearly above the room's own hum starts listening (Whisper drops noise).
  const thr = Math.max(0.025, A.floor * 1.8 + 0.012);
  const speaking = ('speechSynthesis' in window && speechSynthesis.speaking) || t < A.playingUntil;
  if (speaking) A.quietUntil = t + 400;   // don't hear Glide's own voice
  if (S.stream) return;                     // the Mac finds where sentences start and end
  if (!S.rec) {
    if (t > A.quietUntil && lvl > thr) {
      if (!A.loudSince) A.loudSince = t;
      if (t - A.loudSince > 80) beginUtterance();
    } else A.loudSince = 0;
  } else {
    if (lvl > thr * 0.8) { A.lastLoud = t; A.loudMs += dt; }
    const long = t - A.uttStart > 45000;
    // A thinking pause mid-sentence is often a second or more: wait 1.4 s so one request isn't cut in two.
    if (t - A.lastLoud > 1400 || long) endUtterance(true);
  }
}

function beginUtterance() {
  if (!S.connected || S.info.locked || S.info.screensaver) return;
  S.rec = true; A.uttStart = now(); A.lastLoud = A.uttStart; A.loudMs = 120; A.loudSince = 0;
  stopSpeech();
  send({ t: 'audio_start' });
  A.pre.forEach(onPCM); A.pre = [];
  A.srText = ''; A.srFinal = ''; A.liveSent = '';
  $('#heard').textContent = ''; $('#heard').classList.add('live');
  $('#reply').textContent = '';
  renderWait(); updateTalk();
  startSR();
  setHint('');
  updatePill(); buzz();
}

function endUtterance(deliver) {
  if (!S.rec) return;
  S.rec = false;
  const r = A.sr; A.sr = null;
  if (r) { try { r.stop(); } catch (_) { /* ignore */ } }
  // A cough or a door: too little sound and no words, so nothing is sent.
  if (deliver && A.loudMs < 350 && !A.srText) deliver = false;
  if (A.node) { A.flushing = true; A.node.port.postMessage('flush'); }
  setTimeout(() => {
    A.flushing = false;
    if (deliver) {
      send({ t: 'audio_end', text: A.srText || A.srFinal });
      awaitReply();
      setHint('Understanding…');
      setTimeout(() => { if ($('#mic-hint').textContent === 'Understanding…') setHint(); }, 8000);
    } else {
      send({ t: 'audio_cancel' });
      setHint();
      if (S.hud) renderHUD(S.hud);   // nothing was sent: put back what was there
    }
    $('#heard').classList.remove('live');
    renderWait(); updateTalk();
  }, 80);
  updatePill();
}

async function micOn(auto) {
  if (S.micOn) return;
  if (!S.connected) { if (!auto) toast('Not connected to your Mac yet.'); return; }
  primeSpeech();
  S.micOn = true; A.floor = 0; A.pre = []; A.quietUntil = now() + 300;
  renderMic();
  try {
    await ensureAudio();
  } catch (err) {
    S.micOn = false; renderMic();
    // Turned back on by itself at launch: iOS may want a tap first. The next tap anywhere turns it on.
    if (auto) { setHint('Tap anywhere to turn your voice back on'); return; }
    if (err && (err.name === 'NotAllowedError' || err.name === 'SecurityError')) $('#mic-denied').hidden = false;
    else toast("Couldn't start the microphone.");
    return;
  }
  if (!S.micOn) { releaseMic(); return; }   // turned off again while it was starting
  A.lastLevelAt = now();
  buzz();
}

function micOff() {
  if (!S.micOn) return;
  if (S.rec) endUtterance(A.loudMs > 500);
  S.micOn = false;
  renderMic();
  setTimeout(releaseMic, 150);   // after the last chunk is flushed; the iPhone's mic light goes off
}

function releaseMic() {
  if (S.micOn || !A.stream) return;
  A.stream.getTracks().forEach((t) => t.stop());
  try { A.src.disconnect(); } catch (_) { /* ignore */ }
  A.stream = null; A.src = null; A.node = null;
}

function renderMic() {
  const on = S.micOn;
  send({ t: 'mic', on });   // one mic at a time: the Mac's goes quiet while this one is on
  const label = on ? 'Turn the microphone off' : 'Turn the microphone on';
  ['#orb', '#mic-btn'].forEach((q) => {
    const el = $(q);
    el.classList.toggle('on', on); el.setAttribute('aria-pressed', on ? 'true' : 'false'); el.setAttribute('aria-label', label);
  });
  $('#orb').classList.toggle('off', !on);
  setHint(); updatePill();
}

function toggleMic() {
  S.voice = !S.micOn;
  localStorage.setItem('glide.voice', S.voice ? '1' : '0');
  if (S.micOn) micOff(); else micOn();
}
// Voice was on last time but iOS needed a tap: the first touch anywhere brings it back.
document.addEventListener('pointerdown', (e) => {
  if (!S.voice || S.micOn || !S.connected) return;
  if (e.target.closest('#orb, #mic-btn, #pill, #stop, #menu, #menu-btn, input, button')) return;
  micOn(true);
}, true);

function startSR() {
  if (!SR || A.srBroken) return;
  try {
    const r = new SR();
    r.continuous = true; r.interimResults = true; r.lang = navigator.language || 'en-US';
    r.onresult = (e) => {
      if (A.sr !== r) return;
      let fin = '', all = '';
      for (let i = 0; i < e.results.length; i++) {
        all += e.results[i][0].transcript;
        if (e.results[i].isFinal) fin += e.results[i][0].transcript;
      }
      A.srText = all.trim(); A.srFinal = fin.trim();
      if (A.srText) A.lastLoud = Math.max(A.lastLoud, now() - 300);   // still getting words: keep the sentence open
      $('#heard').textContent = A.srText; updateTalk();
      // Live words so Glide can start before you finish (about one update every 400 ms).
      const t = now();
      if (A.srText && A.srText !== A.liveSent && t - A.liveAt > 400) {
        A.liveSent = A.srText; A.liveAt = t;
        send({ t: 'live', text: A.srText });
      }
    };
    r.onerror = (e) => { if (['not-allowed', 'service-not-allowed', 'audio-capture'].includes(e.error)) A.srBroken = true; };
    r.onend = () => { if (S.rec && A.sr === r && !A.srBroken) { try { r.start(); } catch (_) { /* ignore */ } } };
    r.start();
    A.sr = r;
  } catch (_) { A.srBroken = true; }
}

$('#orb').addEventListener('click', toggleMic);
$('#mic-btn').addEventListener('click', toggleMic);
// The pill is a toggle too (its own stop button still stops Glide).
$('#pill').addEventListener('click', (e) => { if (!e.target.closest('#stop')) { toggleMic(); buzz(); } });
$('#orb').addEventListener('contextmenu', (e) => e.preventDefault());
$('#mic-denied-ok').addEventListener('click', () => { $('#mic-denied').hidden = true; $('#text').focus(); });

// Spoken replies.
// iOS only lets a page speak after a tap has "unlocked" speech once; keep trying on taps until it has.
let speechOK = false;
function primeSpeech() {
  if (speechOK || !('speechSynthesis' in window)) return;
  const u = new SpeechSynthesisUtterance(' '); u.volume = 0;
  u.onstart = u.onend = () => { speechOK = true; };
  speechSynthesis.speak(u);
}
document.addEventListener('pointerdown', primeSpeech, true);
function say(text) {
  if (!('speechSynthesis' in window)) return;
  stopSpeech();
  const u = new SpeechSynthesisUtterance(text);
  u.rate = 1.05; u.lang = 'en-US';
  speechSynthesis.speak(u);
}

// Glide's own voice (the one picked in Settings), played through the same audio the mic already opened,
// so iOS lets it play without another tap. While it plays, the mic ignores it.
A.voiceSrc = null; A.playingUntil = 0;
async function playSpeech(ab) {
  try {
    if (!A.ctx) A.ctx = new (window.AudioContext || window.webkitAudioContext)();
    if (A.ctx.state !== 'running') await A.ctx.resume();
    const buf = await A.ctx.decodeAudioData(ab);
    stopSpeech();
    const src = A.ctx.createBufferSource();
    src.buffer = buf; src.connect(A.ctx.destination);
    A.voiceSrc = src; A.playingUntil = now() + buf.duration * 1000 + 350;
    src.onended = () => { if (A.voiceSrc === src) { A.voiceSrc = null; A.playingUntil = now() + 300; } };
    src.start();
  } catch (err) { diag('voice reply failed to play: ' + (err && err.name)); }
}
function stopSpeech() {
  if ('speechSynthesis' in window) speechSynthesis.cancel();
  if (A.voiceSrc) { try { A.voiceSrc.stop(); } catch (_) { /* ignore */ } A.voiceSrc = null; }
  A.playingUntil = 0;
}

// ---------------------------------------------------------------- controls

$('#type-row').addEventListener('submit', (e) => {
  e.preventDefault();
  const t = $('#text').value.trim();
  if (!t) return;
  primeSpeech();
  if (S.info.locked || S.info.screensaver) { toast('Your Mac is locked: unlock it to continue.'); return; }
  if (!send({ t: 'text', text: t })) { toast('Not connected to your Mac.'); return; }
  $('#text').value = ''; $('#send').disabled = true;
  $('#text').blur();
  $('#heard').textContent = t; awaitReply();
});
$('#text').addEventListener('input', () => { $('#send').disabled = !$('#text').value.trim(); });
$('#send').disabled = true;
$('#stop').addEventListener('click', () => {
  if (S.rec) endUtterance(false);
  stopSpeech();
  send({ t: 'stop' });
  buzz();
});
$('#approve').addEventListener('click', () => { send({ t: 'confirm', ok: true }); $('#confirm').hidden = true; buzz(); });
$('#decline').addEventListener('click', () => { send({ t: 'confirm', ok: false }); $('#confirm').hidden = true; buzz(); });
$('#continue').addEventListener('click', () => { send({ t: 'continue' }); $('#paused').hidden = true; });

// Menu
function toggleMenu(on) { $('#menu').hidden = !on; $('#scrim').hidden = !on; if (on) updateStreamStats(); }
$('#menu-btn').addEventListener('click', () => toggleMenu($('#menu').hidden));
$('#mac-btn').addEventListener('click', () => toggleMenu($('#menu').hidden));
$('#scrim').addEventListener('click', () => toggleMenu(false));
$('#m-speak').checked = S.speak;
$('#m-speak').addEventListener('change', (e) => {
  S.speak = e.target.checked; localStorage.setItem('glide.speak', S.speak ? '1' : '0');
  if (S.speak) primeSpeech(); else stopSpeech();
});
$('#m-unpair').addEventListener('click', () => {
  if (!confirm('Unpair this iPhone? To remove it from your Mac too, use Revoke in Glide ▸ Phone.')) return;
  toggleMenu(false);
  forgetToken('Unpaired. Make a new code on your Mac to pair again.');
});
$('#use-safari').addEventListener('click', () => { const c = new URLSearchParams(location.search).get('pair'); if (c) pair(c); else showScreen('pair'); });

// ---------------------------------------------------------------- stats + connection quality

function updateStreamStats() {
  const s = S.stats;
  const lat = s.lat.length ? Math.round(s.lat.reduce((a, b) => a + b, 0) / s.lat.length) : 0;
  $('#m-stream').textContent = S.connected ? `${s.fps} fps · ${s.kbps} KB/s · ${Math.round(s.rtt)} ms` : 'Offline';
  return lat;
}
function setDot() {
  const d = $('#dot');
  d.className = 'dot';
  if (!S.connected) return;
  d.classList.add(S.stats.rtt < 150 ? 'good' : S.stats.rtt < 400 ? 'ok' : 'bad');
}
let statsTick = 0;
setInterval(() => {
  const s = S.stats, t = now(), dt = (t - s.lastAt) / 1000;
  s.fps = Math.round(s.frames / dt); s.kbps = Math.round(s.bytes / 1024 / dt);
  s.frames = 0; s.bytes = 0; s.lastAt = t;
  const lat = updateStreamStats();
  if (S.connected) send({ t: 'ping', c: now() });
  if (++statsTick % 5 === 0 && S.connected) send({ t: 'stats', fps: s.fps, kbps: s.kbps, lat, rtt: Math.round(s.rtt) });
  window.__glideStats = { fps: s.fps, kbps: s.kbps, lat, rtt: Math.round(s.rtt) };
}, 2000);

// ---------------------------------------------------------------- the cloud (same 7-lobe blob as the Mac's HUD)

// Same as Blob.draw in HUD.swift: milky white body, cyan-blue inside, violet hotspot, white rim, navy pointer.
function drawCloud(cv, t, lvl, busy, fill = 0.6) {
  const g = cv.getContext('2d'), W = cv.width, H = cv.height;
  g.clearRect(0, 0, W, H);
  const cx = W / 2, cy = H / 2, R = Math.min(W, H) / 2 * fill;
  const speed = busy ? 2.2 : 1, depth = 0.03 + lvl * 0.25 + (busy ? 0.06 : 0), wob = 0.006 + lvl * 0.025 + (busy ? 0.008 : 0);
  const rot = t * (busy ? 0.5 : 0.12);
  const flower = (scale) => {
    const p = new Path2D(), n = 168;
    for (let i = 0; i <= n; i++) {
      const a = i / n * Math.PI * 2;
      let lobe = 0;
      for (let k = 0; k < 7; k++) {
        const ca = k / 7 * Math.PI * 2 + rot;
        let dA = a - ca; dA = Math.atan2(Math.sin(dA), Math.cos(dA));
        const rl = 0.40 + depth * 0.25 * Math.sin(t * 2.3 * speed + k * 1.9), d = 0.62, sd = d * Math.sin(dA);
        if (Math.abs(sd) <= rl) lobe = Math.max(lobe, d * Math.cos(dA) + Math.sqrt(rl * rl - sd * sd));
      }
      const ripple = 1 + wob * (Math.sin(2 * a + t * 1.7 * speed) + 0.7 * Math.sin(5 * a - t * 2.6 * speed) + 0.4 * Math.sin(9 * a + t * 3.9 * speed));
      const r = R * scale * lobe * ripple;
      const x = cx + r * Math.cos(a), y = cy + r * Math.sin(a);
      i ? p.lineTo(x, y) : p.moveTo(x, y);
    }
    p.closePath();
    return p;
  };
  const body = flower(1);

  // Soft glow behind: sky blue, with violet underneath; both swell with your voice.
  g.save();
  g.fillStyle = '#edf7ff';
  g.shadowColor = `rgba(110,100,255,${0.18 + lvl * 0.3 + (busy ? 0.12 : 0)})`; g.shadowBlur = R * (0.5 + lvl * 0.5); g.shadowOffsetY = R * 0.12;
  g.fill(body);
  g.shadowColor = `rgba(140,217,255,${0.45 + lvl * 0.45})`; g.shadowBlur = R * (0.28 + lvl * 0.5); g.shadowOffsetY = 0;
  g.fill(flower(1.02));
  g.restore();

  g.fillStyle = '#edf7ff'; g.fill(body);
  g.save(); g.clip(body);
  const grad = g.createRadialGradient(cx, cy, 0, cx, cy, R * 1.0);
  grad.addColorStop(0, '#2e8cf7'); grad.addColorStop(0.3, '#40b3fa'); grad.addColorStop(0.6, '#5cd9fa');
  grad.addColorStop(0.82, 'rgba(158,235,255,0.75)'); grad.addColorStop(1, 'rgba(237,247,255,0)');
  g.fillStyle = grad; g.fillRect(0, 0, W, H);
  // Violet-blue hotspot under the pointer.
  g.save();
  g.translate(cx + R * 0.08, cy + R * 0.42); g.scale(1, 0.8);
  const hr = R * (0.26 + lvl * 0.08) * 1.7;
  const hg = g.createRadialGradient(0, 0, 0, 0, 0, hr);
  const ha = 0.75 + lvl * 0.25;
  hg.addColorStop(0, `rgba(84,92,242,${ha})`); hg.addColorStop(0.5, `rgba(84,92,242,${ha * 0.55})`); hg.addColorStop(1, 'rgba(84,92,242,0)');
  g.fillStyle = hg; g.fillRect(-hr, -hr, hr * 2, hr * 2);
  g.restore();
  // Inner white rim.
  g.shadowColor = '#fff'; g.shadowBlur = R * 0.1;
  g.strokeStyle = 'rgba(255,255,255,0.95)'; g.lineWidth = R * 0.12; g.stroke(body);
  g.restore();
  g.strokeStyle = 'rgba(107,133,179,0.7)'; g.lineWidth = Math.max(1, R * 0.012); g.stroke(body);

  // Rounded arrowhead pointer (tip up-left), navy, nudged by your voice.
  const bob = Math.sin(t * (busy ? 4.5 : 1.8)) * R * (0.008 + lvl * 0.025);
  const P = (x, y) => [cx + R * x * 1.2, cy + R * y * 1.2 + bob];
  const A_ = P(-0.34, -0.36), B = P(0.40, -0.06), D = P(0.15, 0.11), C = P(-0.04, 0.41);
  const tri = new Path2D();
  tri.moveTo((C[0] + A_[0]) / 2, (C[1] + A_[1]) / 2);
  tri.arcTo(A_[0], A_[1], B[0], B[1], R * 0.13);
  tri.arcTo(B[0], B[1], D[0], D[1], R * 0.09);
  tri.arcTo(D[0], D[1], C[0], C[1], R * 0.06);
  tri.arcTo(C[0], C[1], A_[0], A_[1], R * 0.09);
  tri.closePath();
  const p0 = P(0, -0.34), p1 = P(0, 0.41);
  const lg = g.createLinearGradient(p0[0], p0[1], p1[0], p1[1]);
  lg.addColorStop(0, 'rgb(8,92,120)'); lg.addColorStop(1, 'rgb(5,13,92)');
  g.fillStyle = lg; g.fill(tri);
}

// The glass panel's height decides where the screen sits.
function sheetResized() {
  const top = $('#sheet').getBoundingClientRect().top;
  document.documentElement.style.setProperty('--sheet-h', Math.max(0, innerHeight - top) + 'px');
  layout();
}
new ResizeObserver(sheetResized).observe($('#sheet'));
addEventListener('resize', sheetResized);

// ---------------------------------------------------------------- one animation loop

const orbCv = $('#orb-cv');
const barEls = [...document.querySelectorAll('#bars i')];
let orbLvl = 0;

function frame(t) {
  const secs = t / 1000;
  document.querySelectorAll('canvas.cloud').forEach((cv) => {
    if (cv.offsetParent === null) return;
    const busy = S.screen === 'connecting';
    drawCloud(cv, secs, cv.classList.contains('sleepy') ? 0 : 0.05 + 0.05 * Math.sin(secs * 2), busy);
  });
  const st = S.hud.state, busy = st === 'thinking' || st === 'acting';
  orbLvl += ((S.micOn ? A.level * (S.rec || (S.stream && S.hud.hearing) ? 1.4 : 0.8) : 0) - orbLvl) * 0.35;
  drawCloud(orbCv, secs, Math.min(1, orbLvl), busy, 0.6);
  if (talking()) {
    // The sound bar follows your voice: taller as you speak louder, a gentle ripple across the bars.
    const lv = Math.min(1, (S.rec || (S.stream && S.micOn) ? A.level : (S.hud.level || 0) * 1.2 + 0.15) * 1.6);
    barEls.forEach((b, i) => {
      const wave = 0.55 + 0.45 * Math.sin(secs * 9 + i * 0.9);
      const shape = 1 - Math.abs(i - (barEls.length - 1) / 2) / barEls.length;
      b.style.height = (5 + 28 * lv * wave * (0.5 + shape)).toFixed(1) + 'px';
    });
  } else if (S.awaiting) renderWait();
  renderInk(t);
  requestAnimationFrame(frame);
}
requestAnimationFrame(frame);

// ---------------------------------------------------------------- boot

if ('serviceWorker' in navigator) navigator.serviceWorker.register('/sw.js').catch(() => {});

(function boot() {
  const code = new URLSearchParams(location.search).get('pair');
  if (S.token) {
    if (code) history.replaceState(null, '', '/');
    connect();
  } else if (code) {
    $('#pair-code').value = code.length > 4 ? code.slice(0, 4) + '-' + code.slice(4) : code;
    if (isIOS && !standalone) showScreen('install');   // add to Home Screen first; the icon opens with the code
    else pair(code);
  } else {
    showScreen('pair');
  }
})();

window.__glide = { S, A, onFrame, onText, showScreen, toast, renderHUD, renderInfo, layout, renderMic, updatePill, updateTalk };

// The soft background glows reach past the screen edge; never let focusing the message box slide the page sideways.
{ const app = document.getElementById('app');
  if (app) app.addEventListener('scroll', () => { if (app.scrollLeft || app.scrollTop) { app.scrollLeft = 0; app.scrollTop = 0; } }); }
