//! **長尺セッションの 2 段波形スライサー**（design/21 §5.1）。
//!
//! 上 = 全体ミニマップ（窓の移動）、下 = ズーム波形（クリックでシーク・ドラッグで選択・端のドラッグで微調整）。
//! 20fps の写しで毎回動くのはカーソル線だけ — 波形とボタン列は Equatable で、窓が動いた tick にしか作り直さない。

import AppKit
import CreoUI
import SwiftUI

struct SessionSlicerView: View {
    @Environment(\.appLanguage) private var language
    @Environment(\.creoTheme) private var theme
    let snap: LadyMultiSampler.Snapshot
    let sampler: LadyMultiSampler

    /// 窓は「セッションを開いた回数」と組で持つ。別のセッションになったら自動的に全体表示へ戻る
    @State private var zoom: (openCount: Int, viewport: ZoomViewport)?
    @State private var drag: (origin: CGPoint, mode: WaveformDrag)?
    @GestureState private var dragging = false
    @State private var pinchBase: ZoomViewport?
    /// 再生カーソルを追うか。自分でカーソルの見えない所へ動かしたら追うのをやめ、見える所へ戻れば再開する
    @State private var following = true

    var body: some View {
        let viewport = viewport(for: snap)
        VStack(alignment: .leading, spacing: CreoUITokens.spacingXs) {
            header(viewport)
            HStack(spacing: CreoUITokens.spacingXs) {
                pageButton("◀", direction: -1, enabled: viewport.start > 0)
                minimap(viewport)
                pageButton("▶", direction: 1, enabled: viewport.end < viewport.duration)
            }
            .frame(height: 22)
            waveform(viewport).frame(height: 118)
        }
        .onChange(of: snap.auditionSeconds) { _, cursor in follow(cursor) }
    }

    // MARK: - 窓

    private func viewport(for snap: LadyMultiSampler.Snapshot) -> ZoomViewport {
        guard let zoom, zoom.openCount == snap.sessionOpenCount, !zoom.viewport.isFit else {
            return ZoomViewport(duration: snap.sessionDuration)
        }
        // レート変更で作り直した素材は長さがわずかに変わりうるので、いまの長さで丸め直す
        return ZoomViewport(start: zoom.viewport.start, span: zoom.viewport.span, duration: snap.sessionDuration)
    }

    /// ユーザー操作で窓を動かす。Equatable な子から古い写しで呼ばれないよう、その場で写しを取り直す
    private func move(_ change: (ZoomViewport, LadyMultiSampler.Snapshot) -> ZoomViewport) {
        let now = sampler.snapshot()
        guard now.sessionDuration > 0 else { return }
        let next = change(viewport(for: now), now)
        zoom = (now.sessionOpenCount, next)
        following = now.auditionSeconds.map(next.contains) ?? true
    }

    private func zoomStep(_ factor: Double) {
        move { viewport, now in
            let playhead = now.auditionSeconds ?? now.seekSeconds
            return viewport.zoomed(by: factor, around: viewport.contains(playhead) ? playhead : nil)
        }
    }

    private func follow(_ cursor: Double?) {
        guard let cursor else {
            if !following { following = true }
            return
        }
        let current = viewport(for: snap)
        if current.contains(cursor) {
            if !following { following = true }
        } else if following, !dragging {
            zoom = (snap.sessionOpenCount, current.following(cursor))
        }
    }

    // MARK: - ヘッダ

