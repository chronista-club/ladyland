//! Compose Node Flow の**モジュールカード**（MIDI FX / Instrument / Audio FX、design/20 §5）。
//!
//! - 角丸アイテム個体（`radiusS`）。寸法はレイアウトが決めた矩形に**完全固定**（scale = 1.0）
//! - 現在の物理操作面（ROTO / Keystage の現ページ）に割当のあるモジュールは**常時** `+Z` に浮上
//!   （サーフェス明度差・上端リムハイライト・ドロップシャドウ）。触れた瞬間だけ点滅させない
//! - ノブを回している最中は、固定ベゼル内のミニノブバーと値ピルだけがその場で点灯する
//! - シングルクリック = 下段 FocusGroup のプレビュー枠へ追従、ダブルクリック / ピン = ピン留め

import AudioToolbox
import AVFoundation
import Combine
import CreoUI
import SwiftUI

/// 物理ノブ 1 席の束縛（現ページの席 0-7 → AU パラメータ）
struct ComposeKnobBinding: Identifiable {
    let position: Int
    let address: UInt64
    let label: String
    let parameter: AUParameter?
    var id: Int { position }
    /// 束縛の同一性（ページ切替で席番号が同じでもパラメータが変われば別物）
    var identity: String { "\(position):\(address):\(label)" }
}

/// 浮上カードのノブ値の監視（浮上中のカードだけが動かす。変化が無ければ publish しない）
@MainActor
final class FlowKnobActivityModel: ObservableObject {
    @Published private(set) var normalized: [Int: Double] = [:]
    /// 直近に動いた席と、値ピルに出す文字列
    @Published private(set) var activePosition: Int?
    @Published private(set) var activeText: String = ""

    private var bindings: [ComposeKnobBinding] = []
    private var timer: Timer?
    private var lastChange = Date.distantPast
    /// 値ピルを点けておく時間（回し終えてから）
    static let holdSeconds: TimeInterval = 1.2

    func bind(_ next: [ComposeKnobBinding]) {
        bindings = next
        sample(publishActivity: false)
        if next.isEmpty { stop() } else { start() }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        if activePosition != nil { activePosition = nil }
    }

    private func start() {
        guard timer == nil else { return }
        // ノブの見た目だけの監視 — 15Hz で十分（音には関与しない）
        timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 15, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.sample(publishActivity: true) }
        }
    }

    private func sample(publishActivity: Bool) {
        var next: [Int: Double] = [:]
        var moved: ComposeKnobBinding?
        for binding in bindings {
            guard let parameter = binding.parameter else { continue }
            let span = parameter.maxValue - parameter.minValue
            let value = span > 0 ? Double((parameter.value - parameter.minValue) / span) : 0
            let clamped = min(1, max(0, value))
            next[binding.position] = clamped
            if let old = normalized[binding.position], abs(old - clamped) > 0.0005 { moved = binding }
        }
        if next != normalized { normalized = next }
        let now = Date()
        if publishActivity, let moved, let parameter = moved.parameter {
            lastChange = now
            activePosition = moved.position
            activeText = "K\(moved.position + 1) \(moved.label): "
                + ParameterFormat.text(value: parameter.value, unit: parameter.unit)
        } else if activePosition != nil, now.timeIntervalSince(lastChange) > Self.holdSeconds {
            activePosition = nil
        }
    }
}

struct FlowModuleCardView: View {
    @Environment(\.appLanguage) private var language
    @Environment(\.creoTheme) private var theme
    @ObservedObject var node: PluginNode
    let size: CGSize
    /// 0.0 盤面 / 1.0 物理ノブ割当で手前
    let zElevation: Double
    let knobBindings: [ComposeKnobBinding]
    /// 音源カードだけが持つ、出口 Trim の持ち主（MIDI FX / Audio FX は nil）
    var trimSlot: InstrumentSlot? = nil
    let isFocused: Bool
    let isPinned: Bool
    let isPerformanceLocked: Bool
    let onFocus: () -> Void
    /// ダブルクリック = ピン留め（既にピン留め済みなら何もしない）
    let onPin: () -> Void
    let onTogglePin: () -> Void
    let onOpenWindow: () -> Void
    let onToggleBypass: () -> Void
    let onRemove: (() -> Void)?

