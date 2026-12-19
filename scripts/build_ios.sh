#!/usr/bin/env bash
# build_ios.sh — build JOAT Brain and install it on the lab iPhone.
#
#   ./scripts/build_ios.sh [--install] [--launch] [--device <udid-or-name>]
#   ./scripts/build_ios.sh --testflight
#
# --testflight archives a Release build and uploads it to App Store Connect
# (app "JOAT Brain Lab", com.joat.brain) for TestFlight, so the phone can
# update away from this Mac. By default xcodebuild uses the account signed
# in to Xcode. For a team API key, set JOAT_ASC_KEY_ID and JOAT_ASC_ISSUER_ID
# in the environment or .env and keep the key in ~/.appstoreconnect/private_keys.
# The build number is the upload time.
#
# Same shape as build_app.sh: xcodegen regenerates the project from the
# committed spec, xcodebuild builds a Debug app signed with the builder's
# own team (JOAT_TEAM_ID, environment or the repo's ignored .env), and
# `xcrun devicectl` installs it over the cable or Wi-Fi pairing. A Debug
# development build is what a lab device needs: it carries get-task-allow
# so Console.app / `log stream --device` can follow it.
#
# The phone must have Developer Mode on (Settings > Privacy & Security >
# Developer Mode) and be paired with this Mac (Xcode > Window > Devices).

set -euo pipefail

REPO_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP_DIR="$REPO_DIR/apps/ios-companion"
DERIVED="$REPO_DIR/dist/ios-derived"
APP="$DERIVED/Build/Products/Debug-iphoneos/JOATBrain.app"
BUNDLE_ID="com.joat.brain"
# Read only named keys from .env when present; never source it (it also holds API keys).
read_env_key() {
  local key="$1"
  local env_file="$REPO_DIR/.env"
  [ -f "$env_file" ] || env_file="$REPO_DIR/../.env"
  [ -f "$env_file" ] || return 0
  sed -n "s/^${key}=//p" "$env_file" 2>/dev/null | tail -n 1 || true
}
TEAM_ID="${JOAT_TEAM_ID:-$(read_env_key JOAT_TEAM_ID)}"

say() { printf '\033[1;32m[ios]\033[0m %s\n' "$*"; }
die() { printf '\033[1;31m[ios]\033[0m %s\n' "$*" >&2; exit 1; }

WANT_INSTALL=0; WANT_LAUNCH=0; WANT_TESTFLIGHT=0; DEVICE=""
while [ $# -gt 0 ]; do
  case "$1" in
    --install) WANT_INSTALL=1 ;;
    --launch) WANT_INSTALL=1; WANT_LAUNCH=1 ;;
    --device) shift; DEVICE="${1:-}" ;;
    --testflight) WANT_TESTFLIGHT=1 ;;
    *) die "unknown flag: $1 (known: --install --launch --device <udid-or-name> --testflight)" ;;
  esac
  shift
done

command -v xcodegen >/dev/null || die "xcodegen missing: brew install xcodegen"
if ! xcodebuild -version >/dev/null 2>&1 && [ -d /Applications/Xcode.app/Contents/Developer ]; then
  export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi
[ -n "$TEAM_ID" ] || die "set JOAT_TEAM_ID (your Apple Developer team ID) in the environment or the repo's .env"
export JOAT_TEAM_ID="$TEAM_ID"   # project.yml reads it as \${JOAT_TEAM_ID}

# The wearer's News choice from the Mac app, as the phone's starting point
# (the phone keeps its own copy once it has one: Documents/news.json).
mkdir -p "$APP_DIR/Generated"
NEWS_CONFIG="$HOME/Library/Application Support/JOAT/news.json"
if [ "$WANT_TESTFLIGHT" = 0 ] && [ -f "$NEWS_CONFIG" ]; then cp "$NEWS_CONFIG" "$APP_DIR/Generated/news-config.json"; fi

