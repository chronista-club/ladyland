#!/usr/bin/env bash
#
# ladyland.app を組み立てる（mako 要望 2026-08-02「Mac App として、
# アイコン付きで起動したい」）。
#
# SPM は .app バンドルを作れないので、release バイナリに Info.plist と
# AppIcon を着せてここで組む。Xcode プロジェクトは導入しない —
# `swift build` / `swift test` の作法を変えないため。
#
# バンドル化で実際に変わること（見た目だけの話ではない）:
#   - Dock / Cmd+Tab にアイコンと名前が出る
#   - **⌘Q と Finder からの終了で willTerminate が確実に飛ぶ**
#     （unbundled バイナリは AppleScript quit も効かず、TERM 落ちで
#      状態を失った実例がある。design/06 §8）
#   - 将来 UTI 宣言（.kdl スナップショットの関連付け）を載せられる
#
# 使い方:
#   scripts/build-app.sh              # ビルドして ./dist/Ladyland.app を作る
#   scripts/build-app.sh --install    # さらに /Applications へ配置
#   scripts/build-app.sh --run        # 作ってそのまま起動
#   scripts/build-app.sh --mas        # App Store / TestFlight（署名が揃えば pkg も生成）
#   scripts/build-app.sh --mas-pkg    # 提出用 pkg 必須（署名・profile 不足なら失敗）
#   scripts/build-app.sh --dist       # 配布物を作る（公証 + staple + DMG）
#   scripts/build-app.sh --publish    # --dist + その tag の Release へ DMG と署名付き appcast を添付
#   scripts/build-app.sh --reinstall  # 開発の輪: 終了 → ビルド → 差し替え → 起動
#
# --publish は **HEAD が tag の上にあるとき**だけ通す（`git describe --exact-match`）。
# tag の無いビルドを tag の名前で配ると「どの版か」が追えなくなる。Release が
# 無ければ作る（`-` を含む tag は pre-release）。既存の asset は --clobber で差し替え。
#
# --reinstall は「今動いているのを正しく終わらせてから入れ替える」ための道。
# ⚠️ kill ではなく **AppleScript quit** を使う — willTerminate が走らないと
# 終了時保存（ラック構成・音色・ウィンドウ配置）が落ちる（design/06 §8）。
# プロセスが消えるのを待ってから置き換える（走っている .app を rm すると壊す）。
#
# 配布（他の Mac へ配る）には**公証**が要る。ダウンロード / AirDrop で付く
# quarantine 属性を Gatekeeper が見るため、Developer ID 署名だけでは
# 「開発元を確認できません」で止まる。公証 → staple すれば、相手が
# オフラインでも検証が通る。
#
# 公証には資格情報の登録が一度だけ必要（対話。ここでは実行しない）:
#   xcrun notarytool store-credentials "ladyland" \
#       --apple-id <Apple ID> --team-id 3EQKG4B352 --password <アプリ用パスワード>
#   ※ アプリ用パスワードは account.apple.com → サインインとセキュリティ で発行
#
# 対象は **arm64 のみ**（mako 裁定 2026-08-02）。Intel Mac では動かない。

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PACKAGE_DIR="$REPO_ROOT/ladyland"
DIST="$REPO_ROOT/dist"
APP="$DIST/Ladyland.app"
CONTENTS="$APP/Contents"
NOTARY_PROFILE="${LADYLAND_NOTARY_PROFILE:-ladyland}"
SPARKLE_BIN="$PACKAGE_DIR/.build/artifacts/sparkle/Sparkle/bin"
SPARKLE_ACCOUNT="ladyland"
# 秘密鍵の正本は 1Password（Engineering）。ビルド Mac は login Keychain に取り込む。
SPARKLE_PUBLIC_KEY="ZZoBmytC4vFPIV5Od+PLOFVX0bdp5pBOVTGVsDbxkvc="
FEED_URL="https://github.com/chronista-club/ladyland/releases/latest/download/appcast.xml"

