// Minimal APNs client (token auth, HTTP/2) with no third-party dependencies.
import http2 from 'node:http2';
import crypto from 'node:crypto';
import fs from 'node:fs';

const HOSTS = {
  production: 'https://api.push.apple.com',
  sandbox: 'https://api.sandbox.push.apple.com',
};

function b64url(input) {
  return Buffer.from(input).toString('base64url');
}

/**
 * Accepts the .p8 key pasted into an env var: real newlines, literal "\n" sequences,
 * or the bare base64 body without BEGIN/END lines.
 */
export function normalizePem(raw) {
  const body = String(raw)
    .replace(/\\n/g, '\n')
    .replace(/-----(BEGIN|END)[A-Z ]*-----/g, '')
    .replace(/[^A-Za-z0-9+/=]/g, '');
  return `-----BEGIN PRIVATE KEY-----\n${body.match(/.{1,64}/g)?.join('\n') ?? ''}\n-----END PRIVATE KEY-----\n`;
}

export class APNs {
  /**
   * @param {{keyPem?: string, keyPath?: string, keyId?: string, teamId?: string, bundleId?: string, log?: Function}} opts
   *   keyPem: the .p8 contents (wins over keyPath); keyPath: path to the .p8 file.
   */
  constructor({ keyPem, keyPath, keyId, teamId, bundleId, log = console.log }) {
    this.log = log;
    this.bundleId = bundleId;
    this.enabled = false;

    let pem = keyPem?.trim() ? normalizePem(keyPem) : null;
    if (!pem && keyPath) {
      try { pem = normalizePem(fs.readFileSync(keyPath, 'utf8')); } catch { log(`[apns] no key file at ${keyPath}`); }
    }
    const missing = [!pem && 'APNS_KEY (or a key file)', !keyId && 'APNS_KEY_ID', !teamId && 'APNS_TEAM_ID', !bundleId && 'APNS_BUNDLE_ID'].filter(Boolean);
    if (missing.length) {
      log(`[apns] push disabled (missing ${missing.join(', ')}); the app still works while open`);
      return;
    }
    try {
      this.key = crypto.createPrivateKey(pem);
    } catch (err) {
      log(`[apns] push disabled: could not read the APNs key (${err.message})`);
      return;
    }
    this.enabled = true;
    log(`[apns] push enabled (key ${keyId}, topic ${bundleId})`);
    this.keyId = keyId;
    this.teamId = teamId;
    this.sessions = {};
    this.jwt = null;
    this.jwtIssuedAt = 0;
  }

  token() {
    const now = Math.floor(Date.now() / 1000);
    if (this.jwt && now - this.jwtIssuedAt < 50 * 60) return this.jwt;
    const header = b64url(JSON.stringify({ alg: 'ES256', kid: this.keyId }));
    const claims = b64url(JSON.stringify({ iss: this.teamId, iat: now }));
    const signature = crypto
      .sign('sha256', Buffer.from(`${header}.${claims}`), { key: this.key, dsaEncoding: 'ieee-p1363' })
      .toString('base64url');
    this.jwt = `${header}.${claims}.${signature}`;
    this.jwtIssuedAt = now;
    return this.jwt;
  }

  session(env) {
    const existing = this.sessions[env];
    if (existing && !existing.closed && !existing.destroyed) return existing;
    const s = http2.connect(HOSTS[env]);
    s.on('error', (err) => {
      this.log(`[apns] ${env} session error: ${err.message}`);
      if (this.sessions[env] === s) delete this.sessions[env];
    });
    s.on('goaway', () => {
      if (this.sessions[env] === s) delete this.sessions[env];
      s.close();
    });
    s.on('close', () => {
      if (this.sessions[env] === s) delete this.sessions[env];
    });
    this.sessions[env] = s;
    return s;
  }

  /**
   * Send a push. Resolves to {status, reason}. Never rejects.
   * kind: 'ptt' (PushToTalk wake-up) or 'alert' (regular notification).
   */
  async send(opts) {
    if (!this.enabled) return { status: 0, reason: 'disabled' };
    const env = opts.sandbox ? 'sandbox' : 'production';
    const first = await this._sendOnce(env, opts);
    if (first.retryable) {
      this.sessions[env]?.close();
      delete this.sessions[env];
      const second = await this._sendOnce(env, opts);
      return { status: second.status, reason: second.reason };
    }
    return { status: first.status, reason: first.reason };
  }

  _sendOnce(env, { deviceToken, kind, payload, collapseId }) {
    const headers = {
      ':method': 'POST',
      ':path': `/3/device/${deviceToken}`,
      authorization: `bearer ${this.token()}`,
      'apns-push-type': kind === 'ptt' ? 'pushtotalk' : 'alert',
      'apns-topic': kind === 'ptt' ? `${this.bundleId}.voip-ptt` : this.bundleId,
      'apns-priority': '10',
      // PushToTalk pushes must not be stored for later; alerts may wait up to a day.
      'apns-expiration': kind === 'ptt' ? '0' : String(Math.floor(Date.now() / 1000) + 86400),
    };
    if (collapseId) headers['apns-collapse-id'] = collapseId;
    const body = JSON.stringify(payload);

    return new Promise((resolve) => {
      let req;
      try {
        req = this.session(env).request(headers);
      } catch (err) {
        resolve({ status: 0, reason: err.message, retryable: true });
        return;
      }
      let status = 0;
      let data = '';
      req.setEncoding('utf8');
      req.on('response', (h) => { status = h[':status']; });
      req.on('data', (chunk) => { data += chunk; });
      req.on('end', () => {
        let reason;
        try { reason = data ? JSON.parse(data).reason : undefined; } catch { reason = data; }
        if (status !== 200) this.log(`[apns] ${kind} push -> ${status} ${reason ?? ''}`);
        resolve({ status, reason, retryable: false });
      });
      req.on('error', (err) => {
        const retryable = err.code === 'ERR_HTTP2_INVALID_SESSION' || err.code === 'ERR_HTTP2_GOAWAY_SESSION' || err.code === 'ECONNRESET';
        resolve({ status: 0, reason: err.message, retryable });
      });
      req.setTimeout(10000, () => { req.close(); resolve({ status: 0, reason: 'timeout', retryable: false }); });
      req.end(body);
    });
  }

  close() {
    for (const s of Object.values(this.sessions || {})) s.close();
  }
}
