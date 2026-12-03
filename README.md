# JOAT // Even Realities G2

A phone-first AI assistant, coding terminal, route-schematic navigator, and Apple Pencil notebook for the **Even Realities G2** smart glasses (`576×288` monochrome green waveguide), powered by **JOAT Brain** on the iPhone paired with an optional home **Mac** (`JOAT.app`) over private Tailscale relays.

Voice in, waveguide HUD out: when paired to **This iPhone · JOAT Brain** (`ws://127.0.0.1:8787/glasses`), the Even Hub plugin keeps its WebSocket pinned locally on the iPhone (`0` mid-session brain switches) so on-device speech recognition (`SpeechAnalyzer`) and the **32-tool JOAT Assistant** (user-selectable `Gemini 3.5 Flash Lite`, `Gemini 4 Hydrogen / Argon / Neon / Carbon`, `Gemini 3.8 Flash`, or `Claude` + `<50 ms` local fast handlers) respond with minimal latency — while reaching your home Mac in the background over Tailscale HTTPS for full iMessage history & read sync (`/messages`), **Claude Code / Codex / Antigravity** coding sessions (`/terminal`), and optional subscription CLI reasoning (`/agent`). At a desk or without `JOAT Brain`, the glasses can also connect directly to `JOAT.app` on the Mac over Tailscale (`wss://`) or direct BLE.

> **Demo Video (`1080p`):** [docs/demo/joat-hackathon-demo.mp4](docs/demo/joat-hackathon-demo.mp4) — end-to-end walkthrough of `evenhub-simulator` + `JOAT Brain` iPhone Simulator (`Gemini 3.5 Flash Lite` voice assistant, R1-safe BLE coexistence, heading-up vector navigation schematic, Apple Pencil post-close note insights, standalone Gmail, and `Agent Terminal`), narrated with `gemini-3.8-flash-tts`, scored with `lyria-3.5`, and framed with `gemini-omni-1.2-flash`.

---

## On the glasses (`576×288` Even G2 HUD)

Captured in `evenhub-simulator` (`576×288` monochrome green waveguide) with synthetic demo data (see [docs/TESTING.md](docs/TESTING.md)).

| | |
|---|---|
| ![Home](docs/images/hud-home.png)<br>**Home**: 5-tab rail (`Notifications`, `Reminders`, `News`, `Pomodoro`, `QuickNotes`), weather & unread previews | ![JOAT Assistant](docs/images/hud-assistant-card.png)<br>**JOAT Assistant**: floating multi-turn card, `JOAT · LISTENING` spine, auto-scroll, 32 tools |
| ![Navigation](docs/images/hud-navigation-schematic.png)<br>**Navigation**: corner-bracketed turn badge, live `mph` & framed `SPD`/`LEFT`/`ETA` pod, heading-up schematic | ![Timekeeping](docs/images/hud-timekeeping.png)<br>**Timekeeping**: 3-mode **Pomodoro**, **Timer** & **Stopwatch** with framed live `1 s` clock card & cross-clock chips |
| ![Reminders](docs/images/hud-reminders.png)<br>**Reminders**: pure full-width native EventKit HUD, `+ New reminder`, instant inspect/snooze/delete | ![Planning](docs/images/hud-planning.png)<br>**Planning**: calendar & EventKit reminders on one month |
| ![Messages](docs/images/hud-messages.png)<br>**Messages**: Mac `/messages` relay with `threadId` 1-1 vs. group isolation & unnamed-group participant labels | ![Messages Contact Picker](docs/images/hud-messages-pick-contact.png)<br>**Contact Picker**: `MESSAGES · PICK CONTACT` ambiguous first-name disambiguation by glasses tap or voice |
| ![Messages Conversation](docs/images/hud-messages-conversation.png)<br>**Messages Thread**: full scrollable history, multi-clause voice reply & Mac/iCloud read sync | ![Agent Terminal](docs/images/hud-agent-terminal.png)<br>**Agent Terminal**: 8-container Command Deck HUD with fleet roster bar, `1 s` working telemetry pod, 4-sided LVGL approvals & menu switching |
| ![Mail](docs/images/hud-mail.png)<br>**Mail**: multi-account Gmail inbox, thread reader, voice reply & upstream IMAP `\Seen` read sync | ![Notifications](docs/images/hud-notification-card.png)<br>**Notifications**: true arrival age, persistent `client.storage` read state & open-thread suppression |
| ![QuickNotes](docs/images/hud-quicknotes.png)<br>**QuickNotes**: voice & Apple Pencil notes with tap/hold live transcription across all mic modes | ![QuickNote Summary](docs/images/hud-quicknote-summary.png)<br>**QuickNote Summary**: post-close AI overview, tap-and-hold `Add to note` live reopen & selective reminder checklist |

