//! Workspace ごとのファイル置き場（design/22）。
//!
//! - Story: `<supportDirectory>/stories/<slug>.kdl`
//! - Master WAV Bounce: `~/Music/Ladyland/Bounces/<slug>/`（Bounces は全 Workspace から横断で見える）
//! - Finger Sampler 50 の切り出し・バウンス: `~/Music/Ladyland/Workspaces/<slug>/Samples/`
//! - Workspace 所持のセッション録音: `~/Music/Ladyland/Workspaces/<slug>/Sessions/`
//!
//! 鍵は **不変の slug**（`WorkspaceRecord.slug`）。表示名を変えてもフォルダは動かない。

import Foundation

enum WorkspacePaths {
    static let storiesFolder = "stories"

    /// `~/Music/Ladyland`
    static var musicRoot: URL {
        (FileManager.default.urls(for: .musicDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory)
            .appendingPathComponent("Ladyland", isDirectory: true)
    }

    static func storyURL(slug: String, supportDirectory: URL) -> URL {
        supportDirectory
            .appendingPathComponent(storiesFolder, isDirectory: true)
            .appendingPathComponent(slug)
            .appendingPathExtension("kdl")
    }

    /// `~/Music/Ladyland/Bounces/<slug>/`
    static func bouncesDirectory(slug: String, root: URL = musicRoot) -> URL {
        root.appendingPathComponent("Bounces", isDirectory: true)
            .appendingPathComponent(slug, isDirectory: true)
    }

    /// `~/Music/Ladyland/Workspaces/<slug>/Samples/`
    static func samplesDirectory(slug: String, root: URL = musicRoot) -> URL {
        root.appendingPathComponent("Workspaces", isDirectory: true)
            .appendingPathComponent(slug, isDirectory: true)
            .appendingPathComponent("Samples", isDirectory: true)
    }

    /// `~/Music/Ladyland/Workspaces/<slug>/Sessions/`（直下 + 1 階層下のセッションフォルダ）
    static func sessionsDirectory(slug: String, root: URL = musicRoot) -> URL {
        root.appendingPathComponent("Workspaces", isDirectory: true)
            .appendingPathComponent(slug, isDirectory: true)
            .appendingPathComponent("Sessions", isDirectory: true)
    }

    /// 旧ルート直下の `story.kdl` を archived-studio の Story へ引き継ぐ（1 度きり。元ファイルは残す）。
    /// - Returns: コピーしたら true
    @discardableResult
    static func migrateLegacyStory(supportDirectory: URL, archivedSlug: String) -> Bool {
        let legacy = supportDirectory.appendingPathComponent("story.kdl")
        let target = storyURL(slug: archivedSlug, supportDirectory: supportDirectory)
        let fm = FileManager.default
        guard fm.fileExists(atPath: legacy.path), !fm.fileExists(atPath: target.path) else { return false }
        do {
            try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.copyItem(at: legacy, to: target)
            NSLog("story.kdl → stories/%@.kdl に引き継ぎました", archivedSlug)
            return true
        } catch {
            NSLog("story.kdl の引き継ぎに失敗: %@", String(describing: error))
            return false
        }
    }
}

/// `Bounces` メニューの 1 行（セッション録音）。サブフォルダ由来なら録った Workspace のラベル付き
struct BounceEntry: Equatable, Hashable, Sendable {
    let url: URL
    /// 録った Workspace の slug（Bounces 直下の旧ファイルは nil）
    let workspace: String?
    let modified: Date

    var title: String {
        let name = url.deletingPathExtension().lastPathComponent
        guard let workspace else { return name }
        return "[\(workspace)] \(name)"
    }
}

enum BounceScanner {
    static let audioExtensions: Set<String> = ["wav", "aif", "aiff", "caf"]

    /// `Bounces/` 直下 + 1 階層下（`Bounces/<slug>/`）を横断して新しい順に並べる
    static func scan(_ directory: URL, limit: Int = 30) -> [BounceEntry] {
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.contentModificationDateKey, .isDirectoryKey]
        func modified(_ url: URL) -> Date {
            (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
        }
        func isAudio(_ url: URL) -> Bool { audioExtensions.contains(url.pathExtension.lowercased()) }

        var entries: [BounceEntry] = []
        let top = (try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: keys,
                                               options: [.skipsHiddenFiles])) ?? []
        for url in top {
            let isDirectory = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            if isDirectory {
                let inner = (try? fm.contentsOfDirectory(at: url, includingPropertiesForKeys: keys,
                                                         options: [.skipsHiddenFiles])) ?? []
                for file in inner where isAudio(file) {
                    entries.append(BounceEntry(url: file, workspace: url.lastPathComponent, modified: modified(file)))
                }
            } else if isAudio(url) {
                entries.append(BounceEntry(url: url, workspace: nil, modified: modified(url)))
            }
        }
        return Array(entries.sorted { $0.modified > $1.modified }.prefix(limit))
    }
}
