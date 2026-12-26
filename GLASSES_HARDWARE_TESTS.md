# Device verification

On 19 December 2026 Xcode 27.2 devicectl listed a connected simulated iPhone 18 Pro. No physical iPhone was listed. JOAT runs the Enterprise client on the phone. A Mac BLE scan cannot validate this path. No on-device installation, live G2 trace, firmware change or real outbound action was performed.

## Reproduction protocol

### Upgrade and recover Mac features

1. Keep the existing JOAT installation and G2/R1 pairing. Update in place. Confirm Tailscale is connected on both devices and JOAT is running on the Mac.
2. In JOAT on the Mac, open **Glasses → Show Pairing Code**. In JOAT Brain choose **Agents → Pair Mac**. Check the hostname against the Mac before accepting. Never record, photograph or share the code.
3. Check the Messages connection and Terminal agent list, and that Home shows the Gemini key as Saved. Reopen the app to verify persistence. Leave real conversations and agent commands untouched.
4. In a controlled session with no active work, interrupt the phone's network and request a refresh. Expect a failure or standby status. Restore the network and confirm a fresh read succeeds without changing Bluetooth pairing.
5. While artwork is arriving, swipe on the current Home tab and open a different list. Confirm the cursor catches up, the first row does not open by itself and one deliberate tap after the list appears selects once. Use a harmless list and avoid live confirmations.

### R1 negative tests after pairing

Keep the current pairing intact. Run these on a device with no pending real approvals. Use only a local test action with a completion that records a result and has no external effect. Skip approval tests if such a fixture is unavailable.

| Situation | Expected result | Record |
|---|---|---|
| Swipe on Home with the R1, then in reverse on the right and left temples | Each swipe moves once. A working swipe can be unlabelled. | Tab changes and Last input in Enterprise G2 |
| Double tap the ring to cancel a harmless confirmation. The log shows whether `click` comes before `doubleClick` | No acceptance. A retryable request may return to editing. | Order, source and elapsed time between click and doubleClick |
| Single tap a harmless confirmation and put the display to sleep immediately | No delayed acceptance after wake if sleep arrived during the 450 ms window | Confirmation outcome, page and timestamps |
| Open a list. Swipe with the ring, then tap the ring, then repeat on a temple | The highlighted row opens | The `kind`, `container`, `row` and `source` fields of each `g2 display` log line |
| Lose the G2 link with a pending test confirmation and reconnect | The old request is declined. The next Home tap acts on Home. | Prior action outcome and new connection generation |
| Interrupt an on-demand hold with the system menu, sleep or a link loss. Release after returning. | The interrupted hold is cancelled once. The late release sends no command. | Mic enable and disable acknowledgements, cancellation and next successful hold |

Run each with the display idle and again during a picture update. A simulator can inject these callbacks but cannot measure radio latency, firmware gesture order or which page was visible to the wearer.

### General checks

Use a licensed pair and the same build recorded in GLASSES_REMAINING_GAPS.md. Verify the license in Glasses before starting. Export Diagnostics after each run. New file logs use Documents/brain-g2.log. Review exports before sharing. Never attach a license, audio recording or message text.

| Run | Wearer checks | Evidence to compare |
|---|---|---|
| Cold and warm launch, ten cycles | Wear G2, launch JOAT, wait for usable Home, scroll before icons settle | Mark launch, power, dispatch, left and right, pair ready, page active, first visible text, accepted scroll, last visible art and first usable dictation separately |
| Link interruptions | Lose one side, lose both, toggle Bluetooth during discovery and connection, then deliberately disconnect | Compare SDK attempt, owner and pair generation. Require bounded retry and no automatic revival after manual stop |
| Display interruptions | Remove, wear, sleep, wake, visit Even OS and return. Lock and unlock phone | Distinguish timeout events, actual close, heartbeat loss and recovery. Check for duplicate pages or a blank surface with a healthy pair |
| Mixed load | Rapidly change tabs during art, start and stop Focus, open and dismiss a card, read News, scroll messages and dictate a draft then cancel | Compare sequence, operation, queue delay, transfer duration, text delay, ack and visible response. Check the selected row after every overlay |
| Voice and services | Start a note, ask a harmless question and follow-up, interrupt capture, repeat without the Mac | Check enable ACK, actual transcript, cancellation, local fallback and explicit service failure. Do not send or call |
| Navigation and endurance | Use a safe walking route, observe position and turn changes, return Home, repeat after long idle and locked use | Count map bytes independently of value changes. Watch stale images, battery, audio gaps and eventual heartbeat recovery |

A firmware acknowledgement and the time a wearer actually sees a change are separate observations. Record misses as well as medians and tail latencies. The current logs do not supply optical timestamps or establish physical button ownership.

## Automated evidence

These results use the Mac, Xcode's simulated iPhone 18 Pro, synthetic inputs and mocked services. The layout replay uses a separate reference renderer. The signed device archive links the native SDK. The hostile transport suites inject fakes.

| Check | Result |
|---|---|
| Xcode JOATBrainTests, final app source | 14 passed, 0 failures |
| Enterprise failure modes | 528 passed, 0 failures, including 12 seeded reconnect sequences |
| G2 HMI | 129 assertions passed, 1,620 property and state checks exercised |
| Layout and optical replay | 8,351 layout and text checks and 545 optical checks passed |
| Assistant and connectors | 1,191 and 156 assertions passed |
| Foundation and Notes | 97 and 172 passed |
| Navigation share and navigation tiles | 91 and 282 passed |
| Phone surfaces and prompts | 385 passed |
| Speech and wake | 70 and 137 passed. Conditional real-recording check skipped because JOAT_G2_WAV_DIR was unset |
| Gmail | 64 passed |
| Uploader | Synthetic key exclusion and failed archive behavior passed |

The standalone iOS suites reused compiled app objects with DEBUG and JOAT_COMPILED_WITH_SOURCES. The runner and font atlas were staged in a temporary directory. Notes needs its plist for PencilKit. Assistant tests need independent defaults because earlier tests can persist read watermarks and recent messages. The assistant test now selects the rendered Alex Rivera row instead of assuming it is always first. Mail, phone surfaces and assistant tests were repeated after the follow-up edits. Earlier passes, including the long failure and layout runs, preceded those edits.

The final XCTest run required a second synchronization fix. During parallel compilation the first swipe measurement started with two of three startup images. The test now asserts the exact three initial image names before requiring zero additional swipe uploads. The separate deferred upload cases still exercise interaction under load.