### Glasses HUD highlights

- **Structured Split Navigation with Live `mph` Telemetry (`NavigationCard.ts`, `NavigationHud.ts`, `NavigationSchematic.ts`)** — Pairs a `56×56` corner-bracketed vector maneuver arrow badge (uploaded only when the maneuver changes), US `ft`/`mi` turn distances, street name, and real next-step lookahead (`Then ← …`) above a framed bottom-left telemetry pod (`SPD` live **`mph`**, `LEFT` distance + trip minutes, clock `ETA`, and measured progress bar) upgraded in place via `textContainerUpgrade` (`~83 ms`, `0` image uploads on ordinary GPS ticks) beside a `264×144` route-quantized heading-up vector schematic, plus 1-tap **Saved Places**, **Walk / Cycle / Drive** modes, and tap-and-hold `Stop navigation`.
- **3-Mode Timekeeping HUD (`TimekeepingCard.ts`, `Pomodoro.swift`)** — Runs **Pomodoro**, sub-minute **Countdown Timer** (`5 s`–`24 h`, `+1m`, `+5m`, preset cycling), and **Stopwatch** (with laps) independently and simultaneously, mounting a framed left-half live `MM:SS` / `HH:MM:SS` clock card that ticks every `1 s` via in-place `textContainerUpgrade` beside right-hand firmware controls, tap-and-hold mode switching, and live header spine chips (`Timer 4m`, `Focus 12m`, `SW 3m`).
- **Pure Native Reminders & Selective QuickNote Reminders (`Reminders.swift`, `QuickNotes.swift`, `ReminderTime.swift`)** — Full-width native G2 `REMINDERS · N OPEN · K LATE` list (`0` PNG tile uploads) with `+ New reminder` voice creation, 14-item pagination, recurring & undated reminders, live EventKit `.EKEventStoreChanged` due alerts, and instant single-frame `REMINDERS · ACTIONS` inspection, snooze, reschedule, and `REMINDERS · DELETE?`. Saved QuickNotes expose `Add to note` (reopening any Voice Note, Apple Pencil Notebook Page, or Quick Text Note directly in the live `QUICKNOTES · NEW NOTE` editor with non-destructive `Undo last input` / `Discard`) and `Create reminders` (interactive `QUICKNOTES · REMINDERS` selective checklist with context-aware time and detail extraction) in Even G2's tap-and-hold contextual menu, with live tap and long-tap transcription working across `glasses`, `phone`, and `on_demand` (R1-safe) mic modes.
- **Isolated 1-1 vs. Group Messages & Ambiguous Contact Picker (`Messages.swift`, `Recipients.swift`, `MessagesViewState.ts`, `imessage.py`)** — Keyed strictly by opaque `threadId` across Mac `chat.db` and iPhone `Messages` so a person's 1-1 chat is never hidden behind a shared group chat; unnamed groups auto-label from `chat_handle_join` participants (`Alex, Sam, Jordan`) with a `GROUP BY` fallback against busy-group starvation. Starting a new message with an ambiguous first name never auto-picks contact #1: it mounts **`MESSAGES · PICK CONTACT`** (showing organization and last 4 digits) and arms a silent 20 s voice follow-up so you can tap on the glasses or say `"Alex Kim"`, `"the second one"`, `"number 2"`, or `"the Acme one"` while preserving any already-dictated message body for `ConfirmGate`.
- **Multi-turn JOAT Assistant (`AssistantConversationSurface.ts` + `Brain.swift`)** — Floating conversation card with `JOAT · LISTENING` spine indicator, LVGL 1-line wrap guarantee and auto-scroll on long exchanges, 1st-try standalone & split phonetic wake + polite lead-in normalization, speech-start follow-up latching, automatic `conversationId` rotation on close/handoff, `<50 ms` local fast handlers, `thinkingLevel: "MINIMAL"` SSE tool calling across **32 tools**, and hardware **`ConfirmGate`** touchpad consent before sending or mutating data.
- **Command Deck `Agent Terminal` (`NativeTerminalSurface.ts`, `TerminalPickerCard.ts`, `GlassesTerminal.swift`)** — Split left-hand Mac fleet/session summary card beside native **Claude Code**, **Codex**, and **Antigravity** pickers → live 8-container Command Deck HUD with a persistent multi-agent roster + `[repo]` bar, adaptive `1 s` `WORKING · MM:SS` block-pulse + live tool-step pod, 4-sided LVGL approval (`tap: approve · swipe: deny`) and inline voice dictation pods, dual-brightness stream card (`> ` user / `>> ` tool / bright output), and in-place tap-and-hold agent switching.
- **Even R1 Ring Coexistence, Persistent Read Sync & Resilient Dictation (`DeviceMonitor.ts`, `AudioStreamer.ts`, `Prompts.swift`, `Cards.swift`)** — Filters `onDeviceStatusChanged` by G2 serial number so Even R1 flaps never mute the G2 mic; offers **Always On**, **Hold to Talk (R1-Safe — `0 pkt/s` idle BLE audio)**, and **Phone Mic (R1-Safe)** modes; settles multi-clause dictation over `2.4 s` pauses with clean `2x tap: retry` handoff; mirrors notification read state to Even Hub `client.storage` across disconnects; and syncs read status upstream via Gmail IMAP `\Seen` and Mac Mini / iCloud `Messages.app` (`POST /v1/read` + `Mark Message Read from JOAT.shortcut`).

