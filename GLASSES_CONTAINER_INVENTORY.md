# G2 container inventory

This inventory follows the native templates used in EnterpriseGlassesLink through GlassTemplates in apps/ios-companion/Sources/GlassHMI.swift. Multiple features reuse a template. For example, News and QuickNotes can both use Reader. The older unprefixed template helpers are outside this live route.

Geometry is x,y width×height on 576×288. Each entry gives ID, wire name and bounds. Entries default to text. No container overlaps another on any page, so no z-order is used. G2PageSpec checks this before a page is sent and logs "PAGE LAYOUT ERROR" if it is broken. * marks the input target. I denotes BMP4 and L denotes a native list. Counts apply per page. Enterprise beta.17 G2EvenHubCommands.page allows up to eight texts, four lists, four images and twelve total, with image size 20–288 by 20–144.

## Shared header

| ID and name | Geometry | Source and intended updates |
| --- | --- | --- |
| I17 hdr-left | 88,0 24–200×24 | Cropped title per screen |
| I18 hdr-right | 480,0 24×24 | Mic glyph per state change, 406 bytes |
| 91 hdr-clock | 24,0 64×27 | Local time every minute |
| 92 hdr-activity | 296,0 180×27 | Running activities on change, space when idle |

withLiveHeader adds 91 and 92 together. It preserves the existing page if capacity, crop, right-side battery, occupied IDs or body placement prevent conversion. Original I17 and I18 are cropped from 288×24 halves at 0,0 and 288,0, each at most 3,574 bytes. The original clock and activity are painted into those halves. Cards over a page use the original header.

## Base surfaces

| Template | Containers and geometry | Source and expected change |
| --- | --- | --- |
| Home overview | 3 time 20,4 92×31 · 2 info 114,4 426×31 · 12–14 run-1 to run-3 y44 h99, only for running things · 16 pane-l x20 w118 · 1 pane* x140 w422 · 4 hint 0,257 576×31 · I18 hdr-right 24×24 at 544,2 | Time, date, weather, Mac status, running things and notifications are text updated in place. The mic is the only picture |
| List | 4 hint 0,253 576×35 · L6 list* 0,35 576×216 | Feature rows and actions when list contents change |
| Reminders | List hint and L6 list* 288,35 288×216 · I19 rem-card 0,35 288×144 | Reminder rows and selected card, 20,854 bytes if full |
| Terminal picker | 36–41 tp-1 to tp-6, one line each, 28,48 240×27 stepping 27 down · 4 hint and L6 list* as Reminders | Selected session metadata and picker rows on selection or refresh. Each line is dim (2) or bright (4). Keeps the bitmap clock because seven texts are occupied |
| Timekeeping | 26 tk-top 28,48 240×54 · 27 tk-clock 28,102 240×54 · 28 tk-foot 28,156 240×54 · 40–43 tk-line-1 to tk-line-4, four thin lines around 16,40 264×205 · 4 hint and L6 list* as Reminders | Timer, stopwatch or focus state and ticks. Keeps the bitmap clock because eight texts are occupied |
| Reader | x,w are 12,552 or 0,576. 1 main* x,35 w×35–218 or 2 cue x,32 w×60 plus 1 main* x,96 w×155. 4 hint x,253 w×35 | Reader content, cue and controls on page turn, transcript or feature update |
| Confirmation | 1 main* 0,35 576×144 · 2 context 0,183 576×35 · 3 tray 0,218 576×35 · 4 hint 0,253 576×35 | Prompt and choice changes |
| Navigation | 1 main* 80,35 204×89 · 27 nav-lbl 26,138 56×81 · 28 nav-val 84,138 188×108 · 4 hint 12,253 552×35 · 30 nav-next 296,192 264×54 · I25 nav-turn 16,38 56×56 · I20 nav-map 296,38 264×144 | GPS values and cues as guidance changes. Turn badge 1,686 bytes, map 19,126 on artwork change. Live header reaches 7 texts and 4 images |
| Agent terminal | 8 terminal-roster 12,30 552×29 · 9 on terminal-pod-1 to -3, one line each, 14,63 536×27 stepping 27 down · 12 on terminal-txt-1* to -5, one line each, 22,B 532×27 stepping 27 down · 4 terminal-foot 12,258 552×29 | Session, running command and output on stream updates. Status and transcript lines are 1 and 5 with B 98 compact, 2 and 4 with B 125 working, 3 and 3 with B 154 expanded. Keeps the bitmap clock because eight texts are occupied |

## Cards over a page

A card is one text container. The page around it keeps only the containers, or the parts of them, that end before the card or start after it. Their input capture is off.

- Assistant and reply questions use 11 conversation* 36,274−H 504×H, with H = 27 × lines + 18. The transcript, the state line and the footer are lines of the same text, so they share one color.
- Notifications use 24 note-body* 40,30 496×(45+27N). The first line holds the app name and age, and N is one to six wrapped rows of the message. Updates follow incoming content.

GlassWorkspacePresenter.commitToGlass compares layoutSignature, including menu and list contents, geometry and capture. A changed signature can rebuild the page. A replacement needs artwork again. Otherwise changed text or color and changed image bytes can update in place. keepingMountedImageBoxes can reuse larger mounted bounds. Actual per-container frequency, rendering cost, optical clipping and transfer latency remain unmeasured. See GLASSES_PERFORMANCE.md for byte checks and diagnostic fields.
