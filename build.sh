#!/bin/sh
# Builds Nook.app for Apple silicon (arm64, macOS 15+).
set -e
cd "$(dirname "$0")"
rm -rf Nook.app && mkdir -p Nook.app/Contents/MacOS Nook.app/Contents/Resources
cp Nook.icns Nook.app/Contents/Resources/
swiftc -O -target arm64-apple-macos15.0 Nook.swift -o Nook.app/Contents/MacOS/Nook
cat > Nook.app/Contents/Info.plist <<PL
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleName</key><string>Nook</string>
<key>CFBundleIdentifier</key><string>io.github.hirquitik.nook</string>
<key>CFBundleExecutable</key><string>Nook</string>
<key>CFBundleIconFile</key><string>Nook</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>2.0</string>
<key>LSMinimumSystemVersion</key><string>15.0</string>
<key>LSUIElement</key><true/>
<key>NSAppleEventsUsageDescription</key><string>Nook shows and controls what Music or Spotify is playing.</string>
<key>NSCalendarsFullAccessUsageDescription</key><string>Nook shows your upcoming events in the notch.</string>
<key>NSRemindersFullAccessUsageDescription</key><string>Nook shows, adds and completes your to-dos from Reminders.</string>
<key>NSLocationUsageDescription</key><string>Nook shows the weather where you are.</string>
<key>NSLocationWhenInUseUsageDescription</key><string>Nook shows the weather where you are.</string>
</dict></plist>
PL
Nook.app/Contents/MacOS/Nook --selftest
codesign --force -s - Nook.app
# shortcut: ad-hoc signing makes each build a "new app" to macOS, so clear the stale Accessibility entry; sign with a real certificate to keep it
tccutil reset Accessibility io.github.hirquitik.nook >/dev/null 2>&1 || true
ditto Nook.app /Applications/Nook.app  # keep the installed (login item) copy current
echo "Built and installed Nook.app"
