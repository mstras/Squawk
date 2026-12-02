import { test, before, after } from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import crypto from 'node:crypto';
import WebSocket from 'ws';
import { createRelay } from '../src/server.js';
import { APNs } from '../src/apns.js';

const SECRET = 'test-secret';
let relay, base, dataDir;
const pushes = [];
const fakeApns = {
  enabled: true,
  async send(p) { pushes.push(p); return { status: 200 }; },
  close() {},
};

before(async () => {
  dataDir = fs.mkdtempSync(path.join(os.tmpdir(), 'squawk-'));
  relay = createRelay({ dataDir, registrationSecret: SECRET, apns: fakeApns, log: () => {} });
  await new Promise((r) => relay.server.listen(0, r));
  base = `http://127.0.0.1:${relay.server.address().port}`;
});
after(async () => { await relay.close(); fs.rmSync(dataDir, { recursive: true, force: true }); });

async function api(method, p, { token, json, body, headers = {} } = {}) {
  const res = await fetch(base + p, {
    method,
    headers: {
      ...(token ? { authorization: `Bearer ${token}` } : {}),
      ...(json ? { 'content-type': 'application/json' } : {}),
      ...headers,
    },
    body: json ? JSON.stringify(json) : body,
  });
  const text = await res.text();
  let data = null;
  try { data = text ? JSON.parse(text) : null; } catch { data = text; }
  return { status: res.status, data };
}

const register = async (name) => (await api('POST', '/api/register', { json: { name, secret: SECRET } })).data;
const fakeAudio = () => Buffer.concat([Buffer.from('....ftypM4A '), crypto.randomBytes(200)]);
const sendAudio = (token, channelId, extra = {}) => api('POST', `/api/channels/${channelId}/messages`, {
  token, body: fakeAudio(), headers: { 'content-type': 'audio/mp4', 'x-duration-ms': '2400', ...extra },
});
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

test('registration requires the server password', async () => {
  const bad = await api('POST', '/api/register', { json: { name: 'Eve', secret: 'nope' } });
  assert.equal(bad.status, 403);
  const ok = await register('Alice');
  assert.ok(ok.token);
  assert.match(ok.user.inviteCode, /^[A-Z2-9]{6}$/);
  assert.equal((await api('GET', '/api/me')).status, 401);
});

test('registration rate-limits repeated failed password attempts', async () => {
  const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), 'squawk-rl-'));
  const rlRelay = createRelay({ dataDir: tmpDir, registrationSecret: SECRET, maxRegisterFailures: 2, log: () => {} });
  await new Promise((r) => rlRelay.server.listen(0, r));
  const rlBase = `http://127.0.0.1:${rlRelay.server.address().port}`;
  try {
    for (let i = 0; i < 2; i++) {
      const r = await fetch(`${rlBase}/api/register`, {
        method: 'POST', headers: { 'content-type': 'application/json' },
        body: JSON.stringify({ name: 'Eve', secret: 'wrong' }),
      });
      assert.equal(r.status, 403);
    }
    const blocked = await fetch(`${rlBase}/api/register`, {
      method: 'POST', headers: { 'content-type': 'application/json' },
      body: JSON.stringify({ name: 'Eve', secret: SECRET }),
    });
    assert.equal(blocked.status, 429);
  } finally {
    await rlRelay.close();
    fs.rmSync(tmpDir, { recursive: true, force: true });
  }
});