---

## On the iPhone & Foldable Duo (`JOAT Brain`)

`JOAT Brain` runs the glasses brain locally on the iPhone (including behind Even Hub and with the screen locked) in a 4-tab **G2 Phosphor Emerald** interface (`Home`, `Mail`, `Notes`, `Agents`) with responsive compact and unfolded Duo split views. See [docs/IOS_APP.md](docs/IOS_APP.md).

| | | |
|:-:|:-:|:-:|
| ![Home](docs/images/ios/home.png)<br>**Home**: Even G2 hero card, 2×2 subsystem tiles & live route card | ![Navigation & Places](docs/images/ios/navigation.png)<br>**Navigation & Places**: Apple Maps search, Saved Places & `Walk \| Cycle \| Drive` | ![Mail](docs/images/ios/mail.png)<br>**Mail**: standalone multi-account Gmail over TLS IMAP/SMTP |
| ![Notes](docs/images/ios/notes.png)<br>**Notes**: `All \| Pages \| Voice \| Prep` with inline AI summaries & reminder badges | ![Notebook Page](docs/images/ios/notebook-page.png)<br>**Apple Pencil Page**: post-close AI summary/insights, handwriting OCR & `0.5×–4×+` zoom | ![Agents](docs/images/ios/agents.png)<br>**Agents**: Tailscale `/terminal` models, workspaces & sessions |

### `JOAT Brain` highlights

- **Home, Selectable Gemini Models, R1-Safe Voice, Reminders Inspector & Navigation Hub** — Live Even G2 connection status, 2×2 subsystem tiles (**On-Phone AI**, **Gmail**, **Mac Messages**, **Agent Terminal**), synced G2 **Reminders** status card (`RemindersInspectorView`), user-selectable **Gemini Model** picker (`Gemini 3.5 Flash Lite`, `Gemini 4 Hydrogen / Argon / Neon / Carbon`, `Gemini 3.8 Flash`, live Google AI model refresh, or custom model ID), **Glasses Mic Mode** (**Always On**, **Hold to Talk · R1-Safe**, **Phone Mic · R1-Safe**), **Navigation & Places** with Apple Maps autocomplete, custom emerald `Home` / `Work` pins, side-by-side MapKit route preview on unfolded Duo, route-only `CLBackgroundActivitySession` lock-screen GPS, and optional spoken turn-by-turn cues in headphones.
- **Apple Pencil Notebook & Post-Close AI Insights (`Notebook.swift`, `NotesInsights.swift`)** — Warm `#FAF8F4` US Letter stationery (`Ruled`, `Dot Grid`, `Grid`, `Blank`) with lag-free background auto-save, `Write | Type` toggle, **pinch zoom out to `0.5×` width-fit (centred) and in to `4×+`**, **post-close handwriting OCR & AI summarization** (`Gemini 3.5 Flash Lite` / `Claude`) across handwritten pages, Voice QuickNotes, and Quick Text Notes, live glasses-to-note appending, selective context-aware reminder extraction, and full `AI cues during QuickNotes` toggle parity across glasses and app.
- **Standalone Multi-Account Gmail (`MailView.swift`, `GmailTransport.swift`)** — Direct TLS IMAP (`imap.gmail.com:993`) and SMTP (`smtp.gmail.com:465`) with Keychain App Passwords, `All | Work | Personal` filtering, threaded conversations, upstream `\Seen` read sync, and full glasses parity.
- **Agents Control Plane (`MacTerminal.swift`)** — Configure models, workspaces, accounts, and new sessions for **Claude**, **Codex**, and **Antigravity** on the phone so raw model IDs never clutter the glasses HUD.

