//! ROTO の Virtual Control Machine — 8 列の面に Controls / Pages / Tracks を載せ替える。
//!
//! 実機（MIX 面）と画面（`RotoVirtualSurfaceView`）は**同じ `RotoSurfaceSnapshot`** を描き、
//! パッド・矢印・階層の操作も同じ関数を通る。画面のノブは常に上段が見えているので、
//! 階層に関係なく効く。ここは純粋な状態機械で、AU にも MIDI にも触らない —
//! 音に効くことは `RotoVcmAction` として返し、`RotoService` が実行する。

import Foundation
import RotoKit

enum RotoVcmLevel: CaseIterable {
    /// 選択ストリップの現在ページ（8 パラメータ）
    case controls
    /// 割当のあるページの一覧
    case pages
    /// 稼働トラックの一覧
    case tracks
}

/// 上段の 1 ノブ
struct RotoVcmKnob: Equatable {
    /// 席番号（= CC）
    let ctrl: Int
    var occupied = false
    /// 画面用の呼び名（日本語可）
    var label = ""
    var lcd = ""
    var colorIndex = rotoColorOffIndex
    var norm: Double?
    var valueText = ""
    /// 段つきパラメータが最小値以外にあるか（ボタンの LED）
    var lit = false
}

/// 下段の 1 パッド（ページかトラック）
struct RotoVcmPad: Equatable {
    enum Target: Equatable { case page(Int), track(Int) }

    var target: Target?
    var label = ""
    var lcd = ""
    var colorIndex = rotoColorOffIndex
    var active = false

    static let empty = Self()
}

/// 面を組み立てる材料（`RotoVcmSource` がラックから起こす）
struct RotoVcmContext {
    /// ノブの持ち主。変わったら打ちかけのボタン操作を捨てる
    var stripKey = 0
    var stripName = ""
    var page = 0
    var pageCount = RotoPageLayout.smartPageCount
    var knobs: [RotoVcmKnob] = []
    var pages: [RotoVcmPad] = []
    var tracks: [RotoVcmPad] = []
    /// Transport 3 のショートカット（Lady Red の Slot 送り）が効くか
    var hasShortcut = false
}

/// いまの面。実機と画面の唯一の元
struct RotoSurfaceSnapshot: Equatable {
    var level = RotoVcmLevel.controls
    var stripName = ""
    var page = 0
    var upper: [RotoVcmKnob] = (0..<RotoMixCC.columnCount).map { RotoVcmKnob(ctrl: $0) }
    var lower: [RotoVcmPad] = Array(repeating: .empty, count: RotoMixCC.columnCount)
    var windowIndex = 0
    var windowCount = 1
    /// 実機の 8 列（`level` に応じて上段か下段を写したもの）
    var columns: [RotoMixColumnSpec] = Array(repeating: .empty, count: RotoMixCC.columnCount)
    var transportLEDs = [Bool](repeating: false, count: RotoMixCC.columnCount)
    var canPrev = false
    var canNext = false
}

/// 面の操作のうち、アプリ側で実行すること
enum RotoVcmAction: Equatable {
    case turn(ctrl: Int, norm: Double)
    /// 段つきパラメータを次の値へ
    case advance(ctrl: Int)
    case reset(ctrl: Int)
    case goToPage(Int)
    case stepPage(Int)
    case selectTrack(Int)
    case shortcut
}

struct RotoVcm {
    /// 8 枠の窓。選択が動いたときだけ追いかけ、手で送った位置は保つ
    private struct Window {
        var index = 0
        private var followed: RotoVcmPad.Target?

        mutating func project(_ items: [RotoVcmPad]) -> (pads: [RotoVcmPad], count: Int) {
            let size = RotoMixCC.columnCount
            let count = max(1, (items.count + size - 1) / size)
            let active = items.firstIndex(where: \.active)
            let target = active.flatMap { items[$0].target }
            if target != followed {
                followed = target
                if let active { index = active / size }
            }
            index = min(index, count - 1)
            let pads = (0..<size).map { offset in
                let position = index * size + offset
                return items.indices.contains(position) ? items[position] : .empty
            }
            return (pads, count)
        }

        /// 次の投影で選択中の項目がある窓へ戻す
        mutating func refollow() { followed = nil }
    }

    private(set) var level = RotoVcmLevel.controls
    private var pageWindow = Window()
    private var trackWindow = Window()
    private var gestures = PadGestureTracker()
    private var gestureOwner: [Int] = []

    mutating func resetGestures() { gestures.reset() }

    // MARK: - 投影