test('direct conversation: send, unheard queue, audio download, mark heard', async () => {
  const a = await register('Alice');
  const b = await register('Bob');

  const contact = await api('POST', '/api/contacts', { token: a.token, json: { inviteCode: b.user.inviteCode.toLowerCase() } });
  assert.equal(contact.status, 201);
  assert.equal(contact.data.kind, 'direct');
  assert.equal(contact.data.name, 'Bob');

  // Adding again returns the same conversation, from either side.
  const again = await api('POST', '/api/contacts', { token: b.token, json: { inviteCode: a.user.inviteCode } });
  assert.equal(again.data.id, contact.data.id);
  assert.equal(again.data.name, 'Alice');

  // Bob listens on the websocket (via Authorization header).
  const ws = new WebSocket(`${base.replace('http', 'ws')}/ws`, { headers: { authorization: `Bearer ${b.token}` } });
  const events = [];
  ws.on('message', (d) => events.push(JSON.parse(d)));
  await new Promise((r) => ws.on('open', r));

  const sent = await sendAudio(a.token, contact.data.id);
  assert.equal(sent.status, 201);
  assert.equal(sent.data.senderName, 'Alice');
  assert.equal(sent.data.durationMs, 2400);

  await sleep(100);
  const msgEvent = events.find((e) => e.type === 'message');
  assert.equal(msgEvent.message.id, sent.data.id);
  assert.equal(msgEvent.message.heard, false);

  const unheard = await api('GET', '/api/messages/unheard', { token: b.token });
  assert.deepEqual(unheard.data.map((m) => m.id), [sent.data.id]);
  assert.equal((await api('GET', '/api/messages/unheard', { token: a.token })).data.length, 0);

  const channels = await api('GET', '/api/channels', { token: b.token });
  assert.equal(channels.data[0].unheard, 1);

  const audio = await fetch(`${base}/api/messages/${sent.data.id}/audio`, { headers: { authorization: `Bearer ${b.token}` } });
  assert.equal(audio.status, 200);
  assert.equal(audio.headers.get('content-type'), 'audio/mp4');

  const heard = await api('POST', `/api/messages/${sent.data.id}/heard`, { token: b.token });
  assert.equal(heard.data.unheard, 0);
  const history = await api('GET', `/api/channels/${contact.data.id}/messages`, { token: b.token });
  assert.equal(history.data[0].heard, true);
  ws.close();
});

test('idempotent upload with client message id', async () => {
  const a = await register('Ann');
  const b = await register('Ben');
  const c = (await api('POST', '/api/contacts', { token: a.token, json: { inviteCode: b.user.inviteCode } })).data;
  const id = crypto.randomUUID();
  const one = await sendAudio(a.token, c.id, { 'x-message-id': id });
  const two = await sendAudio(a.token, c.id, { 'x-message-id': id });
  assert.equal(one.status, 201);
  assert.equal(two.status, 200);
  assert.equal((await api('GET', '/api/messages/unheard', { token: b.token })).data.length, 1);
});

test('group channel: join by code, fan-out, non-members blocked, leave', async () => {
  const a = await register('Carol');
  const b = await register('Dan');
  const c = await register('Erin');
  const outsider = await register('Mallory');

  const group = (await api('POST', '/api/channels', { token: a.token, json: { name: 'Family' } })).data;
  assert.equal(group.kind, 'group');
  assert.match(group.joinCode, /^[A-Z2-9]{6}$/);
  await api('POST', '/api/channels/join', { token: b.token, json: { joinCode: group.joinCode } });
  await api('POST', '/api/channels/join', { token: c.token, json: { joinCode: group.joinCode } });

  const sent = await sendAudio(a.token, group.id);
  assert.equal(sent.status, 201);
  for (const t of [b.token, c.token]) {
    assert.equal((await api('GET', '/api/messages/unheard', { token: t })).data.length, 1);
  }

  assert.equal((await sendAudio(outsider.token, group.id)).status, 404);
  assert.equal((await fetch(`${base}/api/messages/${sent.data.id}/audio`, { headers: { authorization: `Bearer ${outsider.token}` } })).status, 404);

  assert.equal((await api('DELETE', `/api/channels/${group.id}`, { token: c.token })).status, 204);
  assert.equal((await api('GET', '/api/messages/unheard', { token: c.token })).data.length, 0);
});

test('push routing: PTT push to tuned-in device, alert otherwise', async () => {
  const a = await register('Faye');
  const b = await register('Gus');
  const c = (await api('POST', '/api/contacts', { token: a.token, json: { inviteCode: b.user.inviteCode } })).data;
  const other = (await api('POST', '/api/channels', { token: b.token, json: { name: 'Other' } })).data;

  await api('POST', '/api/devices', { token: b.token, json: {
    deviceId: 'phone', platform: 'ios', apnsToken: 'alert-tok', pttToken: 'ptt-tok', pttChannelId: c.id, sandbox: true,
  } });

  pushes.length = 0;
  await sendAudio(a.token, c.id);
  await sleep(50);
  assert.equal(pushes.length, 1);
  assert.equal(pushes[0].kind, 'ptt');
  assert.equal(pushes[0].deviceToken, 'ptt-tok');
  assert.equal(pushes[0].payload.activeSpeaker, 'Faye');

  // Tuned to a different channel -> falls back to a regular notification.
  await api('POST', '/api/devices', { token: b.token, json: {
    deviceId: 'phone', platform: 'ios', pttToken: 'ptt-tok', pttChannelId: other.id, sandbox: true,
  } });
  pushes.length = 0;
  await sendAudio(a.token, c.id);
  await sleep(50);
  assert.equal(pushes.length, 1);
  assert.equal(pushes[0].kind, 'alert');
  assert.equal(pushes[0].deviceToken, 'alert-tok'); // kept from the earlier registration
  assert.equal(pushes[0].payload.aps.badge, 2);

  // Omitting pttToken preserves the existing PTT tuning; passing null clears it.
  await api('POST', '/api/channels/join', { token: a.token, json: { joinCode: other.joinCode } });
  await api('POST', '/api/devices', { token: b.token, json: {
    deviceId: 'phone', platform: 'ios', apnsToken: 'alert-tok-2', sandbox: true,
  } });
  pushes.length = 0;
  await sendAudio(a.token, other.id);
  await sleep(50);
  assert.equal(pushes.length, 1);
  assert.equal(pushes[0].kind, 'ptt');

  await api('POST', '/api/devices', { token: b.token, json: {
    deviceId: 'phone', platform: 'ios', pttToken: null, pttChannelId: null, sandbox: true,
  } });
  pushes.length = 0;
  await sendAudio(a.token, other.id);
  await sleep(50);
  assert.equal(pushes.length, 1);
  assert.equal(pushes[0].kind, 'alert');
  assert.equal(pushes[0].deviceToken, 'alert-tok-2');
});

