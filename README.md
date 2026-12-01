# Squawk

A self-hosted replacement for the Apple Watch **Walkie-Talkie** app that Apple removed in watchOS 27.

- **iPhone app** built on Apple's [PushToTalk](https://developer.apple.com/documentation/pushtotalk) framework. You get the system talk button on the Lock Screen and Dynamic Island, and incoming messages play hands-free even when the phone is locked.
- **Apple Watch app.** Hold to talk from your wrist and play what you missed.
- **Unheard messages are saved.** Anything you don't hear live stays in an *Unheard* queue on the server and on your device until you play it. Unheard audio is kept for 90 days by default, heard audio for 30.
- **1-to-1 contacts and group channels.** Add someone with their 6-character invite code, or create a channel and share its join code.
- **Your own relay.** A small Node container on homeserv. Audio never touches a third-party service, apart from Apple's push service for wake-ups.

```
 iPhone ──┐  HTTPS upload / WebSocket      ┌──────────────────────┐   APNs (PushToTalk + alerts)
 Watch  ──┼──────────────────────────────▶ │ squawk-relay (Docker) │ ─────────────────────────────▶ other iPhones
          │                                │ SQLite + /data/audio  │
          └──────── via Pangolin ───────── └──────────────────────┘
```

## How it behaves

| Situation | What happens |
|---|---|
| Conversation has **walkie-talkie mode** on (tuned in) | The relay sends a PushToTalk push, so iOS wakes Squawk and plays the message right away, even when the phone is locked. The system talk button sends to this conversation. |
| Any other conversation | You get a normal notification, the message goes into **Unheard**, and the audio is pre-downloaded so it plays offline. |
| Conversation is open on screen | New messages auto-play (you can turn this off in Settings). |
| Apple Watch | Polls every few seconds while the app is open, auto-plays in the open conversation, and taps your wrist when something new arrives. When the app is closed, iPhone notifications mirror to the watch as usual. |

Apple allows one active PushToTalk channel per app. Only the conversation you're tuned into rings hands-free; the rest queue up as Unheard.

Messages are recorded while you hold the button and sent when you let go. Like the original, the other side hears the whole clip about a second after you release. It doesn't stream audio live mid-sentence.

## 1. Apple Developer setup

1. In **Certificates, IDs & Profiles → Identifiers**, register these App IDs:
   - `com.strasserco.squawk` with the **Push Notifications** and **Push to Talk** capabilities
   - `com.strasserco.squawk.watchkitapp`
2. Under **Keys**, create a key with **Apple Push Notifications service (APNs)** enabled. Download the `AuthKey_XXXXXXXXXX.p8` and note the **Key ID** and your **Team ID**.

## 2. Run the relay on homeserv

```bash
mkdir -p /mnt/two/Containers/squawk-relay && cd /mnt/two/Containers/squawk-relay
# copy server/docker-compose.yml and server/.env.example here
cp .env.example .env              # set REGISTRATION_SECRET and the APNS_* values
cp ~/Downloads/AuthKey_XXXXXXXXXX.p8 ./AuthKey.p8
docker compose up -d
curl localhost:8787/healthz       # {"ok":true}
```

CI publishes the image to `ghcr.io/mstras/squawk-relay:latest` on every push to `main`. If the package is private, either `docker login ghcr.io` on homeserv or make the package public in GitHub → Packages. You can also build it locally: `docker build -t ghcr.io/mstras/squawk-relay:latest server/`.

Expose it through Pangolin, for example `squawk.strasserco.com → 192.168.50.229:8787`. The app uses a WebSocket at `/ws`, which Pangolin passes through.

| Variable | Purpose |
|---|---|
| `REGISTRATION_SECRET` | Password people type in the app to create an account. Only people you give it to can join. |
| `APNS_KEY_PATH`, `APNS_KEY_ID`, `APNS_TEAM_ID`, `APNS_BUNDLE_ID` | Push credentials. Without them the app still works while open, but nothing rings or plays in the background. |
| `HEARD_RETENTION_DAYS` / `UNHEARD_RETENTION_DAYS` | Audio retention (defaults 30 / 90). |

Data lives in `./data` (`squawk.db` plus `audio/*.m4a`). Back up that folder.

Debug builds (run from Xcode) register as **sandbox** APNs devices. TestFlight and App Store builds register as **production**. The relay picks the right APNs host per device, so both can share one relay.

## 3. Build the app

```bash
brew install xcodegen
xcodegen generate
open Squawk.xcodeproj
```

Set your team in **Signing & Capabilities** for both targets, or put it in `DEVELOPMENT_TEAM` in `project.yml`. Then run it on a real iPhone. PushToTalk doesn't work in the Simulator, but the app falls back to in-app hold-to-talk there. For TestFlight, use **Product → Archive** and upload.

On first launch, enter your name, the relay address (`https://squawk.strasserco.com`), and the server password. The watch picks up the login from the phone automatically.

## Using it

1. Tap **+ → Add contact**, then share your invite code or type theirs. Either direction connects you both.
2. Open a conversation and **hold the yellow button** to talk.
3. Turn on **Walkie-talkie mode** for the person or channel you want to hear hands-free and reach from the Lock Screen.
4. Missed messages show a yellow badge. Tap **Play unheard** to hear them in order; they're marked heard as each one finishes.

## Repo layout

```
Shared/        Models, API client, recorder/player, on-device message + audio store (both apps)
Squawk/        iPhone app: PushToTalk controller, app model, SwiftUI views
SquawkWatch/   watchOS app
server/        Relay (Node 24, zero deps besides `ws`), Dockerfile, compose, tests
project.yml    XcodeGen spec
```

Relay API, all under `Authorization: Bearer <token>`: `POST /api/register`, `GET/PATCH/DELETE /api/me`, `POST /api/devices`, `GET /api/channels`, `POST /api/contacts`, `POST /api/channels`, `POST /api/channels/join`, `DELETE /api/channels/:id`, `GET|POST /api/channels/:id/messages`, `GET /api/messages/unheard`, `GET /api/messages/:id/audio`, `POST /api/messages/:id/heard`, `POST /api/channels/:id/heard`, `WS /ws?token=`.
