#!/bin/bash
# Run the generated scheme against the same simulator as the paired journey.
# Stage sources only. Never load a user's generated credentials into the tests.
set -euo pipefail
: "${JOAT_SIMULATOR_UDID:?select a booted iPhone simulator}"
work="$(mktemp -d "${TMPDIR:-/tmp}/joat-native.XXXXXX")"
trap 'rm -rf "$work"' EXIT
src=apps/ios-companion
app="$work/$src"
mkdir -p "$app/Generated" "$work/apps/mac/joat/services"
cp -R "$src"/{Sources,Fonts,ShareExtension,Tests,project.yml} "$app/"
for part in NotificationProvider NotificationExtension; do
    if [ -d "$src/$part" ]; then cp -R "$src/$part" "$app/"; fi
done
cp apps/mac/joat/services/news_sources.json "$work/apps/mac/joat/services/"
(cd "$app" && xcodegen generate)
xcodebuild -project "$app/JOATBrain.xcodeproj" -scheme JOATBrain \
  -destination "platform=iOS Simulator,id=$JOAT_SIMULATOR_UDID" \
  -derivedDataPath "$work/build" -jobs 4 -parallel-testing-enabled NO test
