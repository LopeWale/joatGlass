# G2 rendering performance

## What changed

| Operation | c154bae | Updated path |
| --- | --- | --- |
| Eligible clock tick | Clock in left bitmap | 91 hdr-clock updateText |
| Home Focus start | Right artwork can grow and rebuild Home | 92 hdr-activity always reserved, including idle |
| Mic change with activity | Shared right bitmap | 24×24 glyph |
| A acknowledged, B transmitting, A desired | Deduplication against old A can leave B visible | Compare exact bytes against B first and queue A |
| A acknowledged, B waiting, A desired | Redundant A upload possible | Remove obsolete B |
| Busy text stream | Smallest dirty ID always first | Rotate dirty IDs. Eligible artwork receives a turn after two texts for initial mounting or four for refresh |
| Disconnect with delayed completion | Previous callback can release next command | Guard sequence and occupied command before touching state |

The header changes apply to eligible base screens. The initial text and controls travel with the page definition, followed by artwork. A text change cannot interrupt an already submitted image. The existing 110 ms spacing is a JOAT policy. The consumer SDK timing quotation formerly in EnterpriseG2Hardware.swift does not establish an Enterprise limit. Text can use this gap. The scheduler uses system uptime so a wall-clock adjustment cannot extend the gap.

## Evidence and limits

A local Swift execution of G2BMP4Encoder.encode4BitLevels on synthetic constant pixels returned 406 bytes for 24×24, 3,574 for 288×24, 8,158 for 120×134, 1,686 for 56×56, 19,126 for 264×144 and 20,854 for 288×144. Raw length is 118 plus height times the 4-byte aligned packed row stride. These are payload sizes before optional compression and transport overhead. Actual crops vary. A mic-only change could already be 406 bytes when the original right tile was tightly cropped.

The mocked transport checks in tests/ios/test_enterprise_failure_modes.swift case 29e exercise header changes, including a 406-byte mic upload and text-only Focus updates. A passing command trace establishes neither lens visibility nor time to first usable screen. Navigation can change nav-val independently of I20. Actual GPS changes may also invalidate map artwork.

G2CommandScheduler.sendCommand logs sequence, page epoch, container ID, BMP dimensions, compression mode, payload bytes, estimated 4096-byte SDK chunks, queue wait and audio state. Match the sequence to the image metric for command duration, and to image end for oldest pending text age when present. Queue age starts at the last coalesced submission and includes encoding before dispatch. SDK retry counts come from successful results. See beta.17 G2EvenHubCommands.swift image slicing and G2EvenHubSession.swift lines 263–289 and 389–397. Chunk count excludes retries and lower-level Bluetooth framing. A failure during upload does not establish why the link or page failed.

No physical latency, frame rate, CPU cost, speech contention or battery improvement is claimed. Remaining work includes measuring main-actor crop and encoding cost, observing continuous map traffic against lower-priority tiles, and comparing paired cold-start and wake traces on hardware with identical artwork and microphone state.

## Layout run

The Xcode simulator journey with a mock SDK produced 62 checkpoints. Four consecutive Home swipes each issued three text changes, zero image commands and zero page replacements. Reapplying identical Home data issued none of those commands. The test runner stalled on an atlas read under Documents. Copying the same font files into the test binary directory let the run finish, and run_enterprise_live_seam.swift now stages them there.

The first reference comparison failed on 14 screens. The old fixture copied the cropped bitmap tiles without adding the new time and activity fields. The updated fixture independently specifies the native fields' geometry, uses the traced strings and retains the full pixel comparison threshold. Additional checks inspect clock, title, activity when populated, and mic regions separately. The rerun passed 8,351 layout and text checks plus 545 simulator checks across 61 rendered screens and 20 reference views, with 36 live headers. This is a layout proxy only. The reference renderer supplies no evidence of native transport or firmware behavior.
