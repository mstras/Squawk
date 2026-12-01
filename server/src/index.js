import { createRelay } from './server.js';
import { APNs } from './apns.js';

const env = process.env;
const log = (...a) => console.log(new Date().toISOString(), ...a);

if (!env.REGISTRATION_SECRET) {
  log('[squawk] REGISTRATION_SECRET is not set. Set it in the compose file (it is the password people enter in the app).');
  process.exit(1);
}

const apns = new APNs({
  keyPem: env.APNS_KEY,
  keyPath: env.APNS_KEY_PATH ?? '/keys/AuthKey.p8',
  keyId: env.APNS_KEY_ID,
  teamId: env.APNS_TEAM_ID,
  bundleId: env.APNS_BUNDLE_ID,
  log,
});

const relay = createRelay({
  dataDir: env.DATA_DIR ?? '/data',
  registrationSecret: env.REGISTRATION_SECRET,
  heardRetentionDays: Number(env.HEARD_RETENTION_DAYS ?? 30),
  unheardRetentionDays: Number(env.UNHEARD_RETENTION_DAYS ?? 90),
  apns,
  log,
});

const port = Number(env.PORT ?? 8787);
relay.server.listen(port, () => log(`[squawk] relay listening on :${port}`));

for (const sig of ['SIGINT', 'SIGTERM']) {
  process.on(sig, async () => {
    log(`[squawk] ${sig}, shutting down`);
    await relay.close();
    process.exit(0);
  });
}
