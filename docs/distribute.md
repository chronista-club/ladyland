# Ladyland を他の Mac へ配る

> 対象: **Apple Silicon (arm64) / macOS 15 以降**（mako 裁定 2026-08-02 で Intel は対象外。2026-10-04 に 3D の机のため 14 → 15）

配布は二系統。日常開発の `--reinstall` と Developer ID 直販の `--dist` / `--publish`
では Sparkle を使う。Mac App Store / TestFlight の `--mas` では Sparkle を依存・UI・
バンドル・リンクから外し、更新を App Store に任せる。

## Mac App Store / TestFlight

```bash
scripts/build-app.sh --mas
python3 scripts/test-app-bundle.py --mas
```

`dist/Ladyland.app` を release ビルドする。通常版と同じ出力先を使うため、必要な成果物は
次のビルド前に退避する。`--mas` は `--install` / `--reinstall` / `--run` / `--dist` /
`--publish` と併用できない。lane では `dist` の検査まで行い、インストール・実機起動は lead が担当する。

証明書がない Mac でも Sandbox entitlements 付きの ad-hoc `.app` を作り、ローカル検査後に
終了する。**これは提出用署名でも TestFlight の動作証明でもない**。提出準備は次の順序で行う。

1. Apple Developer の Certificates, Identifiers & Profiles で、macOS の明示 App ID
   `tech.anycreative.ladyland` を登録し、App Store Connect に同じ Bundle ID のアプリを作成する。
2. Xcode の Accounts → Manage Certificates、または Developer サイトで、
   Apple Distribution（旧名 `3rd Party Mac Developer Application`）と
   Mac Installer Distribution（Keychain 上の名前は `3rd Party Mac Developer Installer`）を準備する。
   ビルド Mac の Keychain には証明書と対応する秘密鍵の両方が必要。秘密情報の正本は 1Password に置く。
3. 上記 App ID と Application 証明書に対応する **Mac App Store 配布用 Provisioning Profile** を作成・ダウンロードする。
   `LADYLAND_MAS_PROFILE` にパスを指定するか、`~/.config/ladyland/mas.provisionprofile` に置く。
   profile は署名前に `Contents/embedded.provisionprofile` に入る。期限切れ・App ID 不一致・開発用は拒否する。
   Profile に `com.apple.security.application-groups` があれば、アプリの署名へその値を引き継ぐ。
   無ければ追加しないため、App Group 未設定の Profile でもビルドできる。将来の lnx 共有グループは
   `3EQKG4B352.tech.anycreative.lnx`。グループ登録・Profile への追加と `endpoint.json` 読み取りの実装・実機確認は別途行う。
4. 提出用 pkg を生成する。証明書は Keychain から自動検出するが、複数チームがある場合は明示する。

```bash
LADYLAND_MAS_PROFILE="$HOME/.config/ladyland/mas.provisionprofile" \
LADYLAND_MAS_APP_IDENTITY="Apple Distribution: ANYCREATIVE, K.K. (3EQKG4B352)" \
LADYLAND_MAS_INSTALLER_IDENTITY="3rd Party Mac Developer Installer: ANYCREATIVE, K.K. (3EQKG4B352)" \
  scripts/build-app.sh --mas-pkg
```

`--mas` も三点（アプリ証明書・Installer 証明書・profile）が揃えば
`dist/Ladyland-<version>-mas.pkg` まで作る。`--mas-pkg` は不足時に exit 1、`--mas` は案内して exit 0。
ローカル検証だけを強制する場合は `LADYLAND_MAS_APP_IDENTITY=-` を指定する。
`.pkg` の生成後も自動アップロードはしない。直販の公証・staple・DMG・appcast 作成とは独立している。

Transporter で pkg を追加し、検証してから「デリバリ」を実行する。CLI を使う場合は以下。
`LADYLAND_ASC_PASSWORD` は事前に Keychain に保存したアプリ用パスワードの項目名で、秘密値をコマンドやログに書かない。

```bash
xcrun altool --validate-app -f 'dist/Ladyland-<version>-mas.pkg' -t macos \
  -u 'your-apple-id@example.com' -p '@keychain:LADYLAND_ASC_PASSWORD'
xcrun altool --upload-app -f 'dist/Ladyland-<version>-mas.pkg' -t macos \
  -u 'your-apple-id@example.com' -p '@keychain:LADYLAND_ASC_PASSWORD'
```

