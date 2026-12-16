// Caches only the app shell so Glide opens instantly and offline. Never caches the screen, the WebSocket or /api.
const VERSION = 'glide-remote-v7';
const SHELL = ['/', '/index.html', '/app.css', '/app.js', '/audio-worklet.js', '/manifest.webmanifest',
  '/icons/icon-180.png', '/icons/icon-192.png', '/icons/icon-512.png'];

self.addEventListener('install', (e) => {
  e.waitUntil(caches.open(VERSION).then((c) => Promise.all(SHELL.map((u) => c.add(new Request(u, { cache: 'reload' })).catch(() => {})))).then(() => self.skipWaiting()));
});

self.addEventListener('activate', (e) => {
  e.waitUntil(caches.keys().then((ks) => Promise.all(ks.filter((k) => k !== VERSION).map((k) => caches.delete(k)))).then(() => self.clients.claim()));
});

self.addEventListener('fetch', (e) => {
  const url = new URL(e.request.url);
  if (e.request.method !== 'GET' || url.origin !== location.origin) return;
  if (url.pathname.startsWith('/api/') || url.pathname === '/ws') return;   // live data: always the network

  if (e.request.mode === 'navigate') {
    // Fresh page when the Mac answers quickly, the cached shell otherwise (so the right "can't reach" screen shows).
    e.respondWith((async () => {
      try {
        const ctl = new AbortController();
        const timer = setTimeout(() => ctl.abort(), 2500);
        const r = await fetch(e.request, { signal: ctl.signal, cache: 'no-cache' });
        clearTimeout(timer);
        if (r.ok) { if (!url.search) { const c = await caches.open(VERSION); c.put('/index.html', r.clone()); } return r; }
        throw new Error('bad status');
      } catch (_) {
        return (await caches.match('/index.html')) || new Response('Offline', { status: 503 });
      }
    })());
    return;
  }

  if (url.search || (!SHELL.includes(url.pathname) && !url.pathname.startsWith('/icons/'))) return;
  // Network first (so a new version shows up at once), the cached copy only when the Mac doesn't answer.
  e.respondWith((async () => {
    try {
      const ctl = new AbortController();
      const timer = setTimeout(() => ctl.abort(), 2500);
      const r = await fetch(e.request, { signal: ctl.signal, cache: 'no-cache' });
      clearTimeout(timer);
      if (r.ok) { const c = await caches.open(VERSION); c.put(url.pathname, r.clone()); return r; }
      throw new Error('bad status');
    } catch (_) {
      return (await caches.match(url.pathname)) || new Response('', { status: 504 });
    }
  })());
});