INSTALL=0
RUN=0
MAKE_DIST=0
PUBLISH=0
REINSTALL=0
MAS=0
MAS_PKG=0
for arg in "$@"; do
    case "$arg" in
        --mas) MAS=1 ;;
        --mas-pkg) MAS=1; MAS_PKG=1 ;;
        --install) INSTALL=1 ;;
        --run) RUN=1 ;;
        --dist) MAKE_DIST=1 ;;
        --publish) PUBLISH=1; MAKE_DIST=1 ;;
        --reinstall) REINSTALL=1; INSTALL=1 ;;
        *) echo "不明な引数: $arg" >&2; exit 2 ;;
    esac
done

if [ "$MAS" = "1" ] && { [ "$MAKE_DIST" = "1" ] || [ "$INSTALL" = "1" ] || [ "$RUN" = "1" ]; }; then
    echo "--mas / --mas-pkg は --dist / --publish / --install / --reinstall / --run と併用できません" >&2
    exit 2
fi
# 呼び出し元に残った環境変数で通常ビルドを Store 版にしない。
export LADYLAND_APP_STORE="$MAS"
if [ "$MAS" = "1" ]; then
    MAS_TEMP="$(mktemp -d)"
    # Sparkle を外すと SwiftPM が pins を書き換える。通常配布の固定版を保持する。
    if [ -f "$PACKAGE_DIR/Package.resolved" ]; then
        cp "$PACKAGE_DIR/Package.resolved" "$MAS_TEMP/Package.resolved"
    fi
    cleanup_mas() {
        if [ -f "$MAS_TEMP/Package.resolved" ]; then
            cp "$MAS_TEMP/Package.resolved" "$PACKAGE_DIR/Package.resolved"
        else
            rm -f "$PACKAGE_DIR/Package.resolved"
        fi
        rm -rf "$MAS_TEMP"
    }
    trap cleanup_mas EXIT
fi

if [ "$PUBLISH" = "1" ]; then
    # 前提は**ビルドの前に**全部確かめる — 公証まで済んでから落ちると数分が無駄になる
    RELEASE_TAG="$(git -C "$REPO_ROOT" describe --tags --exact-match 2>/dev/null || true)"
    if [ -z "$RELEASE_TAG" ]; then
        echo "--publish は tag の上でだけ使えます（HEAD に tag が無い）。" >&2
        echo "  git checkout main && git describe --tags --exact-match で確かめてください" >&2
        exit 1
    fi
    if [ -n "$(git -C "$REPO_ROOT" status --porcelain)" ]; then
        echo "--publish: 作業ツリーに未コミットの変更があります（tag と違う中身を配ってしまう）" >&2
        exit 1
    fi
    if ! gh auth status >/dev/null 2>&1; then
        echo "--publish: gh が未認証です（gh auth login）" >&2
        exit 1
    fi
fi

# --reinstall: ビルドの前に、走っているアプリを**正しく**終わらせる。
# ⚠️ dist と /Applications の同名バンドルが併存すると、名前指定の quit は
# **片方にしか届かない**（二重起動の実例 2026-08-12 — MIDI とシリアルを
# 取り合う）。プロセスごとにバンドルパスへ向けて quit する
if [ "$REINSTALL" = "1" ]; then
    if pgrep -x Ladyland >/dev/null; then
        echo "==> 動いている Ladyland を終了（終了時保存を走らせる）"
        pgrep -x Ladyland | while read -r pid; do
            bundle=$(ps -p "$pid" -o command= | sed 's|/Contents/MacOS/Ladyland$||')
            if [ -n "$bundle" ]; then
                osascript -e "tell application \"$bundle\" to quit" 2>/dev/null || true
            fi
        done
        # 保存が要るので気長に待つ。ただし無限には待たない
        for _ in $(seq 1 40); do
            pgrep -x Ladyland >/dev/null || break
            sleep 0.5
        done
        if pgrep -x Ladyland >/dev/null; then
            echo "⚠️ 20 秒待っても終了しません。走っている .app を置き換えると壊れるので中止します。" >&2
            echo "   手で ⌘Q してから、もう一度実行してください。" >&2
            exit 1
        fi
        echo "    終了を確認"
    fi