App Store Connect の処理が完了したら TestFlight でビルドを選び、テスターへ配布する。
アップロード前に Bundle ID・version・build number を確認し、既存ビルドと重複させない。
`ITSAppUsesNonExemptEncryption=false` は標準暗号（QUIC TLS）のみを使う前提。独自暗号を導入したら再評価する。
手順の一次資料: [Apple のアップロード手順](https://developer.apple.com/help/app-store-connect/manage-builds/upload-builds)、
[Mac の配布パッケージ](https://developer.apple.com/documentation/xcode/packaging-mac-software-for-distribution)。

### Sandbox と AU の実機確認

Field 常駐サーバは外部の `club-field` プロセスに分離されており、`Ladyland.app` 内にヘルパーバイナリは同梱しない。

初回は `temporary-exception.audio-unit-host` を付けて外部 AU をホストする。
例外なしで検証するビルドは以下。署名から例外を取り除き、Info.plist に外部 AU の
`.loadOutOfProcess` を固定するため、Finder 起動にも反映される。

```bash
LADYLAND_AU_OUT_OF_PROCESS=1 scripts/build-app.sh --mas
```

実行時の `LADYLAND_AU_OUT_OF_PROCESS=1` でも外部 AU を切り替えられるが、署名済みの entitlement は変わらない。
内蔵 LadySynth / LadySampler はプロセス内登録のまま保つ。通常版の既定オプションは従来の `[]`。
MAS には `disable-library-validation` を入れない。

自動検査は Sparkle 非同梱・非リンク、SU キー無し、Resources 内の Mach-O 不在、署名と Sandbox 権限を確認する。
TestFlight インストール後の外部 AU・内蔵音源の発音、USB/serial/MIDI、QUIC（`lnx` / `club-field` / `floor-burst`）、
ファイル選択による `.kdl` / `.wav` の読み書き・再起動後の再アクセスは別途実機確認が必要。
審査の受理・AU 例外の承認は、このローカル検査では確認できない。

## 配る側の手順

### 初回だけ: 公証の資格情報を登録

```bash
xcrun notarytool store-credentials "ladyland" \
    --apple-id <Apple ID> \
    --team-id 3EQKG4B352 \
    --password <アプリ用パスワード>
```

**アプリ用パスワード**は account.apple.com → サインインとセキュリティ → アプリ用パスワード
で発行する（Apple ID 本体のパスワードではない）。証明書は
`Developer ID Application: Anycreative Inc. (3EQKG4B352)` を使う — 既に手元にある旧名の証明書。
Apple Developer 上の現在の正式組織名は `ANYCREATIVE, K.K.`、Team ID は同じ `3EQKG4B352`。
旧 Developer ID 証明書の名前はそのまま指定し、MAS 用の新しい証明書と区別する。

### 日常: 自分の Mac へ入れ替える

```bash
scripts/build-app.sh --reinstall   # = VP Chain app:swap
```

ビルド・署名・検証は**稼働中のアプリを止めずに**裏で済ませ、通った後に初めて quit（終了時保存）→
/Applications 差し替え → 起動する。止まるのは最後の数秒だけ。dist が未ビルド・署名不正なら
quit を送らず中止する。止めずに組むだけなら Chain `app:build`。
段だけ叩くときは `scripts/build-app.sh --phase build|verify|swap|launch|preflight-dist|dist`。

### 毎回: 配布物を作る

```bash
scripts/build-app.sh --dist
# → dist/Ladyland-v0.1.0.dmg

scripts/build-app.sh --publish
# → 同じことをして、その tag の GitHub Release に DMG と appcast.xml を添付する
#    （Release が無ければ作る。HEAD が tag の上・作業ツリーが clean・gh 認証済み、が前提）
```

リリースの流れは `release` スキル（nightly → main、tag、GitHub Release）のあとに
`git checkout main && scripts/build-app.sh --publish`。受け取る側は Release ページの
`Ladyland-vX.Y.Z.dmg` を落として /Applications へ入れるだけ。

VP からは R-Peek Chain **`app:dist`**（Preflight → Build & Sign → Verify Bundle → Notarize & DMG）で
`--dist` と同じことをする（Release への添付はしない）。Developer ID と公証の資格はビルドの前に確かめ、公証待ちの数分は detached worker が
抱えるので VP を閉じても止まらない。`--publish` と `--mas` は Chain にしない（手で叩く）。

中でやっていること:

1. release ビルド（arm64）
2. `.app` を組む（Info.plist + AppIcon）
3. **Developer ID 署名 + Hardened Runtime**
4. **公証へ提出して結果を待つ**（数分）
5. **staple** — 結果をアプリ本体に貼る。相手がオフラインでも検証が通る
6. **DMG** — 「Applications へドラッグ」の見慣れた形にする
7. **DMG も署名 → 公証 → staple**（中の .app だけだと Gatekeeper の `-t install` 検証で蹴られる）
8. `--publish` なら **EdDSA 署名付き appcast.xml を生成し、DMG と一緒に添付**

### アプリ内更新（Sparkle 2）

Ladyland メニューの「アップデートを確認…」から公開版を確認できる。
一日一回の定期確認で更新が見つかったときは、フッターに「更新あり」と表示する。
勝手にダイアログを開いたり、ダウンロード・適用・再起動したりはしない。
演奏が終わってから更新を開き、Sparkle の画面で適用を選ぶ。

**v0.3.0 には updater がないため、Sparkle 入りの最初の版だけ手動インストールが必要。**
その次の版からアプリ内更新を使える。配布側は Latest の Release に DMG と `appcast.xml` を
揃えること。`--publish` の代わりに DMG だけを手で添付すると、更新確認が失敗する。

署名鍵の正本は 1Password の **Engineering / ladyland — Sparkle EdDSA signing key** の password。
この Mac には login Keychain の account `ladyland` として取り込み済み。
別のビルド Mac では `swift package resolve`（`ladyland/` 内）で Sparkle を取得した後、
1Password から秘密鍵を権限 600 の一時ファイルへ取り出し、次で取り込む。

```bash
ladyland/.build/artifacts/sparkle/Sparkle/bin/generate_keys --account ladyland -f /path/to/protected-key-file
ladyland/.build/artifacts/sparkle/Sparkle/bin/generate_keys --account ladyland -p
```

取り込み後は一時ファイルを削除する。`-p` が表示する公開鍵と `scripts/build-app.sh` の
`SPARKLE_PUBLIC_KEY` が一致することを確認する。鍵を勝手に再生成しない。
コードには公開鍵だけを置き、秘密鍵をログや共有資料へ載せない。

ビルドした `.app` は起動せずに検査できる（CI でも実行する）。

```bash
scripts/build-app.sh
python3 scripts/test-app-bundle.py
```

## なぜ公証が要るのか

Developer ID で署名しただけでは足りない。ダウンロードや AirDrop で受け取った
ファイルには **quarantine 属性**が付き、Gatekeeper がそれを見て
「開発元を確認できません」で止める。公証は Apple にバイナリを検査させて
「悪意あるものは入っていない」という判定を得る手続きで、staple までやると
その判定がアプリに埋め込まれる。

自分の Mac でビルドして自分で使うだけなら quarantine が付かないので、
署名だけで足りる（`--install` はそれ）。

## 受け取る側へ伝えること

**入れ方**: DMG を開いて Ladyland を Applications へドラッグするだけ。
警告は出ない（公証済みのため）。

**⚠️ 楽器は同梱されていない**: ladyland は **AU プラグインのホスト**であって、
音源そのものは持っていない。相手の Mac に AU 音源（KORG Gadget 等）が
入っていなければ、ラックは空のまま並ぶ。各タイルのメニューから
その Mac にインストール済みの AU を選んでもらう形になる。

**必要な機材**（無くても起動はする）:

| 機材 | 無いとどうなるか |
|---|---|
| KORG Keystage | 鍵盤演奏とノブ操作ができない（GUI とキーボードだけで一応触れる） |
| AKAI LPD8 mk2 | パッド演奏と LED フィードバックが無い |
| AU 音源 | ラックが空のまま（一番効く前提） |

**データの置き場所**（アンインストールしたいとき）:

```
~/Library/Application Support/ladyland/
    ladyland.sqlite   ラック構成と音色
    window.kdl        ウィンドウ位置・表示モード・レンズ姿勢（旧 window.json から自動移行）
    thumbnails/       プラグインの顔
```

## バージョン

`CFBundleVersion` は git のコミット数（Sparkle の比較用）。短縮ハッシュは `LadylandCommit`。
`CFBundleShortVersionString` は直近の git タグから `v` を除いた版（無ければ `0.1.0`）。
配布のたびにタグを切ると、相手に「どれを渡したか」が伝わる。
