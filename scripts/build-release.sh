#!/bin/bash
# 配布用の DMG を作る
#
#   ./scripts/build-release.sh           Developer ID で署名 → アプリを公証 → DMG → DMG を公証
#   ./scripts/build-release.sh --adhoc   Apple Developer アカウントなし（アドホック署名・公証なし）
#
# Developer ID 版で必要なもの（詳しくは RELEASING.md）
#   - キーチェーンに「Developer ID Application」証明書
#   - 公証用の認証情報：xcrun notarytool store-credentials "$NOTARY_PROFILE" で登録済みであること
#
# 環境変数（省略可）
#   TEAM_ID         Team ID（省略時はプロジェクトの DEVELOPMENT_TEAM）
#   NOTARY_PROFILE  notarytool のキーチェーンプロファイル名（既定：3d-ambient-notary）
#
# 出力：dist/3D-Ambient-<バージョン>.dmg と、その .sha256

set -euo pipefail

MODE="developer-id"
if [[ "${1:-}" == "--adhoc" ]]; then MODE="adhoc"; fi

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PROJECT="$ROOT/3D Ambient.xcodeproj"
SCHEME="3D Ambient"
BUILD="$ROOT/build"
DIST="$ROOT/dist"

ARCHIVE="$BUILD/3D Ambient.xcarchive"
EXPORT="$BUILD/export"
APP_NAME="3D Ambient.app"
NOTARY_PROFILE="${NOTARY_PROFILE:-3d-ambient-notary}"

rm -rf "$BUILD" "$DIST"
mkdir -p "$BUILD" "$DIST"

step() { echo; echo "==> $*"; }

# MARK: - ビルド

if [[ "$MODE" == "adhoc" ]]; then
    step "ビルド（アドホック署名）"
    xcodebuild -project "$PROJECT" -scheme "$SCHEME" -configuration Release \
        -derivedDataPath "$BUILD/DerivedData" \
        ARCHS="arm64 x86_64" ONLY_ACTIVE_ARCH=NO \
        CODE_SIGN_IDENTITY="-" CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM="" \
        build
    APP="$BUILD/DerivedData/Build/Products/Release/$APP_NAME"
else
    TEAM_ID="${TEAM_ID:-$(xcodebuild -project "$PROJECT" -scheme "$SCHEME" -configuration Release -showBuildSettings 2>/dev/null \
        | awk -F' = ' '/ DEVELOPMENT_TEAM = / { print $2; exit }')}"
    if [[ -z "$TEAM_ID" ]]; then echo "TEAM_ID が分かりません。環境変数 TEAM_ID を指定してください。" >&2; exit 1; fi

    step "Archive（Developer ID Application / Team $TEAM_ID）"
    xcodebuild -project "$PROJECT" -scheme "$SCHEME" -configuration Release \
        -archivePath "$ARCHIVE" \
        ARCHS="arm64 x86_64" ONLY_ACTIVE_ARCH=NO \
        CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY="Developer ID Application" DEVELOPMENT_TEAM="$TEAM_ID" \
        OTHER_CODE_SIGN_FLAGS="--timestamp" \
        archive

    step "Developer ID で書き出し"
    cp "$ROOT/scripts/ExportOptions.plist" "$BUILD/ExportOptions.plist"
    /usr/libexec/PlistBuddy -c "Set :teamID $TEAM_ID" "$BUILD/ExportOptions.plist"
    xcodebuild -exportArchive -archivePath "$ARCHIVE" -exportPath "$EXPORT" \
        -exportOptionsPlist "$BUILD/ExportOptions.plist"
    APP="$EXPORT/$APP_NAME"

    step "アプリを公証して staple"
    ditto -c -k --keepParent "$APP" "$BUILD/app-for-notarization.zip"
    xcrun notarytool submit "$BUILD/app-for-notarization.zip" --keychain-profile "$NOTARY_PROFILE" --wait
    xcrun stapler staple "$APP"
fi

codesign --verify --deep --strict "$APP"
VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist")"
BUILD_NUMBER="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$APP/Contents/Info.plist")"
DMG="$DIST/3D-Ambient-$VERSION.dmg"

# MARK: - DMG（アプリと「アプリケーション」へのショートカットを入れる）

step "DMG を作成（$VERSION / build $BUILD_NUMBER）"
STAGING="$BUILD/dmg"
mkdir -p "$STAGING"
ditto "$APP" "$STAGING/$APP_NAME"
ln -s /Applications "$STAGING/Applications"
hdiutil create -volname "3D Ambient" -srcfolder "$STAGING" -fs HFS+ -format UDZO -ov "$DMG"

if [[ "$MODE" == "developer-id" ]]; then
    step "DMG を署名・公証して staple"
    # この Team の Developer ID Application 証明書を指紋（SHA-1）で特定する
    SIGN_ID="$(security find-identity -v -p codesigning \
        | awk -v team="($TEAM_ID)" '/Developer ID Application/ && index($0, team) { print $2; exit }')"
    if [[ -z "$SIGN_ID" ]]; then echo "Team $TEAM_ID の Developer ID Application 証明書が見つかりません。" >&2; exit 1; fi
    codesign --force --timestamp --sign "$SIGN_ID" "$DMG"
    xcrun notarytool submit "$DMG" --keychain-profile "$NOTARY_PROFILE" --wait
    xcrun stapler staple "$DMG"

    step "Gatekeeper の判定を確認"
    spctl --assess --type execute --verbose=2 "$APP"
    spctl --assess --type open --context context:primary-signature --verbose=2 "$DMG"
    xcrun stapler validate "$DMG"
fi

# MARK: - 仕上げ

cd "$DIST"
shasum -a 256 "$(basename "$DMG")" | tee "$(basename "$DMG").sha256"
echo
echo "完成：$DMG"
