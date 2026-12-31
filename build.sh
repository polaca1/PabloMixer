#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
[[ "$(uname -m)" == arm64 ]] || { echo "Apple Silicon macOS required for this release."; exit 1; }
export MACOSX_DEPLOYMENT_TARGET=26.0
mkdir -p build
B="$(mktemp -d "$PWD/build/work.XXXXXX")"
trap 'rm -rf "$B"' EXIT
A="$B/Pablo Mixer.app"
mkdir -p "$A/Contents/MacOS" "$A/Contents/Resources"
cp Resources/Info.plist "$A/Contents/Info.plist"
xcrun actool --compile "$A/Contents/Resources" --output-format human-readable-text --warnings --errors --notices --output-partial-info-plist "$B/partial.plist" --app-icon AppIcon --platform macosx --minimum-deployment-target 26.0 --target-device mac --development-region es Resources/AppIcon.icon
python3 - "$A/Contents/Info.plist" "$B/partial.plist" <<'PLIST'
import plistlib,sys
from pathlib import Path
p,q=map(Path,sys.argv[1:]);v=plistlib.loads(p.read_bytes());v.update(plistlib.loads(q.read_bytes()));p.write_bytes(plistlib.dumps(v))
PLIST
xcrun swiftc -swift-version 5 -O -parse-as-library Sources/Mixer.swift -o "$A/Contents/MacOS/PabloMixer"
codesign --force --sign - "$A"
codesign --verify --deep --strict "$A"
python3 - "$B/TestMixer.swift" <<'PYTEST'
from pathlib import Path
import sys
s=Path("Sources/Mixer.swift").read_text().split("@main struct PabloMixer",1)[0]
t=Path("Tests/SelfTest.swift").read_text()
Path(sys.argv[1]).write_text(s+t)
PYTEST
xcrun swiftc -swift-version 5 -parse-as-library -O "$B/TestMixer.swift" -o "$B/test"
"$B/test"

ZIP="$PWD/build/PabloMixer-0.2.2-arm64.zip"
rm -f "$ZIP"
ditto -c -k --norsrc --noextattr --noqtn --keepParent "$A" "$ZIP"
unzip -tq "$ZIP"
shasum -a 256 "$ZIP"
echo "Ad-hoc signed, not notarized: $ZIP"