    @StateObject private var knobs = FlowKnobActivityModel()

    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: CreoUITokens.radiusS) }
    private var elevated: Bool { zElevation > 0 }

    private var kindLabel: String {
        switch node.kind {
        case .midiFX: return "MIDI FX"
        case .instrument: return "INST"
        case .audioFX: return "FX"
        }
    }

    private var kindAccent: Color {
        switch node.kind {
        case .midiFX: return theme.textTertiary
        case .instrument: return theme.brandPrimary
        case .audioFX: return theme.textSecondary
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 4) {
                Text(kindLabel)
                    .font(LadylandFont.chipHeading)
                    .foregroundColor(elevated ? theme.brandPrimary : kindAccent)
                if elevated {
                    Text(knobRangeLabel)
                        .font(LadylandFont.chip)
                        .foregroundColor(theme.brandPrimary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
                Button(action: onTogglePin) {
                    Image(systemName: isPinned ? "pin.fill" : "pin")
                        .font(.system(size: 9))
                        .foregroundColor(isPinned ? theme.brandPrimary : theme.textTertiary)
                }
                .buttonStyle(.plain)
                .help(isPinned
                    ? language.text("Unpin from Focus Group", "下段のピン留めを外す", "Aus Fokusgruppe lösen")
                    : language.text("Pin to Focus Group", "下段にピン留め", "In Fokusgruppe anheften"))
                if node.kind != .instrument {
                    Button(action: onToggleBypass) {
                        Image(systemName: "power")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundColor(node.bypassed ? theme.textTertiary : theme.brandPrimary)
                    }
                    .buttonStyle(.plain)
                    .help(node.bypassed
                        ? language.text("Bypassed — click to enable", "バイパス中 — クリックで有効", "Umgangen — klicken zum Aktivieren")
                        : language.text("Active — click to bypass", "有効 — クリックでバイパス", "Aktiv — klicken zum Umgehen"))
                }
            }

            Text(node.name)
                .font(LadylandFont.deskBody.weight(.semibold))
                .foregroundColor(node.bypassed ? theme.textTertiary : theme.textPrimary)
                .strikethrough(node.bypassed)
                .lineLimit(1)
                .truncationMode(.tail)

            Spacer(minLength: 0)

            // 固定ベゼル: 値ピル（回している間だけ。普段は音源の Trim）とミニノブバー。枠の外へは何も出さない
            ZStack(alignment: .topLeading) {
                if let trimSlot {
                    TrimControl(slot: trimSlot, width: size.width - 16)
                }
                if let active = knobs.activePosition, elevated {
                    Text(knobs.activeText)
                        .font(LadylandFont.chipBold)
                        .foregroundColor(theme.brandPrimary)
                        .lineLimit(1)
                        .padding(.horizontal, 5)
                        .frame(maxWidth: .infinity, minHeight: 14, maxHeight: 14, alignment: .leading)
                        .background(RoundedRectangle(cornerRadius: CreoUITokens.radiusXs).fill(theme.surfaceBgBase))
                        .id(active)
                }
            }
            .frame(height: 14)

            knobBars
                .frame(height: 4)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        // ⚠️ 寸法は固定 — 浮上・ノブ操作でサイズを変えない（scale = 1.0、テストで 0.0pt を検証）
        .frame(width: size.width, height: size.height, alignment: .topLeading)
        .background(shape.fill(elevated ? theme.surfaceSurface : theme.surfaceBgBase))
        .overlay(alignment: .top) {
            if elevated {
                // 上端リムハイライト（光が上から当たっている = 手前にある）
                Rectangle()
                    .fill(Color.white.opacity(0.22))
                    .frame(height: 1)
                    .padding(.horizontal, CreoUITokens.radiusS)
                    .allowsHitTesting(false)
            }
        }
        .overlay(
            shape.strokeBorder(
                isFocused || elevated ? theme.brandPrimary : theme.surfaceBorder,
                lineWidth: isFocused ? 1.6 : 1)
            .allowsHitTesting(false)
        )
        .compositingGroup()
        .shadow(color: .black.opacity(elevated ? 0.32 : 0), radius: elevated ? 3 : 0, y: elevated ? 3 : 0)
        .contentShape(shape)
        .gesture(
            TapGesture(count: 2).onEnded { onPin() }
                .exclusively(before: TapGesture().onEnded { onFocus() })
        )
        .contextMenu {
            Button(language.text("Show in Focus Group", "下段に表示", "In Fokusgruppe zeigen"), action: onFocus)
            Button(isPinned
                ? language.text("Unpin", "ピン留めを外す", "Lösen")
                : language.text("Pin", "ピン留め", "Anheften"), action: onTogglePin)
            Button(language.text("Open in Separate Window", "別ウィンドウで開く", "In eigenem Fenster öffnen"), action: onOpenWindow)
            if node.kind != .instrument {
                Button(node.bypassed
                    ? language.text("Enable", "有効にする", "Aktivieren")
                    : language.text("Bypass", "バイパス", "Umgehen"), action: onToggleBypass)
            }
            if let onRemove, !isPerformanceLocked {
                Divider()
                Button(language.text("Remove", "削除", "Entfernen"), role: .destructive, action: onRemove)
            }
        }
        .help(node.name)
        .onAppear { knobs.bind(elevated ? knobBindings : []) }
        .onDisappear { knobs.stop() }
        .onChange(of: knobBindings.map(\.identity)) { _, _ in knobs.bind(elevated ? knobBindings : []) }
        .onChange(of: elevated) { _, lifted in knobs.bind(lifted ? knobBindings : []) }
    }

    private var knobRangeLabel: String {
        let positions = knobBindings.map { $0.position + 1 }
        guard let first = positions.min(), let last = positions.max() else { return "" }
        return first == last ? "K\(first)" : "K\(first)–\(last)"
    }

    /// ミニノブバー（席 1-8 の固定位置。割当の無い席は空の溝）
    private var knobBars: some View {
        HStack(spacing: 3) {
            ForEach(0..<KnobPages.perPage, id: \.self) { position in
                let bound = knobBindings.contains { $0.position == position }
                let value = knobs.normalized[position] ?? 0
                GeometryReader { proxy in
                    ZStack(alignment: .leading) {
                        Capsule().fill(theme.surfaceBorder.opacity(bound ? 1 : 0.35))
                        if bound && elevated {
                            Capsule()
                                .fill(knobs.activePosition == position ? theme.brandPrimary : theme.textSecondary)
                                .frame(width: max(2, proxy.size.width * value))
                        }
                    }
                }
            }
        }
    }
}