fi

# バージョンは git から採る（タグが無ければコミット数 + 短縮ハッシュ）
cd "$REPO_ROOT"
SHORT_VERSION="$(git describe --tags --abbrev=0 2>/dev/null || echo "0.1.0")"
# Sparkle の版比較には単調増加する整数を使う。commit は別のキーへ。
BUILD_VERSION="$(git rev-list --count HEAD)"
BUILD_COMMIT="$(git rev-parse --short HEAD)"

echo "==> release ビルド"
cd "$PACKAGE_DIR"
swift build -c release --product Ladyland
BIN_DIR="$(swift build -c release --product Ladyland --show-bin-path)"
BINARY="$BIN_DIR/Ladyland"
test -x "$BINARY" || { echo "バイナリが見つかりません: $BINARY" >&2; exit 1; }
if [ "$MAS" = "0" ]; then
    test -d "$BIN_DIR/Sparkle.framework" || { echo "Sparkle.framework がありません" >&2; exit 1; }
fi
if [ "$PUBLISH" = "1" ]; then
    SIGNING_PUBLIC_KEY="$("$SPARKLE_BIN/generate_keys" --account "$SPARKLE_ACCOUNT" -p)"
    [ "$SIGNING_PUBLIC_KEY" = "$SPARKLE_PUBLIC_KEY" ] || {
        echo "Sparkle の署名鍵がアプリの公開鍵と一致しません。docs/distribute.md を確認してください" >&2
        exit 1
    }
fi

echo "==> fieldd を release ビルド（Field 常駐サーバ — アプリに同梱して
#    Ladyland が spawn / 版違いは自動入れ替え。design/07）"
cargo build --release --manifest-path "$REPO_ROOT/field/Cargo.toml"
FIELDD="$REPO_ROOT/field/target/release/fieldd"
test -x "$FIELDD" || { echo "fieldd が見つかりません: $FIELDD" >&2; exit 1; }

echo "==> バンドルを組む"
rm -rf "$APP"
mkdir -p "$CONTENTS/MacOS" "$CONTENTS/Resources" "$CONTENTS/Frameworks" "$CONTENTS/Helpers"
cp "$BINARY" "$CONTENTS/MacOS/Ladyland"
if [ "$MAS" = "0" ]; then
    ditto "$BIN_DIR/Sparkle.framework" "$CONTENTS/Frameworks/Sparkle.framework"
    install_name_tool -add_rpath "@executable_path/../Frameworks" "$CONTENTS/MacOS/Ladyland"
fi
cp "$FIELDD" "$CONTENTS/Helpers/fieldd"

echo "==> AppIcon を生成"
ICONSET="$(mktemp -d)/Ladyland.iconset"
swift "$REPO_ROOT/scripts/make-appicon.swift" "$ICONSET" "$REPO_ROOT/assets/brand/source.svg" >/dev/null
iconutil -c icns "$ICONSET" -o "$CONTENTS/Resources/AppIcon.icns"

