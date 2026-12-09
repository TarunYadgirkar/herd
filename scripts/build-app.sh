#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="$ROOT/build/Herd.app"
TEAM_ID="5AKJYZ7USP"
HELPER_ID="com.tarunyadgirkar.herd.helper"
MCP_ID="com.tarunyadgirkar.herd.mcp"

# Developer ID can be notarized and shipped; Apple Development runs the root helper on this Mac; ad-hoc runs without it.
# Only this team's certificates count: the helper refuses an app signed by anyone else, so a stray identity would fail silently.
# An identity's name carries a certificate ID, not always the team, so the team is read from the certificate's OU.
belongs_to_team() {
  security find-certificate -c "$1" -p 2>/dev/null | openssl x509 -noout -subject 2>/dev/null | grep -q "OU *= *$TEAM_ID"
}

signing_identity() {
  if [[ -n "${HERD_SIGN_IDENTITY:-}" ]]; then
    [[ "$HERD_SIGN_IDENTITY" == "-" ]] || belongs_to_team "$HERD_SIGN_IDENTITY" || { echo "HERD_SIGN_IDENTITY must belong to team $TEAM_ID" >&2; exit 1; }
    echo "$HERD_SIGN_IDENTITY"
    return
  fi
  local identities name
  identities="$(security find-identity -v -p codesigning)"
  for kind in "Developer ID Application" "Apple Development"; do
    while IFS= read -r name; do
      if [[ -n "$name" ]] && belongs_to_team "$name"; then echo "$name"; return; fi
    done < <(grep "\"$kind: " <<<"$identities" | sed -E 's/.*"(.*)"/\1/')
  done
  echo "No signing certificate for team $TEAM_ID; signing ad-hoc, so the root helper won't run." >&2
  echo "-"
}

# Universal by default so Intel Macs run it too. HERD_ARCHS=arm64 builds one slice for a quicker local build.
read -r -a ARCHS <<<"${HERD_ARCHS:-arm64 x86_64}"

cd "$ROOT"
# SwiftPM can put every architecture in the same bin path, so each slice is copied out before the next build replaces it.
SLICES="$ROOT/build/slices"
rm -rf "$SLICES"
BIN_DIRS=()
for arch in "${ARCHS[@]}"; do
  swift build -c release --arch "$arch" --product Herd
  swift build -c release --arch "$arch" --product HerdHelper
  swift build -c release --arch "$arch" --product herd-mcp
  bin="$(swift build -c release --arch "$arch" --show-bin-path)"
  mkdir -p "$SLICES/$arch"
  cp "$bin/Herd" "$bin/HerdHelper" "$bin/herd-mcp" "$SLICES/$arch/"
  BIN_DIRS+=("$SLICES/$arch")
done

# Joins each architecture's build of a product into one binary.
universal() {
  lipo -create "${BIN_DIRS[@]/%//$1}" -output "$2"
}

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$APP/Contents/Library/LaunchDaemons"
universal Herd "$APP/Contents/MacOS/Herd"
universal HerdHelper "$APP/Contents/MacOS/HerdHelper"
universal herd-mcp "$APP/Contents/MacOS/herd-mcp"
cp "Resources/LaunchDaemons/$HELPER_ID.plist" "$APP/Contents/Library/LaunchDaemons/"
cp Resources/Info.plist "$APP/Contents/Info.plist"
[ -f Resources/AppIcon.icns ] && cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
cp -R Resources/Fonts "$APP/Contents/Resources/Fonts"
# actool ships only with Xcode; without it the app falls back to the system accent color.
if xcrun --find actool >/dev/null 2>&1; then
  xcrun actool Resources/Assets.xcassets --compile "$APP/Contents/Resources" \
    --platform macosx --minimum-deployment-target 15.0 --output-format human-readable-text >/dev/null
else
  echo "actool not found (no Xcode); skipping the asset catalog, so the accent color is the system default." >&2
fi

IDENTITY="$(signing_identity)"
SIGN_FLAGS=(--force --sign "$IDENTITY")
[[ "$IDENTITY" != "-" ]] && SIGN_FLAGS+=(--options runtime --timestamp)
codesign "${SIGN_FLAGS[@]}" --identifier "$HELPER_ID" "$APP/Contents/MacOS/HerdHelper" >/dev/null
codesign "${SIGN_FLAGS[@]}" --identifier "$MCP_ID" "$APP/Contents/MacOS/herd-mcp" >/dev/null
codesign "${SIGN_FLAGS[@]}" "$APP" >/dev/null
codesign --verify --strict --deep "$APP"
echo "Signed with: $IDENTITY"
echo "Architectures: $(lipo -archs "$APP/Contents/MacOS/Herd")"
echo "$APP"

if [[ "${1:-}" == "--install" ]]; then
  rm -rf /Applications/Herd.app
  cp -R "$APP" /Applications/Herd.app
  echo "Installed to /Applications/Herd.app"
fi
