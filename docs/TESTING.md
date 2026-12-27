# Testing

Run everything from the repository root on the Mac. None of these needs the glasses.

## iPhone app

```bash
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
(cd apps/ios-companion && xcodegen generate)
xcodebuild test -project apps/ios-companion/JOATBrain.xcodeproj -scheme JOATBrain \
  -destination 'platform=iOS Simulator,name=iPhone Duo'
```

The Swift files in `tests/ios/` run on their own, for example:

```bash
xcrun swift tests/ios/test_wake_discipline.swift
```

## Glasses connection and pages

```bash
./scripts/verify_ios_fast.sh
```

It runs two checks against a simulated Enterprise SDK:

1. `tests/ios/test_enterprise_failure_modes.swift`: lost connections, refused pages, late answers
   and other failures.
2. `tests/ios/verify_enterprise_page_traffic.py`: draws JOAT's real pages one after another, and
   fails when one change replaces the page more than once or would take too long over Bluetooth.
   The times are calculated from the SDK's packet sizes, not measured.

Not checked automatically: whether a text is too long for its box on the glasses, and how a page
looks. Those two checks compared against the older Even Hub plugin and its simulator, which were
removed on 2026-12-27.

## Mac app and engine

```bash
swift test --package-path apps/mac/JOATShell
.venv/bin/python -m pytest -q tests/unit
```

## Real glasses

[GLASSES_HARDWARE_TESTS.md](../GLASSES_HARDWARE_TESTS.md) lists what only the real glasses can
show, and which record each test needs.
