#!/bin/bash
# Builds "Mousekeeper.app" into ~/Applications, where Spotlight can find it.
# With --test, builds and runs the off-screen tests instead (extra arguments go to the test program, for example: ./build.sh --test live muse).
set -euo pipefail
cd "$(dirname "$0")"
flags=(-swift-version 5 -O -target arm64-apple-macos14.0)
core=(Brain.swift Computer.swift Agent.swift Spend.swift OllamaBrain.swift PhoneCodes.swift MCPServer.swift GrokBotLink.swift PhoneApprovals.swift)

if [[ "${1:-}" == "--test" ]]; then
  shift
  out="$(mktemp -d)"
  trap 'rm -rf "$out"' EXIT
  swiftc "${flags[@]}" -o "$out/tests" "${core[@]}" tests/main.swift
  "$out/tests" "$PWD/tests/mock.html" "$@"
  exit
fi

identity="Mousekeeper Local Signing"
if ! security find-identity -p codesigning | grep -q "\"$identity\""; then
  # Signing any other way would make macOS drop the app's permissions.
  echo "No “$identity” certificate on this Mac. Run ./make-signing-cert.sh first." >&2
  exit 1
fi
app="$HOME/Applications/Mousekeeper.app"
new="$(mktemp -d)/Mousekeeper.app"
mkdir -p "$new/Contents/MacOS" "$new/Contents/Resources"
cp Info.plist "$new/Contents/Info.plist"
swiftc "${flags[@]}" -parse-as-library -o "$new/Contents/MacOS/Mousekeeper" "${core[@]}" VoiceController.swift MousekeeperApp.swift
codesign --force --sign "$identity" "$new"
mkdir -p "$HOME/Applications"
rm -rf "$app"
mv "$new" "$app"
echo "Built $app"
