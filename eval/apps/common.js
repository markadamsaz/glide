// Shared by every mock app: report events to the test server and follow the runner's navigation.
const APP = document.body.dataset.app;
const PARAMS = new URLSearchParams(location.search);

function ev(type, data = {}) {
  fetch('/api/event', {
    method: 'POST', headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({ app: APP, type, data, t: Date.now() }),
  }).catch(() => {});
}
// The app's whole visible state, sent after every change. The runner checks the last one.
function snap(state) { ev('state', state); }

// The runner moves this tab by bumping a version number; each page knows the version it was opened with.
(function follow() {
  const mine = Number(PARAMS.get('v') || 0);
  setInterval(async () => {
    try {
      const j = await (await fetch('/api/nav')).json();
      if (j.ver !== mine) location.href = j.url;
    } catch (e) {}
  }, 250);
})();

function $(sel, root = document) { return root.querySelector(sel); }
function $$(sel, root = document) { return [...root.querySelectorAll(sel)]; }
function h(html) { const t = document.createElement('template'); t.innerHTML = html.trim(); return t.content.firstChild; }
function esc(s) { return String(s).replace(/[&<>"]/g, c => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;' }[c])); }
