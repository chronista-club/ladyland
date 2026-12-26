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
#   scripts/build-app.sh --reinstall  # 開発の輪: ビルド → 検証 → 終了 → 差し替え → 起動
#
#   scripts/build-app.sh --phase <build|verify|swap|launch|preflight-dist|dist>
#     1 段だけ実行する（VP Chains app:build / app:swap / app:dist が段ごとに呼ぶ）。
#     他のモード引数とは併用できない。
#
# 隔離テスト用の差し替え先（scripts/test-app-chains.py が使う）:
#   LADYLAND_DIST_DIR          既定 ./dist
#   LADYLAND_INSTALL_APP_PATH  既定 /Applications/Ladyland.app
#
# --publish は **HEAD が tag の上にあるとき**だけ通す（`git describe --exact-match`）。
# tag の無いビルドを tag の名前で配ると「どの版か」が追えなくなる。Release が
# 無ければ作る（`-` を含む tag は pre-release）。既存の asset は --clobber で差し替え。
#
# --reinstall は「今動いているのを正しく終わらせてから入れ替える」ための道。
# 止めるのは**ビルドと検証が済んだ後**（swap 段）だけ — 無音は最後の数秒に収める。
# 壊れた / 未ビルドの dist では、稼働中のアプリに quit すら送らない。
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
DIST="${LADYLAND_DIST_DIR:-$REPO_ROOT/dist}"
case "$DIST" in /*) ;; *) DIST="$PWD/$DIST" ;; esac
INSTALL_APP="${LADYLAND_INSTALL_APP_PATH:-/Applications/Ladyland.app}"
NOTARY_PROFILE="${LADYLAND_NOTARY_PROFILE:-ladyland}"
SPARKLE_BIN="$PACKAGE_DIR/.build/artifacts/sparkle/Sparkle/bin"
SPARKLE_ACCOUNT="ladyland"
# 秘密鍵の正本は 1Password（Engineering）。ビルド Mac は login Keychain に取り込む。
SPARKLE_PUBLIC_KEY="ZZoBmytC4vFPIV5Od+PLOFVX0bdp5pBOVTGVsDbxkvc="
FEED_URL="https://github.com/chronista-club/ladyland/releases/latest/download/appcast.xml"

# dist の実パス（ps が返すのは symlink を解いたパス — dist で走るアプリの照合に使う）
set_dist_paths() {
    if [ -d "$DIST" ]; then DIST="$(cd -P "$DIST" && pwd)"; fi
    APP="$DIST/Ladyland.app"
}
set_dist_paths

INSTALL=0
RUN=0
MAKE_DIST=0
PUBLISH=0
REINSTALL=0
MAS=0
MAS_PKG=0
PHASE=""
while [ $# -gt 0 ]; do
    case "$1" in
        --mas) MAS=1 ;;
        --mas-pkg) MAS=1; MAS_PKG=1 ;;
        --install) INSTALL=1 ;;
        --run) RUN=1 ;;
        --dist) MAKE_DIST=1 ;;
        --publish) PUBLISH=1; MAKE_DIST=1 ;;
        --reinstall) REINSTALL=1; INSTALL=1 ;;
        --phase)
            [ $# -ge 2 ] && [ -n "$2" ] || { echo "--phase には段の名前が要ります" >&2; exit 2; }
            PHASE="$2"; shift ;;
        *) echo "不明な引数: $1" >&2; exit 2 ;;
    esac
    shift
done

if [ -n "$PHASE" ]; then
    if [ "$MAS" = "1" ] || [ "$MAKE_DIST" = "1" ] || [ "$INSTALL" = "1" ] || [ "$RUN" = "1" ]; then
        echo "--phase は --reinstall / --install / --run / --dist / --publish / --mas / --mas-pkg と併用できません" >&2
        exit 2
    fi
    case "$PHASE" in
        build|verify|swap|launch|preflight-dist|dist) ;;
        *) echo "不明な --phase: $PHASE（build / verify / swap / launch / preflight-dist / dist）" >&2; exit 2 ;;
    esac
fi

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

# --------------------------------------------------------------------------
# 共通部品
# --------------------------------------------------------------------------

# 走っている Ladyland の .app パスを 1 行ずつ。$1 を渡すとそのバンドルだけ
running_bundles() {
    local only="${1:-}" pid bundle
    { pgrep -x Ladyland || true; } | while read -r pid; do
        bundle=$(ps -p "$pid" -o command= | sed 's|/Contents/MacOS/Ladyland$||')
        [ -n "$bundle" ] || continue
        if [ -z "$only" ] || [ "$bundle" = "$only" ]; then echo "$bundle"; fi
    done
}

# 走っている Ladyland を**正しく**終わらせる（$1 を渡すとそのバンドルだけ）。
# ⚠️ dist と /Applications の同名バンドルが併存すると、名前指定の quit は
# **片方にしか届かない**（二重起動の実例 2026-08-12 — MIDI とシリアルを
# 取り合う）。プロセスごとにバンドルパスへ向けて quit する
quit_ladyland() {
    local only="${1:-}" bundles bundle
    bundles="$(running_bundles "$only")"
    [ -n "$bundles" ] || return 0
    echo "==> 動いている Ladyland を終了（終了時保存を走らせる）"
    while read -r bundle; do
        osascript -e "tell application \"$bundle\" to quit" 2>/dev/null || true
    done <<< "$bundles"
    # 保存が要るので気長に待つ。ただし無限には待たない
    for _ in $(seq 1 40); do
        [ -n "$(running_bundles "$only")" ] || break
        sleep 0.5
    done
    if [ -n "$(running_bundles "$only")" ]; then
        echo "⚠️ 20 秒待っても終了しません。走っている .app を置き換えると壊れるので中止します。" >&2
        echo "   手で ⌘Q してから、もう一度実行してください。" >&2
        exit 1
    fi
    echo "    終了を確認"
}

# 中身の揃ったバンドルか（未ビルド / 組みかけの dist を先へ流さない）
require_bundle() {
    if [ ! -f "$1/Contents/Info.plist" ] || [ ! -x "$1/Contents/MacOS/Ladyland" ]; then
        echo "バンドルがありません（未ビルドか組みかけ）: $1" >&2
        echo "  先に scripts/build-app.sh --phase build を実行してください" >&2
        exit 1
    fi
}

# バージョンは git から採る（タグが無ければコミット数 + 短縮ハッシュ）
compute_version() {
    SHORT_VERSION="$(git -C "$REPO_ROOT" describe --tags --abbrev=0 2>/dev/null || echo "0.1.0")"
    # Sparkle の版比較には単調増加する整数を使う。commit は別のキーへ。
    BUILD_VERSION="$(git -C "$REPO_ROOT" rev-list --count HEAD)"
    BUILD_COMMIT="$(git -C "$REPO_ROOT" rev-parse --short HEAD)"
}

resolve_identity() {
    IDENTITY="${LADYLAND_SIGN_IDENTITY:-$(security find-identity -v -p codesigning 2>/dev/null \
        | sed -nE '/"Developer ID Application:/s/.*"(.*)"/\1/p' | head -1)}"
}

# --------------------------------------------------------------------------
# 段: build — dist/Ladyland.app を組んで署名する（/Applications の方には触れない）
# --------------------------------------------------------------------------
phase_build() {
    compute_version
    echo "==> release ビルド"
    "$REPO_ROOT/scripts/build-rust-dsp.sh"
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

    # 組み立てと署名はステージングで行い、仕上がってから dist へ入れ替える
    # （途中で落ちても前回の dist/Ladyland.app は壊れない）
    mkdir -p "$DIST"
    set_dist_paths
    local staging="$DIST/.staging"
    local stage_app="$staging/Ladyland.app"
    local contents="$stage_app/Contents"
    echo "==> バンドルを組む"
    rm -rf "$staging"
    mkdir -p "$contents/MacOS" "$contents/Resources" "$contents/Frameworks"
    cp "$BINARY" "$contents/MacOS/Ladyland"
    if [ "$MAS" = "0" ]; then
        ditto "$BIN_DIR/Sparkle.framework" "$contents/Frameworks/Sparkle.framework"
        install_name_tool -add_rpath "@executable_path/../Frameworks" "$contents/MacOS/Ladyland"
    fi

    echo "==> AppIcon を生成"
    local iconset
    iconset="$(mktemp -d)/Ladyland.iconset"
    swift "$REPO_ROOT/scripts/make-appicon.swift" "$iconset" "$REPO_ROOT/assets/brand/source.svg" >/dev/null
    iconutil -c icns "$iconset" -o "$contents/Resources/AppIcon.icns"

    cat > "$contents/Info.plist" <<PLIST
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
        /usr/libexec/PlistBuddy -c 'Add :ITSAppUsesNonExemptEncryption bool false' "$contents/Info.plist"
        AU_OUT_OF_PROCESS=false
        if [ "${LADYLAND_AU_OUT_OF_PROCESS:-0}" = "1" ]; then AU_OUT_OF_PROCESS=true; fi
        /usr/libexec/PlistBuddy -c "Add :LadylandAUOutOfProcess bool $AU_OUT_OF_PROCESS" "$contents/Info.plist"
        /usr/libexec/PlistBuddy -c 'Add :NSMicrophoneUsageDescription string Ladyland uses audio input for live performance.' "$contents/Info.plist"
        /usr/libexec/PlistBuddy -c 'Add :NSLocalNetworkUsageDescription string Ladyland connects to your local MIDI and performance services.' "$contents/Info.plist"
    else
        /usr/libexec/PlistBuddy -c "Add :SUFeedURL string $FEED_URL" "$contents/Info.plist"
        /usr/libexec/PlistBuddy -c "Add :SUPublicEDKey string $SPARKLE_PUBLIC_KEY" "$contents/Info.plist"
        /usr/libexec/PlistBuddy -c 'Add :SUEnableAutomaticChecks bool true' "$contents/Info.plist"
        /usr/libexec/PlistBuddy -c 'Add :SUScheduledCheckInterval integer 86400' "$contents/Info.plist"
        /usr/libexec/PlistBuddy -c 'Add :SUAllowsAutomaticUpdates bool false' "$contents/Info.plist"
        /usr/libexec/PlistBuddy -c 'Add :SUAutomaticallyUpdate bool false' "$contents/Info.plist"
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
            cp "$MAS_PROFILE" "$contents/embedded.provisionprofile"
        fi
        echo "==> MAS 署名: $IDENTITY"
        codesign --force --sign "$IDENTITY" --entitlements "$MAS_TEMP/app.entitlements" "$stage_app"
    else
        resolve_identity
        if [ -n "$IDENTITY" ] && [ "$IDENTITY" != "-" ]; then
            echo "==> Developer ID で署名 + Hardened Runtime"
            echo "    $IDENTITY"
            # Sparkle のネストした実行ファイルを内側から署名。Downloader の entitlements は保持。
            local spk="$contents/Frameworks/Sparkle.framework/Versions/B"
            codesign --force --options runtime --timestamp --sign "$IDENTITY" "$spk/XPCServices/Installer.xpc"
            codesign --force --options runtime --timestamp --sign "$IDENTITY" --preserve-metadata=entitlements "$spk/XPCServices/Downloader.xpc"
            codesign --force --options runtime --timestamp --sign "$IDENTITY" "$spk/Autoupdate"
            codesign --force --options runtime --timestamp --sign "$IDENTITY" "$spk/Updater.app"
            codesign --force --options runtime --timestamp --sign "$IDENTITY" "$contents/Frameworks/Sparkle.framework"
            codesign --force --options runtime \
                --entitlements "$REPO_ROOT/scripts/Ladyland.entitlements" \
                --sign "$IDENTITY" "$contents/MacOS/Ladyland"
            codesign --force --options runtime \
                --entitlements "$REPO_ROOT/scripts/Ladyland.entitlements" \
                --sign "$IDENTITY" "$stage_app"
        else
            echo "==> ad-hoc 署名（Developer ID 未指定、または LADYLAND_SIGN_IDENTITY=-）"
            codesign --force --deep --sign - "$stage_app" 2>/dev/null
        fi
    fi

    # dist の方が過去の --run で走っていたら、それだけ終わらせてから入れ替える
    # （走っている .app を rm すると壊す）。/Applications の方は止めない
    quit_ladyland "$APP"
    rm -rf "$APP"
    mv "$stage_app" "$APP"
    rmdir "$staging"
    # Finder / Dock にアイコンを認識させる（キャッシュが古いままだと白いまま）
    touch "$APP"
    codesign --verify --deep --strict --verbose=1 "$APP" 2>&1 | sed 's/^/    /'

    if [ "$MAS" = "1" ]; then
        build_mas_pkg
    fi

    echo "==> できました: $APP"
    echo "    version ${SHORT_VERSION} (${BUILD_VERSION}.${BUILD_COMMIT})"
}

build_mas_pkg() {
    python3 "$REPO_ROOT/scripts/test-app-bundle.py" --mas --app "$APP"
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
}

# --------------------------------------------------------------------------
# 段: verify — 組んだバンドルの署名と更新ポリシー（アプリは起動しない）
# --------------------------------------------------------------------------
phase_verify() {
    require_bundle "$APP"
    echo "==> バンドル検証: $APP"
    codesign --verify --deep --strict --verbose=1 "$APP" 2>&1 | sed 's/^/    /'
    python3 "$REPO_ROOT/scripts/test-app-bundle.py" --app "$APP"
}

# --------------------------------------------------------------------------
# 段: swap — 検証済みの dist を確かめてから初めて止め、配置先を差し替える
# --------------------------------------------------------------------------
phase_swap() {
    # ⚠️ 稼働中のアプリに触れる前に dist を確かめる。壊れた dist で道連れにしない
    require_bundle "$APP"
    if ! codesign --verify --deep --strict "$APP" 2>/dev/null; then
        echo "署名の検証に失敗: $APP — 差し替えを中止します（稼働中のアプリには触れていません）" >&2
        exit 1
    fi
    # 先に配置先の隣へ複製しておく（止めている時間を短くし、複製の失敗で配置先を失わない）
    SWAP_INCOMING="$(dirname "$INSTALL_APP")/.$(basename "$INSTALL_APP").incoming"
    mkdir -p "$(dirname "$INSTALL_APP")"
    rm -rf "$SWAP_INCOMING"
    trap 'rm -rf "$SWAP_INCOMING"' EXIT
    cp -R "$APP" "$SWAP_INCOMING"

    quit_ladyland

    echo "==> 配置: $INSTALL_APP"
    # 旧版は消す前に横へ退く（中断されても配置先が空にならない — 戻すのは mv 1 回）
    local previous
    previous="$(dirname "$INSTALL_APP")/.$(basename "$INSTALL_APP").previous"
    rm -rf "$previous"
    if [ -e "$INSTALL_APP" ]; then mv "$INSTALL_APP" "$previous"; fi
    mv "$SWAP_INCOMING" "$INSTALL_APP"
    trap - EXIT
    rm -rf "$previous"
    touch "$INSTALL_APP"
}

# --------------------------------------------------------------------------
# 段: launch — 配置先を**パスで**開く（-a Ladyland だと dist の方を開くことがある）
# --------------------------------------------------------------------------
phase_launch() {
    if [ ! -d "$INSTALL_APP" ]; then
        echo "起動するアプリがありません: $INSTALL_APP" >&2
        exit 1
    fi
    echo "==> 起動（$INSTALL_APP）"
    open "$INSTALL_APP"
}

# --------------------------------------------------------------------------
# 段: preflight-dist — 署名と公証の資格を**ビルドの前に**確かめる
# --------------------------------------------------------------------------
DIST_PREFLIGHT_DONE=0
phase_preflight_dist() {
    [ "$DIST_PREFLIGHT_DONE" = "0" ] || return 0
    resolve_identity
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
    DIST_PREFLIGHT_DONE=1
}

# --------------------------------------------------------------------------
# 段: dist — 配布物（公証 + staple + DMG）。--publish なら Release へ添付
# --------------------------------------------------------------------------
phase_dist() {
    require_bundle "$APP"
    # ad-hoc のバンドルを公証へ送らない（送る前に止める）
    local signature
    signature="$(codesign -dv --verbose=2 "$APP" 2>&1 || true)"
    case "$signature" in
        *"Authority=Developer ID Application:"*) ;;
        *)
            echo "$APP は Developer ID で署名されていません（ad-hoc では公証に出せません）" >&2
            echo "  Developer ID を用意して scripts/build-app.sh --phase build からやり直してください" >&2
            exit 1 ;;
    esac
    phase_preflight_dist
    compute_version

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
}

# --------------------------------------------------------------------------
# 実行
# --------------------------------------------------------------------------
case "$PHASE" in
    build) phase_build; exit 0 ;;
    verify) phase_verify; exit 0 ;;
    swap) phase_swap; exit 0 ;;
    launch) phase_launch; exit 0 ;;
    preflight-dist) phase_preflight_dist; exit 0 ;;
    dist) phase_dist; exit 0 ;;
esac

# 従来の 1 コマンド（段を順に呼ぶ）
if [ "$MAKE_DIST" = "1" ]; then
    phase_preflight_dist
fi
phase_build
if [ "$MAKE_DIST" = "1" ]; then
    phase_dist
fi

if [ "$REINSTALL" = "1" ]; then
    # 止めるのは検証まで済んでから — 無音は最後の数秒だけ
    phase_verify
    phase_swap
elif [ "$INSTALL" = "1" ]; then
    echo "==> 配置: $INSTALL_APP"
    rm -rf "$INSTALL_APP"
    cp -R "$APP" "$INSTALL_APP"
    touch "$INSTALL_APP"
    echo "    $INSTALL_APP"
fi

if [ "$RUN" = "1" ]; then
    echo "==> 起動"
    open "$APP"
fi

# --reinstall は **配置先の方**を開く（dist ではなく、いま入れたもの）
if [ "$REINSTALL" = "1" ]; then
    phase_launch
fi