test('removing direct contact or deleting account cleans up channels and closes websockets', async () => {
  const a = await register('Kim');
  const b = await register('Leo');
  const c = (await api('POST', '/api/contacts', { token: a.token, json: { inviteCode: b.user.inviteCode } })).data;
  await sendAudio(a.token, c.id);

  assert.equal((await api('DELETE', `/api/channels/${c.id}`, { token: a.token })).status, 204);
  assert.equal((await api('GET', '/api/channels', { token: b.token })).data.length, 0);
  assert.equal((await api('GET', '/api/messages/unheard', { token: b.token })).data.length, 0);

  // Account deletion closes active WS and clears direct channel for peer.
  const a2 = await register('Mia');
  await api('POST', '/api/contacts', { token: a2.token, json: { inviteCode: b.user.inviteCode } });
  const wsA = new WebSocket(`${base.replace('http', 'ws')}/ws`, { headers: { authorization: `Bearer ${a2.token}` } });
  const wsB = new WebSocket(`${base.replace('http', 'ws')}/ws`, { headers: { authorization: `Bearer ${b.token}` } });
  await Promise.all([new Promise((r) => wsA.on('open', r)), new Promise((r) => wsB.on('open', r))]);
  const bEvents = [];
  wsB.on('message', (d) => bEvents.push(JSON.parse(d)));
  const closedA = new Promise((r) => wsA.on('close', (code) => r(code)));

  assert.equal((await api('DELETE', '/api/me', { token: a2.token })).status, 204);
  assert.equal(await closedA, 4001);
  await sleep(50);
  assert.ok(bEvents.some((e) => e.type === 'channels'));
  assert.equal((await api('GET', '/api/channels', { token: b.token })).data.length, 0);
  wsB.close();
});

test('retention sweep keeps unheard and removes old heard messages', async () => {
  const a = await register('Hal');
  const b = await register('Ivy');
  const c = (await api('POST', '/api/contacts', { token: a.token, json: { inviteCode: b.user.inviteCode } })).data;
  const m1 = (await sendAudio(a.token, c.id)).data;
  const m2 = (await sendAudio(a.token, c.id)).data;
  await api('POST', `/api/messages/${m1.id}/heard`, { token: b.token });

  // Age both messages by 60 days.
  const { DatabaseSync } = await import('node:sqlite');
  const db = new DatabaseSync(path.join(dataDir, 'squawk.db'));
  db.prepare('UPDATE messages SET created_at = created_at - ? WHERE id IN (?, ?)').run(60 * 86400000, m1.id, m2.id);
  db.close();

  // Add an aged orphaned audio file and ensure sweep removes it.
  const orphan = path.join(dataDir, 'audio', `${crypto.randomUUID().toUpperCase()}.m4a`);
  fs.writeFileSync(orphan, Buffer.from('orphan'));
  const oldTime = new Date(Date.now() - 120_000);
  fs.utimesSync(orphan, oldTime, oldTime);

  relay.sweep();
  const history = (await api('GET', `/api/channels/${c.id}/messages`, { token: b.token })).data.map((m) => m.id);
  assert.deepEqual(history, [m2.id]);
  assert.equal(fs.existsSync(orphan), false);
});

