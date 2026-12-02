import http from 'node:http';
import crypto from 'node:crypto';
import fs from 'node:fs';
import path from 'node:path';
import { WebSocketServer } from 'ws';
import { openDatabase } from './db.js';

const MAX_AUDIO_BYTES = 8 * 1024 * 1024; // ~8 MB; a 2-minute AAC clip is well under this
const MAX_JSON_BYTES = 64 * 1024;
const MAX_DURATION_MS = 180_000;
const REGISTER_WINDOW_MS = 15 * 60 * 1000;
const ALLOWED_MIME = new Set(['audio/mp4', 'audio/m4a', 'audio/x-m4a', 'audio/aac', 'audio/mpeg']);

const sha256 = (s) => crypto.createHash('sha256').update(s).digest('hex');
const uuid = () => crypto.randomUUID().toUpperCase();
const now = () => Date.now();

// Unambiguous upper-case code alphabet (no 0/O/1/I).
const CODE_ALPHABET = 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789';
function code(len = 6) {
  const bytes = crypto.randomBytes(len);
  let out = '';
  for (const b of bytes) out += CODE_ALPHABET[b % CODE_ALPHABET.length];
  return out;
}

class HttpError extends Error {
  constructor(status, message) { super(message); this.status = status; }
}

function safeEqual(a, b) {
  const ab = Buffer.from(String(a));
  const bb = Buffer.from(String(b));
  return ab.length === bb.length && crypto.timingSafeEqual(ab, bb);
}

function readBody(req, limit) {
  return new Promise((resolve, reject) => {
    const chunks = [];
    let size = 0;
    req.on('data', (chunk) => {
      size += chunk.length;
      if (size > limit) {
        reject(new HttpError(413, 'Payload too large'));
        req.destroy();
        return;
      }
      chunks.push(chunk);
    });
    req.on('end', () => resolve(Buffer.concat(chunks)));
    req.on('error', reject);
  });
}

async function readJson(req) {
  const buf = await readBody(req, MAX_JSON_BYTES);
  if (!buf.length) return {};
  try { return JSON.parse(buf.toString('utf8')); } catch { throw new HttpError(400, 'Invalid JSON'); }
}

function send(res, status, body) {
  const data = body === undefined ? '' : JSON.stringify(body);
  res.writeHead(status, { 'content-type': 'application/json', 'cache-control': 'no-store' });
  res.end(data);
}

function cleanName(name, max = 40) {
  const n = String(name ?? '').trim().replace(/\s+/g, ' ');
  if (!n) throw new HttpError(400, 'Name is required');
  return n.slice(0, max);
}

/**
 * @param {{dataDir: string, registrationSecret: string, apns?: import('./apns.js').APNs,
 *          heardRetentionDays?: number, unheardRetentionDays?: number,
 *          maxRegisterFailures?: number, log?: Function}} opts
 */
