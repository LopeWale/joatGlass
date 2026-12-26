# JOAT glasses audit

Scope is the native iPhone route from c154bae plus the working changes. Paths below are under apps/ios-companion/Sources. See [contract evidence](GLASSES_ENTERPRISE_SDK_COMPLIANCE.md), [feature matrix](GLASSES_FEATURE_MATRIX.md), [gesture map](GLASSES_GESTURE_MAP.md) and [hardware checks](GLASSES_HARDWARE_TESTS.md).

## December 20 follow-up on uploads, page changes, audio, reconnect and Mac access

The new [XCTest cases](apps/ios-companion/Tests/EnterpriseG2HMITests.swift) run the production scheduler, session manager and gesture handler with a controllable SDK. The image fixture holds a 4 KiB write at the SDK boundary. It tests ordering and ownership without measuring radio throughput or optical rendering. The tests use local callbacks and intercepted requests for confirmations, sends and agent commands.

| Negative case | Observed failure or risk | Change and positive control |
|---|---|---|
| Hold image completion and switch from Home to a selectable list | A tap dispatched the replacement request ID before mount on all six test lists. | Suppress page-specific controls while preparing a list or awaiting a lifecycle write. Once mounted, one temple tap selects the new request exactly once. Swipes during an ordinary upload still update the cursor when the writer is free. |
| Hold both the preceding image and a confirmation rebuild | A tap could target an unseen modal. | A temple tap behind an image and an R1 click during rebuild cannot approve a local challenge. Double click after the rebuild declines it. |
| Queue two different layouts before the first Bluetooth session is ready | The second layout replaced an unsent create with a rebuild. The mock SDK returned notReady and the QuickNotes workflow lost its first page. | The presenter and scheduler preserve createPage and the latest widget ID until the first dispatch. A later layout on a mounted page uses rebuildPage. |
| Request mute while mic enable is awaiting a reply | The scheduler discarded a newer mute. A first fix still published a brief open state. A late success could also revive a retired page. | Respect the newer request, suppress the obsolete open notification and require an active lease for completion. The motion sensor also honours a stop queued during enable. |
| Deliver old disconnect, connecting and ready events during an upload and during a new handshake | The session could lose the active pair or accept the old pair again before the new one became ready. | Reject lower session generations for the lifetime of one SDK owner. Discovery remains separate. A valid new pair can mount its page. The old image completion cannot release the new writer. |
| Malformed, offline or refused Messages and Terminal responses | Invalid inbox data looked empty. Cached agents could appear online after a failed quiet refresh. A 200 response alone could be mistaken for delivery. | Check the service response before reporting success. An ambiguous text warns that delivery is uncertain. Neither an unclear response nor a later state read proves an agent command succeeded. Tests verify recovery and count writes. |
| Revoke Terminal access after opening a real session in the simulator with a mock server | The glasses still showed ready and cached approvals after a 401. | Keep the transcript, mark the session unavailable and lanes offline, hide approval badges, block stale decisions and restore status on a valid poll. |

The tests distinguish queued work from new work. A simulated Home header completed 389 ms after being queued, after a swipe sampled at 350 ms. The idle swipe test now checks that the existing queue drained before counting any additional image. A separate test holds an image open and verifies immediate input handling with serialized writes. The Terminal test waits for the requested state instead of treating the first asynchronous response as the final result. The message receipt test separates two outstanding reads by thread ID.

### Mac mini and Tailscale

Commit `116c5f7` excluded generated personal credential files from Release. Phones relying on those files lost the Mac settings on upgrade unless a separate configuration was present. The phone's previous storage was unavailable for inspection. The failure preceded the reported flat battery. On the Mac, read-only checks of Messages baseline and Terminal state returned HTTP 200 and valid response shapes through both localhost and the Mac's Tailscale HTTPS address. Agent health also returned HTTP 200. This does not establish that the phone reached the Mac or that an agent executed a command.

In the Mac app, **Glasses → Show Pairing Code** displays a private QR containing the existing Mac credentials and, when a usable one is saved on the Mac, the Gemini key. The older [Mac helper](scripts/Pair%20JOAT%20iPhone.command) still works but carries no Gemini key. Keep the code private even after the window closes. In JOAT Brain choose **Agents → Pair Mac** and verify the host before accepting. The phone checks Messages and Terminal, saves one device-only Keychain entry and reloads the three clients. The assistant token is not tested by submitting a prompt. The helper's local QR read-back check does not exercise the phone camera.

### Results for the follow-up

