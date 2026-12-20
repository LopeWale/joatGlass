# Release evidence and remaining work

## Paired controls audit, build 202612201709

JOAT 1.0 internal TestFlight build 202612201709 contains commit 6448002. App Store Connect reported VALID, unexpired and IN_BETA_TESTING internally. External state was READY_FOR_BETA_SUBMISSION. The archive passed signing, resource and entitlement checks. Xcode reported the missing EvenDevicesSDK.framework dSYM. The app and extension symbol files are present.

See [negative test results](GLASSES_AUDIT.md) and [physical checks](GLASSES_HARDWARE_TESTS.md). The R1 pairing was already working according to the wearer. The audit changed input handling and left device pairing alone. No physical phone was available for this run.

Local artifacts are `dist/ios-archive/JOATBrain-202612201709.xcarchive` and `dist/ios-export/202612201709/export.log`.

## Wearer impact

1. Confirm real license, pair startup, lock, temple loss, display ownership and audio delivery on the iPhone. No physical trace was available to explain the original intermittent disconnect or identify the exact rejected operation. Automated tests only reproduce specific state transitions.
2. Measure the live header on the lenses, including long titles, activity combinations and text-only fallback. Verify artwork completion during navigation and voice capture. See GLASSES_CONTAINER_INVENTORY.md and GLASSES_PERFORMANCE.md. Actual packet duration, fragmentation overhead, visible latency and battery cost remain unknown.
3. Verify configuration on the upgraded phone. This worktree did not have an Enterprise license file. EnterpriseLicenseStore reads Documents/enterprise-licenses.json first, and Glasses supports import. The release intentionally excludes personal news choices, AI keys and Mac credentials. Previously bundle-only configuration will need provisioning on the phone. MacLink, MacMessages and MacTerminal check Documents for mac-link.json, mac-messages.json and mac-terminal.json respectively. Never put bearer tokens into a distributed app. Review and rotate any credentials distributed through older builds separately.
4. Exercise actual providers, permission denial and the full voice workflow. Phone calls, system notification mirroring and music controls lack verified routes. The feature matrix records source-level wiring. It does not certify every action, background state, external account or iOS capability.
5. Free-form Log.add entries retain source locations only. This reduces troubleshooting detail for non-G2 services. Add typed counters as needed. Earlier brain.log files remain outside the new export path. Do not share them without review.

## Release record

The isolated local branch joat/g2-reliability is based on c154bae. Original main and the two uncommitted Mac agent edits in the Developer checkout were left in place. Xcode 27.2 used the existing account and team, automatic signing, JOATBrain and com.joat.brain. XcodeGen resolved EvenDevicesSDK 0.1.0-beta.17 at bda880daaff0297fb340735598f877127b04cd5f.

Xcode archived and uploaded version 1.0 builds 202612191722 and 202612191740. Prefer 202612191740 for Mail filter refresh and contact disambiguation. Both exports succeeded. Apple returned VALID for the first build. See dist/ios-archive/JOATBrain-202612191740.xcarchive, dist/ios-export/202612191740/export.log and dist/g2-evidence/ in this worktree. These artifacts are intentionally outside Git.

Local checks verified strict code signing, shared app group, matching extension version, permission keys, Bluetooth background mode, native dynamic framework linkage, App Intents metadata, assets and font atlas. The scan for known local service credentials, private key signatures and sensitive configuration resources found no matches. This is a targeted check. Xcode emitted warnings including Swift concurrency diagnostics in Swift 5 mode. Both exports warned about the missing EvenDevicesSDK.framework dSYM. The app and extension dSYMs are present. A matching binary symbol file from the SDK publisher would improve crash symbolication.

No public submission, tester changes or firmware operations were made.

App Store Connect subsequently confirmed build 202612191740 as VALID, unexpired and IN_BETA_TESTING internally. External state was READY_FOR_BETA_SUBMISSION. No external review was submitted.

## R1 control follow-up

JOAT 1.0 build 202612200828 includes local commit a408487. App Store Connect confirmed VALID, unexpired and IN_BETA_TESTING internally. External state was READY_FOR_BETA_SUBMISSION. Xcode reported a missing EvenDevicesSDK.framework dSYM. See dist/ios-archive/JOATBrain-202612200828.xcarchive and dist/ios-export/202612200828/export.log.

The initial simulated R1 regression failed against the December 19 implementation. After the changes all 15 Xcode tests passed. Two standalone timing failures cleared on repeat runs. The audio retry fixture now selects the glasses mic and restores the prior setting. The final standalone run passed 129 assertions and 1,620 property checks. Evidence is in dist/check/r1-before.log, dist/check/r1-final.log and dist/check/shared/enterprise_g2_hmi.log.

No physical phone was connected for this verification. Test the native G2 dashboard and wake independently of JOAT, then compare R1 and temple swipes as described in GLASSES_GESTURE_MAP.md. The cause of lost control outside JOAT remains unknown. This update does not create or remove a ring pairing.
