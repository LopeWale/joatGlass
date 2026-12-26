# Wearer capability matrix

This source trace covers the iPhone target at c154bae plus the reliability worktree. Each path starts in EnterpriseGlassesLink or Brain.routeCommand and ends through a native display request. No consumer plugin is required. “Implemented” means implemented but unverified end to end. Even where a simulator exercises the route, physical gestures, visible presentation, external service success, reconnect and locked-phone behavior remain unverified for every row. See [gesture map](GLASSES_GESTURE_MAP.md) for selection and cancellation.

| Capability | iPhone and JOAT backend | Wearer action and result | Mac and status |
|---|---|---|---|
| Home | Cards.publish, PanelPublisher.publishAll and Brain.connectOverview | Time, date, weather, Mac status, running things and notifications. Every feature opens from the menu | None, implemented |
| Notifications | Cards.persist, publish, acknowledge and dismiss JOAT-originated cards | Popup, browse, dismiss or open cue | Source dependent, partially wired. No general phone notification mirror found |
| Messages | Messages.confirmDraft, MacMessages.threads/history/send, Intents.ShowTextIntent, NextTextIntent and TextSentIntent | Select conversation, dictate, pick contact, review before sending | Requires Mac service for Mac history and delivery. Shortcut-based routes require setup |
| Mail | Mail, GmailTransport, GmailKeychain and MIMEParser | Unified Gmail list, thread, reply or new draft with confirmation | None, implemented with configured accounts and network |
| Contacts | Contacts access in AppScreens, Recipients and contacts_lookup | Resolve a spoken recipient, select ambiguous matches or ask assistant | None for local contacts, partially wired. No standalone directory |
| Phone calls | No call control tool or lens action found | No demonstrated call route | Missing |
| Calendar | EventKit access in AppScreens and calendar_agenda in AssistantTools | Ask for schedule. open_surface calendar maps to Reminders | None, partially wired. No dedicated event editor identified |
| Reminders and tasks | Reminders.listPage, selectPageRow and RemindersStore | Inspect, create, complete, snooze or edit. Voice planning and tasks now open this page | None, implemented subject to EventKit access |
| Weather | Cards.refreshWeather and get_weather using network forecast | Ambient data or spoken query with place or location | None, implemented |
| News | PanelPublisher.select, News and NewsFeed | Select story, read or refresh with hold | None, implemented with network |
| Navigation and maps | Navigation.startRoute, sendRoute, sendPhoneFix, NavigationMapTiles, PhoneLocation | Choose destination and mode, preview, start, reroute, finish or cancel | None, implemented with location and relevant routing data. Locked GPS unverified |
| Music and media | No dedicated playback transport found | No verified controls | Missing |
| Focus, countdown, stopwatch | Pomodoro checkpoint, setMode, Commands and PanelPublisher | Select mode, start, pause or reset, use laps or extend timer. Explicit voice opens now select the named mode | None, implemented |
| QuickNotes, prep, cues | QuickNotes, Notebook, Prep, NotesInsights | Browse saved notes, record, append, review and extract reminders | Local storage, generated insights depend on provider. Implemented |
| Voice and dictation | Transcriber, WakeGate, Brain, Prompts and Voice | Wake, hold in on-demand mode, dictate or cancel prompt | Local speech path, implemented subject to authorization and language assets. No verified identity guarantee |
| Assistant and history | Brain, OnPhoneAI, ClaudeLink and PhoneToolBelt | Continue conversation, scroll prior turns, trigger tools and structured cards | Provider dependent, implemented. Durable lens history across reconnect unverified |
| Web search | Search and web_search | Ask assistant for results. Dedicated search rail retired | None, partially wired, network required |
| Terminal and Mac controls | GlassesTerminal, MacLink and MacTerminal | Select agent and session, dictate, approve, deny, cancel and inspect status | Requires Mac service. No general Mac desktop controller verified |
| Connectors | Connectors, ConnectorConfig and MCPClient | Configured tools through assistant with tool-specific confirmation | Endpoint dependent, implemented but no live calls tested |
| Settings | JOATSettings, AppScreens, notifications_and_voice | Voice controls for spoken replies and navigation voice. Service credentials and access setup on phone | None for local settings, partially wired |
| Confirmation and contextual menu | ConfirmGate, EnterpriseGlassesLink.handleMenuItemClick | Confirm, retry, cancel or switch surfaces | None for routing, implemented. Service effects unverified |
| Background activity | KeepAlive, Pomodoro checkpoints, Navigation fixes, Cards.pluginConnected | Resume current work from phone state where supported | Feature dependent, partially wired. No guaranteed continuous execution |

## Evidence and limits

Brain registers CapabilityMenu before PomodoroCommands. The previous timer alias activated a common panel without selecting the countdown. An isolated Swift handler test reproduced “open my timer” leaving Stopwatch active and “open planning” failing to match the advertised AssistantTools.glasses_command example. After correction the same handler selected all three clock modes and routed both planning and tasks to Reminders. The full Brain regressions live in tests/ios/test_assistant_omnifunction.swift. CapabilityMenu also stopped storing the unused hello handoff flag and unused reminder row ID mirror. Reminders.selectPageRow retains ownership of row actions.

CapabilityMenu.retire releases the current visit. Its request checks suppress outdated responses, whereas Cards and clocks have persisted state and a new hello can restore active notes. A screen switch does not promise persistence of a draft or selection. Validate cancel and return on a mock account before attempting transactions. Apple permission prompts and account setup belong on the phone. Intents.swift also exposes StartBrainIntent, TextGroupIntent, NavigateOnGlassesIntent and SavePlaceIntent for Shortcuts. Missing entries describe this build's interface or backend, without claiming an Apple or Enterprise restriction.

## Follow-up verification

The new screen-transition fixture covers selectable lists labelled Messages, Mail, Reminders, QuickNotes, News and Agent Terminal. Each case checks the request ID that reaches the input handler. The separate feature suites exercise the feature logic. Real service delivery and lens visibility still need device checks.

**Agents → Pair Mac** configures Messages, Agent Terminal and the Mac assistant over Tailscale, and saves the Mac's Gemini key when the code carries one. These services share a hostname and use separate credentials. A working BLE connection cannot establish Mac availability. Cached terminal data is no longer evidence of a successful refresh. See the [failure cases and recovery instructions](GLASSES_AUDIT.md).

Mail.pageList filters the existing threads. The previous setting observer applied the new filter before comparing both snapshots, suppressing the redraw. Mail now publishes once per changed value. The foundation suite checks the two filter directions, the contents inside the callback and duplicate suppression.

Messages.resolveRecipient previously returned a cached conversation named Alex before looking up contacts. In a new draft this hid the choice between three matching contacts. The shared resolver now consults contacts first and uses cached threads for a missing result. Replies continue to use their selected thread. The glasses picker, voice and assistant paths are exercised by test_phone_brain_surfaces_and_prompts.swift using fake contacts and mock endpoints. No live message delivery was attempted.
