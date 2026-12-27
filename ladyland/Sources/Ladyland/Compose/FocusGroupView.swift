//! Compose 下段の **FocusGroup**（design/20 §6）。
//!
//! - 外枠・タブバー帯・AU ホスト枠は直角 0pt（区画）。タブチップだけが角丸（`CUPinnableTabBar`）
//! - 本体は既存の `FocusPaneNodeView` をそのまま使う（AU VC の 0ms 貸出 = `PluginEditorWindows`）
//! - どのノードを貸すかは `ComposeFocusCustody` が決める — **`rack.selected`（鍵盤の演奏対象）は奪わない**

import CreoUI
import StoryKit
import SwiftUI

struct FocusGroupView: View {
    @Environment(\.appLanguage) private var language
    @Environment(\.creoTheme) private var theme
    @Environment(\.ladylandRhythm) private var rhythm
    @EnvironmentObject private var appState: AppState
    let mapCollapsed: Bool
    let onToggleMap: () -> Void
    let onCollapse: () -> Void

    var body: some View {
        let tabs = appState.composeFocusTabState
        let nodes = PerformerFlowCanvasView.nodeIndex(appState: appState)
        let items = tabs.orderedIDs.compactMap { id -> CUPinnableTabItem<ComposeFocusTabID>? in
            switch id {
            case .plugin(let nodeID):
                // 消えたノードは描かない（掃除は AppState.pruneComposeFocusTabs が節目で行う）
                guard let node = nodes[nodeID] else { return nil }
                return CUPinnableTabItem(
                    id: id, title: node.name, subtitle: appState.composeOwnerTitle(of: nodeID),
                    systemImage: icon(for: node.kind), isPinned: tabs.isPinned(id))
            case .drumOrbits(let track):
                return CUPinnableTabItem(
                    id: id, title: "Drum Pad Orbits", subtitle: drumTrackTitle(track),
                    systemImage: "circle.circle", isPinned: tabs.isPinned(id))
            }
        }
        let activeNode = tabs.activeID?.pluginID.flatMap { nodes[$0] }
        let activeOrbitsTrack = tabs.activeID?.drumOrbitsTrack
        VStack(spacing: 0) {
            CUPinnableTabBar(
                items: items,
                activeID: tabs.activeID,
                rhythm: rhythm.rhythm(.interaction),
                onSelect: { appState.composeFocus(tab: $0) },
                onTogglePin: { appState.composeTogglePin(tab: $0) },
                onClose: { appState.composeCloseTab(tab: $0) },
                leading: {
                    Text(language.text("Focus", "Focus", "Fokus"))
                        .font(LadylandFont.chipHeading)
                        .foregroundColor(theme.textTertiary)
                        .padding(.horizontal, 4)
                },
                trailing: {
                    HStack(spacing: CreoUITokens.spacingXs) {
                        Button(action: onToggleMap) {
                            Label(
                                language.text("Map", "Map", "Map"),
                                systemImage: mapCollapsed ? "chevron.down" : "chevron.up")
                                .font(LadylandFont.chip)
                                .foregroundColor(mapCollapsed ? theme.brandPrimary : theme.textSecondary)
                        }
                        .buttonStyle(.borderless)
                        .help(mapCollapsed
                            ? language.text("Show Map", "Map を開く", "Map zeigen")
                            : language.text("Collapse Map", "Map を畳む", "Map einklappen"))
                        Button {
                            if let activeNode {
                                openWindow(activeNode)
                            } else if let activeOrbitsTrack {
                                DrumOrbitWindows.shared.open(track: activeOrbitsTrack, appState: appState)
                            }
                        } label: {
                            Label(language.text("Window", "別窓", "Fenster"), systemImage: "macwindow.badge.plus")
                                .font(LadylandFont.chip)
                        }
                        .buttonStyle(.borderless)
                        .disabled(activeNode == nil && activeOrbitsTrack == nil)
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
                if let activeOrbitsTrack {
                    // SwiftUI ネイティブの面 — AU VC は誰にも貸さない（custody = composeEmpty）
                    DrumPadOrbitsFocusView(orbits: appState.drumOrbits, track: activeOrbitsTrack)
                } else if let activeNode {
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

    private func drumTrackTitle(_ track: Int) -> String {
        guard let slot = appState.storySlot(track) else { return "Drum" }
        return slot.customName ?? (track == StoryDocument.drumTrackIndex ? "Drum" : "T\(track + 1)")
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
