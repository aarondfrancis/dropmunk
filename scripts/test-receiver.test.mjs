import { test } from 'node:test';
import assert from 'node:assert/strict';
import { once } from 'node:events';
import { createHash, createHmac } from 'node:crypto';
import { mkdtemp, readFile, readdir, rm } from 'node:fs/promises';
import { request } from 'node:http';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { createTestReceiver } from './test-receiver.mjs';

const secret = 'fixture-key';
function headers(body) {
  const id = 'test-drop';
  const ts = String(Math.floor(Date.now() / 1000));
  const signature = createHmac('sha256', secret).update(`${id}.${ts}.`).update(body).digest('hex');
  return {
    'webhook-id': id, 'webhook-timestamp': ts, 'webhook-signature': 'v1,' + signature,
    'x-drop-filename': 'test%20file.bin', 'x-drop-size': String(body.length),
    'x-drop-sha256': createHash('sha256').update(body).digest('hex'),
  };
}

async function fixture(t, log = () => {}) {
  const outDir = await mkdtemp(join(tmpdir(), 'osdrop-inbox-'));
  const server = createTestReceiver({ secret, outDir, log });
  t.after(async () => {
    server.closeAllConnections();
    await new Promise(resolve => server.close(resolve));
    await rm(outDir, { recursive: true, force: true });
  });
  server.listen(0, '127.0.0.1');
  await once(server, 'listening');
  const url = `http://127.0.0.1:${server.address().port}/drops`;
  const post = (body, extra) => fetch(url, { method: 'POST', body, headers: { ...headers(body), ...extra } });
  return { outDir, url, post, server };
}

test('streams simultaneous signed uploads without collisions', async t => {
  const { outDir, post } = await fixture(t);
  const body = Buffer.alloc(2 * 1024 * 1024 + 7, 127);
  const drops = await Promise.all([post(body), post(body)]);
  for (const response of drops) {
    assert.equal(response.status, 200);
    const drop = await response.json();
    assert.equal(drop.file, 'test file.bin');
    assert.equal(drop.bytes, body.length);
    assert.deepEqual(await readFile(drop.savedTo), body);
  }
  assert.equal((await readdir(outDir)).length, 2);
});

test('ping and rejected uploads leave no files', async t => {
  const { outDir, post } = await fixture(t);
  const body = Buffer.from('fixture');
  assert.equal((await (await post(body, { 'x-drop-ping': '1' })).json()).ping, true);
  assert.equal((await post(body, headers(Buffer.from('another fixture')))).status, 401);
  assert.equal((await post(body, { 'x-drop-size': '99' })).status, 400);
  assert.equal((await post(body, { 'x-drop-filename': '%' })).status, 400);
  assert.deepEqual(await readdir(outDir), []);
});

test('aborted requests remove partial output', { timeout: 5000 }, async t => {
  let settled;
  const finished = new Promise(resolve => { settled = resolve; });
  const { outDir, url, server } = await fixture(t, settled);
  const started = once(server, 'request');
  const body = Buffer.alloc(100_000);
  const req = request(url, { method: 'POST', headers: headers(body) });
  req.on('error', () => {});
  req.write(body.subarray(0, 5000));
  await started;
  req.destroy();
  assert.equal(await finished, 'Receive failed');
  assert.deepEqual(await readdir(outDir), []);
});