    private func header(_ viewport: ZoomViewport) -> some View {
        HStack(spacing: CreoUITokens.spacingS) {
            Text(snap.sessionName ?? language.text("No session source — open a recording or pick from Sources",
                                                  "セッション音源なし — 録音を開くか「音源」から選ぶ",
                                                  "Keine Session-Quelle"))
                .font(LadylandFont.caption)
                .foregroundColor(snap.sessionName == nil ? theme.textTertiary : theme.textPrimary)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(snap.sessionName ?? "")
            Spacer(minLength: 0)
            if snap.sessionName != nil {
                Text(timeText)
                    .font(LadylandFont.captionNumber).foregroundColor(theme.textSecondary)
                    .lineLimit(1).fixedSize()
            }
            SessionSlicerControls(
                state: .init(loaded: snap.sessionDuration > 0, playing: snap.auditionSeconds != nil,
                             hasSelection: snap.selection != nil, isFit: viewport.isFit, canZoomIn: viewport.canZoomIn),
                sampler: sampler,
                onZoom: zoomStep,
                onFit: { move { viewport, _ in ZoomViewport(duration: viewport.duration) } },
                onZoomSelection: {
                    move { viewport, now in
                        now.selection.map { viewport.zoomed(toStart: $0.start, end: $0.end) } ?? viewport
                    }
                })
                .equatable()
                .fixedSize()
        }
    }

    private var timeText: String {
        if let selection = snap.selection {
            return "\(SessionTimeFormat.clock(selection.start)) – \(SessionTimeFormat.clock(selection.end))"
                + String(format: "  Δ %.2fs", selection.end - selection.start)
        }
        return "\(SessionTimeFormat.clock(snap.auditionSeconds ?? snap.seekSeconds)) / "
            + SessionTimeFormat.clock(snap.sessionDuration)
    }

    private func pageButton(_ title: String, direction: Double, enabled: Bool) -> some View {
        Button(title) { move { viewport, _ in viewport.panned(by: direction * viewport.span) } }
            .controlSize(.small)
            .disabled(!enabled)
            .help(direction < 0 ? language.text("Previous page", "前のページ", "Vorherige Seite")
                                : language.text("Next page", "次のページ", "Nächste Seite"))
    }

    // MARK: - ミニマップ

    private func minimap(_ viewport: ZoomViewport) -> some View {
        GeometryReader { geo in
            let width = max(1, geo.size.width)
            let whole = ZoomViewport(duration: viewport.duration)
            ZStack(alignment: .topLeading) {
                Rectangle().fill(theme.surfaceBgSubtle)
                PeakCanvas(key: .init(generation: snap.sessionGeneration, viewport: whole, columns: 0),
                           color: theme.textTertiary) { snap.sessionEnvelope }
                    .equatable()
                if let selection = snap.selection {
                    band(selection, in: whole, width: width, color: theme.brandPrimary.opacity(0.35))
                }
                if whole.duration > 0, !viewport.isFit {
                    let x = whole.x(viewport.start, width: width)
                    let size = max(3, whole.x(viewport.end, width: width) - x)
                    Rectangle().fill(theme.brandPrimary.opacity(0.12))
                        .overlay(Rectangle().stroke(theme.brandPrimary, lineWidth: 1))
                        .frame(width: size)
                        .offset(x: min(x, width - size))
                }
                playhead(in: whole, width: width)
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .updating($dragging) { _, state, _ in state = true }
                .onChanged { value in
                    guard !viewport.isFit else { return }
                    let seconds = whole.seconds(atX: value.location.x, width: width)
                    move { viewport, _ in viewport.centered(at: seconds) }
                }
                .onEnded { value in
                    guard viewport.isFit else { return }
                    sampler.seekSession(to: whole.seconds(atX: value.location.x, width: width))
                })
        }
        .clipShape(Rectangle())
    }

    // MARK: - メイン波形

