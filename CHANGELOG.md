# Changelog

## v1.4.0

### Motion and feel (iPhone and Apple Watch)
- **Talk button:** springs in under your thumb and bounces back on release; while you talk, two red rings grow and shrink with your voice and the waveform icon animates. Haptic taps on start and stop now come from the button itself, so they also fire when talking through walkie-talkie mode.
- **Rolling numbers:** unheard counts on badges, the Unheard banner and the Play unheard buttons tick over instead of jumping.
- **Messages arriving:** new messages and outbox items slide into the conversation; conversations glide to the top of the list when a message arrives; badges and unheard dots pop in and fade out.
- **Now playing:** the playing bubble gets a yellow outline and a slight lift, play/stop icons morph, and the waveform fills smoothly.
- **Outbox:** messages being sent shimmer; a message that fails to send shakes once with an error haptic.
- **Smoother state changes:** the walkie-talkie caption, the Unheard banner and the Play unheard row animate in and out.
- **Reduce Motion:** every animation turns off when Reduce Motion is on in Settings > Accessibility > Motion; haptics stay.
- All timings come from one shared file (`Shared/Motion.swift`) so motion stays consistent.

### Relay
- No changes; version bumped to 1.4.0 to match the apps.

## v1.3.0

### New features & UX
- **Account recovery / device migration:** Generate a 16-character recovery key in **Settings** (`POST /api/me/recovery`) and sign back into an existing account on a new phone (`POST /api/recover`) using your invite code, recovery key, and server password.
- **Real voice waveforms & playback progress:** Recorded clips capture 18 peak buckets (`X-Waveform`) stored on the relay and rendered in `MessageRow`, filling in yellow with elapsed/total duration during playback.
- **Failed-upload outbox:** Clips that fail to send on iPhone or Apple Watch stay saved locally in `LocalStore` and appear in the thread with tap-to-retry and swipe/button discard.
- **Walkie-talkie switch confirmation:** Enabling Walkie-talkie mode when another conversation is already tuned prompts before switching.
- **Apple Watch play-all unheard:** Added a top-level **Play unheard** button on `WatchChannelList` alongside per-conversation playback.

### Relay hardening & bug fixes
- Rate-limit failed `POST /api/register` and `POST /api/recover` attempts per IP (`429`).
- Clean up `direct` channels and audio for both participants when removing a contact or deleting an account; close active WebSockets (`4001` / `4002`) and notify peers on account deletion, contact removal, and user rename.
- Preserve existing `ptt_token` / `ptt_channel_id` in `POST /api/devices` unless explicitly passed or cleared (`null`).
- Retry APNs pushes once on a fresh HTTP/2 session after `GOAWAY` or session errors, and normalize PEM keys loaded from disk.
- Clean up audio files if message insertion fails, sweep orphaned `.m4a` files, add `PRAGMA busy_timeout = 5000`, cap `X-Duration-Ms` (`180s`), and handle audio read stream errors/aborts safely.
- Send WebSocket bearer tokens via `Authorization` header instead of `?token=`, share Keychain `CredentialStore` across iOS and watchOS, deactivate `AVAudioSession` after in-app recording/playback, coordinate `AppModel` and `PTTController` audio playback, guard background PTT downloads with a `UIBackgroundTaskIdentifier` + fallback notification, offload `LocalStore` persistence to a background queue, isolate `-demo` storage, and clean up Watch temp files and idle timers.

### CI
- Updated GitHub Actions workflows to Node 24-native action majors (#1) and refreshed simulator screenshots.

_v1.2.0 was withdrawn; its changes ship in v1.3.0._

## v1.1.0
- Self-hosted Docker Compose stack at repo root (`docker-compose.yml` + `docker-compose.build.yml`) with inline `APNS_KEY` support and `PUID`/`PGID` entrypoint.
- CI image smoke-testing and multi-arch GHCR builds on `v*` tags.

## v1.0.0
- Initial release: iOS `PushToTalk` app, watchOS companion app, and self-hosted Node 24 relay.
