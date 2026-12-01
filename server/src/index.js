import { createRelay } from './server.js';
import { APNs } from './apns.js';

const env = process.env;
const log = (...a) => console.log(new Date().toISOString(), ...a);

const apns = new APNs({
  keyPath: env.APNS_KEY_PATH,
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
