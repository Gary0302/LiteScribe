#!/bin/zsh
# Builds release artifacts in dist/: LiteScribe.dmg (drag to Applications) and
# LiteScribe.zip (what install.sh downloads). Usage: ./package.sh
#
# Apple Silicon only, macOS 14+ (translation needs macOS 15). There is no Developer ID certificate, so the
# app is ad-hoc signed and not notarized (same approach as LiteWallpaper): the
# curl installer in install.sh avoids the Gatekeeper quarantine prompt.
set -e
set -o pipefail
cd "${0:A:h}"

echo "==> Native dependencies (whisper.cpp project, autocorrect, libomp)"
cmake -G Xcode -B libwhisper/build -S libwhisper >/dev/null
mkdir -p build
CARGO_PROFILE_RELEASE_LTO=true \
CARGO_PROFILE_RELEASE_CODEGEN_UNITS=1 \
CARGO_PROFILE_RELEASE_STRIP=symbols \
CARGO_PROFILE_RELEASE_PANIC=abort \
cargo build -q -p autocorrect-swift --release --target aarch64-apple-darwin --manifest-path=libautocorrect/Cargo.toml
cp ./libautocorrect/target/aarch64-apple-darwin/release/libautocorrect_swift.dylib ./build/
install_name_tool -id "@rpath/libautocorrect_swift.dylib" ./build/libautocorrect_swift.dylib
rm -f ./build/libomp.dylib && cp /opt/homebrew/opt/libomp/lib/libomp.dylib ./build/
chmod u+w ./build/libomp.dylib
install_name_tool -id "@rpath/libomp.dylib" ./build/libomp.dylib 2>/dev/null
# Changing the id invalidates the signature; unsigned test and debug runs load this copy as is.
codesign --force --sign - ./build/libomp.dylib

echo "==> Release build"
APP=build/Build/Products/Release/LiteScribe.app
rm -rf "$APP"   # never package a stale app from an earlier build
if ! xcodebuild -scheme OpenSuperWhisper -configuration Release -derivedDataPath build -quiet \
  -destination 'platform=macOS,arch=arm64' -clonedSourcePackagesDirPath SourcePackages \
  -skipPackagePluginValidation -skipMacroValidation \
  CODE_SIGNING_ALLOWED=NO CODE_SIGN_IDENTITY="" CODE_SIGNING_REQUIRED=NO build > build/release-build.log 2>&1; then
  grep -E "error:" build/release-build.log | head -20
  echo "Release build failed (full log: build/release-build.log)"
  exit 1
fi
[[ -d "$APP" ]] || { echo "Release build failed: $APP not found"; exit 1; }
# The unit tests build the app under another id (LS_ID_SUFFIX) to stay out of
# the real library; a release under any other id would lose people's notes.
ID=$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "$APP/Contents/Info.plist")
[[ $ID == com.gary.LiteScribe ]] || { echo "Release build has the bundle id $ID, expected com.gary.LiteScribe"; exit 1; }

echo "==> Ad-hoc signing (nested code first, then the app)"
if [[ -d "$APP/Contents/Frameworks" ]]; then
  find "$APP/Contents/Frameworks" -maxdepth 1 \( -name '*.dylib' -o -name '*.framework' \) \
    -exec codesign --force --sign - {} \;
fi
codesign --force --sign - --entitlements OpenSuperWhisper/OpenSuperWhisper.entitlements "$APP"
codesign --verify --deep --strict "$APP"

echo "==> DMG and zip"
DIST=dist
STAGE=$DIST/dmg
rm -rf "$STAGE" "$DIST/LiteScribe.dmg" "$DIST/LiteScribe.zip"
mkdir -p "$STAGE"
cp -R "$APP" "$STAGE/"
ln -s /Applications "$STAGE/Applications"
hdiutil create -volname LiteScribe -srcfolder "$STAGE" -fs HFS+ -format UDZO -ov "$DIST/LiteScribe.dmg" >/dev/null
rm -rf "$STAGE"
ditto -c -k --keepParent "$APP" "$DIST/LiteScribe.zip"
VERSION=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$APP/Contents/Info.plist")
echo "built LiteScribe $VERSION -> $DIST/LiteScribe.dmg, $DIST/LiteScribe.zip"