cat > "$CONTENTS/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key><string>Ladyland</string>
    <key>CFBundleDisplayName</key><string>Ladyland</string>
    <key>CFBundleIdentifier</key><string>tech.anycreative.ladyland</string>
    <key>CFBundleExecutable</key><string>Ladyland</string>
    <key>CFBundleIconFile</key><string>AppIcon</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>${SHORT_VERSION#v}</string>
    <key>CFBundleVersion</key><string>${BUILD_VERSION}</string>
    <key>LadylandCommit</key><string>${BUILD_COMMIT}</string>
    <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
    <key>LSMinimumSystemVersion</key><string>15.0</string>
    <key>LSApplicationCategoryType</key><string>public.app-category.music</string>
    <key>NSHighResolutionCapable</key><true/>
    <key>NSPrincipalClass</key><string>NSApplication</string>
    <!-- ライブ用途: ウィンドウを閉じたら終了（AppDelegate と対） -->
    <key>NSSupportsAutomaticTermination</key><false/>
    <key>NSSupportsSuddenTermination</key><false/>
</dict>
</plist>
PLIST

if [ "$MAS" = "1" ]; then
    /usr/libexec/PlistBuddy -c 'Add :ITSAppUsesNonExemptEncryption bool false' "$CONTENTS/Info.plist"
    AU_OUT_OF_PROCESS=false
    if [ "${LADYLAND_AU_OUT_OF_PROCESS:-0}" = "1" ]; then AU_OUT_OF_PROCESS=true; fi
    /usr/libexec/PlistBuddy -c "Add :LadylandAUOutOfProcess bool $AU_OUT_OF_PROCESS" "$CONTENTS/Info.plist"
    /usr/libexec/PlistBuddy -c 'Add :NSMicrophoneUsageDescription string Ladyland uses audio input for live performance.' "$CONTENTS/Info.plist"
    /usr/libexec/PlistBuddy -c 'Add :NSLocalNetworkUsageDescription string Ladyland connects to your local MIDI and performance services.' "$CONTENTS/Info.plist"
else
    /usr/libexec/PlistBuddy -c "Add :SUFeedURL string $FEED_URL" "$CONTENTS/Info.plist"
    /usr/libexec/PlistBuddy -c "Add :SUPublicEDKey string $SPARKLE_PUBLIC_KEY" "$CONTENTS/Info.plist"
    /usr/libexec/PlistBuddy -c 'Add :SUEnableAutomaticChecks bool true' "$CONTENTS/Info.plist"
    /usr/libexec/PlistBuddy -c 'Add :SUScheduledCheckInterval integer 86400' "$CONTENTS/Info.plist"
    /usr/libexec/PlistBuddy -c 'Add :SUAllowsAutomaticUpdates bool false' "$CONTENTS/Info.plist"
    /usr/libexec/PlistBuddy -c 'Add :SUAutomaticallyUpdate bool false' "$CONTENTS/Info.plist"
fi

# 署名: Developer ID があればそれを使い、無ければ ad-hoc に落ちる。
#
# Developer ID + Hardened Runtime にすると**公証に出せる** = 他の Mac へ
# 配れる（AirDrop / ダウンロードで付く quarantine を Gatekeeper が通す）。
# 自分の Mac でビルドして自分で使うだけなら ad-hoc で足りる。
#
# ⚠️ Hardened Runtime は既定で library validation を効かせ、**別 Team の
# dylib（= 第三者 AU プラグイン）の読み込みを拒否する**。ladyland は AU ホスト
# なので Ladyland.entitlements で明示的に外す（DAW が軒並みそうしているのと同じ）。
if [ "$MAS" = "1" ]; then
    # find-identity の検索結果が 0 件でも set -e / pipefail で終了しない。
    IDENTITY="${LADYLAND_MAS_APP_IDENTITY:-$(security find-identity -v -p codesigning 2>/dev/null \
        | sed -nE '/"(3rd Party Mac Developer Application|Apple Distribution):/s/.*"(.*)"/\1/p' | head -1)}"
    IDENTITY="${IDENTITY:--}"
    MAS_PROFILE="${LADYLAND_MAS_PROFILE:-$HOME/.config/ladyland/mas.provisionprofile}"
    if [ -n "${LADYLAND_MAS_PROFILE:-}" ] && [ ! -f "$MAS_PROFILE" ]; then
        echo "LADYLAND_MAS_PROFILE が見つかりません: $MAS_PROFILE" >&2
        exit 1
    fi
    cp "$REPO_ROOT/scripts/Ladyland-mas.entitlements" "$MAS_TEMP/app.entitlements"
    if [ "${LADYLAND_AU_OUT_OF_PROCESS:-0}" = "1" ]; then
        /usr/libexec/PlistBuddy -c 'Delete :com.apple.security.temporary-exception.audio-unit-host' "$MAS_TEMP/app.entitlements"
    fi
    if [ -f "$MAS_PROFILE" ]; then
        # profile の App ID / Team ID を署名へ引き継ぐ（TestFlight の識別に必要）。
        security cms -D -i "$MAS_PROFILE" > "$MAS_TEMP/profile.plist"
        python3 "$REPO_ROOT/scripts/mas-profile.py" "$MAS_TEMP/profile.plist" "$MAS_TEMP/app.entitlements"
        cp "$MAS_PROFILE" "$CONTENTS/embedded.provisionprofile"
    fi
    echo "==> MAS 署名: $IDENTITY"
    codesign --force --sign "$IDENTITY" \
        --entitlements "$REPO_ROOT/scripts/fieldd-mas.entitlements" "$CONTENTS/Helpers/fieldd"
    codesign --force --sign "$IDENTITY" --entitlements "$MAS_TEMP/app.entitlements" "$APP"
    codesign --verify --deep --strict --verbose=1 "$APP"
    python3 "$REPO_ROOT/scripts/test-app-bundle.py" --mas
    INSTALLER_IDENTITY="${LADYLAND_MAS_INSTALLER_IDENTITY:-$(security find-identity -v 2>/dev/null \
        | sed -nE '/"3rd Party Mac Developer Installer:/s/.*"(.*)"/\1/p' | head -1)}"
    PKG="$DIST/Ladyland-${SHORT_VERSION}-mas.pkg"
    # 前回の pkg を今回の成果物として取り違えない。
    rm -f "$PKG"
    if [ "$IDENTITY" != "-" ] && [ -n "$INSTALLER_IDENTITY" ] && [ "$INSTALLER_IDENTITY" != "-" ] && [ -f "$MAS_PROFILE" ]; then
        productbuild --component "$APP" /Applications --sign "$INSTALLER_IDENTITY" "$PKG"
        pkgutil --check-signature "$PKG"
        echo "==> MAS pkg: $PKG（未アップロード）"
    else
        cat <<GUIDE
==> MAS .app のローカル検証まで完了: $APP
TestFlight 提出には Apple Distribution（または 3rd Party Mac Developer Application）、
3rd Party Mac Developer Installer の証明書と秘密鍵、および Mac App Store 用 Provisioning Profile が必要です。
LADYLAND_MAS_APP_IDENTITY / LADYLAND_MAS_INSTALLER_IDENTITY / LADYLAND_MAS_PROFILE を指定し、
scripts/build-app.sh --mas-pkg で提出用 pkg を作成してください。
Transporter に pkg を追加して検証・デリバリ、または xcrun altool --upload-app を使います。
認証情報の扱いと手順: docs/distribute.md（このスクリプトはアップロードしません）。
GUIDE
        if [ "$MAS_PKG" = "1" ]; then exit 1; fi
    fi
else
IDENTITY="${LADYLAND_SIGN_IDENTITY:-$(security find-identity -v -p codesigning 2>/dev/null \
    | sed -nE '/"Developer ID Application:/s/.*"(.*)"/\1/p' | head -1)}"

if [ -n "$IDENTITY" ] && [ "$IDENTITY" != "-" ]; then
    echo "==> Developer ID で署名 + Hardened Runtime"
    echo "    $IDENTITY"
    # Sparkle のネストした実行ファイルを内側から署名。Downloader の entitlements は保持。
    SPK="$CONTENTS/Frameworks/Sparkle.framework/Versions/B"
    codesign --force --options runtime --timestamp --sign "$IDENTITY" "$SPK/XPCServices/Installer.xpc"
    codesign --force --options runtime --timestamp --sign "$IDENTITY" --preserve-metadata=entitlements "$SPK/XPCServices/Downloader.xpc"
    codesign --force --options runtime --timestamp --sign "$IDENTITY" "$SPK/Autoupdate"
    codesign --force --options runtime --timestamp --sign "$IDENTITY" "$SPK/Updater.app"
    codesign --force --options runtime --timestamp --sign "$IDENTITY" "$CONTENTS/Frameworks/Sparkle.framework"
    # 同梱 fieldd（ネスト実行ファイル）も個別に署名 — 公証はこれが無いと弾く
    codesign --force --options runtime \
        --sign "$IDENTITY" "$CONTENTS/Helpers/fieldd"
    codesign --force --options runtime \
        --entitlements "$REPO_ROOT/scripts/Ladyland.entitlements" \
        --sign "$IDENTITY" "$CONTENTS/MacOS/Ladyland"
    codesign --force --options runtime \
        --entitlements "$REPO_ROOT/scripts/Ladyland.entitlements" \
        --sign "$IDENTITY" "$APP"
    codesign --verify --deep --strict --verbose=1 "$APP" 2>&1 | sed 's/^/    /'
else
    echo "==> ad-hoc 署名（Developer ID 未指定、または LADYLAND_SIGN_IDENTITY=-）"
    codesign --force --deep --sign - "$APP" 2>/dev/null
fi

fi # MAS / Developer ID 署名

# Finder / Dock にアイコンを認識させる（キャッシュが古いままだと白いまま）
touch "$APP"

echo "==> できました: $APP"
echo "    version ${SHORT_VERSION} (${BUILD_VERSION}.${BUILD_COMMIT})"

# --------------------------------------------------------------------------
# 配布物（公証 + staple + DMG）
# --------------------------------------------------------------------------
if [ "$MAKE_DIST" = "1" ]; then
    if [ -z "$IDENTITY" ] || [ "$IDENTITY" = "-" ]; then
        echo "配布には Developer ID 署名が必要です（ad-hoc では公証に出せません）" >&2
        exit 1
    fi

    # 資格情報が無いと notarytool は失敗する。**先に確認して手順を出す** —
    # 途中で落ちて「何をすればいいか分からない」状態を作らない
    if ! xcrun notarytool history --keychain-profile "$NOTARY_PROFILE" >/dev/null 2>&1; then
        cat >&2 <<GUIDE

公証の資格情報 "$NOTARY_PROFILE" が未登録です。一度だけ以下を実行してください
（Apple ID とアプリ用パスワードの入力があるため、この scripts では代行しません）:

  xcrun notarytool store-credentials "$NOTARY_PROFILE" \\
      --apple-id <あなたの Apple ID> \\
      --team-id 3EQKG4B352 \\
      --password <アプリ用パスワード>

  ※ アプリ用パスワードは account.apple.com → サインインとセキュリティ →
     アプリ用パスワード で発行します（Apple ID 本体のパスワードではありません）

登録後にもう一度 scripts/build-app.sh --dist を実行してください。
GUIDE
        exit 1
    fi

    ZIP="$DIST/Ladyland-${SHORT_VERSION}.zip"
    echo "==> 公証へ提出（数分かかります）"
    # ditto は署名とシンボリックリンクを保つ。zip コマンドでは壊れる
    ditto -c -k --keepParent "$APP" "$ZIP"
    xcrun notarytool submit "$ZIP" --keychain-profile "$NOTARY_PROFILE" --wait 2>&1 | sed 's/^/    /'

    echo "==> staple（結果をアプリに貼る = 相手がオフラインでも検証が通る）"
    xcrun stapler staple "$APP" 2>&1 | sed 's/^/    /'
    rm -f "$ZIP"

    echo "==> DMG を作る"
    DMG="$DIST/Ladyland-${SHORT_VERSION}.dmg"
    STAGE="$(mktemp -d)/Ladyland"
    mkdir -p "$STAGE"
    cp -R "$APP" "$STAGE/"
    # 「Applications へドラッグ」の見慣れた作法にする
    ln -s /Applications "$STAGE/Applications"
    rm -f "$DMG"
    hdiutil create -volname "Ladyland" -srcfolder "$STAGE" -ov -format UDZO "$DMG" \
        >/dev/null
    rm -rf "$(dirname "$STAGE")"

    # DMG 自体も署名 → 公証 → staple する。中の .app だけでは
    # `spctl -t install` が "no usable signature" で DMG を蹴る（実測 2026-09-12、v0.1.0）
    echo "==> DMG を署名して公証へ提出"
    codesign --sign "$IDENTITY" --timestamp "$DMG" 2>&1 | sed 's/^/    /'
    xcrun notarytool submit "$DMG" --keychain-profile "$NOTARY_PROFILE" --wait 2>&1 | sed 's/^/    /'
    xcrun stapler staple "$DMG" 2>&1 | sed 's/^/    /'
    spctl -a -t install "$DMG" 2>&1 | sed 's/^/    /' || { echo "DMG の検証に失敗" >&2; exit 1; }

    if [ "$PUBLISH" = "1" ]; then
        # 生成対象を今回の DMG だけに絞る。古い dist のアプリが feed に混ざらないようにする。
        FEED_DIR="$(mktemp -d)"
        trap 'rm -rf "$FEED_DIR"' EXIT
        cp "$DMG" "$FEED_DIR/"
        "$SPARKLE_BIN/generate_appcast" --account "$SPARKLE_ACCOUNT" \
            --download-url-prefix "https://github.com/chronista-club/ladyland/releases/download/${RELEASE_TAG}/" \
            --link "https://github.com/chronista-club/ladyland/releases/tag/${RELEASE_TAG}" \
            -o "$DIST/appcast.xml" "$FEED_DIR"
        grep -q 'sparkle:edSignature' "$DIST/appcast.xml" || { echo "appcast に署名がありません" >&2; exit 1; }
        rm -rf "$FEED_DIR"
        trap - EXIT
        echo "==> GitHub Release $RELEASE_TAG へ添付"
        if ! gh release view "$RELEASE_TAG" >/dev/null 2>&1; then
            PRERELEASE=()
            case "$RELEASE_TAG" in *-*) PRERELEASE=(--prerelease) ;; esac
            gh release create "$RELEASE_TAG" --title "$RELEASE_TAG" --generate-notes \
                "${PRERELEASE[@]}" >/dev/null
            echo "    Release を新規作成（notes は自動生成 — 後で整える）"
        fi
        gh release upload "$RELEASE_TAG" "$DMG" "$DIST/appcast.xml" --clobber >/dev/null
        echo "    $(gh release view "$RELEASE_TAG" --json url -q .url)"
    fi

    echo "==> 配布物ができました"
    echo "    $DMG"
    echo "    受け取った人が /Applications に入れればそのまま開けます（警告なし）"
    echo
    echo "    ⚠️ 相手の Mac に AU プラグイン（KORG Gadget 等）が無いと"
    echo "       ラックは空のままです。楽器はこのアプリには同梱されません。"
fi

if [ "$INSTALL" = "1" ]; then
    echo "==> /Applications へ配置"
    rm -rf "/Applications/Ladyland.app"
    cp -R "$APP" "/Applications/Ladyland.app"
    touch "/Applications/Ladyland.app"
    echo "    /Applications/Ladyland.app"
fi

if [ "$RUN" = "1" ]; then
    echo "==> 起動"
    open "$APP"
fi

# --reinstall は **/Applications の方**を開く（dist ではなく、いま入れたもの）
if [ "$REINSTALL" = "1" ]; then
    echo "==> 起動（/Applications/Ladyland.app）"
    open -a Ladyland
fi
