'use strict';
const test = require('node:test');
const assert = require('node:assert');
const { createApp } = require('../src/app');

function start() {
  return new Promise((resolve) => {
    const server = createApp().listen(0, () => resolve(server));
  });
}

test('healthz returns ok', async () => {
  const server = await start();
  const res = await fetch(`http://127.0.0.1:${server.address().port}/healthz`);
  assert.strictEqual(res.status, 200);
  assert.strictEqual((await res.json()).status, 'ok');
  server.close();
});

test('rejects invalid order id', async () => {
  const server = await start();
  const res = await fetch(`http://127.0.0.1:${server.address().port}/api/orders/abc`);
  assert.strictEqual(res.status, 400);
  server.close();
});
