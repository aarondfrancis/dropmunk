#!/usr/bin/env node
// Local receiver for Dropmunk's v1 HMAC-SHA256 format (UTF-8 secret, hex digest).
// DROP_SECRET=dev-secret node scripts/test-receiver.mjs
import http from 'node:http';
import crypto from 'node:crypto';
import fs from 'node:fs/promises';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

function send(res, status, body) {
  res.writeHead(status, { 'Content-Type': 'application/json' });
  res.end(JSON.stringify(body));
}

async function receive(req, { secret, outDir }) {
  const headers = req.headers;
  const id = headers['webhook-id'];
  const ts = headers['webhook-timestamp'];
  const sig = headers['webhook-signature'];
  const ping = headers['x-drop-ping'] === '1';
  let hmac;
  if (secret) {
    if (!id || !/^\d+$/.test(ts) || !/^v1,[0-9a-f]{64}$/.test(sig)) {
      req.resume();
      return [401, { ok: false, error: 'missing or malformed signature headers' }];
    }
    if (Math.abs(Math.floor(Date.now() / 1000) - Number(ts)) > 300) {
      req.resume();
      return [401, { ok: false, error: 'timestamp outside 5m window' }];
    }
    hmac = crypto.createHmac('sha256', secret).update(`${id}.${ts}.`);
  }

  let safeName;
  try {
    const rawName = decodeURIComponent(headers['x-drop-filename'] || 'drop.bin');
    safeName = path.basename(rawName).replace(/[^a-zA-Z0-9._ -]/g, '_').slice(0, 200) || 'drop.bin';
  } catch {
    req.resume();
    return [400, { ok: false, error: 'invalid filename encoding' }];
  }

  const uuid = crypto.randomUUID();
  const temp = path.join(outDir, `.${uuid}.partial`);
  const hash = crypto.createHash('sha256');
  let bytes = 0;
  let pending = false;
  try {
    let file;
    if (!ping) {
      await fs.mkdir(outDir, { recursive: true, mode: 0o700 });
      file = await fs.open(temp, 'wx', 0o600);
      pending = true;
    }
    try {
      for await (const chunk of req) {
        hmac?.update(chunk);
        hash.update(chunk);
        bytes += chunk.length;
        if (file) await file.writeFile(chunk);
      }
    } finally {
      await file?.close();
    }
    if (hmac && !crypto.timingSafeEqual(hmac.digest(), Buffer.from(sig.slice(3), 'hex'))) {
      return [401, { ok: false, error: 'HMAC-SHA256 mismatch' }];
    }
    const auth = hmac ? 'v1 HMAC-SHA256 verified' : 'unsigned (no DROP_SECRET set)';
    if (ping) return [200, { ok: true, ping, auth }];
    if ((headers['x-drop-size'] != null && headers['x-drop-size'] !== String(bytes)) ||
        (headers['x-drop-sha256'] != null && headers['x-drop-sha256'] !== hash.digest('hex'))) {
      return [400, { ok: false, error: 'file size or SHA-256 mismatch' }];
    }

    const dest = path.join(outDir, `${uuid}-${safeName}`);
    await fs.rename(temp, dest);
    pending = false;
    const route = headers['x-drop-route'] || 'auto';
    return [200, { ok: true, file: safeName, bytes, route, savedTo: dest }];
  } finally {
    if (pending) await fs.rm(temp, { force: true });
  }
}

export function createTestReceiver({ outDir, secret = '', log = console.log }) {
  return http.createServer(async (req, res) => {
    if (req.method !== 'POST') {
      req.resume();
      return send(res, 405, { error: 'Use POST' });
    }
    try {
      const [status, body] = await receive(req, { outDir, secret });
      log(status, body);
      send(res, status, body);
    } catch (error) {
      log('Receive failed', error.message);
      if (!res.destroyed) send(res, 500, { ok: false, error: 'Could not save drop' });
    }
  });
}

if (fileURLToPath(import.meta.url) === path.resolve(process.argv[1] || '')) {
  const port = Number(process.env.PORT || 8787);
  const secret = process.env.DROP_SECRET || '';
  const outDir = process.env.DROP_DIR || '/tmp/os-drop-inbox';
  const server = createTestReceiver({ secret, outDir });
  server.listen(port, '127.0.0.1', () => {
    console.log(`Dropmunk test receiver listening on http://127.0.0.1:${server.address().port}/drops`);
    console.log(`Saving drops to ${outDir}`);
    console.log(secret ? 'HMAC verification ENABLED' : 'HMAC verification DISABLED (set DROP_SECRET to enforce)');
  });
}
