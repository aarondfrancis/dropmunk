#!/usr/bin/env node
/**
 * Local test receiver for OS Drop.
 * Verifies Standard Webhooks v1 HMAC-SHA256 signatures and saves dropped files.
 *
 * Usage:
 *   DROP_SECRET=dev-secret node scripts/test-receiver.mjs
 *   # Then configure OS Drop endpoint: http://127.0.0.1:8787/drops
 */
import http from 'node:http';
import crypto from 'node:crypto';
import fs from 'node:fs';
import path from 'node:path';

const PORT = Number(process.env.PORT || 8787);
const SECRET = process.env.DROP_SECRET || '';
const OUT_DIR = process.env.DROP_DIR || '/tmp/os-drop-inbox';

fs.mkdirSync(OUT_DIR, { recursive: true });

function verifySignature(headers, rawBody, secret) {
  if (!secret) return { ok: true, note: 'unsigned (no DROP_SECRET set)' };
  const id = headers['webhook-id'];
  const ts = headers['webhook-timestamp'];
  const sig = headers['webhook-signature'];
  if (!id || !ts || !sig || !/^v1,[0-9a-f]{64}$/.test(sig)) {
    return { ok: false, note: 'missing or malformed signature headers' };
  }
  const age = Math.abs(Math.floor(Date.now() / 1000) - Number(ts));
  if (!Number.isFinite(age) || age > 300) {
    return { ok: false, note: `timestamp outside 5m window (${age}s)` };
  }
  const expected = crypto
    .createHmac('sha256', secret)
    .update(`${id}.${ts}.`)
    .update(rawBody)
    .digest();
  const actual = Buffer.from(sig.slice(3), 'hex');
  if (expected.length !== actual.length || !crypto.timingSafeEqual(expected, actual)) {
    return { ok: false, note: 'HMAC-SHA256 mismatch' };
  }
  return { ok: true, note: 'v1 HMAC-SHA256 verified' };
}

const server = http.createServer((req, res) => {
  if (req.method !== 'POST') {
    res.writeHead(405, { 'Content-Type': 'application/json' });
    res.end(JSON.stringify({ error: 'Use POST' }));
    return;
  }

  const chunks = [];
  req.on('data', chunk => chunks.push(chunk));
  req.on('end', () => {
    const rawBody = Buffer.concat(chunks);
    const check = verifySignature(req.headers, rawBody, SECRET);
    if (!check.ok) {
      console.log(`✗ Rejected: ${check.note}`);
      res.writeHead(401, { 'Content-Type': 'application/json' });
      res.end(JSON.stringify({ ok: false, error: check.note }));
      return;
    }

    if (req.headers['x-drop-ping'] === '1') {
      console.log(`✓ Ping handshake OK (${check.note})`);
      res.writeHead(200, { 'Content-Type': 'application/json' });
      res.end(JSON.stringify({ ok: true, ping: true, auth: check.note }));
      return;
    }

    const rawName = decodeURIComponent(req.headers['x-drop-filename'] || 'drop.bin');
    const safeName = path.basename(rawName).replace(/[^a-zA-Z0-9._ -]/g, '_');
    const route = req.headers['x-drop-route'] || 'auto';
    const dest = path.join(OUT_DIR, `${Date.now()}-${safeName}`);
    fs.writeFileSync(dest, rawBody);

    console.log(`✓ Received "${safeName}" (${rawBody.length} B, route=${route}, ${check.note}) -> ${dest}`);
    res.writeHead(200, { 'Content-Type': 'application/json' });
    res.end(JSON.stringify({ ok: true, file: safeName, bytes: rawBody.length, route, savedTo: dest }));
  });
});

server.listen(PORT, '127.0.0.1', () => {
  console.log(`OS Drop test receiver listening on http://127.0.0.1:${PORT}/drops`);
  console.log(`Saving drops to ${OUT_DIR}`);
  console.log(SECRET ? `HMAC verification ENABLED (DROP_SECRET set)` : `HMAC verification DISABLED (set DROP_SECRET=... to enforce)`);
});
