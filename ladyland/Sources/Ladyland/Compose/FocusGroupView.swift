//! Compose 下段の **FocusGroup**（design/20 §6）。
//!
//! - 外枠・タブバー帯・AU ホスト枠は直角 0pt（区画）。タブチップだけが角丸（`CUPinnableTabBar`）
//! - 本体は既存の `FocusPaneNodeView` をそのまま使う（AU VC の 0ms 貸出 = `PluginEditorWindows`）
//! - どのノードを貸すかは `ComposeFocusCustody` が決める — **`rack.selected`（鍵盤の演奏対象）は奪わない**

import CreoUI
import SwiftUI

struct FocusGroupView: View {
    @Environment(\.appLanguage) private var language
    @Environment(\.creoTheme) private var theme
    @Environment(\.ladylandRhythm) private var rhythm
    @EnvironmentObject private var appState: AppState
    let onCollapse: () -> Void

    var body: some View {
        let tabs = appState.composeFocusTabState
        let nodes = PerformerFlowCanvasView.nodeIndex(appState: appState)
        let items = tabs.orderedIDs.compactMap { id -> CUPinnableTabItem<UUID>? in
            // 消えたノードは描かない（掃除は AppState.pruneComposeFocusTabs が節目で行う）
            guard let node = nodes[id] else { return nil }
            return CUPinnableTabItem(
                id: id, title: node.name, subtitle: appState.composeOwnerTitle(of: id),
                systemImage: icon(for: node.kind), isPinned: tabs.isPinned(id))
        }
        let activeNode = tabs.activeID.flatMap { nodes[$0] }
        VStack(spacing: 0) {
            CUPinnableTabBar(
                items: items,
                activeID: tabs.activeID,
                rhythm: rhythm.rhythm(.interaction),
                onSelect: { appState.composeFocus($0) },
                onTogglePin: { appState.composeTogglePin($0) },
                onClose: { appState.composeCloseTab($0) },
                leading: {
                    Text(language.text("Focus", "Focus", "Fokus"))
                        .font(LadylandFont.chipHeading)
                        .foregroundColor(theme.textTertiary)
                        .padding(.horizontal, 4)
                },
                trailing: {
                    HStack(spacing: CreoUITokens.spacingXs) {
                        Button {
                            if let activeNode { openWindow(activeNode) }
                        } label: {
                            Label(language.text("Window", "別窓", "Fenster"), systemImage: "macwindow.badge.plus")
                                .font(LadylandFont.chip)
                        }
                        .buttonStyle(.borderless)
                        .disabled(activeNode == nil)
                        .help(language.text("Open in Separate Window", "別ウィンドウで開く", "In eigenem Fenster öffnen"))
                        Button(action: onCollapse) {
                            Label(language.text("Collapse", "畳む", "Einklappen"), systemImage: "chevron.down")
                                .font(LadylandFont.chip)
                        }
                        .buttonStyle(.borderless)
                        .help(language.text("Collapse the Focus Group", "下段を畳む", "Fokusgruppe einklappen"))
                    }
                })

            Group {
                if let activeNode {
                    let isReceded = appState.metaFocus.isFocused || appState.isFocusPaneReceded
                    FocusPaneNodeView(
                        activeNode: activeNode,
                        fallbackTitle: appState.composeOwnerTitle(of: activeNode.id) ?? "",
                        // 借りた view がこのノードのものと確定しているときだけ載せる（取り違え防止）
                        hosted: appState.focusPaneNodeID == activeNode.id ? appState.focusPaneView : nil,
                        editorOnScreen: appState.editors.isOpenOnScreen(activeNode.id),
                        thumbnail: appState.thumbnails.image(for: activeNode),
                        recededForMetaFocus: isReceded,
                        recededSnapshot: appState.recededSnapshotImage(for: activeNode),
                        cornerRadius: CreoUITokens.radiusNone,
                        onOpenWindow: { openWindow(activeNode) })
                } else {
                    emptyState
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Rectangle().fill(theme.surfaceBgBase))
        }
        .background(Rectangle().fill(theme.surfaceSurface))
    }

    private var emptyState: some View {
        VStack(spacing: 6) {
            Image(systemName: "square.dashed")
                .font(.system(size: 18))
            Text(language.text(
                "Click a module above to preview it here. Double-click or use the pin to keep it.",
                "上のモジュールをクリックするとここに表示。ダブルクリックかピンで固定。",
                "Klicke oben auf ein Modul für die Vorschau. Doppelklick oder Pin hält es fest."))
                .font(LadylandFont.deskCaption)
                .multilineTextAlignment(.center)
        }
        .foregroundColor(theme.textTertiary)
        .padding()
    }

    private func icon(for kind: PluginKind) -> String {
        switch kind {
        case .midiFX: return "pianokeys"
        case .instrument: return "music.note"
        case .audioFX: return "slider.horizontal.3"
        }
    }

    private func openWindow(_ node: PluginNode) {
        let slotIndex = appState.rack.slots.first { $0.allNodes.contains { $0.id == node.id } }?.index
        appState.openEditor(for: node, slotIndex: slotIndex)
    }
}