    private func waveform(_ viewport: ZoomViewport) -> some View {
        GeometryReader { geo in
            let width = max(1, geo.size.width)
            ZStack(alignment: .topLeading) {
                Rectangle().fill(theme.surfaceBgSubtle)
                PeakCanvas(key: .init(generation: snap.sessionGeneration, viewport: viewport,
                                      columns: min(960, max(64, Int(width)))),
                           color: theme.textSecondary) { [sampler] in
                    sampler.sessionWaveformPeaks(startSeconds: viewport.start, endSeconds: viewport.end,
                                                 columns: min(960, max(64, Int(width))))
                }
                .equatable()
                if let selection = snap.selection {
                    band(selection, in: viewport, width: width, color: theme.brandPrimary.opacity(0.18))
                    line(selection.start, in: viewport, width: width, color: theme.brandPrimary, thickness: 2)
                    line(selection.end, in: viewport, width: width, color: theme.brandPrimary, thickness: 2, trailing: true)
                }
                line(snap.markStartSeconds, in: viewport, width: width, color: theme.semanticWarningText)
                line(snap.markEndSeconds, in: viewport, width: width, color: theme.semanticWarningText)
                playhead(in: viewport, width: width)
            }
            .contentShape(Rectangle())
            .gesture(selectionGesture(viewport, width: width))
            .simultaneousGesture(MagnifyGesture()
                .onChanged { value in
                    let base = pinchBase ?? viewport
                    pinchBase = base
                    let anchor = base.seconds(atX: value.startAnchor.x * width, width: width)
                    move { _, _ in base.zoomed(by: value.magnification, around: anchor) }
                }
                .onEnded { _ in pinchBase = nil })
            .overlay(WaveformScrollCatcher(
                canPan: !viewport.isFit,
                onPan: { points in move { viewport, _ in viewport.panned(by: -points / width * viewport.span) } },
                onZoom: { factor, x in
                    move { viewport, _ in viewport.zoomed(by: factor, around: viewport.seconds(atX: x, width: width)) }
                }))
        }
        .clipShape(Rectangle())
    }

    /// 3pt 未満で離せばクリック = シーク。それ以上動いたら選択（端を掴んでいれば片側だけ）
    private func selectionGesture(_ viewport: ZoomViewport, width: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .updating($dragging) { _, state, _ in state = true }
            .onChanged { value in
                guard viewport.duration > 0 else { return }
                let mode: WaveformDrag
                if let drag, drag.origin == value.startLocation {
                    mode = drag.mode
                } else {
                    guard hypot(value.translation.width, value.translation.height) >= WaveformDrag.clickDistance else { return }
                    mode = .begin(x: value.startLocation.x, width: width, viewport: viewport, selection: snap.selection)
                    drag = (value.startLocation, mode)
                }
                let range = mode.selection(x: value.location.x, width: width, viewport: viewport, snap: sampler.snapSeconds)
                if let range { sampler.setSelection(start: range.start, end: range.end) }
            }
            .onEnded { value in
                if drag?.origin != value.startLocation, viewport.duration > 0 {
                    sampler.seekSession(to: viewport.seconds(atX: value.location.x, width: width))
                }
                drag = nil
            }
    }

    // MARK: - 線と帯

    @ViewBuilder
    private func playhead(in viewport: ZoomViewport, width: CGFloat) -> some View {
        if snap.sessionDuration > 0 {
            line(snap.seekSeconds, in: viewport, width: width, color: theme.textPrimary.opacity(0.6))
            line(snap.auditionSeconds, in: viewport, width: width, color: theme.semanticSuccessText)
        }
    }

    @ViewBuilder
    private func line(_ seconds: Double?, in viewport: ZoomViewport, width: CGFloat, color: Color,
                      thickness: CGFloat = 1, trailing: Bool = false) -> some View {
        if let seconds, viewport.contains(seconds) {
            let x = viewport.x(seconds, width: width) - (trailing ? thickness : 0)
            Rectangle().fill(color).frame(width: thickness)
                .offset(x: min(max(0, x), width - thickness))
                .allowsHitTesting(false)
        }
    }

    @ViewBuilder
    private func band(_ range: (start: Double, end: Double), in viewport: ZoomViewport, width: CGFloat,
                      color: Color) -> some View {
        if range.end >= viewport.start, range.start <= viewport.end {
            let x0 = max(0, viewport.x(range.start, width: width)), x1 = min(width, viewport.x(range.end, width: width))
            Rectangle().fill(color).frame(width: max(1, x1 - x0)).offset(x: x0).allowsHitTesting(false)
        }
    }
}

// MARK: - ボタン列（Equatable）

private struct SessionSlicerControls: View, Equatable {
    struct State: Equatable {
        var loaded: Bool
        var playing: Bool
        var hasSelection: Bool
        var isFit: Bool
        var canZoomIn: Bool
    }

