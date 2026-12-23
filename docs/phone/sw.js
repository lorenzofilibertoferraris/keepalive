// Keepalive Companion service worker — shows the "Mac is offline" push.
self.addEventListener('install', () => self.skipWaiting());
self.addEventListener('activate', (e) => e.waitUntil(self.clients.claim()));

// GitHub Pages lets the page be cached for 10 minutes; always revalidate it so
// reopening the app shows the current version.
self.addEventListener('fetch', (event) => {
  if (event.request.mode !== 'navigate') return;
  event.respondWith(
    fetch(event.request.url, { cache: 'no-cache' }).catch(() => fetch(event.request))
  );
});

self.addEventListener('push', (event) => {
  let data = { title: 'Keepalive', body: 'Your Mac needs you.' };
  try { data = event.data.json(); } catch (_) {}
  event.waitUntil(self.registration.showNotification(data.title || 'Keepalive', {
    body: data.body || '',
    icon: 'icon-180.png',
    badge: 'icon-180.png',
    tag: 'keepalive-offline',
  }));
});

self.addEventListener('notificationclick', (event) => {
  event.notification.close();
  event.waitUntil(clients.matchAll({ type: 'window' }).then((list) =>
    list.length ? list[0].focus() : clients.openWindow('./')
  ));
});