    mutating func project(_ context: RotoVcmContext) -> RotoSurfaceSnapshot {
        // 押している間に面の中身が替わったら、その操作は別のパラメータ宛てになる
        let owner = [context.stripKey, context.page]
        if owner != gestureOwner {
            gestureOwner = owner
            gestures.reset()
        }

        var next = RotoSurfaceSnapshot()
        next.level = level
        next.stripName = context.stripName
        next.page = context.page
        for (index, knob) in context.knobs.prefix(next.upper.count).enumerated() { next.upper[index] = knob }

        let window = level == .tracks
            ? trackWindow.project(context.tracks) : pageWindow.project(context.pages)
        next.lower = window.pads
        next.windowCount = window.count
        next.windowIndex = level == .tracks ? trackWindow.index : pageWindow.index

        switch level {
        case .controls:
            next.columns = next.upper.map { knob in
                guard knob.occupied else { return .empty }
                return .init(
                    occupied: true, lcdAscii12: knob.lcd, colorIndex: knob.colorIndex,
                    motorNorm: knob.norm, buttonLit: knob.lit)
            }
            next.canPrev = context.page > 0
            next.canNext = context.page + 1 < context.pageCount
        case .pages, .tracks:
            next.columns = next.lower.map { pad in
                guard pad.target != nil else { return .empty }
                return .init(
                    occupied: true, lcdAscii12: pad.lcd, colorIndex: pad.colorIndex,
                    motorNorm: pad.active ? 1 : 0, buttonLit: pad.active)
            }
            next.canPrev = next.windowIndex > 0
            next.canNext = next.windowIndex + 1 < next.windowCount
        }
        next.transportLEDs[0] = level == .pages
        next.transportLEDs[1] = level == .tracks
        next.transportLEDs[2] = context.hasShortcut
        return next
    }

    // MARK: - 操作（`surface` = いま見えている面。押した人が見ていたものに効かせる）

    mutating func handle(
        _ event: RotoMixInputEvent, on surface: RotoSurfaceSnapshot, now: TimeInterval
    ) -> [RotoVcmAction] {
        switch event {
        case .knobTurn(let slot, let norm):
            guard level == .controls, surface.upper.indices.contains(slot) else { return [] }
            return [.turn(ctrl: surface.upper[slot].ctrl, norm: norm)]
        case .trackButton(let slot, let pressed):
            guard let gesture = gestures.onButton(slot: slot, pressed: pressed, now: now) else { return [] }
            return perform(gesture, slot: slot, on: surface)
        case .cycleLevel:
            cycleLevel()
            return []
        case .transportPress(0):
            toggle(.pages)
            return []
        case .transportPress(1):
            toggle(.tracks)
            return []
        case .transportPress(2):
            return [.shortcut]
        case .stepArrow(let delta):
            return step(delta, on: surface)
        case .protocolHandshake, .modeReady, .knobTouch, .transportPress:
            return []
        }
    }

    private mutating func perform(
        _ gesture: PadGesture, slot: Int, on surface: RotoSurfaceSnapshot
    ) -> [RotoVcmAction] {
        guard level == .controls else { return activate(slot, on: surface) }
        switch gesture {
        case .tap:
            return surface.upper[slot].occupied ? [.advance(ctrl: surface.upper[slot].ctrl)] : []
        case .doubleTap:
            return surface.upper[slot].occupied ? [.reset(ctrl: surface.upper[slot].ctrl)] : []
        }
    }

    /// 下段の 1 枠を選ぶ（一覧での 1 押しと、画面のパッドのクリック）。
    /// 一覧（`Pages / Tracks`）で空枠を押したときも迷子にせず `Controls` へ戻す。
    mutating func activate(_ slot: Int, on surface: RotoSurfaceSnapshot) -> [RotoVcmAction] {
        guard surface.lower.indices.contains(slot) else { return [] }
        guard let target = surface.lower[slot].target else {
            if level != .controls { enter(.controls) }
            return []
        }
        enter(.controls)
        switch target {
        case .page(let page): return [.goToPage(page)]
        case .track(let index): return [.selectTrack(index)]
        }
    }

    /// `◀ / ▶`: Controls はページ送り、一覧は窓送り
    mutating func step(_ delta: Int, on surface: RotoSurfaceSnapshot) -> [RotoVcmAction] {
        let index = min(max(surface.windowIndex + delta, 0), surface.windowCount - 1)
        switch level {
        case .controls: return [.stepPage(delta)]
        case .pages: pageWindow.index = index
        case .tracks: trackWindow.index = index
        }
        return []
    }

    /// `◀ + ▶` 同時押し: `Controls → Tracks → Pages → Controls`
    mutating func cycleLevel() {
        switch level {
        case .controls: enter(.tracks)
        case .tracks: enter(.pages)
        case .pages: enter(.controls)
        }
    }

    mutating func toggle(_ target: RotoVcmLevel) { enter(level == target ? .controls : target) }

    mutating func enter(_ next: RotoVcmLevel) {
        level = next
        // 一覧での 2 打目が、戻った先のパラメータの DoubleTap（初期化）に化けないように
        gestures.reset()
        pageWindow.refollow()
        trackWindow.refollow()
    }
}
