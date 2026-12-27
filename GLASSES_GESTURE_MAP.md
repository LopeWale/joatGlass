# Native glasses interaction map

## Checking R1 control without the consumer app

With the G2 connected, open **Enterprise G2 → R1 & temple controls** on the phone. On JOAT Home, swipe once on a temple and then swipe in the opposite direction on the ring. With two or more notifications listed, check that the ">" moves, and compare **Last input** after each action. **R1 gestures** counts only ring-labelled clicks, double clicks, scrolls, presses and releases in the current connection. A working swipe can appear as **Unspecified**. Foreground changes and heartbeats do not count as gestures.

**Restart JOAT Controls** closes and recreates JOAT’s page when you press it, briefly interrupting the glasses microphone. It keeps the G2 Bluetooth connection. JOAT never does this by itself after a foreground event: Even says the page then “comes to the front or leaves it” ([events](https://hub.evenrealities.com/docs/enterprise/evenhub)), and “Only exact widget/session-scoped terminal exits retire a page” ([iOS guide](https://github.com/even-realities/enterprise_sdk/blob/0.1.0-beta.17/docs/enterprise/enterprise-ios-sdk.md?plain=1#L399-L400)).

If the R1 also fails on the native dashboard with iPhone Bluetooth off, isolate the ring and glasses first. Keep the existing pairing records. The [native Enterprise SDK](https://github.com/even-realities/enterprise_sdk/blob/0.1.0-beta.17/docs/enterprise/enterprise-ios-sdk.md) can receive forwarded ring events but cannot pair the R1. See [Even’s restart instructions](https://support.evenrealities.com/hc/en-us/articles/17115532994191-R1-Cannot-Control-G2). Verify wake, native navigation and JOAT navigation separately on hardware.

## Actions by surface

For a ring-labelled confirmation click JOAT waits 450 ms for a possible double-click. This wait is JOAT’s own rule with no Even source. It stays until a recording on real glasses shows whether a ring double tap sends a click first. A different gesture, the page leaving the front, a changed confirmation or a closed page cancels the queued approval. Losing the G2 connection declines the pending confirmation. Temple navigation and scrolling remain immediate.

[Enterprise iOS beta.17 input events](https://github.com/even-realities/enterprise_sdk/blob/0.1.0-beta.17/docs/enterprise/enterprise-ios-sdk.md#L391) name events. The table describes JOAT's handlers in EnterpriseGlassesLink.handleHubEvent, handleMenuItemClick and handleMenuSubitemSwitch. These are app actions on receipt. Every event is read once, by `EnterpriseHubEvent.signal` in EnterpriseG2Hardware.swift, and the handlers switch on that. The source (left temple, right temple, ring) is only a label. It never says that the ring is connected or that a page is open. The SDK sends a list row only with list input, and a source only with system input, so a ring-labelled click has no row and uses the remembered row. How a ring tap on a list really arrives remains unverified. There is no separate left/right navigation policy in this handler. A swipe here means a reported scroll. The app cannot guarantee interception of a gesture Even OS consumes.

| Surface | Click | Scroll | Double click |
|---|---|---|---|
| Home | Open the notification card at the ">" | Move the ">" one notification, stopping at both ends | Clear all notifications |
| Notification popup | tapNotificationCard, including note cue when applicable | Browse stored cards or hide transient popup | Dismiss all cards |
| Confirmation | Accept | Decline when retry unavailable | Retry when offered, otherwise decline |
| Dictation prompt | Commit prompt | No selection | Cancel and restore |
| Assistant conversation | Continue when offered, otherwise dismiss | Read prior turns | Dismiss |
| Messages and Mail | New on first inbox row, open thread or select recipient, reply in reader | Move cursor or page text | Return to list then Home |
| Reminders | Select row through Reminders.selectPageRow | Move or read | planning-back on detail, Home from root |
| QuickNotes | Select, change archive page, or invoke row zero on live note | Select row or read pages | Back within notes, finish live note or exit root |
| News | Open article via panel revision | Select or read | Leave reader or list |
| Timekeeping | Panel action through Pomodoro.open | Select action | Leave list |
| Navigation | Choose saved place, confirm destination, select repair or mode, start preview, retry error or finish arrival | Change selection, retry destination, change preview destination or cancel error | Cancel and return Home |
| Agent Terminal | Choose agent/session, approve, retry or start input according to lane state | Browse output, scroll down denies pending approval | Deck to sessions to agents to Home |
| Custom list | Execute bound action | Move selection | Exit list |

Modal handling precedes normal page clicks. Native contextual menu events are dispatched independently. Home menu entries open Messages, Mail, Reminders, Navigation, Agent Terminal, QuickNotes, Pomodoro and News. Clock entries select Pomodoro, Timer or Stopwatch. Notes offer editing, prep and cue actions by state. Navigation offers reroute and end. Terminal offers agent, session, prompt and exit actions. Confirmation menu offers accept, retry or cancel according to state.

Hold begins note capture in live notes, cancels a running terminal lane, refreshes News or starts on-demand push-to-talk elsewhere. Release ends capture. Opening a menu or the page leaving the front cancels a hold. The page coming to the front does nothing. Test a hold followed by a menu event and release, especially during a screen transition. Never test approval against a real pending action. PanelPublisher.select checks panel revisions and CapabilityMenu.handle checks request IDs, but a raw event without an originating generation cannot prove which page the user saw. Test stale selection during page replacement on hardware.
