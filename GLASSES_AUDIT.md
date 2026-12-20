# JOAT glasses audit

Scope is the native iPhone route from c154bae plus the working changes. Paths below are under apps/ios-companion/Sources. See [contract evidence](GLASSES_ENTERPRISE_SDK_COMPLIANCE.md), [feature matrix](GLASSES_FEATURE_MATRIX.md), [gesture map](GLASSES_GESTURE_MAP.md) and [hardware checks](GLASSES_HARDWARE_TESTS.md).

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
* Build 202612181652 scheduled a page shutdown after an unresolved foregroundExit. Build 202612191740 removed that timer to avoid interrupting the microphone during normal foreground changes. This also removed the fallback for persistent exits. JOAT now waits for a same-page heartbeat after a ring-labelled exit before attempting recovery. See GLASSES_GESTURE_MAP.md and testR1PageRecoveryAndGestureRouting. Test 33 covers ordinary round trips, audio continuity, menu, sleep and unpaged recovery. Explicit timeout wake still refreshes the surface separately. Physical R1 control and display ownership remain unverified.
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
