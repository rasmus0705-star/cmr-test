// Increment with each release so installed phones get a new app shell.
const VERSION = 'cmr-test-v1.0';
const PDF_LIBRARY = 'https://cdn.jsdelivr.net/npm/jspdf@4.2.1/dist/jspdf.umd.min.js';
const ROOT = new URL('./', self.location);
const INDEX = new URL('index.html', ROOT).href;
const SHELL = ['./index.html', './config.js', './driver-api.js', './manifest.webmanifest',
  './icon-192.png', './icon-512.png', './apple-touch-icon.png'];
const shellUrls = new Set(SHELL.map(file => new URL(file, ROOT).href));

self.addEventListener('install', event => {
  event.waitUntil((async () => {
    const cache = await caches.open(VERSION);
    await cache.addAll(SHELL.map(file => new Request(file, { cache: 'reload' })));
    await cache.add(new Request(PDF_LIBRARY, { mode: 'cors' })).catch(() => {});
    await self.skipWaiting();
  })());
});

self.addEventListener('activate', event => {
  event.waitUntil((async () => {
    const keys = await caches.keys();
    await Promise.all(keys.filter(key => key.startsWith('cmr-test-') && key !== VERSION).map(key => caches.delete(key)));
    await self.clients.claim();
  })());
});

self.addEventListener('fetch', event => {
  const request = event.request;
  if (request.method !== 'GET') return;
  const url = new URL(request.url);
  if (request.mode === 'navigate' && url.origin === ROOT.origin &&
      (url.pathname === ROOT.pathname || url.pathname === new URL(INDEX).pathname)) {
    event.respondWith((async () => {
      try {
        // Navigation may carry a driver token. Never cache the request URL.
        const response = await fetch(request);
        if (!response.ok) throw new Error('Navigation unavailable');
        const cache = await caches.open(VERSION);
        await cache.put(INDEX, response.clone());
        return response;
      } catch {
        return (await caches.match(INDEX, { cacheName: VERSION })) || Response.error();
      }
    })());
    return;
  }
  if (!shellUrls.has(url.href) && url.href !== PDF_LIBRARY) return;
  event.respondWith((async () => {
    const cache = await caches.open(VERSION);
    const cached = await cache.match(request);
    if (cached) return cached;
    const response = await fetch(request);
    if (response.ok) await cache.put(request, response.clone());
    return response;
  })());
});
