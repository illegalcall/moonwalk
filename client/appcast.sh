#!/bin/bash
# Writes dist/appcast.xml, the signed feed that offers dist/Moonwalk.dmg to installed copies.
# usage: client/appcast.sh URL-OF-THE-DMG < PRIVATE-KEY
set -euo pipefail
cd "$(dirname "$0")"
key=$(cat)
info=dist/moonwalk.app/Contents/Info.plist
bin=.build/artifacts/sparkle/Sparkle/bin
value() { plutil -extract "$1" raw "$info"; }
public=$(swift -e 'import CryptoKit
import Foundation
let key = Data(base64Encoded: readLine() ?? "").flatMap { try? Curve25519.Signing.PrivateKey(rawRepresentation: $0) }
print(key?.publicKey.rawRepresentation.base64EncodedString() ?? "no key")' <<< "$key")
[ "$public" = "$(value SUPublicEDKey)" ] || { echo "The private key does not belong to the public key in the app" >&2; exit 1; }
signature=$("$bin/sign_update" --ed-key-file - dist/Moonwalk.dmg <<< "$key")
cat > dist/appcast.xml <<XML
<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
  <channel>
    <title>Moonwalk</title>
    <sparkle:bundleIdentifier>$(value CFBundleIdentifier)</sparkle:bundleIdentifier>
    <item>
      <title>$(value CFBundleShortVersionString)</title>
      <sparkle:version>$(value CFBundleVersion)</sparkle:version>
      <sparkle:shortVersionString>$(value CFBundleShortVersionString)</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>$(value LSMinimumSystemVersion)</sparkle:minimumSystemVersion>
      <enclosure url="$1" type="application/octet-stream" $signature />
    </item>
  </channel>
</rss>
XML
"$bin/sign_update" --ed-key-file - dist/appcast.xml <<< "$key"
"$bin/sign_update" --verify --ed-key-file - dist/appcast.xml <<< "$key"
