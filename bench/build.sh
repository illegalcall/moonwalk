#!/bin/bash
# Builds the read-only macOS probes the drivers use (window list, AX hit test, document readback, closing test
# documents) into $MOONWALK_BENCH_DIR (default /tmp/mw).
W=${MOONWALK_BENCH_DIR:-/tmp/mw}; mkdir -p $W
for f in wins hit readback alldocs closedoc keys newdoc settext micuse notes appstate ui chrome axq mkdoc poke inputwatch winctl; do swiftc -O "$(dirname "$0")/$f.swift" -o $W/$f || exit 1; done
# An app bundle, so the dialog has AX like any app's and the front app is named Backup.
mkdir -p $W/Backup.app/Contents/MacOS && swiftc -O "$(dirname "$0")/alert.swift" -o $W/Backup.app/Contents/MacOS/Backup || exit 1
printf '%s\n' '<?xml version="1.0" encoding="UTF-8"?>' '<plist version="1.0"><dict><key>CFBundleName</key><string>Backup</string>' \
  '<key>CFBundleExecutable</key><string>Backup</string><key>CFBundleIdentifier</key><string>local.moonwalk.bench.backup</string>' \
  '<key>CFBundlePackageType</key><string>APPL</string></dict></plist>' > $W/Backup.app/Contents/Info.plist
mkdir -p $W/Scratch.app/Contents/MacOS && swiftc -O "$(dirname "$0")/scratch.swift" -o $W/Scratch.app/Contents/MacOS/Scratch || exit 1
printf '%s\n' '<?xml version="1.0" encoding="UTF-8"?>' '<plist version="1.0"><dict><key>CFBundleName</key><string>Scratch</string>' \
  '<key>CFBundleExecutable</key><string>Scratch</string><key>CFBundleIdentifier</key><string>local.moonwalk.bench.scratch</string>' \
  '<key>CFBundlePackageType</key><string>APPL</string></dict></plist>' > $W/Scratch.app/Contents/Info.plist
echo "built into $W"