# Even Realities Enterprise SDK license bundle (com.joat.brain), copied into
# Generated/enterprise-licenses.json when present; never prints signatures.
ENTERPRISE_LICENSE_CANDIDATES=()
[ -n "${JOAT_ENTERPRISE_LICENSE_FILE:-}" ] && ENTERPRISE_LICENSE_CANDIDATES+=("$JOAT_ENTERPRISE_LICENSE_FILE")
ENTERPRISE_LICENSE_CANDIDATES+=(
  "$REPO_DIR/com.joat.brain.licenses.json"
  "$APP_DIR/com.joat.brain.licenses.json"
)
shopt -s nullglob
for f in "$REPO_DIR"/*.licenses.json "$APP_DIR"/*.licenses.json; do
  ENTERPRISE_LICENSE_CANDIDATES+=("$f")
done
shopt -u nullglob
ENTERPRISE_LICENSE_CANDIDATES+=(
  "$REPO_DIR/enterprise-licenses.json"
  "$HOME/Library/Application Support/JOAT/com.joat.brain.licenses.json"
  "$HOME/Library/Application Support/JOAT/enterprise-licenses.json"
)
BUNDLED_ENTERPRISE_LICENSE=""
for cand in "${ENTERPRISE_LICENSE_CANDIDATES[@]}"; do
  if [ -n "$cand" ] && [ -s "$cand" ]; then
    BUNDLED_ENTERPRISE_LICENSE="$cand"
    break
  fi
done
if [ -n "$BUNDLED_ENTERPRISE_LICENSE" ]; then
  if LIC_META="$(LIC_IN="$BUNDLED_ENTERPRISE_LICENSE" LIC_OUT="$APP_DIR/Generated/enterprise-licenses.json" python3 - <<'PY_LIC'
import json, os, sys
src = os.environ["LIC_IN"]
dst = os.environ["LIC_OUT"]
with open(src, "rb") as f:
    raw = f.read()
doc = json.loads(raw.decode("utf-8"))
if not isinstance(doc, dict) or "app_id" not in doc or ("licenses" not in doc and "proofs" not in doc):
    sys.exit(1)
count = len(doc.get("licenses", doc.get("proofs", [])))
fd = os.open(dst, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
with os.fdopen(fd, "wb") as out:
    out.write(raw)
print(f"{count} licensed device(s) for app_id={doc['app_id']}")
PY_LIC
  )"; then
    say "enterprise license: bundled ($LIC_META)"
  else
    rm -f "$APP_DIR/Generated/enterprise-licenses.json"
    say "enterprise license file invalid JSON or missing app_id/licenses; skipped"
  fi
else
  rm -f "$APP_DIR/Generated/enterprise-licenses.json"
  say "no enterprise license file in repo (can be imported in JOAT Brain > Glasses)"
fi
if [ "$WANT_TESTFLIGHT" = 0 ]; then
# The link to this Mac's assistant: its tailnet address (Tailscale Serve
# carries /agent to the agent endpoint) and the endpoint's bearer token.
AGENT_TOKEN_FILE="$HOME/Library/Application Support/JOAT/agent-token"
# The App Store Tailscale app does not put `tailscale` on PATH; its CLI lives
# inside the app bundle.
TAILSCALE_CLI="$(command -v tailscale || true)"
if [ -z "$TAILSCALE_CLI" ] && [ -x /Applications/Tailscale.app/Contents/MacOS/Tailscale ]; then
  TAILSCALE_CLI=/Applications/Tailscale.app/Contents/MacOS/Tailscale
fi
TS_HOST="$("${TAILSCALE_CLI:-tailscale}" status --json 2>/dev/null | python3 -c 'import json,sys; print(json.load(sys.stdin)["Self"]["DNSName"].rstrip("."))' 2>/dev/null || true)"
if [ -n "$TS_HOST" ] && [ -f "$AGENT_TOKEN_FILE" ]; then
  TS_HOST="$TS_HOST" TOKEN_FILE="$AGENT_TOKEN_FILE" OUT="$APP_DIR/Generated/mac-link.json" python3 - <<'PY_LINK'
import json, os
token = open(os.environ["TOKEN_FILE"]).read().strip()
url = f"https://{os.environ['TS_HOST']}/agent/v1/chat/completions"
with open(os.environ["OUT"], "w") as f:
    json.dump({"url": url, "token": token}, f)
PY_LINK
  say "mac link: https://$TS_HOST/agent"
else
  say "no mac link (tailscale or the agent token missing): answers will say the Mac is unreachable"
fi

# Texts through this Mac (services/messages_endpoint.py), served by Tailscale
# Serve at /messages and guarded by its own bearer token.
MESSAGES_TOKEN_FILE="$HOME/Library/Application Support/JOAT/messages-token"
if [ -n "$TS_HOST" ] && [ -f "$MESSAGES_TOKEN_FILE" ]; then
  TS_HOST="$TS_HOST" TOKEN_FILE="$MESSAGES_TOKEN_FILE" OUT="$APP_DIR/Generated/mac-messages.json" python3 - <<'PY_MESSAGES'
import json, os
token = open(os.environ["TOKEN_FILE"]).read().strip()
url = f"https://{os.environ['TS_HOST']}/messages"
with open(os.environ["OUT"], "w") as f:
    json.dump({"url": url, "token": token}, f)
PY_MESSAGES
  say "messages: through https://$TS_HOST/messages"
else
  rm -f "$APP_DIR/Generated/mac-messages.json"
  say "no messages link (tailscale or the messages token missing): connect Mac over Tailscale for texts"
fi

# Agent Terminal controls on this Mac (services/terminal_endpoint.py), served
# by Tailscale Serve at /terminal and guarded by its own bearer token.
TERMINAL_TOKEN_FILE="$HOME/Library/Application Support/JOAT/terminal-token"
if [ -n "$TS_HOST" ] && [ -s "$TERMINAL_TOKEN_FILE" ]; then
  TS_HOST="$TS_HOST" TOKEN_FILE="$TERMINAL_TOKEN_FILE" OUT="$APP_DIR/Generated/mac-terminal.json" python3 - <<'PY_TERMINAL'
import json, os
token = open(os.environ["TOKEN_FILE"]).read().strip()
url = f"https://{os.environ['TS_HOST']}/terminal"
with open(os.environ["OUT"], "w") as f:
    json.dump({"url": url, "token": token}, f)
PY_TERMINAL
  say "terminal: through https://$TS_HOST/terminal"
else
  rm -f "$APP_DIR/Generated/mac-terminal.json"
  say "no terminal link (tailscale or the terminal token missing): Agents tab will wait for Mac setup"
fi

# Claude, asked directly by the phone (the wearer's choice, 2026-10-23):
# only ANTHROPIC_API_KEY is read from .env, never the whole file.
CLAUDE_KEY="${ANTHROPIC_API_KEY:-$(read_env_key ANTHROPIC_API_KEY)}"
if [ -n "$CLAUDE_KEY" ]; then
  CLAUDE_KEY="$CLAUDE_KEY" OUT="$APP_DIR/Generated/claude.json" python3 -c 'import json, os; json.dump({"key": os.environ["CLAUDE_KEY"].strip().strip(chr(34) + chr(39))}, open(os.environ["OUT"], "w"))'
  say "claude: answers and note summaries go straight to Claude"
else
  rm -f "$APP_DIR/Generated/claude.json"
  say "no ANTHROPIC_API_KEY: Claude not bundled"
fi

# Gemini, asked directly by the phone (gemini-3.5-flash-lite):
# seeded from GEMINI_API_KEY, ~/Library/Application Support/JOAT/gemini-api-key,
# or GEMINI_API_KEY in .env when non-empty and mode-safe; never echoed.
GEMINI_KEY_FILE="$HOME/Library/Application Support/JOAT/gemini-api-key"
GEMINI_RAW_KEY="${GEMINI_API_KEY:-$(read_env_key GEMINI_API_KEY)}"
if [ -n "$GEMINI_RAW_KEY" ] || [ -s "$GEMINI_KEY_FILE" ]; then
  if GEMINI_RAW_KEY="$GEMINI_RAW_KEY" GEMINI_KEY_FILE="$GEMINI_KEY_FILE" OUT="$APP_DIR/Generated/gemini.json" python3 - <<'PY_GEMINI'
import json, os, stat, sys
raw = os.environ.get("GEMINI_RAW_KEY", "").strip().strip("\"'").strip()
if not raw:
    key_file = os.environ["GEMINI_KEY_FILE"]
    try:
        st = os.lstat(key_file)
        if stat.S_ISLNK(st.st_mode) or (st.st_mode & 0o077) != 0:
            sys.exit(2)
        raw = open(key_file, "r", encoding="utf-8").read().strip().strip("\"'").strip()
    except OSError:
        raw = ""
if not raw:
    sys.exit(1)
out = os.environ["OUT"]
fd = os.open(out, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
with os.fdopen(fd, "w", encoding="utf-8") as f:
    json.dump({"key": raw}, f)
PY_GEMINI
  then
    say "gemini: on-phone Gemini 3.5 Flash Lite seeded"
  else
    rm -f "$APP_DIR/Generated/gemini.json"
    say "no usable GEMINI_API_KEY (missing, empty, or unsafe permissions on gemini-api-key)"
  fi
else
  rm -f "$APP_DIR/Generated/gemini.json"
  say "no GEMINI_API_KEY: on-phone Gemini not bundled (can be added in JOAT Brain › Home)"
fi

fi

say "regenerating the project from project.yml"
(cd "$APP_DIR" && xcodegen generate >/dev/null)

if [ "$WANT_TESTFLIGHT" = 1 ]; then
  AUTH=()
  ASC_ISSUER="${JOAT_ASC_ISSUER_ID:-$(read_env_key JOAT_ASC_ISSUER_ID)}"
  if [ -n "$ASC_ISSUER" ]; then
    ASC_KEY_ID="${JOAT_ASC_KEY_ID:-$(read_env_key JOAT_ASC_KEY_ID)}"
    [ -n "$ASC_KEY_ID" ] || die "set JOAT_ASC_KEY_ID for the configured team issuer"
    ASC_KEY="$HOME/.appstoreconnect/private_keys/AuthKey_${ASC_KEY_ID}.p8"
    [ -f "$ASC_KEY" ] || die "missing App Store Connect team key in ~/.appstoreconnect/private_keys"
    AUTH=(-authenticationKeyPath "$ASC_KEY" -authenticationKeyID "$ASC_KEY_ID" -authenticationKeyIssuerID "$ASC_ISSUER")
  else
    say "using the Apple account signed in to Xcode"
  fi
  BUILD_NUMBER="$(date +%Y%m%d%H%M)"
  ARCHIVE="$REPO_DIR/dist/ios-archive/JOATBrain-$BUILD_NUMBER.xcarchive"
  EXPORT="$REPO_DIR/dist/ios-export/$BUILD_NUMBER"
  mkdir -p "$EXPORT"
  [ ! -e "$ARCHIVE" ] || die "archive already exists for this minute"
  say "archiving Release build $BUILD_NUMBER"
  xcodebuild -project "$APP_DIR/JOATBrain.xcodeproj" -scheme JOATBrain \
    -configuration Release -destination "generic/platform=iOS" \
    -archivePath "$ARCHIVE" -allowProvisioningUpdates ${AUTH[@]+"${AUTH[@]}"} \
    CURRENT_PROJECT_VERSION="$BUILD_NUMBER" archive \
     > "$EXPORT/archive.log" 2>&1 || {
      grep 'error:' "$EXPORT/archive.log" || true
      die "archive failed (see $EXPORT/archive.log)"
    }
  [ -d "$ARCHIVE" ] || die "archive failed — run the xcodebuild line without the grep to see why"
  RELEASE_APP="$ARCHIVE/Products/Applications/JOATBrain.app"
  codesign --verify --deep --strict "$RELEASE_APP" || die "archive signature failed"
  if find "$RELEASE_APP" \( -name 'mac-*.json' -o -name gemini.json -o -name claude.json -o -name news-config.json -o -name '*.p8' -o -name '.env*' \) -print | grep .; then
    die "private resource in release"
  fi
  say "verifying AppIntents metadata against ITMS-90626"
  python3 "$REPO_DIR/scripts/check_appintents_itms.py" \
    "$APP_DIR/Sources/Intents.swift" \
    "$ARCHIVE" || die "ITMS-90626 AppIntents metadata check failed; aborting upload"
  cat > "$EXPORT/ExportOptions.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>method</key><string>app-store-connect</string>
  <key>destination</key><string>upload</string>
  <key>teamID</key><string>$TEAM_ID</string>
  <key>signingStyle</key><string>automatic</string>
  <key>uploadSymbols</key><true/>
  <key>manageAppVersionAndBuildNumber</key><false/>
</dict></plist>
PLIST
  say "uploading to App Store Connect"
  xcodebuild -exportArchive -archivePath "$ARCHIVE" -exportPath "$EXPORT" \
    -exportOptionsPlist "$EXPORT/ExportOptions.plist" -allowProvisioningUpdates ${AUTH[@]+"${AUTH[@]}"} \
    > "$EXPORT/export.log" 2>&1 || die "upload failed (see $EXPORT/export.log)"
  grep -E '^error|Uploaded|EXPORT (SUCCEEDED|FAILED)' "$EXPORT/export.log" || true
  grep -q 'EXPORT SUCCEEDED' "$EXPORT/export.log" || die "upload failed (see $EXPORT/export.log)"
  say "uploaded build $BUILD_NUMBER; TestFlight lists it once Apple finishes processing (usually 5-15 minutes)"
  exit 0
fi

# Pick the phone: the only connected iPhone, or the one named with --device.
pick_device() {
  local json
  json="$(xcrun devicectl list devices --json-output /dev/stdout 2>/dev/null || true)"
  [ -n "$json" ] || return 1
  JSON="$json" DEVICE="$DEVICE" python3 - <<'PY'
import json, os, sys
doc = json.loads(os.environ["JSON"])
want = os.environ["DEVICE"]
rows = []
for d in doc.get("result", {}).get("devices", []):
    props = d.get("deviceProperties", {})
    hw = d.get("hardwareProperties", {})
    conn = d.get("connectionProperties", {})
    name = props.get("name", "")
    udid = hw.get("udid", "")
    plat = hw.get("platform", "")
    state = conn.get("pairingState", "") + "/" + conn.get("tunnelState", "")
    if plat != "iOS":
        continue
    if want and want not in (name, udid, d.get("identifier", "")):
        continue
    rows.append((d.get("identifier", ""), name, udid, state))
if not rows:
    sys.exit(1)
if len(rows) > 1 and not want:
    for r in rows:
        print(f"  {r[1]}  {r[0]}  {r[3]}", file=sys.stderr)
    print("several iPhones; pick one with --device", file=sys.stderr)
    sys.exit(2)
print(rows[0][0])
PY
}

DEVICE_ID="$(pick_device)" || die "no paired iPhone found (xcrun devicectl list devices). Plug it in, trust this Mac, and enable Developer Mode."
say "device: $DEVICE_ID"

say "building Debug for the device"
# Never leave an older build behind to be installed when this one fails
# (2026-10-23: the phone dropped off, the build failed, and the previous
# app was about to be installed in its place).
rm -rf "$APP"
xcodebuild -project "$APP_DIR/JOATBrain.xcodeproj" -scheme JOATBrain \
  -configuration Debug -destination "generic/platform=iOS" \
  -derivedDataPath "$DERIVED" -allowProvisioningUpdates build \
  2>&1 | grep -E 'error:|warning: .*(entitlement|provisioning)|BUILD (SUCCEEDED|FAILED)' || true
[ -d "$APP" ] || die "build failed — run the xcodebuild line without the grep to see why"
say "built: $APP"

if [ "$WANT_INSTALL" = 1 ]; then
  say "installing on the phone"
  xcrun devicectl device install app --device "$DEVICE_ID" "$APP"
fi
if [ "$WANT_LAUNCH" = 1 ]; then
  say "launching $BUNDLE_ID"
  xcrun devicectl device process launch --device "$DEVICE_ID" --terminate-existing "$BUNDLE_ID"
fi
say "done. Follow it in Console.app (pick the iPhone, filter subsystem com.joatlabs.joatbrain), or snapshot with: log collect --device-udid <udid> --last 10m"