---

## System architecture

```text
Even Realities G2 (576×288 green waveguide, dual-BLE lenses, LC3 mic, temple touchpad + IMU)
   │
   ├── [Mobile / Default] Even Hub Plugin (apps/hub-plugin, TypeScript + Vite)
   │      │   Pinned WebSocket: ws://127.0.0.1:8787/glasses (zero mid-session BrainHandoff)
   │      ▼
   │   JOAT Brain on iPhone (apps/ios-companion, Swift + Background Audio Keep-Alive)
   │      ├── LoopbackServer (127.0.0.1:8787) + Transcriber (SpeechAnalyzer STT) + WakeGate
   │      ├── Prompts (2.4 s multi-clause dictation + pre-prompt speech fence + 0 ms tap commit)
   │      ├── Brain + OnPhoneAI (Gemini 3.5 Flash Lite / Gemini 4 / Claude + <50 ms local fast handlers)
   │      ├── PhoneToolBelt (32 tools) + ConfirmGate (hardware touchpad consent on writes/sends)
   │      ├── Native iOS features:
   │      │     ├── Navigation (MapKit Directions + PhoneLocation GPS + live mph + headphone Voice cues)
   │      │     ├── Timekeeping (simultaneous Pomodoro + sub-minute Countdown Timer + Stopwatch w/ laps)
   │      │     ├── Mail (direct TLS IMAP/SMTP Gmail + MIMEParser + Keychain + IMAP \Seen read sync)
   │      │     ├── Notes (PencilKit Notebook + post-close OCR & NotesInsights + selective reminders)
   │      │     ├── Messages & Recipients (threadId 1-1/group isolation + MESSAGES · PICK CONTACT picker)
   │      │     └── EventKit Calendar & Reminders (live due sync) + persistent Cards (client.storage sync)
   │      └── Private Tailscale HTTPS relays to Home Mac (optional, background):
   │            ├── /messages ──► MessagesEndpoint (macOS chat.db threads, unnamed-group labels, ?q=, /v1/read)
   │            ├── /terminal ──► TerminalEndpoint (Claude / Codex / Antigravity sessions & approvals)
   │            └── /agent    ──► AgentEndpoint (subscription CLI mind fallback)
   │
   └── [Desk / Direct-Mac] wss://<mac>.<tailnet>.ts.net/glasses  OR  Mac direct-BLE
          ▼
       JOAT.app on Mac mini / Mac Studio (apps/mac/joat, Python + Swift menu-bar shell)
          ├── Audio pipeline: WhisperKit / Parakeet-MLX STT + adaptive RMS VAD + wake gate
          ├── Reasoning & coding: Claude CLI (`claude -p`), Codex CLI (`codex exec`), Antigravity + MCP tools
          ├── Relay services: /messages, /terminal, /agent, /mcp (guarded by per-service bearer tokens)
          └── Channels & computer use: iMessage, Mail, Calendar, Verifier Gate, cua + Lume sandbox
```

---

## Repository layout

