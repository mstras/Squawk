# Squawk

A self-hosted replacement for the Apple Watch **Walkie-Talkie** app that Apple removed in watchOS 27.

- **iPhone app** built on Apple's [PushToTalk](https://developer.apple.com/documentation/pushtotalk) framework. You get the system talk button on the Lock Screen and Dynamic Island, and incoming messages play hands-free even when the phone is locked.
- **Apple Watch app.** Hold to talk from your wrist and play what you missed.
- **Unheard messages are saved.** Anything you don't hear live stays in an *Unheard* queue on the server and on your device until you play it. Unheard audio is kept for 90 days by default, heard audio for 30.
- **1-to-1 contacts and group channels.** Add someone with their 6-character invite code, or create a channel and share its join code.
- **Your own relay.** A small Node container on homeserv. Audio never touches a third-party service, apart from Apple's push service for wake-ups.

<p align="center">
  <img src="docs/screenshots/iphone-list.png" width="200" alt="Conversations with unheard messages">
  <img src="docs/screenshots/iphone-channel.png" width="200" alt="Group channel">
  <img src="docs/screenshots/iphone-talking.png" width="200" alt="Talking">
  <img src="docs/screenshots/watch-channel.png" width="150" alt="Apple Watch">
</p>

## Screenshots

### iPhone

| Conversations | Group channel | Talking |
|:---:|:---:|:---:|
| <img src="docs/screenshots/iphone-list.png" width="230"> | <img src="docs/screenshots/iphone-channel.png" width="230"> | <img src="docs/screenshots/iphone-talking.png" width="230"> |
| Unheard banner with one-tap **Play all**, per-conversation badges, and the conversation in walkie-talkie mode | Message history, unheard dots, **Play unheard**, hold-to-talk button and the **Walkie-talkie mode** switch | The button turns red while you hold it; the clip sends when you let go |

| Add contact | Settings | Sign in |
|:---:|:---:|:---:|
| <img src="docs/screenshots/iphone-add.png" width="230"> | <img src="docs/screenshots/iphone-settings.png" width="230"> | <img src="docs/screenshots/iphone-onboarding.png" width="230"> |
| Share your invite code, or enter theirs | Profile, recovery key, auto-play, relay status, sign out | First launch: create a new account or sign back in with a recovery key |

### Apple Watch

| Conversations | Conversation | Talking |
|:---:|:---:|:---:|
| <img src="docs/screenshots/watch-list.png" width="170"> | <img src="docs/screenshots/watch-channel.png" width="170"> | <img src="docs/screenshots/watch-talking.png" width="170"> |

Screenshots are made by CI in the iOS and watchOS simulators with sample data (`scripts/screenshots.sh`, which runs the Debug build with `-demo -screen <name>`). They update automatically whenever the app code changes.

## Architecture

```mermaid
flowchart LR
    subgraph Devices
        P1["iPhone<br/>(PushToTalk)"]
        W1["Apple Watch"]
        P2["Friend's iPhone"]
    end
    subgraph homeserv
        PG["Pangolin tunnel<br/>squawk.strasserco.com"]
        R["squawk-relay container<br/>Node 24 · SQLite"]
        D[("/data<br/>squawk.db + audio/*.m4a")]
    end
    APNS["Apple Push<br/>Notification service"]

    P1 -- "HTTPS upload + WebSocket" --> PG
    W1 -- "HTTPS (polling while open)" --> PG
    PG --> R
    R --- D
    R -- "PushToTalk / alert push" --> APNS
    APNS --> P2
    P2 -- "download audio, mark heard" --> PG
    P1 -. "login handed over via WatchConnectivity" .-> W1
```

### What happens when you talk