| Test run | Passed | Local evidence under `dist/check` |
|---|---:|---|
| JOATBrainTests on iPhone 18 Pro simulator | 29 tests | `deep-cold.log` |
| Enterprise failures, including QuickNotes, notifications, audio and randomized Bluetooth interruption | 528 assertions | `shared/enterprise_failure_modes.log` |
| G2 display, image handling, scheduling and controls | 130 assertions and 1,620 invariant checks | `relay-final/enterprise_g2_hmi.log` |
| Phone interactions, Messages, Terminal, prompts and notifications | 393 assertions | `relay-final/phone_brain_surfaces_and_prompts.log` |
| Assistant and connectors | 1,191 and 156 assertions | `relay-final/assistant_omnifunction.log` and `relay-final/connectors_mcp_and_tools.log` |
| Navigation routing and maps | 91 and 282 assertions | `shared/navigation_share_and_urls.log` and `deep-nav-final.log` |
| Notes, speech and wake handling | 172, 70 and 137 assertions | `shared/notes_insights.log`, `shared/speech_transcriber_pipeline.log` and `shared/wake_discipline.log` |
| Foundation and Gmail | 97 and 64 assertions | `shared/foundation_contracts.log` and `deep-gmail.log` |
| Mac unit and integration | 3,598 tests | `deep-mac-rerun.log` |

These are results across successive runs. The failure, display, phone interaction and Xcode suites ran against the final app changes. The other suites ran earlier during the audit. The speech suite skipped the optional real G2 WAV benchmark because no sample directory was supplied. Xcode listed simulators only. No physical G2 or R1, live outbound message, agent execution or account approval was tested.

The standalone navigation test supplies its own doubles and must run through its own Swift entry point. The isolated Enterprise failure run avoids inheriting the notes fixture's bundle identifier, which changes the simulated phone microphone path. The QuickNotes hold case explicitly checks JOAT's active microphone setting. The Mac cold-start shutdown test records child creation in the parent process because a reaped child can exit before its fixture writes a log. The test continues to require one child, a completed shutdown and no restart.

## December 20 follow-up on paired R1 and G2 controls

Four new simulator tests failed on the app at 065a4dc. Each test uses a mock SDK with the production session manager and input handler. Confirmation tests use the real ConfirmGate with a harmless local callback. No provider or external action is attached. The user reported that pairing was restored before this audit.

| Risk | Negative case and observed behavior before the fix | Required result after the fix |
|---|---|---|
| Unintended approval after reconnect | Disconnect during a confirmation, reconnect, then tap Home. The tap accepted the outstanding challenge. | Disconnect declines the pending request and clears the menu. A new session cannot approve it. |
| Double tap approves before cancellation | Inject a ring click immediately followed by doubleClick. The first event approved the action. | Delay ring approval 450 ms. A double click can decline or retry. A single ring click still accepts the same active modal. Foreground loss cancels the delayed tap. |
| Interrupted recording | Duplicate a press, interrupt it with sleep or a foreground change and send the release late. JOAT emitted duplicate starts, accepted orphan releases and left the on-demand mic enabled. | One start per hold. An interruption cancels it and closes the active on-demand mic. No late release finishes a cancelled hold. |
| Wrong connection or page | Inject another serial, an older generation, another page, a click with no page, and a heartbeat after closure. Some inputs counted as gestures and old callbacks changed the page state. | Reject mismatched callbacks before touching the scheduler. Keep the live page intact. Accept a real temple swipe and allow unpaged menu startup. |

Run the five `testR1` methods in [EnterpriseG2HMITests.swift](apps/ios-companion/Tests/EnterpriseG2HMITests.swift) for the new cases and the existing recovery regression. The older failure suite now uses the same mock serial for pair readiness and its positive input fixtures. The separate wrong-serial case explicitly exercises rejection.

### Verification

| Run | Result | Local evidence |
|---|---|---|
| Four new cases on the original app | All four failed | `dist/check/negative-before.log` |
| Patched iPhone simulator target | 19 tests passed, including all five R1 tests | `dist/check/negative-after.log` |
| Full failure suite | 528 checks passed, including 12 seeded sequences of Bluetooth interruptions | `dist/check/shared/enterprise_failure_modes.log` |
| Display and gesture suite | 129 assertions and 1,620 property checks passed | `dist/check/shared/enterprise_g2_hmi.log` |

The unpaged startup check waits for the asynchronous Home render. The baseline version of that check sampled too early. Its timing failure is excluded from the findings. The local logs are outside version control. To repeat the Xcode tests on this Mac, run the following from the repository root.

```sh
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer TEST_RUNNER_JOAT_SKIP_SIM_PROMPTS=1 \
  xcodebuild test -project apps/ios-companion/JOATBrain.xcodeproj \
  -scheme JOATBrain -destination 'platform=iOS Simulator,name=iPhone 18 Pro'
```

### Remaining risks

* The 450 ms window is an app choice. Measure the interval between paired R1 events on hardware, especially during image transfer. An unlabelled click or a double click arriving after the window can escape this protection. The delay applies only to ring-labelled confirmation clicks.
* The SDK page identifier stays the same across a rebuild. It cannot identify which row or card the wearer saw during an in-place change. JOAT checks the local page revision before a delayed approval. A live test is still needed for gestures crossing a rebuild.
* No simulator result proves physical pairing, wear detection, radio reliability, microphone shutdown on the device or display visibility. See [device checks](GLASSES_HARDWARE_TESTS.md). Keep the working pairing intact.

## Ownership and flow