    @Environment(\.appLanguage) private var language
    let state: State
    let sampler: LadyMultiSampler
    let onZoom: (Double) -> Void
    let onFit: () -> Void
    let onZoomSelection: () -> Void

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.state == rhs.state && lhs.sampler === rhs.sampler
    }

    var body: some View {
        HStack(spacing: 4) {
            Button("−") { onZoom(0.5) }
                .disabled(!state.loaded || state.isFit)
                .help(language.text("Zoom out (⌥ + scroll)", "縮小（⌥ + スクロール）", "Verkleinern (⌥ + Scrollen)"))
            Button("+") { onZoom(2) }
                .disabled(!state.loaded || !state.canZoomIn)
                .help(language.text("Zoom in (⌥ + scroll)", "拡大（⌥ + スクロール）", "Vergrößern (⌥ + Scrollen)"))
            Button("Fit", action: onFit).disabled(!state.loaded || state.isFit)
            Button("Zoom Sel", action: onZoomSelection).disabled(!state.loaded || !state.hasSelection)
            if state.hasSelection {
                Button("Clear Sel") { sampler.setSelection(start: nil, end: nil) }
            }
            Button(state.playing ? "■ A1" : "▶︎ A1") {
                if state.playing { sampler.stopAudition() } else { sampler.startAudition() }
            }
            .disabled(!state.loaded)
        }
        .controlSize(.small)
    }
}

// MARK: - 波形（Equatable — 素材・窓・幅が変わったときだけピークを取り直す）

private struct PeakCanvas: View, Equatable {
    struct Key: Equatable {
        /// セッションの中身の世代。素材の長さ（作り直し中は 0）は `viewport.duration` が持つ
        var generation: Int
        var viewport: ZoomViewport
        var columns: Int
    }

    let key: Key
    let color: Color
    let peaks: () -> LadySampler.PeakEnvelope?

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.key == rhs.key && lhs.color == rhs.color }

    var body: some View {
        let envelope = peaks()
        Canvas { context, size in
            guard let envelope, !envelope.isEmpty else { return }
            let count = envelope.lows.count
            let mid = size.height / 2
            var path = Path()
            for index in 0..<count {
                let x = size.width * (CGFloat(index) + 0.5) / CGFloat(count)
                path.move(to: CGPoint(x: x, y: mid - CGFloat(envelope.highs[index]) * mid))
                path.addLine(to: CGPoint(x: x, y: mid - CGFloat(envelope.lows[index]) * mid))
            }
            context.stroke(path, with: .color(color), lineWidth: 1)
        }
        .allowsHitTesting(false)
    }
}

// MARK: - スクロールホイール

/// スクロールだけを受ける透明な層。横 = パン、⌥ + 縦 = カーソル位置を中心にズーム。
/// クリックとドラッグは下の SwiftUI へ、素の縦スクロールは外側のスクロールビューへ素通しする
private struct WaveformScrollCatcher: NSViewRepresentable {
    let canPan: Bool
    let onPan: (Double) -> Void
    let onZoom: (_ factor: Double, _ x: Double) -> Void

    func makeNSView(context: Context) -> CatcherView { CatcherView() }

    func updateNSView(_ view: CatcherView, context: Context) {
        view.canPan = canPan
        view.onPan = onPan
        view.onZoom = onZoom
    }

    final class CatcherView: NSView {
        var canPan = false
        var onPan: ((Double) -> Void)?
        var onZoom: ((Double, Double) -> Void)?

        override func hitTest(_ point: NSPoint) -> NSView? {
            NSApp.currentEvent?.type == .scrollWheel ? super.hitTest(point) : nil
        }

        override func scrollWheel(with event: NSEvent) {
            // ホイールマウスは「行」単位で来るので pt 相当へ伸ばす
            let scale = event.hasPreciseScrollingDeltas ? 1.0 : 10.0
            let dx = event.scrollingDeltaX * scale, dy = event.scrollingDeltaY * scale
            if event.modifierFlags.contains(.option), dy != 0 {
                onZoom?(exp(dy * 0.01), convert(event.locationInWindow, from: nil).x)
            } else if canPan, abs(dx) > abs(dy) {
                onPan?(dx)
            } else {
                super.scrollWheel(with: event)
            }
        }
    }
}
