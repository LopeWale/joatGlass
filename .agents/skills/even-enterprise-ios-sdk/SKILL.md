---
name: even-enterprise-ios-sdk
description: Complete native Swift reference for Even Realities Enterprise iOS SDK (EvenDevicesSDK 0.1.0-beta.17) — BLE auth, lifecycle, EvenHub command contract, 4-mic PCM audio, time sync, and dual-temple .evenota OTA. Use whenever reading, writing, or debugging Enterprise G2 code in JOAT Brain.
---

# Even Realities Enterprise iOS SDK (`EvenDevicesSDK 0.1.0-beta.17`) Reference

Source of truth: `https://github.com/even-realities/enterprise_sdk.git` tag `0.1.0-beta.17` (`docs/enterprise/enterprise-ios-sdk.md`, `native/protocol/evenhub_commands.json`, `native/protocol/contract.json`, `native/ios/Sources/EvenDevicesSDK/*.swift`).

## 1. GATT Services & Admission Boundaries
- **Enterprise service `8450`**: RX `8401` (write), TX `8402` (notify), AUTH `8403` (notify + write). Minimum MTU `150` (`attPayload >= 147`). Never falls back to legacy `5450/5401/5402/5403`.
- **Audio stream service `6450`**: STREAM notify `6402` (raw LC3 decoded natively to 16 kHz mono signed PCM16LE).
- **OTA service `1001`**: write `0001` (writeWithoutResponse), notify `0002` (notify).
- **Business service allowlist (`G2BusinessService`)**: `0x04` (`notification`), `0x80` (`deviceSettings`), `0xE0` (`evenHub`). R1 ring, consumer services, and iOS background state restoration are outside this release.
- **License admission**: Bundle portal JSON (`format: "enterprise-sdk-license-v1"`, `app_id`, `licenses: [{sn, signature}]`) or `{schema_version: 1, app_id, proofs}`. Exact 14-byte ASCII SN match, 64-byte canonical Base64 signature, no duplicate keys/SNs.

## 2. Initialization, Pairing, & Reconnect Rules
- Create and call `EvenDevicesG2SDK` on the **main queue**; callbacks also run on `.main`.
- **Cold-launch `CBCentralManager` rule**: `EvenDevicesG2SDK.init` creates `CBCentralManager` in state `.unknown`. Do **not** call `connectG2(...)` until Bluetooth is `.poweredOn` (otherwise SDK immediately emits `.failed(.bluetoothUnavailable)`).
- **Foreground retrieval rule**: `connectG2(serialNumber:endpointIDs:)` requires `UIApplication.shared.applicationState == .active`; in background it emits `.waitingForForeground` and defers until `didBecomeActiveNotification`.
- **Sequential first pair vs parallel recovery**: Cold/first connect pairs left temple first (30 s `8403` notify timeout for iOS pairing dialog), then right temple after left passes `8403`. Known recovery of an already-READY pair connects both legs in parallel (3 s timeout).
- **Whole-pair READY**: Only `event.phase == .ready && event.side == nil` means both temples completed 8403 + 8401 business AUTH. Save `G2EndpointPair(left:right:)` only after whole-pair READY.
- **Owner fencing**: Advance an `ownerEpoch` before calling `disconnect()` or replacing `EvenDevicesG2SDK`; drop callbacks whose `ownerEpoch` or `sessionGeneration` is stale.

## 3. Even Hub Command Contract (`executeEvenHubCommand`)
All dictionary keys are **case-sensitive**; unknown keys fail `.invalidArguments`; booleans are not ints; strings reject NUL. Never pass native-owned fields (`sessionId`, `containerTotalNum`, `mapSessionId`, `mapTotalSize`, `mapFragmentIndex`, `mapFragmentPacketSize`, `count`, `magic`, `syncId`).

