# Changelog

## v1.2.0

### Relay
- Rate-limit failed `POST /api/register` attempts per IP (`429`) to protect `REGISTRATION_SECRET` from brute force.
- Clean up `direct` channels and audio for both participants when removing a contact or deleting an account; close active WebSockets and notify peers on account deletion, contact removal, and user rename.
- Preserve existing `ptt_token` / `ptt_channel_id` in `POST /api/devices` unless explicitly passed or cleared (`null`).
- Retry APNs pushes once on a fresh HTTP/2 session if the connection receives `GOAWAY` or closes mid-flight, and normalize PEM keys loaded from disk.
- Clean up audio files if message insertion fails, sweep orphaned `.m4a` files, add `PRAGMA busy_timeout = 5000`, cap uploaded message duration, and handle audio read stream errors/aborts safely.
- Expand `server/test/relay.test.js` to cover rate limiting, header-authenticated WebSockets, partial/clear device updates, direct contact/account cleanup, and orphan file sweeping.

### iPhone & Apple Watch
- Move `CredentialStore` to `Shared/` so both iPhone and Apple Watch store bearer tokens in the Keychain (readable after first unlock and included in encrypted device backups), migrating legacy Watch `UserDefaults` credentials automatically.
- Send the WebSocket bearer token via `Authorization` header instead of the URL query string, cancel pending reconnect timers cleanly, and reset backoff when returning to the foreground.
- Deactivate `AVAudioSession` when in-app recording or playback completes, coordinate playback between `AppModel` and `PTTController` so two clips never play over each other, and serialize `registerDevice` calls.
- Improve `PushToTalk` reliability: serialize channel switching (`leave` before `requestJoinChannel`), protect background incoming-audio downloads with a `UIBackgroundTaskIdentifier`, and post a local fallback notification if locked-screen audio download fails.
- Offload `LocalStore` JSON persistence onto a serial background I/O queue, isolate `-demo` storage into `SquawkDemo`, prune old heard messages on Apple Watch, clean up Watch temp `.m4a` files after upload, and update channel `lastMessageAt` on live messages.
- Replace `TalkButton`'s always-running idle meter timer with an active-only task, cancel hold-to-talk if backgrounded on iOS or watchOS, and extract 6-character codes cleanly from pasted share text.

## v1.1.0
- Self-hosted Docker Compose stack at repo root (`docker-compose.yml` + `docker-compose.build.yml`) with inline `APNS_KEY` support and `PUID`/`PGID` entrypoint.
- CI image smoke-testing and multi-arch GHCR builds on `v*` tags.

## v1.0.0
- Initial release: iOS `PushToTalk` app, watchOS companion app, and self-hosted Node 24 relay.
