//! 仮想 ROTO 盤面 — 実機へ投影しているのと同じ `RotoSurfaceSnapshot` を 2 枚のカードで描く。
//!
//! 上段は 8 ノブ、下段はページかトラックの 8 パッド。パッドと矢印は実機のボタンと同じ
//! `RotoVcm` を通る。上段は一覧を開いていても見えたままなので、ノブはいつでも動かせる。
//! `RotoService` を直接観測する — ノブを回すたびにアプリ全体を描き直さないため。

import AppKit
import CreoUI
import RotoKit
import SwiftUI

struct RotoVirtualSurfaceView: View {
    @Environment(\.appLanguage) private var language
    @Environment(\.creoTheme) private var theme
    @ObservedObject var roto: RotoService

    private var surface: RotoSurfaceSnapshot { roto.vcmSnapshot }

    var body: some View {
        VStack(alignment: .leading, spacing: CreoUITokens.spacingS) {
            header
            navigation
            card {
                LazyVGrid(
                    columns: Array(repeating: GridItem(.flexible(), spacing: CreoUITokens.spacingXs), count: 4),
                    spacing: CreoUITokens.spacingXs
                ) {
                    ForEach(surface.upper.indices, id: \.self) { slot in
                        RotoKnobCell(
                            knob: surface.upper[slot],
                            onTurn: { roto.turnVcmKnob(slot, norm: $0) },
                            onReset: { roto.resetVcmKnob(slot) })
                    }
                }
            }
            card {
                HStack(spacing: 3) {
                    ForEach(surface.lower.indices, id: \.self) { pad(surface.lower[$0], slot: $0) }
                }
            }
        }
    }

    private var header: some View {
        HStack(spacing: CreoUITokens.spacingS) {
            Circle()
                .fill(roto.connected ? theme.semanticSuccessText : theme.textSecondary)
                .frame(width: 8, height: 8)
            Text(roto.connected
                ? language.text("ROTO Connected", "ROTO 接続中", "ROTO verbunden")
                : language.text("ROTO Disconnected", "ROTO 未接続", "ROTO getrennt"))
                .font(LadylandFont.deskCaption)
                .foregroundColor(theme.textSecondary)
            Spacer(minLength: 0)
            Text(verbatim: roto.usesVcm ? "VCM DAW/MIX · 0-Flash" : "Legacy SMART")
                .font(LadylandFont.logCompact)
                .foregroundColor(roto.usesVcm ? theme.brandPrimary : theme.semanticWarningText)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(theme.surfaceBgSubtle, in: Capsule())
        }
        .lineLimit(1)
    }