```mermaid
sequenceDiagram
    autonumber
    actor A as You (iPhone or Watch)
    participant R as Relay
    participant APNs
    actor B as Friend's iPhone

    A->>A: Hold button, record AAC clip
    A->>R: POST /api/channels/:id/messages (on release)
    R->>R: Save audio, mark unheard for every other member
    R-->>B: WebSocket "message" (if the app is open)
    alt Friend is tuned in to this conversation
        R->>APNs: pushtotalk push
        APNs->>B: Wake app, system shows your name
        B->>R: GET audio
        B->>B: Plays hands-free, even when locked
    else Any other conversation
        R->>APNs: alert push with unheard badge
        APNs->>B: Notification
        B->>R: Pre-download audio into Unheard
    end
    B->>R: POST /api/messages/:id/heard (after it finishes playing)
    R-->>A: WebSocket "listened"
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

## 2. Run the relay (Docker Compose)

The relay is one Compose stack: [`docker-compose.yml`](docker-compose.yml) at the root of this repo.

**With Dockhand:** create a stack, paste in `docker-compose.yml`, and set the values below as stack variables, or type them straight into the `environment:` section. Then deploy.

**From the command line:**

```bash
mkdir -p /mnt/two/Containers/squawk-relay && cd /mnt/two/Containers/squawk-relay
curl -fsSLO https://raw.githubusercontent.com/mstras/Squawk/main/docker-compose.yml
curl -fsSL https://raw.githubusercontent.com/mstras/Squawk/main/.env.example -o .env
nano .env                      # set REGISTRATION_SECRET and the APNS_* values
# (Private repo? The curl lines need a token, so copy the two files over instead.)
docker compose up -d
docker compose logs -f         # look for "push enabled" and "relay listening on :8787"
```

| Setting | Required | Purpose |
|---|:---:|---|
| `REGISTRATION_SECRET` | yes | Password people type in the app to create an account. The stack refuses to start without it. |
| `APNS_KEY_ID`, `APNS_TEAM_ID` | for push | From developer.apple.com > Keys |
| `APNS_KEY` | for push | Contents of the `.p8` key. Paste it as-is, on one line, or just the base64 body. Or leave it empty and put the file at `keys/AuthKey.p8`. |
| `APNS_BUNDLE_ID` | | Defaults to `com.strasserco.squawk` |
| `SQUAWK_VERSION` | | Image tag, e.g. `1.3.0` to pin a release (default `latest`) |
| `SQUAWK_DIR` | | Host folder for data and keys (default `/mnt/two/Containers/squawk-relay`) |
| `SQUAWK_PORT` | | Host port (default `8787`) |
| `HEARD_RETENTION_DAYS` / `UNHEARD_RETENTION_DAYS` | | Audio retention (defaults 30 / 90) |
| `PUID` / `PGID` | | Owner of files in the data folder (default 1000:1000) |

Without the `APNS_*` values the relay still runs and the app works while it's open. Messages just won't ring or auto-play when the phone is locked, and the log says which value is missing.

What lives on the host:

```
/mnt/two/Containers/squawk-relay/
├── data/        squawk.db + audio/*.m4a   (back this up)
└── keys/        AuthKey.p8 (only if you're not using APNS_KEY)
```

The image is `ghcr.io/mstras/squawk-relay`, built by CI for amd64 and arm64. If the package is private, either run `docker login ghcr.io` on homeserv or make the package public in GitHub > Packages. To build from source instead:

```bash
docker compose -f docker-compose.yml -f docker-compose.build.yml up -d --build
```

Expose it through Pangolin, for example `squawk.strasserco.com → 192.168.50.229:8787`. The app uses a WebSocket at `/ws`, which Pangolin passes through.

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
scripts/       Simulator screenshot renderer (CI)
server/        Relay source (Node 24, only dependency is `ws`), Dockerfile, tests
docker-compose.yml        Relay stack (paste into Dockhand)
project.yml    XcodeGen spec
```

Relay API, all under `Authorization: Bearer <token>` except `/api/register` and `/api/recover`: `POST /api/register`, `POST /api/recover`, `GET/PATCH/DELETE /api/me`, `POST /api/me/recovery`, `POST /api/devices`, `GET /api/channels`, `POST /api/contacts`, `POST /api/channels`, `POST /api/channels/join`, `DELETE /api/channels/:id`, `GET|POST /api/channels/:id/messages`, `GET /api/messages/unheard`, `GET /api/messages/:id/audio`, `POST /api/messages/:id/heard`, `POST /api/channels/:id/heard`, `WS /ws`.

## License

Copyright © 2026 Michael Strasser. All rights reserved. The source code is published for viewing only: it may not be used, copied, modified, hosted or redistributed without written permission. See [LICENSE](LICENSE).
