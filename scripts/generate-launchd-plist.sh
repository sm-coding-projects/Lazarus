#!/bin/sh
# Xcode build phase: writes the helper's launchd plist into
#   Lazarus.app/Contents/Library/LaunchDaemons/<app bundle id>.helper.plist
# The label is derived from the app's bundle identifier, so it follows LAZARUS_BUNDLE_ID_PREFIX.
set -eu

LABEL="${PRODUCT_BUNDLE_IDENTIFIER}.helper"
OUT="${SCRIPT_OUTPUT_FILE_0}"
mkdir -p "$(dirname "$OUT")"

cat > "$OUT" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>Label</key>
	<string>${LABEL}</string>
	<key>BundleProgram</key>
	<string>Contents/MacOS/LazarusHelper</string>
	<key>MachServices</key>
	<dict>
		<key>${LABEL}</key>
		<true/>
	</dict>
	<key>AssociatedBundleIdentifiers</key>
	<array>
		<string>${PRODUCT_BUNDLE_IDENTIFIER}</string>
	</array>
</dict>
</plist>
PLIST

plutil -lint "$OUT" >/dev/null