test('APNs JWT is a valid ES256 signature', () => {
  const { privateKey, publicKey } = crypto.generateKeyPairSync('ec', { namedCurve: 'P-256' });
  const keyPath = path.join(dataDir, 'key.p8');
  fs.writeFileSync(keyPath, privateKey.export({ type: 'pkcs8', format: 'pem' }));
  const apns = new APNs({ keyPath, keyId: 'KEY123', teamId: 'TEAM123', bundleId: 'com.example', log: () => {} });
  const [h, c, s] = apns.token().split('.');
  assert.deepEqual(JSON.parse(Buffer.from(h, 'base64url')), { alg: 'ES256', kid: 'KEY123' });
  assert.equal(JSON.parse(Buffer.from(c, 'base64url')).iss, 'TEAM123');
  const ok = crypto.verify('sha256', Buffer.from(`${h}.${c}`), { key: publicKey, dsaEncoding: 'ieee-p1363' }, Buffer.from(s, 'base64url'));
  assert.ok(ok);
});

test('APNs key can be pasted inline in any common shape', () => {
  const { privateKey } = crypto.generateKeyPairSync('ec', { namedCurve: 'P-256' });
  const pem = privateKey.export({ type: 'pkcs8', format: 'pem' });
  const body = pem.split('\n').filter((l) => l && !l.startsWith('-----')).join('');
  const shapes = {
    multiline: pem,
    escaped: pem.replace(/\n/g, '\\n'),
    oneLineWithSpaces: pem.replace(/\n/g, ' '),
    bareBody: body,
  };
  for (const [name, keyPem] of Object.entries(shapes)) {
    const apns = new APNs({ keyPem, keyId: 'K', teamId: 'T', bundleId: 'com.example', log: () => {} });
    assert.ok(apns.enabled, `${name} should enable push`);
  }
});

test('APNs stays disabled (no crash) when the key is missing or bad', () => {
  const logs = [];
  const missing = new APNs({ keyPath: '/nonexistent/AuthKey.p8', keyId: 'K', teamId: 'T', bundleId: 'b', log: (m) => logs.push(m) });
  assert.equal(missing.enabled, false);
  const bad = new APNs({ keyPem: 'not a key', keyId: 'K', teamId: 'T', bundleId: 'b', log: (m) => logs.push(m) });
  assert.equal(bad.enabled, false);
  assert.ok(logs.some((l) => l.includes('push disabled')));
});

test('waveform header is sanitized and persisted with messages', async () => {
  const a = await register('Nora');
  const b = await register('Owen');
  const c = (await api('POST', '/api/contacts', { token: a.token, json: { inviteCode: b.user.inviteCode } })).data;
  const sent = await sendAudio(a.token, c.id, { 'x-waveform': '10,50,150,-5,80' });
  assert.equal(sent.status, 201);
  assert.deepEqual(sent.data.waveform, [10, 50, 100, 0, 80]);

  const unheard = await api('GET', '/api/messages/unheard', { token: b.token });
  assert.deepEqual(unheard.data[0].waveform, [10, 50, 100, 0, 80]);
});

test('account recovery issues a new token, preserves channels, and rotates old session', async () => {
  const a = await register('Pat');
  const b = await register('Quinn');
  await api('POST', '/api/contacts', { token: a.token, json: { inviteCode: b.user.inviteCode } });

  const rec = await api('POST', '/api/me/recovery', { token: a.token });
  assert.equal(rec.status, 200);
  assert.match(rec.data.recoveryCode, /^[A-Z2-9]{4}(-[A-Z2-9]{4}){3}$/);

  const bad = await api('POST', '/api/recover', {
    json: { secret: SECRET, inviteCode: a.user.inviteCode, recoveryCode: 'XXXX-XXXX-XXXX-XXXX' },
  });
  assert.equal(bad.status, 403);

  const wsOld = new WebSocket(`${base.replace('http', 'ws')}/ws`, { headers: { authorization: `Bearer ${a.token}` } });
  await new Promise((r) => wsOld.on('open', r));
  const wsClosed = new Promise((r) => wsOld.on('close', (code) => r(code)));

  const ok = await api('POST', '/api/recover', {
    json: { secret: SECRET, inviteCode: a.user.inviteCode.toLowerCase(), recoveryCode: rec.data.recoveryCode.toLowerCase() },
  });
  assert.equal(ok.status, 200);
  assert.equal(ok.data.user.id, a.user.id);
  assert.notEqual(ok.data.token, a.token);
  assert.equal(await wsClosed, 4002);

  assert.equal((await api('GET', '/api/me', { token: a.token })).status, 401);
  assert.equal((await api('GET', '/api/channels', { token: ok.data.token })).data.length, 1);
});
