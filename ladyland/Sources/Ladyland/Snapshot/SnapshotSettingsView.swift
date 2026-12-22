//! スナップショットタブ — 書き出しと**部分ロード**の UI
//! （mako 要望 2026-08-02）。
//!
//! 書き出しは 1 クリック。読み込みは**必ず中身を見せてから選ばせる** —
//! 「開いた瞬間に全部入れ替わる」を作らない（ライブ機材で一番怖い操作）。

import AppKit
import CreoUI
import SwiftUI

struct SnapshotSettingsView: View {
    @Environment(\.appLanguage) private var language
    @Environment(\.creoTheme) private var theme
    @EnvironmentObject private var appState: AppState
    var isPerformanceLocked: Bool = false

    @State private var loaded: LlDataSnapshot?
    @State private var loadedURL: URL?
    @State private var selection: Set<Int> = []
    @State private var includeGlobals = false
    @State private var includeBlobs = true
    @State private var message: AppCopy?
    @State private var isError = false

    var body: some View {
        VStack(alignment: .leading, spacing: CreoUITokens.spacingM) {
            Text(language.text("Export", "書き出し", "Exportieren"))
                .font(LadylandFont.deskHeading)
                .foregroundColor(theme.textPrimary)

            HStack {
                Button(language.text("Export Snapshot…", "スナップショットを書き出す…", "Snapshot exportieren …"), action: exportSnapshot)
                Toggle(language.text("Include Patches", "音色を含める", "Sounds einbeziehen"), isOn: $includeBlobs)
                    .toggleStyle(.checkbox)
            }
            Text(
                language.text(
                    "Export current Tracks, levels, assignments and drafts to `lldata-snapshot-{date}.kdl`.",
                    "いまの席・音量・割当・棚を `lldata-snapshot-{日付}.kdl` に書き出します。",
                    "Aktuelle Tracks, Pegel, Zuweisungen und Entwürfe nach `lldata-snapshot-{Datum}.kdl` exportieren."
                )
                    + language.text(
                        "Include patches for a complete portable copy. A structure-only export is smaller and easier to diff.",
                        "音色を含めると持ち出せる完全な控えに、外すと構造だけの軽いファイル（差分向き）になります。",
                        "Mit Sounds entsteht eine vollständige, portable Kopie. Ein Export nur der Struktur ist kleiner und leichter zu vergleichen."
                    )
            )
            .font(LadylandFont.deskCaption)
            .foregroundColor(theme.textTertiary)
            .fixedSize(horizontal: false, vertical: true)

            Divider()

            Text(language.text("Selective Import", "読み込み（部分ロード）", "Selektiver Import"))
                .font(LadylandFont.deskHeading)
                .foregroundColor(theme.textPrimary)

            if isPerformanceLocked {
                Label(
                    language.text(
                        "Snapshot import is locked in Play stage — switch to Compose or Produce to replace Tracks.",
                        "Play 中は本番音源保護のため読み込み（差し替え）をロックしています（Compose / Produce で実行）",
                        "Snapshot-Import ist auf der Play-Bühne gesperrt — auf Compose oder Produce wechseln."
                    ),
                    systemImage: "lock.fill"
                )
                .font(LadylandFont.deskCaption)
                .foregroundColor(theme.semanticSuccessText)
            }

            HStack {
                Button(language.text("Choose File…", "ファイルを選ぶ…", "Datei auswählen …"), action: openSnapshot)
                    .disabled(isPerformanceLocked)
                if let loadedURL {
                    Text(loadedURL.lastPathComponent)
                        .font(LadylandFont.deskCaption)
                        .foregroundColor(theme.textSecondary)
                }
            }

            if let loaded {
                Text(language.text(
                    "Select the Tracks to replace.",
                    "入れたい席にチェックを付けてください（チェックした席だけが入れ替わります）",
                    "Tracks auswählen, die ersetzt werden sollen."
                ))
                    .font(LadylandFont.deskCaption)
                    .foregroundColor(theme.textTertiary)

                List {
                    ForEach(loaded.contents, id: \.index) { item in
                        Toggle(isOn: binding(for: item.index)) {
                            HStack(spacing: CreoUITokens.spacingS) {
                                Text("\(item.index + 1)")
                                    .font(LadylandFont.deskBody.monospacedDigit())
                                    .foregroundColor(theme.textTertiary)
                                    .frame(width: 28, alignment: .trailing)
                                Text(item.name)
                                if !item.hasState {
                                    Text(language.text("No Patch", "音色なし", "Kein Sound"))
                                        .font(LadylandFont.deskCaption)
                                        .foregroundColor(theme.semanticWarningText)
                                }
                                if item.drafts > 0 {
                                    Text(language.text("Drafts: \(item.drafts)", "棚 \(item.drafts)", "Entwürfe: \(item.drafts)"))
                                        .font(LadylandFont.deskCaption)
                                        .foregroundColor(theme.textTertiary)
                                }
                            }
                        }
                        .toggleStyle(.checkbox)
                    }
                }
                .frame(minHeight: 160)

                HStack {
                    Button(language.text("Select All", "すべて選ぶ", "Alle auswählen")) { selection = Set(loaded.contents.map(\.index)) }
                    Button(language.text("Deselect All", "選択を外す", "Auswahl aufheben")) { selection = [] }
                    Toggle(language.text(
                        "Include Key, Output and LED Settings",
                        "キー・出力・LED も入れる",
                        "Tonart, Ausgang und LEDs übernehmen"
                    ), isOn: $includeGlobals)
                        .toggleStyle(.checkbox)
                    Spacer()
                    Button(language.text("Import Selected Tracks", "選んだ席を入れる", "Ausgewählte Tracks importieren")) { apply(loaded) }
                        .buttonStyle(.borderedProminent)
                        .disabled(selection.isEmpty || isPerformanceLocked)
                }
            }

            if let message {
                Text(message.resolve(in: language))
                    .font(LadylandFont.deskCaption)
                    .foregroundColor(
                        isError ? theme.semanticWarningText : theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onChange(of: isPerformanceLocked) { _, locked in
            if locked {
                loaded = nil
                loadedURL = nil
                selection = []
            }
        }
    }

    private func binding(for index: Int) -> Binding<Bool> {
        Binding(
            get: { selection.contains(index) },
            set: { isOn in
                if isOn { selection.insert(index) } else { selection.remove(index) }
            })
    }

    private func exportSnapshot() {
        let panel = NSSavePanel()
        panel.prompt = language.text("Export", "書き出す", "Exportieren")
        panel.nameFieldStringValue = LlDataSnapshot.fileName(for: Date(), workspace: appState.activeWorkspace?.slug)
        panel.allowedContentTypes = []
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try appState.exportSnapshot(to: url, includeBlobs: includeBlobs)
            report(AppCopy(
                "Exported: \(url.lastPathComponent)",
                "書き出しました: \(url.lastPathComponent)",
                "Exportiert: \(url.lastPathComponent)"
            ), error: false)
        } catch {
            report(AppCopy(
                "Export failed: \(error.localizedDescription)",
                "書き出しに失敗しました: \(error.localizedDescription)",
                "Export fehlgeschlagen: \(error.localizedDescription)"
            ), error: true)
        }
    }

    private func openSnapshot() {
        let panel = NSOpenPanel()
        panel.prompt = language.text("Import", "読み込む", "Importieren")
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let snapshot = try appState.readSnapshot(at: url)
            loaded = snapshot
            loadedURL = url
            selection = []
            report(AppCopy(
                "The snapshot contains \(snapshot.slots.count) Tracks. Choose which to import.",
                "\(snapshot.slots.count) 席が入っています。入れたい席を選んでください。",
                "Der Snapshot enthält \(snapshot.slots.count) Tracks. Die zu importierenden Tracks auswählen."
            ), error: false)
        } catch {
            loaded = nil
            loadedURL = nil
            report(AppCopy("Could not import: \(error)", "読み込めませんでした: \(error)", "Import fehlgeschlagen: \(error)"), error: true)
        }
    }

    private func apply(_ snapshot: LlDataSnapshot) {
        appState.applySnapshot(
            snapshot, slotIndices: selection, includeGlobals: includeGlobals)
        report(AppCopy("Imported \(selection.count) Tracks.", "\(selection.count) 席を入れました。", "\(selection.count) Tracks importiert."), error: false)
    }

    private func report(_ text: AppCopy, error: Bool) {
        message = text
        isError = error
    }
}
