---
name: even-g2-display-and-input
description: Official Even Realities G2 display, LVGL font measurement, container layout, and gesture/input reference adapted from github.com/even-realities/everything-evenhub for JOAT Brain's native Enterprise Swift SDK.
---

# Even Realities G2 Display, Typography & Input Reference

Adapted from Even Realities' official `even-realities/everything-evenhub` plugin skills (`glasses-ui`, `handle-input`, `design-guidelines`, `font-measurement`) with native `EvenDevicesSDK` Swift field names.

> **Important:** `everything-evenhub` documents the web/consumer `@evenrealities/even_hub_sdk` bridge. For native iOS transport, auth, audio, time sync, and command dictionary keys (`containerId`, `isEventCapture: Bool`, `itemNames`), always use `.agents/skills/even-enterprise-ios-sdk/SKILL.md`.

## 1. Display & Color Depth
- **Canvas**: `576 × 288` px, origin `(0, 0)` top-left, 4-bit greyscale green (`0` = transparent/off, `15` = brightest green).
- **Container caps**: max **12** total (`<= 8` text, `<= 4` list, `<= 4` image), `<= 1` `isEventCapture: true`.
- **Bounds**: `xPosition + width <= 576`, `yPosition + height <= 288`. Image containers: `width: 20...288`, `height: 20...144`, no border/eventCapture fields.
- **No overlap**: containers on a page never overlap, so JOAT sends no `zOrderIndex`. The Enterprise guide does not describe stacking. `G2PageSpec` logs `PAGE LAYOUT ERROR` if two boxes overlap.
- **`textColor`**: Brightness level `0...4` (default `4`).
- **Firmware typography (`@evenrealities/pretext`)**:
  - Line height: **27 px** fixed (match in `G2FirmwareText` and `verify_enterprise_golden_and_sim.py`).
  - List item height: **40 px** fixed, horizontal padding **12 px** per side.
  - Always subtract `2 * (paddingLength + borderWidth)` when measuring inner text width.

## 2. Optimal Hybrid Container Strategy (Firmware Font vs Image Container)
- Use **firmware text/list containers** (`updateText`, ~180 B) for anything that changes frequently (selection indicators, scrolling rows, live transcripts, distance/ETA readouts, terminal streams).
- Use **image containers** (`updateImage`) ONLY for static chrome, icons, or quantized graphics (`home-top`, `home-bot`, `rem-card`, `nav-turn`, `nav-map`). Never re-upload image tiles on sub-quantum jitter or rapid tick loops.

## 3. Touchpad & System Events (`G2EvenHubEvents.swift`)
- `click` (`0`), `scrollUp` (`1`), `scrollDown` (`2`), `doubleClick` (`3`), `foregroundEnter` (`4`), `foregroundExit` (`5`), `abnormalExit` (`6`), `exit` (`7`), `imuData` (`8`), `longPress` (`9`), `longPressRelease` (`10`).
- **One reader**: `EnterpriseHubEvent.signal`, `.pageState` and `.source` in `EnterpriseG2Hardware.swift` are the only place that reads these names. Handlers switch on them. Unknown names are logged and do nothing. Page state comes from the phase alone.
- `foregroundEnter` does nothing and `foregroundExit` only ends a held press. Even: "The page comes to the front or leaves it" (https://hub.evenrealities.com/docs/enterprise/evenhub). Neither closes or rebuilds a page.
- **Tap-then-long-press safety**: `longPress` (`9`) and `longPressRelease` (`10`) are NOT guaranteed to arrive as a pair if the page rebuilds or enters background — always reset press/PTT state on `foregroundExit` (`5`), `closed`, `failed`, and disconnect.
- **Contextual menus**: Keep under ~16 ASCII chars per item, prefer `<= 6` items, respond to `menuSubitemSwitch` with `menuSubitemResponse` within firmware's **10 s** deadline.
- **Terminal exits**: Only `abnormalExit` (`6`) / `exit` (`7`) with matching `widgetId` + `pageSessionId` retire the page lease.
