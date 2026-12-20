# JOAT glasses audit

Scope is the native iPhone route from c154bae plus the working changes. Paths below are under apps/ios-companion/Sources. See [contract evidence](GLASSES_ENTERPRISE_SDK_COMPLIANCE.md), [feature matrix](GLASSES_FEATURE_MATRIX.md), [gesture map](GLASSES_GESTURE_MAP.md) and [hardware checks](GLASSES_HARDWARE_TESTS.md).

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
