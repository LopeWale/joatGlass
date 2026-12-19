#!/bin/bash
set -eu
root=$(mktemp -d)
trap 'rm -rf "$root"' EXIT
mkdir -p "$root/scripts" "$root/apps/ios-companion/Generated" "$root/bin"
cp scripts/build_ios.sh "$root/scripts/"
cd "$root"
export HOME="$root" PATH="$root/bin:$PATH" JOAT_TEAM_ID=TEST GEMINI_API_KEY=synthetic
unset JOAT_ASC_KEY_ID JOAT_ASC_ISSUER_ID
printf '#!/bin/bash\nexit 0\n' > bin/xcodegen
printf '#!/bin/bash\nexit 1\n' > bin/tailscale
cat > bin/xcodebuild <<'MOCK'
#!/bin/bash
if [[ $1 == -version ]]; then exit 0; fi
touch "$HOME/attempted"
exit 1
MOCK
chmod +x bin/*
if bash scripts/build_ios.sh --testflight > log 2>&1; then exit 1; fi
test ! -e apps/ios-companion/Generated/gemini.json
test -e attempted
grep -q 'archive failed' log
