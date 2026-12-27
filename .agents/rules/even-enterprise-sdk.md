---
description: Authoritative Even Realities G2 Enterprise iOS SDK (EvenDevicesSDK 0.1.0-beta.17) architecture, BLE transport, command contract, and UX guardrails for JOAT Brain.
---

# Even Realities Enterprise iOS SDK (`EvenDevicesSDK 0.1.0-beta.17`) — Mandatory Rules

Always consult this rule and the bundled skill `.agents/skills/even-enterprise-ios-sdk/SKILL.md` before modifying any glasses transport, BLE, display, audio, time sync, OTA, or iOS companion settings code. Never confuse the web/consumer Even Hub SDK (`@evenrealities/even_hub_sdk`) with the native Swift Enterprise SDK (`EvenDevicesSDK`).

## 1. Scope & Transport Ownership (No Even Hub Consumer Leftovers)
- **Standalone Direct BLE only:** JOAT Brain connects directly to authorized Even G2 left & right temples over BLE enterprise service `8450` (`8401` RX / `8402` TX / `8403` AUTH) and audio stream `6450` / `6402`. Never fall back to legacy `5450/5401/5402/5403`.
- **No Even Realities consumer app or Even Hub WebView UX:** Do not show instructions telling the user to open the Even Realities app, launch Even Hub, or connect on loopback (`ws://127.0.0.1:8787`). The plugin path, its local WebSocket server and the transport switch were removed at the user's request (2026-12-18). Do not add them back. The plugin folder was deleted on 2026-12-27; the two font files the app bundles are in `apps/ios-companion/Fonts`.
- **R1 Ring is outside Enterprise SDK 0.1.0-beta.17 scope:** Do not show fake/dead "R1 Ring Events" or "R1 coexistence" clutter in Enterprise G2 settings or Diagnostics. (The glasses relay ring presses with `source == "ring"`. That label marks the last input only. Whether the ring is connected can only come from the iPhone's own Bluetooth check, never from a press.)

- **Firmware requirement:** G2 glasses need firmware **2.5.0 or later, installed with the Even Realities app** (`https://hub.evenrealities.com/docs/enterprise/index`). There is no separate Enterprise firmware to find. A pair that reaches whole-pair READY already meets this. `enterpriseServiceMissing` usually means older firmware: stop retrying and tell the user to update.

## 2. CoreBluetooth & Session Lifecycle
- **Gate `connectG2` on `.poweredOn` and active foreground:** `EvenDevicesG2SDK.init` creates a fresh `CBCentralManager` whose initial state is `.unknown`. Calling `connectG2` before `.poweredOn` immediately fails with `.bluetoothUnavailable`. Wait for Bluetooth `.poweredOn` and active foreground before auto-connecting a saved `G2EndpointPair`.
- **Whole-pair READY only:** A single temple's `.ready` (`side != nil`) is NOT ready. Only `event.phase == .ready && event.side == nil` admits page commands, `syncTime`, or OTA. Persist `G2EndpointPair(left:right:)` only after whole-pair READY.
- **Fence every callback by `ownerEpoch` & `sessionGeneration`:** Advance an owner epoch before retiring/disconnecting an SDK instance and drop any stale callback whose epoch or session does not match (matching Even's `GlassesViewController.swift`). Never run a competing reconnect loop alongside `autoReconnect: true` or OTA recovery.
- **Keep main queue light:** All `EvenDevicesG2SDK` methods and callbacks run on `.main`. Copy/enqueue PCM (`audioEvent`), file I/O, heavy image prep/compression, and log export OFF the main queue. Never mutate `@Published` properties on every audio packet (`10–50 Hz`) or every business frame.

## 3. Single-Flight BLE Channel, 5 s Heartbeat & Image Physics
- **One command in flight at a time:** `G2EvenHubSession` enforces a strict single-flight lock (`page.pendingID`) and fires an internal `heartbeat` every **5.0 s** after ACK. Any host command colliding with an in-flight command or heartbeat returns `.busy` — serialize all commands through `G2CommandScheduler` with bounded `.busy` backoff.
- **Any unrecovered page command failure retires the page:** A failed/timed-out `updateImage` (after the SDK's 1 retry) or `updateText` calls `fail(page)`, retiring the entire page and revoking audio. Never overload BLE with uncoalesced render bursts, unquantized 1 Hz GPS map redraws, or background spine-clock image uploads during active audio/map transfers.
- **Image wire physics:** `EvenDevicesSDK` does NOT compress images or convert PNG/JPEG. Every 4,096 B fragment is split into ~236 B `.withResponse` ATT writes (~400–500 ms firmware ACK per 4 KB chunk, hard **3.0 s per-chunk timeout**). Always:
  - Upload primary content tiles ahead of header spine tiles, and upload initial boot tiles before enabling 50 pkt/s LC3 audio (`audioControl(enabled: true)`).
  - Preempt incremental `updateText` bursts for unmounted primary images (`nav-turn`, `nav-map`, `home-top`, `home-bot`, `rem-card`).
  - Quantize dynamic graphics (e.g., `nav-map` schematic `12m/25m/50m` + `10°`) and invalidate presenter image cache on `.failure` so failed tiles always retry.
  - Send every image with `compressMode: 0`, the SDK default (https://github.com/even-realities/enterprise_sdk/blob/0.1.0-beta.17/docs/enterprise/enterprise-ios-sdk.md?plain=1#L317). Do not add compression guesses or fallbacks.

- **Space out rebuilds of a failing page:** One unrecovered `updateImage` retires the page and the microphone. `EnterpriseGlassesLink.scheduleFailedPageRecovery` rebuilds the complete page, pictures included, after 0.25, 0.9, 3.24, 10, 20 and then 45 s; only a heartbeat with no picture waiting resets that count. Never switch to a different, text-only layout. Every page must stay usable while its images are missing.

## 4. Strict Mutual Exclusion: EvenHub Page vs `syncTime` & `startOta`
- **Nothing may interrupt a running OTA except Cancel OTA:** `EvenDevicesG2SDK.disconnect()` cancels an update, so `connect`, `forceReconnect`, `disconnect` and SDK re-creation must all check for an active OTA first.
- **Close page and wait for `closed` BEFORE `syncTime` or `startOta`:** `EvenDevicesG2SDK` rejects non-EvenHub business commands (`0x80` `deviceSettings`, `syncTime`, `startOta`) with `.busy` while `evenHub.hasPage == true`.
- **Restore active workspace after `syncTime`:** Manual or drift-triggered `syncTime` must close the active page, wait for `!hasPageLease`, run `syncTime`, record sync time/offset, and restore the wearer's current surface (`onRestoreWorkspace`) rather than resetting the glasses to Home.
- **OTA (`.evenota`) is manual enterprise package install only:** `EvenDevicesSDK` does not download firmware from the cloud. Keep OTA behind an explicit Advanced disclosure explaining that an official Even Realities Enterprise `.evenota` file is required, validate the `EVENOTA\0` header and `s200_<version>` tag locally before opening transport, and remember `transportCompleted` is NOT success — only verified dual-temple version readback (`phase == "succeeded"`) is.

## 5. Display Contract & Security Hygiene
- Canvas is `576×288` 4-bit greyscale green (`0` = transparent/off, `15` = bright). Max **12** containers (`<= 8` text, `<= 4` list, `<= 4` image), `<= 1` `isEventCapture: true`, image dimensions `20...288 × 20...144`, `containerName` `1...15` UTF-8 bytes, `createPage`/`rebuildPage` text `<= 999` B, `updateText` `<= 1,999` B, `textColor` `0...4` (brightness).
- **Contextual menu wire rule (CRITICAL):** Always **omit `"position"`** (keep `position = 0` for ALL items) and omit empty `"subItems"`/`"checkedIndex"` on `menu.items`, matching `EvenDevicesSDK`'s `G2EvenHubCommandTests.swift` and `@evenrealities/even_hub_sdk` `MenuItemProperty`. Mixing `position: 0` on item 0 with `position: 1..N` on items `1..N` causes real G2 firmware to drop item 0 (`"Messages"`, `"Add to note"`, `"Undo last input"`, `"Stop navigation"`, etc.). Keep `menu.items` `<= 10`, unique nonzero `itemId`, and zero duplicate self-entries.
- **Never log licenses, signature bytes, or PCM content** in production diagnostics.
