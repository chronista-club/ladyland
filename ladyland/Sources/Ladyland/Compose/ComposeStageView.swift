//! **Compose ステージの Center Pane**（design/20、`mem_1CiBaGpJBeVLzyFGfeKGPG`）。
//!
//! 上段 = 演者コンテナ Node Flow（`PerformerFlowCanvasView`）、下段 = ピン留め FocusGroup。
//! 外枠・上下分割面・スプリッタはすべて直角 0pt（区画）。スプリッタはドラッグ中だけ拍で脈打ち、
//! 比率と折りたたみは離したとき / 切り替えたときに `window.kdl` へ書く。

import CreoUI
import SwiftUI

struct ComposeStageView: View {
    @Environment(\.creoTheme) private var theme
    @Environment(\.appLanguage) private var language
    @Environment(\.ladylandRhythm) private var rhythm
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @EnvironmentObject private var appState: AppState
    let isPerformanceLocked: Bool

    /// ドラッグ中の比率（離すまで永続化しない）
    @State private var draggingRatio: Double?
    @State private var dragStartRatio: Double?

    private static let splitterHitHeight: CGFloat = 9

    var body: some View {
        GeometryReader { proxy in
            let collapsed = appState.windowPlacement.composeFocusCollapsed
            let available = max(0, proxy.size.height - Self.splitterHitHeight)
            let ratio = draggingRatio ?? appState.windowPlacement.composeSplitRatio
            let topHeight = collapsed ? available : (available * ratio).rounded()
            VStack(spacing: 0) {
                PerformerFlowCanvasView(probe: appState.rack.signalProbe, isPerformanceLocked: isPerformanceLocked)
                    .frame(height: topHeight)
                    .clipShape(Rectangle())
                splitter(totalHeight: available, collapsed: collapsed)
                if !collapsed {
                    FocusGroupView(onCollapse: { setCollapsed(true) })
                        .frame(height: max(0, available - topHeight))
                        .clipShape(Rectangle())
                }
            }
            .animation(rhythm.animation(.interaction, reduceMotion: reduceMotion), value: collapsed)
        }
        .background(Rectangle().fill(theme.surfaceBgBase))
        .overlay(Rectangle().strokeBorder(theme.surfaceBorder, lineWidth: 1).allowsHitTesting(false))
    }

    private func setCollapsed(_ collapsed: Bool) {
        if collapsed { NSCursor.arrow.set() }  // 畳んだ瞬間に上下リサイズのカーソルを残さない
        appState.setComposeFocusCollapsed(collapsed)
    }

    // MARK: - 水平スプリッタ（ContentView.splitter と同じ拍パルス）

    private func splitter(totalHeight: CGFloat, collapsed: Bool) -> some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30, paused: draggingRatio == nil)) { context in
            ZStack {
                Rectangle()
                    .fill(Color.clear)
                    .frame(height: Self.splitterHitHeight)
                    .contentShape(Rectangle())
                Rectangle()
                    .fill(splitterColor(at: context.date))
                    .frame(height: draggingRatio != nil ? 3 : 1)
                Button {
                    setCollapsed(!collapsed)
                } label: {
                    Image(systemName: collapsed ? "chevron.up" : "chevron.down")
                        .font(.system(size: 8, weight: .bold))
                        .foregroundColor(theme.textSecondary)
                        .frame(width: 44, height: 8)
                        .background(Capsule().fill(theme.surfaceBgSubtle))
                }
                .buttonStyle(.plain)
                .help(collapsed
                    ? language.text("Show the Focus Group", "下段を開く", "Fokusgruppe zeigen")
                    : language.text("Collapse the Focus Group", "下段を畳む", "Fokusgruppe einklappen"))
            }
            .frame(height: Self.splitterHitHeight)
            .onHover { hovering in
                guard !collapsed else { return }
                if hovering { NSCursor.resizeUpDown.set() } else { NSCursor.arrow.set() }
            }
            .onTapGesture(count: 2) { setCollapsed(!collapsed) }
            .gesture(collapsed ? nil : splitterDrag(totalHeight: totalHeight))
        }
    }

    private func splitterColor(at date: Date) -> Color {
        guard draggingRatio != nil else { return theme.textTertiary.opacity(0.3) }
        let bpm = max(appState.playbackBPM, 1)
        let beat = date.timeIntervalSince1970 / (60.0 / bpm)
        let onBeat = beat - beat.rounded(.down) < 0.5
        return onBeat ? theme.brandPrimary : theme.brandPrimarySubtle
    }

    private func splitterDrag(totalHeight: CGFloat) -> some Gesture {
        DragGesture(coordinateSpace: .global)
            .onChanged { value in
                guard totalHeight > 0 else { return }
                let start = dragStartRatio ?? appState.windowPlacement.composeSplitRatio
                dragStartRatio = start
                draggingRatio = WindowPlacementController.clampComposeSplit(
                    start + Double(value.translation.height / totalHeight))
            }
            .onEnded { _ in
                if let ratio = draggingRatio {
                    appState.windowPlacement.composeSplitRatio = ratio
                }
                draggingRatio = nil
                dragStartRatio = nil
            }
    }
}
