#!/usr/bin/env node
// Loopback-only demo. It auto-approves a fictional account, discards uploads,
// and forgets all registrations and tokens when you stop it.
import { createHash, randomBytes } from 'node:crypto';
import { readFileSync } from 'node:fs';
import http from 'node:http';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const fixture = readFileSync(new URL('../Tests/OSDropCoreTests/Fixtures/homeos-destinations.json', import.meta.url), 'utf8');
const scope = 'drops:write profile:read';
const random = () => randomBytes(32).toString('base64url');

async function readForm(req) {
  let text = '';
  for await (const chunk of req) {
    text += chunk;
    if (text.length > 16_384) throw new Error('Request too large');
  }
  return text;
}

export function createDestinationDemo(log = console.log) {
  const registrations = new Map();
  const tokens = new Map();
  const server = http.createServer(async (req, res) => {
    const origin = 'http://127.0.0.1:' + server.address().port;
    const json = (status, data) => {
      res.writeHead(status, { 'Content-Type': 'application/json', 'Cache-Control': 'private, no-store' });
      res.end(JSON.stringify(data));
    };
    try {
      if (req.headers.host !== new URL(origin).host || !req.url.startsWith('/')) return json(400, {});
      const { pathname, searchParams: params } = new URL(req.url, origin);
      const route = req.method + ' ' + pathname;
      if (route === 'GET /.well-known/oauth-authorization-server') {
        return json(200, {
          issuer: origin, authorization_endpoint: origin + '/oauth/authorize',
          registration_endpoint: origin + '/oauth/register', token_endpoint: origin + '/oauth/token',
          revocation_endpoint: origin + '/oauth/revoke', response_types_supported: ['code'],
          code_challenge_methods_supported: ['S256'], scopes_supported: scope.split(' '),
          authorization_response_iss_parameter_supported: true,
        });
      }

      if (route === 'POST /oauth/register') {
        const { redirect_uris: redirects } = JSON.parse(await readForm(req));
        if (!Array.isArray(redirects) || redirects.length !== 1 || typeof redirects[0] !== 'string' ||
            !/^http:\/\/127\.0\.0\.1:[1-9]\d{0,4}\/callback$/.test(redirects[0]) || !URL.canParse(redirects[0])) {
          return json(400, { error: 'invalid_redirect_uri' });
        }
        const id = random();
        registrations.set(id, { redirect: redirects[0], expires: Date.now() + 180_000 });
        return json(201, { client_id: id });
      }

      if (route === 'GET /oauth/authorize') {
        const registration = registrations.get(params.get('client_id'));
        if (!registration || registration.expires < Date.now() || registration.redirect !== params.get('redirect_uri') ||
            params.get('scope') !== scope || params.get('response_type') !== 'code' || !params.get('state') ||
            params.get('code_challenge_method') !== 'S256' || !/^[\w-]{43}$/.test(params.get('code_challenge'))) {
          return json(400, { error: 'invalid_request' });
        }
        registration.challenge = params.get('code_challenge');
        registration.code = random();
        const callback = new URL(registration.redirect);
        callback.search = new URLSearchParams({ code: registration.code, state: params.get('state'), iss: origin });
        res.writeHead(302, { Location: callback.href, 'Cache-Control': 'no-store' });
        return res.end();
      }

      if (route === 'POST /oauth/token') {
        const form = new URLSearchParams(await readForm(req));
        const id = form.get('client_id');
        const registration = registrations.get(id);
        if (!registration?.code || registration.expires < Date.now() || form.get('grant_type') !== 'authorization_code' ||
            registration.code !== form.get('code') || registration.redirect !== form.get('redirect_uri') ||
            createHash('sha256').update(form.get('code_verifier') || '').digest('base64url') !== registration.challenge) {
          return json(400, { error: 'invalid_grant' });
        }
        registrations.delete(id);
        const token = random();
        tokens.set(token, id);
        return json(200, { access_token: token, token_type: 'Bearer', scope });
      }

      if (route === 'POST /oauth/revoke') {
        const form = new URLSearchParams(await readForm(req));
        if (tokens.get(form.get('token')) === form.get('client_id')) tokens.delete(form.get('token'));
        return json(200, {});
      }

      const token = req.headers.authorization?.match(/^Bearer ([\w-]+)$/)?.[1];
      if (!tokens.has(token)) return json(401, { error: 'invalid_token' });
      const profile = JSON.parse(fixture.replaceAll('https://home.example.com', origin));
      if (route === 'GET /api/me') return json(200, profile);
      const target = profile.drops.destinations.find(item => item.endpoint === origin + pathname);
      if (!target || req.method !== 'POST') return json(404, {});
      if (req.headers['x-drop-ping'] === '1') {
        req.resume();
        return json(200, { ping: true });
      }

      let bytes = 0;
      const hash = createHash('sha256');
      for await (const chunk of req) {
        bytes += chunk.length;
        if (bytes > target.max_bytes) return json(413, { error: 'file_too_large' });
        hash.update(chunk);
      }
      if (String(bytes) !== req.headers['x-drop-size'] || hash.digest('hex') !== req.headers['x-drop-sha256']) {
        return json(400, { error: 'invalid_payload' });
      }
      if (!tokens.has(token)) return json(401, { error: 'invalid_token' });
      log(target.name + ' received ' + bytes + ' bytes (discarded)');
      return json(200, { destination: target.id, bytes });
    } catch {
      return json(400, { error: 'invalid_request' });
    }
  });
  return server;
}

if (fileURLToPath(import.meta.url) === path.resolve(process.argv[1] || '')) {
  const server = createDestinationDemo();
  server.listen(Number(process.env.PORT || 0), '127.0.0.1', () => {
    console.log('http://127.0.0.1:' + server.address().port);
    console.log('Dropmunk demo. Sign-in is simulated and all uploads are discarded. Press Ctrl-C to stop.');
  });
}
