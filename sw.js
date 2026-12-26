const CACHE_NAME = 'step-viewer-pwa-v15';
const ASSETS = [
  './',
  './index.html',
  './manifest.json',
  './egg-data.js',
  './libs/three.module.js',
  './libs/OrbitControls.js',
  './libs/occt-import-js.js',
  './libs/occt-import-js.wasm'
];

self.addEventListener('install', (e) => {
  e.waitUntil(caches.open(CACHE_NAME).then((cache) => cache.addAll(ASSETS)));
  self.skipWaiting();
});

self.addEventListener('activate', (e) => {
  e.waitUntil(
    caches.keys().then((keys) =>
      Promise.all(keys.filter((k) => k !== CACHE_NAME).map((k) => caches.delete(k)))
    )
  );
  self.clients.claim();
});

self.addEventListener('fetch', (e) => {
  const url = new URL(e.request.url);
  if (e.request.method !== 'GET' || url.pathname.includes('/api/') || url.pathname.includes('/models/')) {
    return;
  }
  // HTML 页面（./ 和 index.html）改为网络优先，确保每次更新即时生效；离线时才回退缓存
  const isHtml = e.request.mode === 'navigate' || url.pathname.endsWith('/') || url.pathname.endsWith('.html');
  if (isHtml) {
    e.respondWith(
      fetch(e.request, { cache: 'no-store' })
        .then((res) => {
          const copy = res.clone();
          caches.open(CACHE_NAME).then((cache) => cache.put(e.request, copy));
          return res;
        })
        .catch(() => caches.match(e.request))
    );
    return;
  }
  // libs/ 等大体积静态依赖继续走缓存优先
  e.respondWith(
    caches.match(e.request).then((cached) => cached || fetch(e.request))
  );
});
