// Keepalive Companion service worker — shows the "Mac is offline" push.
self.addEventListener('install', () => self.skipWaiting());
self.addEventListener('activate', (e) => e.waitUntil(self.clients.claim()));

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
