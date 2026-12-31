# سورة ورق — Performance & Play-Readiness Grill Audit

**Date:** 2026-09-06
**Scope:** online game latency (production, `SERVER_AUTHORITY=true`), app speed, download size, Google Play publishing readiness.
**Verdict:** Play-publishing plumbing is in good shape (AAB workflow, enforced signing, monotonic version codes, R8 mapping upload — all done). But **online games are structurally slow in production builds** and **download size is ~2–3× what it needs to be**. The single biggest change: every online move makes an HTTPS round trip through an Edge Function that internally does a WebSocket handshake **and runs all bot turns with artificial delays before responding**.

---

## 1. Online game speed — the real problem

In Play builds `SERVER_AUTHORITY=true` (`.github/workflows/play-release.yml:101`), every card play goes:
client → `game-action` Edge Function → DB → broadcast.

What **one move** costs before the HTTP response returns:

1. `auth.getUser()` — a live network call to Supabase Auth on **every action** (`supabase/functions/game-action/index.ts:77`).
2. `is_room_member` RPC + `loadAuthorityState` + `hydrateLobbyPlayers` — **3 separate DB round trips** before the reducer runs (`supabase/functions/game-action/index.ts:88-102`).
3. `apply_game_action` RPC — the commit.
4. `broadcastToRoom` — creates a **brand-new Realtime channel, waits for the WebSocket subscribe handshake, sends one message, tears it down** — per broadcast, per action, per bot step (`supabase/functions/game-action/index.ts:252-271`).
5. **`runServerBotTurns` runs inside the awaited request** with artificial thinking delays of 180–420 ms *per bot step*, up to 40 steps (`supabase/functions/game-action/bot_runner.ts:15-17,40-44`). Each bot step re-reads state from the DB twice and does its own commit + fresh WS channel.

**Consequence:** when a bot is next (bot-fill is core to matchmaking), a human's move response can take **1.5–5+ seconds**, and `_serverActionInFlight` (`lib/providers/game_provider.dart:620`) blocks their next input until the whole bot chain finishes. This is the exact "not lightning fast" feeling.

### Changes to make (ranked)

- [ ] **Return the HTTP response immediately after the human's commit.** Run bot turns and broadcasts via `EdgeRuntime.waitUntil` (fire-and-forget) instead of awaiting them. Alone, this turns multi-second stalls into ~150–300 ms.
- [ ] **Kill the per-message WS handshake.** Use Supabase Realtime's HTTP broadcast endpoint (`POST /realtime/v1/api/broadcast` with the service key) for server-side pushes, or keep a module-scoped persistent connection reused across warm invocations. Never `channel().subscribe()` per send (`index.ts:252-271`).
- [ ] **Verify the JWT locally** (jose/JWKS) instead of `auth.getUser()` — saves one network RTT per action (`index.ts:77`).
- [ ] **Collapse `is_room_member` + `loadAuthorityState` + `hydrateLobbyPlayers` into one RPC** — three DB round trips become one (`index.ts:88-102`).
- [ ] **Client: stop blocking the next action while bots think.** Let players queue/plan their card while `_serverActionInFlight` is true (`lib/providers/game_provider.dart:620`); reject at commit time via `expectedSeq` instead of locally.
- [ ] **Ensure `useServerAuthority` cannot silently default to false** (`lib/services/game_action_service.dart:15`). Any build without the dart-define runs the cheat-able host path.

### Cheaper wins worth taking

- [ ] 99/Basra hosts write **every human player's hand to the DB on every state broadcast** (`lib/modes/ninety_nine/networking/ninety_nine_game_server.dart:332-340`, same in `basra_game_server.dart:278`) — fire-and-forget, so no added latency, but heavy DB churn. Estimation does it right: save only on phase transitions (`lib/networking/game_server.dart:827`). Align 99/Basra.
- [ ] **Matchmaking waiting is a 3-second polling timer** (`lib/providers/game_provider.dart:959`) even though the app already speaks Realtime — subscribe to `game_rooms`/`room_players` changes instead. Cuts join latency from up to 3 s to ~0.
- [ ] **Trim `roundHistory` from per-move state broadcasts** (`lib/core/models/game_state.dart:207`) — the payload grows every round; clients already track it.
- [ ] **Reduce heartbeat RPC from 5 s to 10–15 s** once server authority owns the truth (`lib/services/reconnection_manager.dart:49`). Fine individually, but it's background chatter per player.

---

## 2. App speed (startup + rendering)

