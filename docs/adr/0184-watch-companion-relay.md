# 0184. Apple Watch companion relay

Area: watch

## Relay every Hermes call through the iPhone over WatchConnectivity

A watchOS app lives in its own sandbox: neither App Groups nor Keychain access groups bridge iOS to watchOS, and Apple's TN3135 restricts `URLSessionWebSocketTask` outside audio-streaming and CallKit use cases (issue `#575`). Copying server credentials onto the watch would also break Hermex's per-server isolation rules (`docs/agents/multi-server-state-isolation.md`).

`HermesWatch` never holds a server URL, password, cookie, OAuth token, or custom header. Every Hermes request goes over `WatchConnectivity` to `WatchRelayManager` and `WatchRelayHandler` on the paired iPhone, which activates `WCSession` inside `HermesMobileApp.init()` (so cold background wakeups deliver messages before SwiftUI views appear), brackets in-flight watch voice turns with `UIApplication.beginBackgroundTask`, runs transcription through `HermesTranscription` (`POST /api/audio/transcribe`), and sends chat turns through `HermesConnection` / `BotClient` / `HermesConversation` against the active signed-in Hermes server only. Legacy `hermes-webui` servers are reported as `.unsupportedServer`.

Lives in: `HermesMobile/HermesMobileApp.swift`, `HermesMobile/Watch/WatchRelayContract.swift`, `HermesMobile/Watch/WatchHermesTurnRunner.swift`, `HermesMobile/Watch/WatchRelayHandler.swift`, `HermesMobile/Watch/WatchRelayManager.swift`, `HermesWatch/WatchSessionClient.swift`

## Publish a bounded, credential-free snapshot via `applicationContext`

So the watch can show Bots and recent chats immediately on launch — even before an interactive round-trip completes — the phone publishes a single JSON-encoded `WatchRelaySnapshot` under `WatchRelayProtocol.applicationContextKey` via `WCSession.updateApplicationContext(_:)`.

The snapshot mirrors `BotWidgetSnapshot`'s privacy boundaries: the server is identified only by a SHA-256 digest (`serverKey`) and a neutral title (`BotWidgetPublisher.registryTitle`), never by its URL, host, connection UUID, or headers. Payloads are bounded to at most 30 Bots, 25 recent chats, and 48 KiB encoded (`WatchRelaySnapshot.bounded`) to stay below `WatchConnectivity`'s ~65 KiB practical context ceiling. Switching servers, signing out, removing the active server, or selecting a legacy `hermes-webui` server immediately overwrites the context with empty lists and cancels in-flight watch turns for the departed server.

Lives in: `HermesMobile/Watch/WatchRelayContract.swift`, `HermesMobile/Watch/WatchRelayManager.swift`, `HermesMobile/ContentView.swift`, `HermesMobile/Features/Bots/BotInbox.swift`, `HermesMobile/Features/SessionList/SessionListViewModel.swift`

## Capture voice notes in AAC with dual-path transfer and wrist-drop cancellation

`WatchVoiceRecorder` records mono AAC (`.m4a`, 16 kHz, 24 kbps) capped at 60 seconds (`WatchRelayProtocol.maxVoiceDurationSeconds`), yielding roughly 3 KB/s so clips stay small over Bluetooth and well within Hermes's `POST /api/audio/transcribe` limit.

To prevent accidental sends when a user lowers their arm or taps the record button briefly, recordings shorter than 0.5 seconds (`minVoiceDurationSeconds`) are discarded on release, and any transition out of active wrist-up display (`scenePhase != .active` or `isLuminanceReduced == true`) cancels the active recording and deletes its temporary file instead of sending.

Short clips (`<= WatchRelayProtocol.maxInlineVoiceBytes`, 40 KiB) send inline inside `WatchRelayRequest.sendVoiceNote` over `sendMessage` when reachable for immediate acknowledgement; larger clips (up to 60 s) use `WCSession.transferFile(_:metadata:)` carrying `WatchVoiceNoteMetadata`. Both paths feed the same `WatchRelayHandler.handleVoiceNote` entry point on the iPhone.

Lives in: `HermesWatch/WatchVoiceRecorder.swift`, `HermesWatch/WatchSessionClient.swift`, `HermesWatch/WatchRecordView.swift`, `HermesMobile/Watch/WatchRelayManager.swift`, `HermesMobile/Watch/WatchRelayHandler.swift`

## Fetch replies while the watch app is open instead of relying on APNs push

`HermesWatch` does not depend on APNs push notifications for replies. While a voice turn runs on the iPhone, `WatchRelayHandler` tracks `WatchTurnStatus` by `requestID`, pushes live updates over `sendMessage` when the watch is reachable, and answers `WatchRelayRequest.pollTurn(requestID:)` so the watch can pull incremental or final replies (and waiting-for-approval/clarify states) while open.

Custom forks using their own `APP_BUNDLE_IDENTIFIER` (via `Config/Local.xcconfig`) cannot register with Hermex's default Cloudflare Worker relay (`https://hermex-relay.hermex-relay.workers.dev`): the upstream `uzairansaruzi/hermex-push` relay binds its APNs signing JWT to the maintainer's Apple Team (`APNS_TEAM_ID` / `APNS_KEY_ID` / `APNS_PRIVATE_KEY` in `relay/wrangler.jsonc`) and restricts `bundle_id` in `relay/src/contract.ts` to `com.uzairansar.hermesmobile` and `com.uzairansar.hermesmobile.branch`.

Self-hosting the push relay for a custom bundle ID requires:

1. Creating an APNs `.p8` key under your own Apple Developer Team ID and enabling Push Notifications on your custom iOS App ID.
2. Cloning `uzairansaruzi/hermex-push`, adding your custom `APP_BUNDLE_IDENTIFIER` to `deviceSchema.bundle_id` in `relay/src/contract.ts`, and provisioning a Cloudflare KV namespace (`hermex_relay`) and Durable Object (`InstallCoordinator`) in `relay/wrangler.jsonc` with your `account_id`, `APNS_TEAM_ID`, and `APNS_KEY_ID` (keeping `observability.enabled = false` so install capability URLs are never logged).
3. Deploying with `npm ci && npm run check && npm run deploy` and setting `APNS_PRIVATE_KEY` via `npx wrangler secret put APNS_PRIVATE_KEY`.
4. Setting `HERMEX_PUSH_RELAY_URL` on your Hermes host to your Worker's HTTPS URL and pairing in Settings → Notifications (`PushBuildIdentity.supports(relayURL:)` permits any non-empty custom bundle identifier when paired with a non-default relay while keeping the official allowlist for the default relay). Once iPhone push works, watchOS mirrors locked-iPhone notifications to the paired watch automatically; standalone watchOS push would additionally require adding the watch bundle ID to `contract.ts` and registering watch APNs tokens.

Lives in: `HermesMobile/Watch/WatchRelayHandler.swift`, `HermesWatch/WatchSessionClient.swift`
