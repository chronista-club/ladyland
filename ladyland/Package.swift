// swift-tools-version: 6.0

import PackageDescription
import Foundation

let appStore = ProcessInfo.processInfo.environment["LADYLAND_APP_STORE"] == "1"
let distributionSettings: [SwiftSetting] = appStore ? [.define("LADYLAND_APP_STORE")] : []

// Lady Red の Rust 核。`swift build` の前に scripts/build-rust-dsp.sh が .a を作る。
// 相対パスだと `swift test --package-path ladyland` で外れるので、この場所から組み立てる
let packageDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().path

let package = Package(
    name: "ladyland",
    platforms: [
        // macOS 15 — 3D の机（RealityKit の RealityView / 部品を掴むジェスチャ）が
        // macOS 15 から（2026-10-04）
        .macOS(.v15)
    ],
    dependencies: [
        // lnx Plug & Identify（USB "Finger Drum Pad" → profileID "fgdp" / model "FGDP-50"）入りの commit を指定（club-unison と同じ revision ピン）。
        .package(url: "https://github.com/chronista-club/lnx.git", revision: "47c429dd0ad6be0bdd3640afbabd02a84500e954"),
        // creo-ui デザインシステム（Creo エコシステム共通の視覚言語）。
        // GitHub URL 参照はルートに Package.swift が無いため未対応 — 艦隊の
        // 「path 依存で共有」パターン（cortex ↔ lnx-gear と同型）
        .package(path: "../../creo-ui/packages/swift"),
        // Field (UnisonSync) と LnxClient が共有する club-unison（v2.6.0 タグ発行までは PR #153 マージ commit を指定）。
        .package(url: "https://github.com/chronista-club/club-unison.git", revision: "a0f4e929317c38b82ba52f96b9acffb909c05945"),
        // 永続化の SSOT（mako 裁定 2026-08-02「GRDB 導入しよう。ここが SSOT」）。
        // SQLite ツールキット — 接続を直接触らせない設計（DatabaseQueue が
        // 書き込みを直列化）なので、競合を「解決」せず存在させない構造に載る
        .package(url: "https://github.com/groue/GRDB.swift.git", from: "7.0.0")
    ] + (appStore ? [] : [.package(url: "https://github.com/sparkle-project/Sparkle", from: "2.10.0")]),
    targets: [
        .target(
            name: "BuiltinDSP", publicHeadersPath: "include",
            linkerSettings: [.unsafeFlags(["-L\(packageDir)/rust-dsp/target/release", "-llady_red_dsp"])]),
        .target(name: "StoryKit", swiftSettings: [.swiftLanguageMode(.v5)]),
        // LPD8 mk2 SysEx の純粋層 + CoreMIDI 送信（design/06 §8）。
        // 本体 Ladyland と RigBench の両方から使う共有ライブラリ
        .target(
            name: "Lpd8Kit",
            path: "Sources/Lpd8Kit",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        // ROTO-CONTROL SysEx の純粋層（docs/roto-control/protocol.md）。
        // 本体の RotoService と RigBench の roto-probe が共有する
        .target(
            name: "RotoKit",
            path: "Sources/RotoKit",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        // Keystage SysEx の純粋層（docs/keystage/README.md）。
        // Scene / Global の Dump 経由でしか Arp・Chord 設定に触れないため、
        // 7bit ⇄ 8bit の詰め替えとオフセット定義をここに閉じ込める
        .target(
            name: "KeystageKit",
            path: "Sources/KeystageKit",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        .executableTarget(
            name: "Ladyland",
            dependencies: [
                "BuiltinDSP",
                "StoryKit",
                "Lpd8Kit",
                "RotoKit",
                "KeystageKit",
                .product(name: "LnxClient", package: "lnx"),
                .product(name: "CreoUI", package: "swift"),
                .product(name: "UnisonClient", package: "club-unison"),
                .product(name: "GRDB", package: "GRDB.swift")
            ] + (appStore ? [] : [.product(name: "Sparkle", package: "Sparkle")]),
            path: "Sources/Ladyland",
            swiftSettings: [
                // Swift Testing の swift test 統合には tools 6.0 が必要。
                // 言語モードは v5 に留め、strict concurrency への移行は別途判断する
                .swiftLanguageMode(.v5)
            ] + distributionSettings
        ),
        // 機材測定ベンチ集（本体とは独立、8/8 本番には不使用）。
        // cortex の rigcheck の Swift 側相棒 — swift run RigBench で一覧
        .executableTarget(
            name: "RigBench",
            dependencies: ["StoryKit", "Lpd8Kit", "RotoKit", "KeystageKit"],
            path: "Sources/RigBench",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        .testTarget(
            name: "LadylandTests",
            dependencies: [
                "Ladyland", "StoryKit", "Lpd8Kit", "KeystageKit", "RigBench",
                .product(name: "GRDB", package: "GRDB.swift"),
            ],
            path: "Tests/LadylandTests",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ] + distributionSettings
        ),
    ],
    cxxLanguageStandard: .cxx17
)