| Area | Owner and boundary |
|---|---|
| Availability, license, discovery, saved pair | EnterpriseG2Hardware.swift — EnterpriseG2SessionManager.notifyBluetoothState, initializeSDK, startScan, connectSavedPair. EnterpriseLicenseStore supplies credentials. Enterprise settings persist paired endpoint references. The Bluetooth monitor observes availability. RealEvenDevicesG2Adapter wraps the physical SDK. |
| Connection and retry | Native SDK owns transport, authentication and physical retries. The manager filters callbacks by SDK owner, tracks side and pair generations, coordinates discovery and readiness through completeReadySequence, and uses checkLink and armDisconnectedDeadmanIfNeeded for host recovery. These mechanisms have different scopes. Instrument transitions before further consolidation. |
| Page and command lifetime | G2CommandScheduler tracks lease, pending operations, active page, image state and acknowledged audio. Native G2EvenHubSession owns actual renewal. EnterpriseGlassesLink.handleHubEvent controls JOAT recovery and recreateCurrentSurface restores the surface plus modal state. |
| Input to action | SDK event → manager.handleHubEvent → EnterpriseGlassesLink.handleHubEvent → local navigation, onExecuteContainerAction or emitUplink → Brain.swift router and capability handlers. MacLink, MacMessages and MacTerminal mediate remote work where used. |
| Action to display | Brain updates via PluginLink.send → EnterpriseGlassesLink.send → surface state and GlassHMI templates → presenter → scheduler → native completion. Gesture to next command latency is a proxy. A coincident update could be unrelated. |
| Audio and background | SDK audioEvent → manager endpoint choice → link.ingestGlassesAudio → Brain.onAudio wiring. Phone mode uses an alternate AVAudioEngine and generation checks. KeepAlive yields audio session ownership before capture starts. Lock and suspension behavior requires device evidence. |

## Confirmed code paths and changes

* The old connect buttons could force disconnection even on an authenticated pair. Ordinary Connect now respects pending work and the explicit Disconnect control remains available. A Bluetooth reset during discovery can happen before a native session exists. JOAT must clean up provisional state without relying on a later disconnect callback.
* Build 202612181652 scheduled a page shutdown after an unresolved foregroundExit. Build 202612191740 removed that timer to avoid interrupting the microphone during normal foreground changes. JOAT no longer restarts a page after a foreground exit at all: “Only exact widget/session-scoped terminal exits retire a page” ([iOS guide](https://github.com/even-realities/enterprise_sdk/blob/0.1.0-beta.17/docs/enterprise/enterprise-ios-sdk.md?plain=1#L399-L400)). See GLASSES_GESTURE_MAP.md and testR1PageRecoveryAndGestureRouting. Test 33 covers ordinary round trips, audio continuity, menu, sleep and unpaged recovery. Physical R1 control and display ownership remain unverified.
* Pair readiness previously appeared as a general READY badge. Pair, display and acknowledged glasses mic now have distinct labels. Text fallback and SDK errors remain visible. A page marked active can still be hidden by the system.
* A failed phone engine could notify Brain that capture was already running. Phone mode now waits for a successful engine install with the current generation. KeepAlive’s pre-start handoff remains separate. Test 25h covers failure and retry.
* A stale list index selected the last visible row by clamping. Test 16 uses an out-of-range row and UInt64.max before valid QuickNotes selection. The scheduler test in 10 holds a previous connection’s create completion across a new create.
* Home clock and activity changes no longer require fresh image data on the hybrid path. Scheduler tests exercise competing live values, pending versus acknowledged images and native failure attribution. See [measurements](GLASSES_PERFORMANCE.md).

No trace here establishes why a physical temple dropped, which command received a particular reported rejection, or how long firmware needed to present pixels. Compare session, attempt, operation, page, sequence, heartbeat, queue and completion records during a device run. Keep logs free of audio, content, identifiers and credentials.

## Regression evidence

The first Xcode simulator pass reported 14 failures across six cases. The second reported one. The final run of JOATBrainTests executed all 14 cases with zero failures. Changes in EnterpriseG2HMITests.swift cover the following differences.

- The old Home test expected a home-top bitmap and a weather image resend. The current page has firmware info, clock and activity fields. Tests require these fields, ordered artwork, no image dispatch on swipe after mounting and no page replacement.
- A timeout event is distinct from terminal exit in the native session. Tests exercise both the scoped timeout and terminal exit followed by unpaged menu startup. They count creations across recovery.
- Navigation, fleet and note drawing are asynchronous. Bounded waits check the resulting content and geometry. QuickNotes takes its item ID from the emitted menu.
- The old OTA inspector fixture did not contain a valid component. The test now checks a valid synthetic component and rejects a modified byte. No device OTA was attempted.
- Brain allows wake before the first recognized wearer sample. The bystander test establishes recognition, drains the asynchronous audio queue via dominantSpeakerRole, lets the sample window expire and verifies rejection of other-speaker audio. Voice identity and false wake before first recognition remain open hardware risks.

Log.swift formerly forwarded free-form messages to public system logging, stderr, memory and disk. Mail and Messages supplied previews and names. A synthetic privacy probe reproduced leakage before the change and passed afterward. New structured Enterprise metrics use recordMetric, while legacy free-form calls record source location only. See GLASSES_REMAINING_GAPS.md for the tradeoff.