export function createRelay({
  dataDir,
  registrationSecret,
  apns,
  heardRetentionDays = 30,
  unheardRetentionDays = 90,
  maxRegisterFailures = 10,
  log = console.log,
}) {
  if (!registrationSecret) throw new Error('REGISTRATION_SECRET is required');
  const db = openDatabase(dataDir);
  const audioDir = path.join(dataDir, 'audio');
  fs.mkdirSync(audioDir, { recursive: true });
  const audioPath = (id) => path.join(audioDir, `${id}.m4a`);

  // ---- queries -------------------------------------------------------------
  const q = {
    userByToken: db.prepare('SELECT * FROM users WHERE token_hash = ?'),
    userById: db.prepare('SELECT * FROM users WHERE id = ?'),
    userByInvite: db.prepare('SELECT * FROM users WHERE invite_code = ?'),
    insertUser: db.prepare('INSERT INTO users (id, name, token_hash, invite_code, created_at) VALUES (?, ?, ?, ?, ?)'),
    renameUser: db.prepare('UPDATE users SET name = ? WHERE id = ?'),
    setRecoveryHash: db.prepare('UPDATE users SET recovery_hash = ? WHERE id = ?'),
    rotateToken: db.prepare('UPDATE users SET token_hash = ? WHERE id = ?'),
    deleteUser: db.prepare('DELETE FROM users WHERE id = ?'),

    upsertDevice: db.prepare(`
      INSERT INTO devices (id, user_id, platform, apns_token, ptt_token, ptt_channel_id, sandbox, updated_at)
      VALUES (?, ?, ?, ?, ?, ?, ?, ?)
      ON CONFLICT (user_id, id) DO UPDATE SET
        platform = excluded.platform,
        apns_token = CASE WHEN ? THEN excluded.apns_token ELSE devices.apns_token END,
        ptt_token = CASE WHEN ? THEN excluded.ptt_token ELSE devices.ptt_token END,
        ptt_channel_id = CASE WHEN ? THEN excluded.ptt_channel_id ELSE devices.ptt_channel_id END,
        sandbox = excluded.sandbox,
        updated_at = excluded.updated_at`),
    devicesForUser: db.prepare('SELECT * FROM devices WHERE user_id = ?'),
    clearApnsToken: db.prepare('UPDATE devices SET apns_token = NULL WHERE apns_token = ?'),
    clearPttToken: db.prepare('UPDATE devices SET ptt_token = NULL, ptt_channel_id = NULL WHERE ptt_token = ?'),

    channel: db.prepare('SELECT * FROM channels WHERE id = ?'),
    channelByJoinCode: db.prepare("SELECT * FROM channels WHERE join_code = ? AND kind = 'group'"),
    channelByDirectKey: db.prepare('SELECT * FROM channels WHERE direct_key = ?'),
    insertChannel: db.prepare('INSERT INTO channels (id, kind, name, join_code, direct_key, created_by, created_at) VALUES (?, ?, ?, ?, ?, ?, ?)'),
    deleteChannel: db.prepare('DELETE FROM channels WHERE id = ?'),
    channelMessageIds: db.prepare('SELECT id FROM messages WHERE channel_id = ?'),
    renameChannel: db.prepare('UPDATE channels SET name = ? WHERE id = ?'),
    isMember: db.prepare('SELECT 1 FROM members WHERE channel_id = ? AND user_id = ?'),
    addMember: db.prepare('INSERT OR IGNORE INTO members (channel_id, user_id, joined_at) VALUES (?, ?, ?)'),
    removeMember: db.prepare('DELETE FROM members WHERE channel_id = ? AND user_id = ?'),
    memberCount: db.prepare('SELECT COUNT(*) AS n FROM members WHERE channel_id = ?'),
    members: db.prepare(`
      SELECT u.id, u.name FROM members m JOIN users u ON u.id = m.user_id
      WHERE m.channel_id = ? ORDER BY m.joined_at`),
    channelsForUser: db.prepare(`
      SELECT c.*,
        (SELECT COUNT(*) FROM deliveries d JOIN messages msg ON msg.id = d.message_id
           WHERE msg.channel_id = c.id AND d.user_id = ? AND d.heard_at IS NULL) AS unheard,
        (SELECT MAX(created_at) FROM messages msg WHERE msg.channel_id = c.id) AS last_message_at
      FROM channels c JOIN members m ON m.channel_id = c.id
      WHERE m.user_id = ?`),

    insertMessage: db.prepare('INSERT INTO messages (id, channel_id, sender_id, duration_ms, mime, size, waveform, created_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?)'),
    insertDelivery: db.prepare('INSERT OR IGNORE INTO deliveries (message_id, user_id, heard_at) VALUES (?, ?, NULL)'),
    message: db.prepare('SELECT * FROM messages WHERE id = ?'),
    messagesInChannel: db.prepare(`
      SELECT msg.*, u.name AS sender_name, d.heard_at
      FROM messages msg
      LEFT JOIN users u ON u.id = msg.sender_id
      LEFT JOIN deliveries d ON d.message_id = msg.id AND d.user_id = ?
      WHERE msg.channel_id = ? AND msg.created_at < ?
      ORDER BY msg.created_at DESC LIMIT ?`),
    unheardForUser: db.prepare(`
      SELECT msg.*, u.name AS sender_name, NULL AS heard_at
      FROM deliveries d
      JOIN messages msg ON msg.id = d.message_id
      LEFT JOIN users u ON u.id = msg.sender_id
      WHERE d.user_id = ? AND d.heard_at IS NULL
      ORDER BY msg.created_at ASC`),
    unheardCount: db.prepare('SELECT COUNT(*) AS n FROM deliveries WHERE user_id = ? AND heard_at IS NULL'),
    markHeard: db.prepare('UPDATE deliveries SET heard_at = ? WHERE message_id = ? AND user_id = ? AND heard_at IS NULL'),
    markChannelHeard: db.prepare(`
      UPDATE deliveries SET heard_at = ?
      WHERE user_id = ? AND heard_at IS NULL
        AND message_id IN (SELECT id FROM messages WHERE channel_id = ?)`),

    expiredMessages: db.prepare(`
      SELECT id FROM messages msg WHERE
        (msg.created_at < ? AND NOT EXISTS (
          SELECT 1 FROM deliveries d WHERE d.message_id = msg.id AND d.heard_at IS NULL))
        OR msg.created_at < ?`),
    deleteMessage: db.prepare('DELETE FROM messages WHERE id = ?'),
  };

  const tx = (fn) => (...args) => {
    db.exec('BEGIN');
    try { const r = fn(...args); db.exec('COMMIT'); return r; } catch (e) { db.exec('ROLLBACK'); throw e; }
  };

  // ---- presentation --------------------------------------------------------
  function channelView(c, viewerId) {
    const members = q.members.all(c.id);
    let name = c.name;
    if (c.kind === 'direct') {
      const other = members.find((m) => m.id !== viewerId);
      name = other ? other.name : 'Unknown';
    }
    return {
      id: c.id,
      kind: c.kind,
      name,
      joinCode: c.kind === 'group' ? c.join_code : null,
      members,
      unheard: c.unheard ?? 0,
      lastMessageAt: c.last_message_at ?? null,
      createdAt: c.created_at,
    };
  }

  function parseWaveform(raw) {
    if (!raw) return null;
    try {
      const list = Array.isArray(raw) ? raw : String(raw).trim().startsWith('[') ? JSON.parse(raw) : String(raw).split(',');
      if (!Array.isArray(list)) return null;
      const clean = list.slice(0, 32).map((n) => Math.max(0, Math.min(100, Math.round(Number(n))))).filter(Number.isFinite);
      return clean.length ? clean : null;
    } catch {
      return null;
    }
  }

  function messageView(m) {
    let waveform = null;
    if (m.waveform) {
      try { waveform = JSON.parse(m.waveform); } catch { waveform = null; }
    }
    return {
      id: m.id,
      channelId: m.channel_id,
      senderId: m.sender_id,
      senderName: m.sender_name ?? q.userById.get(m.sender_id)?.name ?? 'Unknown',
      durationMs: m.duration_ms,
      mime: m.mime,
      size: m.size,
      waveform,
      createdAt: m.created_at,
      heard: m.heard_at !== null && m.heard_at !== undefined,
    };
  }

  function listChannels(userId) {
    return q.channelsForUser.all(userId, userId)
      .map((c) => channelView(c, userId))
      .sort((a, b) => (b.lastMessageAt ?? b.createdAt) - (a.lastMessageAt ?? a.createdAt));
  }

  // ---- realtime ------------------------------------------------------------
  /** userId -> Set<WebSocket> */
  const sockets = new Map();
  function emit(userId, event) {
    const set = sockets.get(userId);
    if (!set) return;
    const data = JSON.stringify(event);
    for (const ws of set) if (ws.readyState === 1) ws.send(data);
  }
  function emitToChannel(channelId, event, exceptUserId) {
    for (const m of q.members.all(channelId)) if (m.id !== exceptUserId) emit(m.id, event);
  }

  // ---- push ----------------------------------------------------------------
  async function pushNewMessage(message, channel, recipientId) {
    if (!apns?.enabled) return;
    const devices = q.devicesForUser.all(recipientId);
    const badge = q.unheardCount.get(recipientId).n;
    const view = messageView(message);
    const seconds = Math.max(1, Math.round(message.duration_ms / 1000));
    const recipientChannelName = channelView(channel, recipientId).name;
    const data = { messageId: message.id, channelId: channel.id, senderName: view.senderName, durationMs: message.duration_ms };

    await Promise.all(devices.map(async (d) => {
      // If this device has tuned its PushToTalk channel to this conversation, wake it with a PTT push so the
      // system plays the message hands-free (even when locked). Otherwise fall back to a normal notification.
      if (d.ptt_token && d.ptt_channel_id === channel.id) {
        const r = await apns.send({
          deviceToken: d.ptt_token, sandbox: !!d.sandbox, kind: 'ptt',
          payload: { ...data, activeSpeaker: view.senderName },
        });
        if (r.status === 200) return;
        if (r.status === 410 || r.reason === 'BadDeviceToken') q.clearPttToken.run(d.ptt_token);
      }
      if (d.apns_token) {
        const title = channel.kind === 'group' ? recipientChannelName : view.senderName;
        const body = channel.kind === 'group'
          ? `${view.senderName}: voice message (${seconds}s)`
          : `Voice message (${seconds}s)`;
        const r = await apns.send({
          deviceToken: d.apns_token, sandbox: !!d.sandbox, kind: 'alert',
          payload: {
            aps: { alert: { title, body }, sound: 'default', badge, 'thread-id': channel.id, category: 'VOICE_MESSAGE' },
            ...data,
          },
        });
        if (r.status === 410 || r.reason === 'BadDeviceToken' || r.reason === 'Unregistered') q.clearApnsToken.run(d.apns_token);
      }
    }));
  }

  // ---- auth ----------------------------------------------------------------
  function auth(req) {
    const header = req.headers.authorization ?? '';
    const token = header.startsWith('Bearer ') ? header.slice(7) : null;
    if (!token) throw new HttpError(401, 'Missing token');
    const user = q.userByToken.get(sha256(token));
    if (!user) throw new HttpError(401, 'Invalid token');
    return user;
  }

  function requireMember(channelId, userId) {
    const channel = q.channel.get(channelId);
    if (!channel || !q.isMember.get(channelId, userId)) throw new HttpError(404, 'Channel not found');
    return channel;
  }

  function uniqueCode(lookup) {
    for (let i = 0; i < 20; i++) {
      const c = code();
      if (!lookup.get(c)) return c;
    }
    throw new HttpError(500, 'Could not allocate code');
  }

  // ---- handlers ------------------------------------------------------------
  const createDirect = tx((me, other) => {
    const key = [me.id, other.id].sort().join(':');
    let channel = q.channelByDirectKey.get(key);
    if (!channel) {
      const id = uuid();
      q.insertChannel.run(id, 'direct', null, null, key, me.id, now());
      channel = q.channel.get(id);
    }
    q.addMember.run(channel.id, me.id, now());
    q.addMember.run(channel.id, other.id, now());
    return channel;
  });

  const createGroup = tx((me, name) => {
    const id = uuid();
    q.insertChannel.run(id, 'group', name, uniqueCode(q.channelByJoinCode), null, me.id, now());
    q.addMember.run(id, me.id, now());
    return q.channel.get(id);
  });

  const storeMessage = tx((id, channel, sender, durationMs, mime, size, waveform) => {
    const ts = now();
    q.insertMessage.run(id, channel.id, sender.id, durationMs, mime, size, waveform ? JSON.stringify(waveform) : null, ts);
    for (const m of q.members.all(channel.id)) if (m.id !== sender.id) q.insertDelivery.run(id, m.id);
    return q.message.get(id);
  });

  function deleteMessageFiles(ids) {
    for (const id of ids) fs.rm(audioPath(id), { force: true }, () => {});
  }

  const leaveChannel = tx((channel, user) => {
    if (channel.kind === 'direct') {
      const ids = q.channelMessageIds.all(channel.id).map((r) => r.id);
      q.deleteChannel.run(channel.id);
      return ids;
    }
    q.removeMember.run(channel.id, user.id);
    // Drop the leaver's unheard backlog for this channel.
    q.markChannelHeard.run(now(), user.id, channel.id);
    if (q.memberCount.get(channel.id).n === 0) {
      const ids = q.channelMessageIds.all(channel.id).map((r) => r.id);
      q.deleteChannel.run(channel.id);
      return ids;
    }
    return [];
  });

  const registerFailures = new Map();
  function clientIp(req) {
    const fwd = req.headers['x-forwarded-for'];
    if (typeof fwd === 'string' && fwd.trim()) return fwd.split(',')[0].trim();
    return req.socket?.remoteAddress ?? 'unknown';
  }
  function checkRegisterRateLimit(ip) {
    const entry = registerFailures.get(ip);
    if (!entry) return;
    if (now() > entry.resetAt) { registerFailures.delete(ip); return; }
    if (entry.count >= maxRegisterFailures) throw new HttpError(429, 'Too many failed attempts; try again later');
  }
  function recordRegisterFailure(ip) {
    if (registerFailures.size > 5000) registerFailures.clear();
    const t = now();
    const entry = registerFailures.get(ip);
    if (!entry || t > entry.resetAt) registerFailures.set(ip, { count: 1, resetAt: t + REGISTER_WINDOW_MS });
    else entry.count += 1;
  }

  function notifyPeersForUserChannels(userId) {
    const notified = new Set();
    for (const c of q.channelsForUser.all(userId, userId)) {
      for (const m of q.members.all(c.id)) {
        if (m.id !== userId && !notified.has(m.id)) {
          notified.add(m.id);
          emit(m.id, { type: 'channels' });
        }
      }
    }
  }

  async function route(req, res, url) {
    const { pathname } = url;
    const method = req.method;
    let m;

    if (method === 'GET' && pathname === '/healthz') return send(res, 200, { ok: true });

    if (method === 'POST' && pathname === '/api/register') {
      const ip = clientIp(req);
      checkRegisterRateLimit(ip);
      const body = await readJson(req);
      if (!safeEqual(body.secret ?? '', registrationSecret)) {
        recordRegisterFailure(ip);
        throw new HttpError(403, 'Wrong server password');
      }
      const name = cleanName(body.name);
      const token = crypto.randomBytes(32).toString('base64url');
      const id = uuid();
      q.insertUser.run(id, name, sha256(token), uniqueCode(q.userByInvite), now());
      const user = q.userById.get(id);
      return send(res, 201, { token, user: { id, name, inviteCode: user.invite_code } });
    }

    if (method === 'POST' && pathname === '/api/recover') {
      const ip = clientIp(req);
      checkRegisterRateLimit(ip);
      const body = await readJson(req);
      if (!safeEqual(body.secret ?? '', registrationSecret)) {
        recordRegisterFailure(ip);
        throw new HttpError(403, 'Wrong server password');
      }
      const inviteCode = String(body.inviteCode ?? '').trim().toUpperCase();
      const recoveryCode = String(body.recoveryCode ?? '').replace(/[^A-Za-z0-9]/g, '').toUpperCase();
      const user = inviteCode ? q.userByInvite.get(inviteCode) : null;
      if (!user || !user.recovery_hash || !recoveryCode || !safeEqual(sha256(recoveryCode), user.recovery_hash)) {
        recordRegisterFailure(ip);
        throw new HttpError(403, 'Invalid invite code or recovery key');
      }
      const token = crypto.randomBytes(32).toString('base64url');
      q.rotateToken.run(sha256(token), user.id);
      const userSockets = sockets.get(user.id);
      if (userSockets) {
        for (const ws of userSockets) ws.close(4002, 'Session rotated');
        sockets.delete(user.id);
      }
      return send(res, 200, { token, user: { id: user.id, name: user.name, inviteCode: user.invite_code } });
    }

    const me = auth(req);

    if (pathname === '/api/me/recovery' && method === 'POST') {
      const raw = code(16);
      q.setRecoveryHash.run(sha256(raw), me.id);
      const recoveryCode = raw.match(/.{1,4}/g).join('-');
      return send(res, 200, { recoveryCode });
    }

    if (pathname === '/api/me') {
      if (method === 'GET') return send(res, 200, { id: me.id, name: me.name, inviteCode: me.invite_code });
      if (method === 'PATCH') {
        const body = await readJson(req);
        const name = cleanName(body.name);
        q.renameUser.run(name, me.id);
        notifyPeersForUserChannels(me.id);
        return send(res, 200, { id: me.id, name, inviteCode: me.invite_code });
      }
      if (method === 'DELETE') {
        const channels = q.channelsForUser.all(me.id, me.id);
        const peers = new Set();
        for (const c of channels) {
          for (const m of q.members.all(c.id)) if (m.id !== me.id) peers.add(m.id);
        }
        for (const c of channels) deleteMessageFiles(leaveChannel(c, me));
        q.deleteUser.run(me.id);
        for (const pid of peers) emit(pid, { type: 'channels' });
        const userSockets = sockets.get(me.id);
        if (userSockets) {
          for (const ws of userSockets) ws.close(4001, 'Account deleted');
          sockets.delete(me.id);
        }
        return send(res, 204);
      }
    }

    if (method === 'POST' && pathname === '/api/devices') {
      const b = await readJson(req);
      if (!b.deviceId || !['ios', 'watchos'].includes(b.platform)) throw new HttpError(400, 'deviceId and platform are required');
      const hasApns = Object.hasOwn(b, 'apnsToken') ? 1 : 0;
      const hasPtt = Object.hasOwn(b, 'pttToken') ? 1 : 0;
      const hasPttChannel = Object.hasOwn(b, 'pttChannelId') ? 1 : 0;
      q.upsertDevice.run(
        String(b.deviceId).slice(0, 64), me.id, b.platform,
        b.apnsToken ?? null, b.pttToken ?? null, b.pttChannelId ?? null,
        b.sandbox ? 1 : 0, now(),
        hasApns, hasPtt, hasPttChannel,
      );
      return send(res, 204);
    }

    if (method === 'GET' && pathname === '/api/channels') return send(res, 200, listChannels(me.id));

    if (method === 'POST' && pathname === '/api/contacts') {
      const b = await readJson(req);
      const other = q.userByInvite.get(String(b.inviteCode ?? '').trim().toUpperCase());
      if (!other) throw new HttpError(404, 'No one has that invite code');
      if (other.id === me.id) throw new HttpError(400, "That's your own invite code");
      const channel = createDirect(me, other);
      emit(other.id, { type: 'channels' });
      return send(res, 201, channelView(channel, me.id));
    }

    if (method === 'POST' && pathname === '/api/channels') {
      const b = await readJson(req);
      const channel = createGroup(me, cleanName(b.name, 60));
      return send(res, 201, channelView(channel, me.id));
    }

    if (method === 'POST' && pathname === '/api/channels/join') {
      const b = await readJson(req);
      const channel = q.channelByJoinCode.get(String(b.joinCode ?? '').trim().toUpperCase());
      if (!channel) throw new HttpError(404, 'No channel has that code');
      q.addMember.run(channel.id, me.id, now());
      emitToChannel(channel.id, { type: 'channels' }, me.id);
      return send(res, 200, channelView(channel, me.id));
    }

    if ((m = pathname.match(/^\/api\/channels\/([0-9A-F-]{36})$/i))) {
      const channel = requireMember(m[1].toUpperCase(), me.id);
      if (method === 'PATCH') {
        if (channel.kind !== 'group') throw new HttpError(400, 'Only group channels can be renamed');
        const b = await readJson(req);
        q.renameChannel.run(cleanName(b.name, 60), channel.id);
        emitToChannel(channel.id, { type: 'channels' });
        return send(res, 200, channelView(q.channel.get(channel.id), me.id));
      }
      if (method === 'DELETE') {
        const peers = q.members.all(channel.id).map((member) => member.id).filter((id) => id !== me.id);
        deleteMessageFiles(leaveChannel(channel, me));
        for (const pid of peers) emit(pid, { type: 'channels' });
        return send(res, 204);
      }
    }

    if ((m = pathname.match(/^\/api\/channels\/([0-9A-F-]{36})\/messages$/i))) {
      const channel = requireMember(m[1].toUpperCase(), me.id);

      if (method === 'GET') {
        const limit = Math.min(200, Math.max(1, Number(url.searchParams.get('limit')) || 50));
        const before = Number(url.searchParams.get('before')) || Number.MAX_SAFE_INTEGER;
        const rows = q.messagesInChannel.all(me.id, channel.id, before, limit);
        // The sender's own messages have no delivery row; treat them as heard.
        return send(res, 200, rows.reverse().map((r) => messageView(r.sender_id === me.id ? { ...r, heard_at: r.created_at } : r)));
      }

      if (method === 'POST') {
        const mime = String(req.headers['content-type'] ?? '').split(';')[0].trim();
        if (!ALLOWED_MIME.has(mime)) throw new HttpError(415, 'Send AAC/M4A audio');
        const durationMs = Math.round(Number(req.headers['x-duration-ms']));
        if (!Number.isFinite(durationMs) || durationMs <= 0 || durationMs > MAX_DURATION_MS) {
          throw new HttpError(400, 'Valid X-Duration-Ms header is required');
        }
        const audio = await readBody(req, MAX_AUDIO_BYTES);
        if (audio.length < 32) throw new HttpError(400, 'Empty recording');

        // Accept a client-generated id so retries after a dropped connection don't duplicate messages.
        let id = String(req.headers['x-message-id'] ?? '').toUpperCase();
        if (!/^[0-9A-F-]{36}$/.test(id)) id = uuid();
        const existing = q.message.get(id);
        if (existing) {
          if (existing.sender_id !== me.id) throw new HttpError(409, 'Message id conflict');
          return send(res, 200, messageView({ ...existing, heard_at: existing.created_at }));
        }

        const waveform = parseWaveform(req.headers['x-waveform']);
        await fs.promises.writeFile(audioPath(id), audio);
        let message;
        try {
          message = storeMessage(id, channel, me, durationMs, mime, audio.length, waveform);
        } catch (err) {
          await fs.promises.rm(audioPath(id), { force: true }).catch(() => {});
          throw err;
        }
        const view = messageView(message);

        emitToChannel(channel.id, { type: 'message', message: { ...view, heard: false } }, me.id);
        emit(me.id, { type: 'message', message: { ...view, heard: true } });
        for (const member of q.members.all(channel.id)) {
          if (member.id !== me.id) pushNewMessage(message, channel, member.id).catch((e) => log(`[push] ${e.message}`));
        }
        return send(res, 201, { ...view, heard: true });
      }
    }

    if (method === 'GET' && pathname === '/api/messages/unheard') {
      return send(res, 200, q.unheardForUser.all(me.id).map(messageView));
    }

    if ((m = pathname.match(/^\/api\/messages\/([0-9A-F-]{36})\/(audio|heard)$/i))) {
      const message = q.message.get(m[1].toUpperCase());
      if (!message || !q.isMember.get(message.channel_id, me.id)) throw new HttpError(404, 'Message not found');

      if (m[2] === 'audio' && method === 'GET') {
        const file = audioPath(message.id);
        let stat;
        try { stat = await fs.promises.stat(file); } catch { throw new HttpError(410, 'Audio has expired'); }
        const stream = fs.createReadStream(file);
        stream.on('error', (err) => {
          log(`[http] audio read error ${message.id}: ${err.message}`);
          if (!res.headersSent) send(res, 500, { error: 'Server error' });
          else res.destroy();
        });
        res.on('close', () => stream.destroy());
        res.writeHead(200, {
          'content-type': message.mime,
          'content-length': stat.size,
          'cache-control': 'private, max-age=31536000, immutable',
        });
        stream.pipe(res);
        return;
      }

      if (m[2] === 'heard' && method === 'POST') {
        const changed = q.markHeard.run(now(), message.id, me.id).changes;
        if (changed) {
          emit(me.id, { type: 'heard', messageId: message.id, channelId: message.channel_id });
          emitToChannel(message.channel_id, { type: 'listened', messageId: message.id, userId: me.id, name: me.name }, me.id);
        }
        return send(res, 200, { unheard: q.unheardCount.get(me.id).n });
      }
    }

    if ((m = pathname.match(/^\/api\/channels\/([0-9A-F-]{36})\/heard$/i)) && method === 'POST') {
      const channel = requireMember(m[1].toUpperCase(), me.id);
      q.markChannelHeard.run(now(), me.id, channel.id);
      emit(me.id, { type: 'channels' });
      return send(res, 200, { unheard: q.unheardCount.get(me.id).n });
    }

    throw new HttpError(404, 'Not found');
  }

  // ---- server --------------------------------------------------------------
  const server = http.createServer(async (req, res) => {
    const url = new URL(req.url, 'http://localhost');
    try {
      await route(req, res, url);
    } catch (err) {
      const status = err instanceof HttpError ? err.status : 500;
      if (status === 500) log(`[http] ${req.method} ${url.pathname}: ${err.stack ?? err}`);
      if (!res.headersSent) send(res, status, { error: status === 500 ? 'Server error' : err.message });
      else res.destroy();
    }
  });

  const wss = new WebSocketServer({ noServer: true });
  server.on('upgrade', (req, socket, head) => {
    const url = new URL(req.url, 'http://localhost');
    const authHeader = req.headers.authorization ?? '';
    const token = (authHeader.startsWith('Bearer ') ? authHeader.slice(7) : null) ?? url.searchParams.get('token');
    const user = url.pathname === '/ws' && token ? q.userByToken.get(sha256(token)) : null;
    if (!user) {
      socket.write('HTTP/1.1 401 Unauthorized\r\n\r\n');
      socket.destroy();
      return;
    }
    wss.handleUpgrade(req, socket, head, (ws) => {
      if (!sockets.has(user.id)) sockets.set(user.id, new Set());
      sockets.get(user.id).add(ws);
      ws.isAlive = true;
      ws.on('pong', () => { ws.isAlive = true; });
      ws.on('close', () => sockets.get(user.id)?.delete(ws));
      ws.on('message', () => {}); // clients only listen
      ws.send(JSON.stringify({ type: 'hello', unheard: q.unheardCount.get(user.id).n }));
    });
  });

  const heartbeat = setInterval(() => {
    for (const ws of wss.clients) {
      if (!ws.isAlive) { ws.terminate(); continue; }
      ws.isAlive = false;
      ws.ping();
    }
  }, 30000);

  function sweep() {
    const day = 86400000;
    const ids = q.expiredMessages.all(now() - heardRetentionDays * day, now() - unheardRetentionDays * day).map((r) => r.id);
    for (const id of ids) q.deleteMessage.run(id);
    deleteMessageFiles(ids);
    if (ids.length) log(`[sweep] removed ${ids.length} expired message(s)`);

    // Remove orphaned audio files whose message rows no longer exist (e.g. crash mid-upload).
    const graceCutoff = now() - 60_000;
    let orphans = 0;
    for (const entry of fs.readdirSync(audioDir)) {
      if (!entry.endsWith('.m4a')) continue;
      const id = entry.slice(0, -4);
      if (q.message.get(id)) continue;
      const full = path.join(audioDir, entry);
      try {
        if (fs.statSync(full).mtimeMs < graceCutoff) {
          fs.rmSync(full, { force: true });
          orphans += 1;
        }
      } catch { /* file already removed */ }
    }
    if (orphans) log(`[sweep] removed ${orphans} orphaned audio file(s)`);
  }
  sweep();
  const sweeper = setInterval(sweep, 6 * 3600000);

  return {
    server,
    sweep,
    close() {
      clearInterval(heartbeat);
      clearInterval(sweeper);
      for (const ws of wss.clients) ws.terminate();
      wss.close();
      apns?.close();
      return new Promise((resolve) => server.close(() => { db.close(); resolve(); }));
    },
  };
}
