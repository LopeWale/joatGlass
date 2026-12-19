# G2 container inventory

This inventory follows the native templates used in EnterpriseGlassesLink through GlassTemplates in apps/ios-companion/Sources/GlassHMI.swift. Multiple features reuse a template. For example, News and QuickNotes can both use Reader. The older unprefixed template helpers are outside this live route.

Geometry is x,y width×height on 576×288. Each entry gives ID, wire name and bounds. Entries default to text with no explicit z-order. * marks the input target. I denotes BMP4 and L denotes a native list. Z values in ordered groups follow the listed sequence. Counts apply per page. Enterprise beta.17 G2EvenHubCommands.page allows up to eight texts, four lists, four images and twelve total, with image size 20–288 by 20–144.

## Shared header

| ID and name | Geometry | Source and intended updates |
| --- | --- | --- |
| I17 hdr-left | 88,0 24–200×24 | Cropped title per screen |
| I18 hdr-right | 480,0 24×24 | Mic glyph per state change, 406 bytes |
| 91 hdr-clock | 24,0 64×27 | Local time every minute |
| 92 hdr-activity | 296,0 180×27 | Running activities on change, space when idle |
| 90 hdr-text | 0,0 576×30 | Scheduler fallback when artwork suspended and a text slot is available |

withLiveHeader adds 91 and 92 together after the highest explicit z when present. It preserves the existing page if capacity, crop, right-side battery, occupied IDs or body placement prevent conversion. Original I17 and I18 are cropped from 288×24 halves at 0,0 and 288,0, each at most 3,574 bytes. The original clock and activity are painted into those halves. Overlays use the original header. Fallback strips images and can omit the replacement title when all eight text slots are occupied. Home thus loses tab artwork in fallback.

## Base surfaces

| Template | Containers and geometry | Source and expected change |
| --- | --- | --- |
| Home overview | 2 info 10,31 140×85 · 3 tab-cursor 0,116 18×139 · 5 rule 153,33 2×216 · 16 pane-l 158,31 96×220 · 1 pane* 254,31 322×220 · 4 hint 0,257 576×31 · I20 home-bot trimmed within 18,116 120×134 | Date, weather and unread updates. Tab cursor, labels and values on selection. Rule and tab artwork static, at most 8,158 bytes |
| List | 4 hint 0,253 576×35 · L6 list* 0,35 576×216 | Feature rows and actions when list contents change |
| Reminders | List hint and L6 list* 288,35 288×216 · I19 rem-card 0,35 288×144 | Reminder rows and selected card, 20,854 bytes if full |
| Terminal picker | z1–5 35 tp-frame 16,40 264×205 · 36 tp-dim and 37 tp-bright both 28,48 240×162 · 4 hint and L6 list* as Reminders | Selected session metadata and picker rows on selection or refresh. Header images z6–7 |
| Timekeeping | z1–5 25 tk-frame 16,40 264×205 · 26 tk-dim 28,48 240×162 · 27 tk-bright 28,102 240×54 · 4 hint and L6 list* as Reminders | Timer, stopwatch or focus state and ticks. Header images z6–7 |
| Reader | x,w are 12,552 or 0,576. 1 main* x,35 w×35–218 or 2 cue x,32 w×60 plus 1 main* x,96 w×155. 4 hint x,253 w×35 | Reader content, cue and controls on page turn, transcript or feature update |
| Confirmation | 1 main* 0,35 576×144 · 2 context 0,183 576×35 · 3 tray 0,218 576×35 · 4 hint 0,253 576×35 | Prompt and choice changes |
| Navigation | z1–5 1 main* 80,35 204×89 · 26 nav-pod 16,132 264×116 · 27 nav-lbl 26,138 56×81 · 28 nav-val 84,138 188×108 · 4 hint 12,253 552×35 · z6–7 header images · z8 I25 nav-turn 16,38 56×56 · z9 I20 nav-map 296,38 264×144 · z10 30 nav-next 296,192 264×54 | GPS values and cues as guidance changes. Turn badge 1,686 bytes, map 19,126 on artwork change. Live header reaches 8 texts and 4 images |
| Agent terminal | z1–7 8 terminal-roster 12,30 552×29 · 9 terminal-pod-dm 12,61 552×P · 10 terminal-pod-br inset 2 or 3 on all sides · 12 terminal-card* 12,C 552×H · 13 terminal-dim and 14 terminal-bright both 22,B 532×D · 4 terminal-foot 12,258 552×29 | Session, running command and output on stream updates. P,C,H,B,D are 31,95,160,98,135 compact, 58,122,133,125,108 working, 85 or 87,150,105,154,81 expanded. Header z8–9 retains bitmap clock because seven texts are occupied |

## Overlays

Both overlays retain a clipped subset of the underlying containers with capture disabled. Z ascends through retained images, texts, lists, the four foreground texts below, then header images. Bounds depend on wrapping.

- Assistant and draft updates use 11 conversation* 36,T 504×H, 12 wearer-turns and 13 joat-turns both 52,T+8 458×R, 15 generation 52,243 or 261 458×27. R is 27 times transcript capacity. H is R+13 plus 31 when a footer is shown. T is max(28,274−H).
- Notifications use 21 note-frame 40,30 496×(43+27N), 22 note-head 56,38 with measured width and height 27, 23 note-meta right-aligned to x520 at y38 with measured width and height 27, 24 note-body* 56,65 464×27N. N is one to six wrapped rows. Updates follow incoming content.

GlassWorkspacePresenter.commitToGlass compares layoutSignature, including menu and list contents, geometry, capture and z-order. A changed signature can rebuild the page. A replacement needs artwork again. Otherwise changed text or color and changed image bytes can update in place. keepingMountedImageBoxes can reuse larger mounted bounds. Actual per-container frequency, rendering cost, optical clipping and transfer latency remain unmeasured. See GLASSES_PERFORMANCE.md for byte checks and diagnostic fields.
