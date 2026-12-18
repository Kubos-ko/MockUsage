#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
xcodegen generate
xcodebuild -project MockUsage.xcodeproj -scheme MockUsage -configuration Release \
  -destination 'generic/platform=macOS' -derivedDataPath build/DerivedData build \
  CODE_SIGNING_ALLOWED=NO ONLY_ACTIVE_ARCH=NO ARCHS="arm64 x86_64"
mkdir -p build
mock_stage=$(mktemp -d "${TMPDIR:-/tmp}/mockusage-build.XXXXXX")
trap 'rm -rf "$mock_stage"' EXIT
ditto --norsrc --noextattr build/DerivedData/Build/Products/Release/MockUsage.app "$mock_stage/MockUsage.app"
xattr -cr "$mock_stage/MockUsage.app"
# Remove linker debug maps containing developer home paths before signing.
strip -S "$mock_stage/MockUsage.app/Contents/MacOS/MockUsage"
strip -S "$mock_stage/MockUsage.app/Contents/PlugIns/MockUsageWidget.appex/Contents/MacOS/MockUsageWidget"
python3 scripts/audit-public.py --bundle "$mock_stage/MockUsage.app"
codesign --force --sign - --options runtime --entitlements Config/Widget.entitlements \
  "$mock_stage/MockUsage.app/Contents/PlugIns/MockUsageWidget.appex"
codesign --force --sign - --options runtime --entitlements Config/App.entitlements "$mock_stage/MockUsage.app"
codesign --verify --deep --strict "$mock_stage/MockUsage.app"
# The archive is advertised as universal even when CI runs on an Intel Mac.
for binary in MacOS/MockUsage PlugIns/MockUsageWidget.appex/Contents/MacOS/MockUsageWidget; do
  architectures=$(lipo -archs "$mock_stage/MockUsage.app/Contents/$binary")
  echo "$binary architectures: $architectures"
  if [[ " $architectures " != *" arm64 "* || " $architectures " != *" x86_64 "* ]]; then
    echo "Expected both arm64 and x86_64 in $binary" >&2
    exit 1
  fi
done
ditto -c -k --keepParent --norsrc --noextattr "$mock_stage/MockUsage.app" build/MockUsage.zip
echo "Built and signature-verified: $(pwd)/build/MockUsage.zip"
echo "Install with: bash scripts/install.sh"