```text
joatGlass/
├── apps/
│   ├── hub-plugin/               # Even Hub SDK plugin (TypeScript + Vite + joat.ehpk package)
│   │   ├── joat.ehpk             # Packaged Even Hub plugin build
│   │   └── src/                  # HUD surfaces: NavigationCard, NavigationSchematic, TimekeepingCard,
│   │                             # AssistantConversationSurface, NativeTerminalSurface, MessagesViewState,
│   │                             # NotificationCard, DeviceMonitor, EventRouter, HudPresenter
│   ├── ios-companion/            # JOAT Brain iPhone & Duo app (SwiftUI + XcodeGen)
│   │   ├── Sources/              # Brain, WakeGate, OnPhoneAI, AssistantTools (32 tools), Prompts,
│   │   │                         # GlassesTerminal, MacTerminal, MacMessages, Messages, Recipients, Mail,
│   │   │                         # Navigation, Pomodoro, Notebook, NotesInsights, QuickNotes,
│   │   │                         # Reminders, RemindersStore, ReminderTime, Cards, AppScreens
│   │   └── Shortcuts/            # Optional iOS Shortcuts & Mac/iCloud read-sync shortcut
│   └── mac/joat/                 # Home Mac engine & background Tailscale relays (Python, layered OOP)
│       ├── core/                 # Domain models, protocol contracts, abstract interfaces
│       ├── ble/                  # Direct-BLE & Hub gateway transports
│       ├── audio/                # LC3 decode, WhisperKit / Parakeet-MLX STT, adaptive VAD
│       ├── display/              # 576×288 canvas renderer & page builders
│       ├── agents/               # Claude / Codex / Antigravity CLI & A2A/OpenClaw terminal adapters
│       ├── verifier/             # Live-web Verifier Gate (fetch, Wayback, quote-match, NLI)
│       ├── channels/             # macOS iMessage (`chat.db`), Mail, Notification triage
│       ├── computeruse/          # Sandboxed cua + Lume & iPhone Mirroring drivers
│       └── services/             # VoiceOrchestrator, MessagesEndpoint, TerminalEndpoint, AgentEndpoint
├── docs/                         # Architecture, iOS app, Mac app, Hub plugin, testing, rules & demo video
│   └── demo/joat-hackathon-demo.mp4
├── scripts/                      # Build/deploy scripts (`build_ios.sh`, `build_app.sh`) & simulator E2Es
└── tests/                        # `tests/ios/` Swift suites + `tests/unit/` & `tests/integration/` pytest
```

---

## Docs

| Doc | Contents |
|---|---|
| [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) | Layered architecture, interfaces, data flow, Mac CLI adapters + Verifier Gate |
| [docs/IOS_APP.md](docs/IOS_APP.md) | `JOAT Brain` on iPhone & Duo — screens, Apple Pencil notebook, 32-tool assistant, Navigation, Timekeeping, Reminders & Messages |
| [docs/MAC_APP.md](docs/MAC_APP.md) | `JOAT.app` on Mac — direct brain, Tailscale `/messages` & `/terminal` relays, pairing |
| [docs/HUB_PLUGIN.md](docs/HUB_PLUGIN.md) | Even Hub SDK plugin — container geometry, BLE budget, audio/IMU/location & native surfaces |
| [docs/TESTING.md](docs/TESTING.md) | Vitest, Swift Simulator suites, `evenhub-simulator` E2E flows, and hardware verification |
| [docs/RULES.md](docs/RULES.md) | Engineering rules, privacy/allowlist invariants, `ConfirmGate` safety, ToS constraints |
| [docs/ROADMAP.md](docs/ROADMAP.md) | Project phases and milestones |

---

## Run your own

JOAT is not listed on the public Even Hub store: Even Hub fixes a plugin's network allowlist at packaging time with no wildcards, so every package is built for its owner's endpoints. Personal hostnames, team IDs, and keys live only in gitignored `.env` files — nothing personal is committed.

### Option A (Recommended): Phone-First (`JOAT Brain` on iPhone + Home Mac Relays)