    private var navigation: some View {
        HStack(spacing: CreoUITokens.spacingXs) {
            ForEach(RotoVcmLevel.allCases, id: \.self) { level in
                let selected = surface.level == level
                Button { roto.setVcmLevel(level) } label: {
                    Text(title(of: level))
                        .font(LadylandFont.deskCaption)
                        .foregroundColor(selected ? theme.brandPrimary : theme.textSecondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(
                            selected ? theme.brandPrimarySubtle : theme.surfaceBgSubtle,
                            in: RoundedRectangle(cornerRadius: CreoUITokens.radiusXs))
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
            Spacer(minLength: 0)
            arrow(-1, "chevron.left", language.text("Previous", "前へ", "Zurück"), enabled: surface.canPrev)
            Text(verbatim: surface.level == .controls
                ? "P\(surface.page + 1)" : "\(surface.windowIndex + 1)/\(surface.windowCount)")
                .font(LadylandFont.deskNumber)
                .foregroundColor(theme.textPrimary)
            arrow(1, "chevron.right", language.text("Next", "次へ", "Weiter"), enabled: surface.canNext)
        }
        .lineLimit(1)
    }

    private func title(of level: RotoVcmLevel) -> String {
        switch level {
        case .controls: language.text("Controls", "ノブ", "Regler")
        case .pages: language.text("Pages", "ページ", "Seiten")
        case .tracks: language.text("Tracks", "トラック", "Tracks")
        }
    }

    private func arrow(_ delta: Int, _ symbol: String, _ label: String, enabled: Bool) -> some View {
        Button { roto.stepVcm(delta) } label: { Image(systemName: symbol) }
            .buttonStyle(.borderless)
            .disabled(!enabled)
            .accessibilityLabel(label)
    }

    private func card(@ViewBuilder _ content: () -> some View) -> some View {
        content()
            .padding(CreoUITokens.spacingS)
            .frame(maxWidth: .infinity)
            .background(theme.surfaceBgSubtle, in: RoundedRectangle(cornerRadius: CreoUITokens.radiusS))
            .overlay(
                RoundedRectangle(cornerRadius: CreoUITokens.radiusS)
                    .stroke(theme.surfaceBorderSubtle, lineWidth: 0.5))
    }

    private func pad(_ pad: RotoVcmPad, slot: Int) -> some View {
        Button { roto.activateVcmPad(slot) } label: {
            VStack(spacing: 2) {
                Rectangle()
                    .fill(pad.target == nil ? theme.surfaceBorderSubtle : RotoPaletteMap.color(pad.colorIndex))
                    .frame(height: 3)
                Text(verbatim: pad.lcd)
                    .font(pad.active ? LadylandFont.chipBold : LadylandFont.chip)
                    .foregroundColor(pad.active ? theme.textPrimary : theme.textSecondary)
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity, minHeight: 24)
            }
            .background(pad.active ? theme.brandPrimarySubtle : theme.surfaceBgBase)
            .clipShape(RoundedRectangle(cornerRadius: CreoUITokens.radiusXs))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(pad.target == nil)
        .opacity(pad.target == nil ? 0.4 : 1)
        .help(pad.label)
        .accessibilityLabel(pad.label)
        .accessibilityAddTraits(pad.active ? .isSelected : [])
    }
}

/// 上段の 1 ノブ。上下ドラッグで値、ダブルクリックで初期値
private struct RotoKnobCell: View {
    @Environment(\.appLanguage) private var language
    @Environment(\.creoTheme) private var theme
    let knob: RotoVcmKnob
    let onTurn: (Double) -> Void
    let onReset: () -> Void

    /// 端から端まで動かすドラッグの長さ（pt）
    private static let travel = 160.0
    @State private var drag: (origin: CGPoint, norm: Double)?

    var body: some View {
        let color = RotoPaletteMap.color(knob.colorIndex)
        VStack(alignment: .leading, spacing: 3) {
            Rectangle().fill(knob.occupied ? color : theme.surfaceBorderSubtle).frame(height: 3)
            Text(verbatim: knob.occupied ? knob.lcd : "–")
                .font(LadylandFont.logCompact)
                .foregroundColor(knob.occupied ? theme.textPrimary : theme.textTertiary)
            Text(verbatim: knob.occupied ? knob.valueText : " ")
                .font(LadylandFont.chip.monospacedDigit())
                .foregroundColor(theme.textSecondary)
            GeometryReader { area in
                ZStack(alignment: .leading) {
                    Rectangle().fill(theme.surfaceBorderSubtle)
                    Rectangle().fill(theme.brandPrimary)
                        .frame(width: area.size.width * min(max(knob.norm ?? 0, 0), 1))
                }
            }
            .frame(height: 4)
        }
        .lineLimit(1)
        .padding(4)
        .background(theme.surfaceBgBase, in: RoundedRectangle(cornerRadius: CreoUITokens.radiusXs))
        .opacity(knob.occupied ? 1 : 0.4)
        .contentShape(Rectangle())
        .gesture(DragGesture(minimumDistance: 1)
            .onChanged { move in
                if drag?.origin != move.startLocation { drag = (move.startLocation, knob.norm ?? 0) }
                guard let drag else { return }
                let fine = NSEvent.modifierFlags.contains(.shift) ? 0.1 : 1
                turn(to: drag.norm - Double(move.translation.height) / Self.travel * fine)
            }
            .onEnded { _ in drag = nil })
        .simultaneousGesture(TapGesture(count: 2).onEnded(onReset))
        .allowsHitTesting(knob.occupied)
        .help(language.text(
            "\(knob.label) — drag up or down, Shift for fine, double-click to reset",
            "\(knob.label) — 上下ドラッグで調整、Shift で微調整、ダブルクリックで初期値",
            "\(knob.label) — auf/ab ziehen, Shift für fein, Doppelklick setzt zurück"))
        .accessibilityElement()
        .accessibilityHidden(!knob.occupied)
        .accessibilityLabel(knob.label)
        .accessibilityValue(knob.valueText)
        .accessibilityAdjustableAction { turn(to: (knob.norm ?? 0) + ($0 == .increment ? 0.05 : -0.05)) }
    }

    private func turn(to norm: Double) { onTurn(min(max(norm, 0), 1)) }
}