| Command | Parameters | Wire / Ack Semantics |
|---|---|---|
| `createPage` | `widgetId` (nonzero UInt32, default `11417`), `listObjects` (`<=4`), `textObjects` (`<=8`), `imageObjects` (`<=4`), optional `menu` | Total containers `1...12`, `<=1` `isEventCapture: true`. Starts native **5.0 s** heartbeat after ACK (`result 0`). **Menu rule:** omit `"position"` (`0` for all items) — mixing `position: 0` on item `0` with `position: 1..N` drops item `0` on real G2 firmware. |
| `rebuildPage` | Same inline page fields **without** `widgetId` | Replaces containers/menu after ACK (`result 6`), keeps `pageSessionId`. |
| `updateText` | `containerId`, `containerName`, `content` (`0...1999` UTF-8 B), `contentOffset`, `contentLength`, optional `textColor` (`0...4`) | ACK `result 8`. Offsets/lengths are UTF-8 byte counts. |
| `updateImage` | `containerId`, `containerName`, `data: Data` (`1...1,048,576` B), `compressMode` (`0...2`, default `0`) | Native splits into **4,096 B** chunks, each split into ~236 B `.withResponse` ATT writes (**3.0 s per-chunk timeout**). At most 1 native whole-image retry. SDK does **not** compress LZ4 or convert PNG/JPEG. |
| `shutdownPage` | `exitMode` (`0...1`, default `0`) | Mode `0` closes page (`result 10`). Mode `1` prompts exit (`awaitingExit: true`, keeps heartbeat until scoped `exit`). |
| `audioControl` | `enabled: Bool` | Requires active page + `6402` STREAM notifying. Disable revokes PCM delivery immediately before ACK. |
| `imuControl` | `enabled: Bool`, `reportFrequency` (`100...1000`, default `100`) | Device status must echo requested state. |
| `menuSubitemResponse` | `parentItemId`, `subItemId`, `status` (default `0`) | One-way (`acknowledged: false`). Answer within firmware's **10 s** deadline. |
| `menuStartupFailed` | `errorCode`, `errorString` (`0...199` B) | One-way; allowed unpaged under whole-pair READY. |
| `heartbeat` | `{}` | Owned by native SDK every **5.0 s**; hosts must NOT run a competing heartbeat timer. |

### Critical Failure & Concurrency Semantics (`G2EvenHubSession.swift`)
- **Single-flight lock (`page.pendingID`)**: Only 1 command may be in flight per page. Host calls overlapping an in-flight command or the SDK's 5 s internal heartbeat return `.busy`.
- **Terminal page failure**: Any unrecovered `updateText`, `updateImage` (after 1 retry), `rebuildPage`, or `heartbeat` failure calls `fail(page)`, retiring the entire page (`phase == "failed"`) and shutting off audio.
- **No non-EvenHub business commands while paged**: `syncTime` and `startOta` return `.busy` whenever `evenHub.hasPage == true`. Always `shutdownPage(exitMode: 0)` and wait for `closed` first.

## 4. 4-Mic Audio (`audioEvent`)
- Delivered on `.main` after `audioControl(enabled: true)` ACK: `audioPcm: Data` (16 kHz, mono, signed PCM16LE, no WAV header), `speakerRole` (`"self"`, `"other"`, `"unknown"`), optional `direction`.
- First frame after enable is an initialization/smoothing block (1-frame delay in `G2AudioPcmProcessor`); `G2AudioPcmProcessor` bit-inverts (`~$0`) `"other"` frames.
- **Mandatory threading rule**: Copy `audioPcm` and enqueue decoding/ASR/metering **off `.main`** immediately. Do not mutate `@Published` UI state on every audio packet.

## 5. Time Sync (`syncTime`) & Firmware OTA (`startOta`)
- **Time Sync**: Sent over right temple (`0x80` `deviceSettings`, `commandId = 128`, timezone in 15-minute units). Must close active page first, wait for `closed`, call `syncTime`, then restore the user's active surface (`onRestoreWorkspace`) rather than resetting to Home.
- **OTA (`.evenota`)**: Manual enterprise firmware install only (SDK has no cloud download). Header layout (`G2OtaWire.swift`): bytes `0..<8` = `"EVENOTA\0"`, bytes `48..<64` = null-padded ASCII version `"s200_<targetVersion>"`. Close page first. `transportCompleted` is **not** success—SDK reconnects, re-authenticates, and verifies dual-temple readback before emitting `phase == "succeeded"`. Do not run a competing reconnect loop during OTA.