You need an Apple silicon Mac (with Xcode + `brew install xcodegen`), Even G2 glasses with the Even Realities app, [Tailscale](https://tailscale.com) on the Mac and iPhone, an Even Hub developer account, and an Apple Developer account.

1. **Home Mac & Tailscale relays.** Run `./scripts/setup_brain.sh`, copy `.env.example` to `.env` with `JOAT_TEAM_ID`, and install `JOAT.app` via `./scripts/build_app.sh --install`. Expose the private Tailnet paths on your Mac:
   ```bash
   tailscale serve --bg --set-path /glasses  http://127.0.0.1:8787
   tailscale serve --bg --set-path /agent    http://127.0.0.1:8788
   tailscale serve --bg --set-path /messages http://127.0.0.1:8789
   tailscale serve --bg --set-path /terminal http://127.0.0.1:8790
   ```
2. **Build `JOAT Brain` for iPhone.** Update `PRODUCT_BUNDLE_IDENTIFIER` in `apps/ios-companion/project.yml` and `BUNDLE_ID` in `scripts/build_ios.sh` to your own bundle ID, optionally add `GEMINI_API_KEY` / `ANTHROPIC_API_KEY` to `.env` (or enter keys later in `JOAT Brain › Home`), then install on your paired iPhone (or upload to TestFlight):
   ```bash
   ./scripts/build_ios.sh --install --device "<your iPhone>"
   # or: ./scripts/build_ios.sh --testflight
   ```
   `build_ios.sh` automatically seeds your Mac's Tailscale `/messages`, `/terminal`, and `/agent` bearer tokens into `apps/ios-companion/Generated/` (gitignored).
3. **Pack & upload the Even Hub plugin (`phone-first`).** In `apps/hub-plugin/.env`, set `JOAT_PACKAGE_ID`, `JOAT_RELEASE_ALLOW_LOOPBACK=1`, and list `ws://127.0.0.1:8787/glasses` **first** in `JOAT_RELEASE_WS_URLS` (followed by `wss://<your-mac>.<your-tailnet>.ts.net/glasses`). Then pack and upload:
   ```bash
   cd apps/hub-plugin && npm ci && npm run pack
   evenhub upload joat.ehpk --package-id <your-package-id> -m "Initial build"
   evenhub promote <version> --to beta --package-id <your-package-id>
   ```
4. **Connect.** Launch `JOAT Brain` once on your iPhone, open the Even Realities app, start **JOAT**, and select **This iPhone · JOAT Brain**.

### Option B: Direct Mac Brain Only

Follow step 1 above, omit `JOAT_RELEASE_ALLOW_LOOPBACK` so `JOAT_RELEASE_WS_URLS` points directly to `wss://<your-mac>.<your-tailnet>.ts.net/glasses`, pair once in `JOAT.app`, and launch JOAT on the glasses. See [docs/MAC_APP.md](docs/MAC_APP.md).

---

## Verification

```bash
# 1. Even Hub plugin typecheck, unit suites (Vitest) & release-manifest guards
cd apps/hub-plugin && npx tsc --noEmit && npm test && npm run test:release-candidates

# 2. JOAT Brain (iOS) unit & integration suites
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcrun swift tests/ios/test_wake_discipline.swift
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcrun swift tests/ios/test_assistant_omnifunction.swift
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcrun swift tests/ios/test_phone_brain_surfaces_and_prompts.swift
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcrun swift tests/ios/test_notes_insights.swift
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcrun swift tests/ios/test_navigation_tiles_and_grammar.swift
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcrun swiftc apps/ios-companion/Sources/{GmailKeychain,MIMEParser,GmailTransport}.swift tests/ios/test_gmail_mime_and_imap.swift -o /tmp/test_gmail && /tmp/test_gmail && rm -f /tmp/test_gmail

# 3. Mac Python unit suites & real evenhub-simulator E2E flows
PYTHONPATH=.:apps/mac .venv/bin/pytest tests/unit
PYTHONPATH=.:apps/mac .venv/bin/python -u scripts/simulator_wake_discipline_e2e.py
PYTHONPATH=.:apps/mac .venv/bin/python -u scripts/simulator_nav_schematic_flow.py
PYTHONPATH=.:apps/mac .venv/bin/python -u scripts/simulator_phone_first_e2e.py
```

---

## Key constraints (read [docs/RULES.md](docs/RULES.md) before coding)

- HUD canvas is **576×288 monochrome green** — build and verify every surface against real G2 container limits (`≤ 999` UTF-8 bytes per text upgrade) and `evenhub-simulator` optical screenshots.
- One BLE central per lens; stay on stock G2 firmware.
- Every outbound message, email, reminder mutation, or consequential computer-use action requires explicit hardware confirmation (`ConfirmGate` touchpad tap, IMU nod, or R1 ring).
- Subscription-backed CLI agents (`claude`, `codex`, `antigravity`) invoke their official binaries only — never extract or reuse OAuth tokens in third-party clients.
- Never commit personal paths, Tailnet `*.ts.net` hostnames, device serials, or API keys.

## License

[MIT](LICENSE)
