//! Workspace 所持のセッション録音（`Workspaces/<slug>/Sessions/`、design/22 §4）— 一覧・メニュー・取り込み。

import Foundation

enum SessionScanner {
    /// `Sessions/` 直下 + 1 階層下（`Sessions/sess_20260923/`）。フォルダ名は `BounceEntry.workspace` に入る
    static func scan(_ directory: URL, limit: Int = 50) -> [BounceEntry] {
        BounceScanner.scan(directory, limit: limit)
    }
}

/// Finger Sampler 50 上段の音源メニュー: この Workspace のセッション / Bounces ▸ / 取り込み…
enum SessionSourceMenu {
    static func items(
        language: AppLanguage, sessions: [BounceEntry], bounces: [BounceEntry],
        onLoad: @escaping @MainActor (URL) -> Void, onImport: @escaping @MainActor () -> Void
    ) -> [PopUpMenuItem] {
        func files(_ entries: [BounceEntry]) -> [PopUpMenuItem] {
            entries
                .sorted { $0.url.lastPathComponent.localizedStandardCompare($1.url.lastPathComponent) == .orderedAscending }
                .map { entry in
                    .action(entry.url.deletingPathExtension().lastPathComponent) { onLoad(entry.url) }
                }
        }
        var items: [PopUpMenuItem] = [
            .label(language.text("Workspace Sessions", "この Workspace のセッション", "Workspace-Sessions")),
        ]
        if sessions.isEmpty {
            items.append(.label(language.text("No recordings yet", "録音がありません", "Keine Aufnahmen")))
        }
        // フォルダは新しい順（スキャン結果に最初に出てくる順）、中のファイルは名前順
        var folders: [String] = []
        for case let folder? in sessions.map(\.workspace) where !folders.contains(folder) { folders.append(folder) }
        items += folders.map { folder in .submenu(folder, files(sessions.filter { $0.workspace == folder })) }
        items += files(sessions.filter { $0.workspace == nil })

        let bounceItems: [PopUpMenuItem] = bounces.isEmpty
            ? [.label(language.text("No recordings in ~/Music/Ladyland/Bounces",
                                    "~/Music/Ladyland/Bounces に録音がありません",
                                    "Keine Aufnahmen in ~/Music/Ladyland/Bounces"))]
            : bounces.map { entry in .action(entry.title) { onLoad(entry.url) } }
        items += [
            .separator,
            .submenu("Bounces", bounceItems),
            .separator,
            .action(language.text("Import Session to Workspace…", "セッションを Workspace に取り込む…",
                                  "Session in Workspace importieren …"), perform: onImport),
        ]
        return items
    }
}

enum SessionImporter {
    /// 音声ファイルを `directory` 直下へコピーし、コピー先を返す。既に `directory` の中にあるファイルはそのまま返す。
    /// 同名があれば `名前 2.wav` … と連番にする（上書きしない）。
    /// ⚠️ 1GB 級のコピーなので main の外で呼ぶ
    static func importFile(_ source: URL, into directory: URL) throws -> URL {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let root = directory.resolvingSymlinksInPath().standardizedFileURL.pathComponents
        if source.resolvingSymlinksInPath().standardizedFileURL.pathComponents.starts(with: root) { return source }

        // 隠しファイルへ写し終えてから名前を付ける（途中のファイルが一覧に出ない・失敗しても残らない）
        let partial = directory.appendingPathComponent(".import-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: partial) }
        try fm.copyItem(at: source, to: partial)

        let base = source.deletingPathExtension().lastPathComponent
        var index = 1
        while true {
            let name = index == 1 ? base : "\(base) \(index)"
            let target = directory.appendingPathComponent(name).appendingPathExtension(source.pathExtension)
            do {
                try fm.moveItem(at: partial, to: target)  // 同名があれば失敗する = 上書きしない
                return target
            } catch CocoaError.fileWriteFileExists {
                index += 1
            }
        }
    }
}