- [ ] **Cold start is network-bound.** `main.dart` awaits `Supabase.initialize`, then a `Future.wait` over `AuthService.initialize()` (Google Sign-In init), Settings, and DevicePerformance before showing anything but a pulsing logo (`lib/main.dart:100-115`). Render the shell first; restore auth/sessions after the first frame.
- [ ] `AppFonts.loadFonts()` runs before `runApp` and loads DGGhayaty **twice** under two family names (`lib/theme/app_fonts.dart:48-60`). Pick one family name.
- [ ] **`GoogleFonts.cinzel` fetches a font over the network at runtime** (`lib/theme/app_fonts.dart:259`) — on a fresh install with poor connectivity, those numerals stall or pop. Bundle the ~30 KB TTF and drop the `google_fonts` dependency entirely.
- [ ] **Scope provider subscriptions on huge screens.** `game_screen.dart` has 9 watch/Consumer sites on a 1,100-line screen; `profile_screen.dart` is 4,153 lines. Use small scoped widgets, `RepaintBoundary` around the card table, and split the monolith screens. (Audit doc P1-04 — still open.)
- Keep (already good): adaptive low-spec mode (`lib/services/device_performance_service.dart`), audio preloaded with low-latency mode (`lib/services/audio_service.dart:43-52`), periodic tickers isolated to tiny widgets (`round_advance_timer.dart`, `turn_timer_badge.dart`).

---

## 3. Download size (38 MB arm64 APK today)

- [ ] **~26 MB of bundled assets:** 12 MB wallpapers, 12.4 MB across theme_1–4, plus 1 MB+ each for logo/login/back/basra1/p1. Convert to WebP at display resolution — realistically saves 15–20 MB. `compress_assets.dart` exists; finish the job and wire it into CI so assets can't regress.
- [ ] Verify the AAB's actual per-device download size in Play Console afterwards; target **< 15 MB**.

---

## 4. Google Play — done vs. remaining

### Already handled (don't redo)

- AAB pipeline (`play-release.yml`) with **monotonic version-code gate**, `flutter test` + `flutter analyze` before build.
- Enforced release signing — no debug fallback (`android/app/build.gradle.kts:21-40`).
- R8 minify + resource shrink + mapping.txt and native-symbols artifacts.
- `SERVER_AUTHORITY=true` on Play builds (`play-release.yml:101`).
- In-app APK self-update flow **removed** (old audit P0-01 is dead in code; no `releases/download` refs in `lib/`).
- Account deletion (`lib/services/auth_service.dart:294`) + hosted legal site (`legal-site/` with privacy, terms, account-deletion).
- target/compile SDK 36, minSdk = Flutter default, flavors dev/staging/prod.

### Remaining before submission

- [ ] **Play Console paperwork:** Data Safety form must declare Google account profile data + the local device UUID (`lib/services/device_identity_service.dart`) + IP; content rating questionnaire.
- [ ] **`NEARBY_WIFI_DEVICES` permission** (local LAN multiplayer): state its purpose in the listing. `neverForLocation` is set (`android/app/src/main/AndroidManifest.xml`) so no location declaration needed, but expect review questions — it's a sensitive permission.
- [ ] **Backup rules:** backup is enabled; verify `xml/backup_rules` + `data_extraction_rules` exclude shared prefs holding session/device IDs (e.g. `installation_device_id`) from device transfer.
- [ ] **Attach mapping.txt + native symbols** for each Play release (workflow produces the artifacts — don't skip attaching them in the Console).
- [ ] **Play App Signing:** register both the app-signing key SHA-1 and upload-key SHA-1 for the Google Sign-In OAuth client (flagged in `build.gradle.kts:96-99` — do it).
- [ ] **16 KB page-size compatibility:** Flutter 3.38 + current NDK should produce compatible builds, but run one install test on a 16 KB emulator (old audit flagged it unverified).

---

## 5. Hygiene

- [ ] **Realtime channels are public** (`Supabase.instance.client.channel('room_$roomId')` with no `private: true`). Anyone with the anon key who guesses a room ID can read broadcasts (sanitized — hands are safe) and **inject `action`/`joinRequest` broadcasts spoofing player IDs** in host-authority mode. Move to private channels with broadcast RLS, or have the host validate the sender's presence/auth before acting on broadcast actions.
- [ ] **Repo housekeeping:** ~10 crash/replay logs, three overlapping audit docs, `scratch/`, and PNG screenshots at repo root. Move to `docs/` or delete.
- [ ] **Re-date / retire stale audit docs** (`GOOGLE_PLAY_DEEP_AUDIT_2026-08-31.md`, `PRODUCTION_READINESS_AUDIT.md`, `FLUTTER_FULL_AUDIT.md`) — several items they list as open are now fixed in code, and vice versa. They will mislead future work.

---

## Suggested attack order

1. **Edge Function response path** (§1, first four checkboxes) — biggest game-feel change; self-contained in `supabase/functions/game-action/`.
2. **Asset WebP pass** (§3) — mechanical, big download-size win.
3. **Cold-start deferral** (§2) — render shell before network work.
4. **Matchmaking realtime** (§1 cheaper wins).
5. **Play Console paperwork** (§4) — can run in parallel with 1–4.
