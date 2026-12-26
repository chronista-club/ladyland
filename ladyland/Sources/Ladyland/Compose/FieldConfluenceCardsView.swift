//! Compose 右端の **合流** — DarkNight からの Vision ピアカードと、最終到達の `◈ FIELD`（club-field SSOT）カード
//! （design/20 §2、mako 裁定 2026-12-20「Ladyland からの sound、Darknight からの vision が field に集まっていく」）。
//!
//! どちらも角丸アイテム個体。値はすべて `FieldLink.ssot`（remoteSlots の純粋投影）から読む —
//! Field が SSOT なので、手元の値ではなく Field に載った値を見せる。

import CreoUI
import SwiftUI

/// `🎥 vision.camera` / `💡 vision.light` — DarkNight が Field に書いた Vision の受信状態
struct VisionPeerCardView: View {
    @Environment(\.appLanguage) private var language
    @Environment(\.creoTheme) private var theme
    @ObservedObject var fieldLink: FieldLink
    let kind: ClubFieldVisionKind
    let size: CGSize

    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: CreoUITokens.radiusS) }

    var body: some View {
        let ssot = fieldLink.ssot
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 4) {
                Text(kind == .camera ? "🎥" : "💡")
                    .font(LadylandFont.chip)
                Text(kind.slotName)
                    .font(LadylandFont.chipBold)
                    .foregroundColor(theme.textSecondary)
                Spacer(minLength: 0)
                Text("DarkNight")
                    .font(LadylandFont.chip)
                    .foregroundColor(theme.textTertiary)
            }
            Text(summary(ssot))
                .font(LadylandFont.deskBody.weight(.semibold))
                .foregroundColor(isPresent(ssot) ? theme.textPrimary : theme.textTertiary)
                .lineLimit(1)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .frame(width: size.width, height: size.height, alignment: .topLeading)
        .background(shape.fill(theme.surfaceSurface))
        .overlay(
            shape.strokeBorder(theme.brandSecondary.opacity(isPresent(ssot) ? 0.9 : 0.35), lineWidth: 1)
                .allowsHitTesting(false))
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(kind.slotName) \(summary(ssot))")
    }

    private func isPresent(_ ssot: ClubFieldSSOTSnapshot) -> Bool {
        kind == .camera ? ssot.camera != nil : ssot.light != nil
    }

    private func summary(_ ssot: ClubFieldSSOTSnapshot) -> String {
        let waiting = language.text("Waiting…", "待機中…", "Wartet…")
        switch kind {
        case .camera:
            return ssot.camera.map { "rig: \($0.rig)" } ?? waiting
        case .light:
            guard let light = ssot.light else { return waiting }
            if light.blackout { return "BLACKOUT" }
            if light.released { return language.text("Released", "解放", "Freigegeben") }
            func pct(_ value: Double?) -> String { value.map { "\(Int(($0 * 100).rounded()))%" } ?? "–" }
            return "ceil \(pct(light.ceiling)) · floor \(pct(light.floor))"
        }
    }
}

/// `◈ FIELD` — club-field SSOT ノード（アドレス・4 段階スコープ・接続ランプ・4 ステム・Pulse・Vision・Cue）
struct FieldSSOTCardView: View {
    @Environment(\.appLanguage) private var language
    @Environment(\.creoTheme) private var theme
    @EnvironmentObject private var appState: AppState
    @ObservedObject var fieldLink: FieldLink
    let size: CGSize
    let isPerformanceLocked: Bool

    /// クイック Cue（`appState.sendFloorBurstCue(kind, label: "ladyland")`）
    static let quickCues: [(kind: String, title: String)] = [
        ("drop", "Drop"), ("build", "Build"), ("break", "Break"), ("pulse", "Pulse"),
    ]

    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: CreoUITokens.radiusM) }

    var body: some View {
        let ssot = fieldLink.ssot
        let target = fieldLink.effectiveTarget
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 4) {
                Text("◈ FIELD")
                    .font(LadylandFont.chipBold)
                    .foregroundColor(theme.brandPrimary)
                Text(target.canonical)
                    .font(LadylandFont.deskBody.weight(.semibold))
                    .foregroundColor(theme.textPrimary)
                    .lineLimit(1)
                Spacer(minLength: 0)
                Text(target.scope.badgeTitle(in: language))
                    .font(LadylandFont.chip)
                    .foregroundColor(target.isHubPublishable ? theme.semanticWarningText : theme.textSecondary)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(RoundedRectangle(cornerRadius: CreoUITokens.radiusXs).fill(theme.surfaceBgBase))
            }
            connectionLamp
            VStack(spacing: 3) {
                ForEach(BandPart.allCases) { part in
                    stemRow(part, stem: ssot.stems[part])
                }
            }
            HStack(spacing: 8) {
                Text(pulseText(ssot.pulse))
                    .font(LadylandFont.chip)
                    .foregroundColor(theme.textSecondary)
                Spacer(minLength: 0)
                visionBadge("CAM", present: ssot.camera != nil)
                visionBadge("LIGHT", present: ssot.light != nil)
            }
            Text(cueText(ssot.cue))
                .font(LadylandFont.chip)
                .foregroundColor(theme.textTertiary)
                .lineLimit(1)
            HStack(spacing: 4) {
                ForEach(Self.quickCues, id: \.kind) { cue in
                    Button {
                        appState.sendFloorBurstCue(cue.kind, label: ClubFieldCueEvent.defaultLabel)
                    } label: {
                        Text(cue.title)
                            .font(LadylandFont.chip)
                            .foregroundColor(fieldLink.connected ? theme.textSecondary : theme.textTertiary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(RoundedRectangle(cornerRadius: CreoUITokens.radiusXs).fill(theme.surfaceBgBase))
                    }
                    .buttonStyle(.plain)
                    .disabled(!fieldLink.connected)
                }
            }
        }
        .padding(8)
        .frame(width: size.width, height: size.height, alignment: .topLeading)
        .background(shape.fill(theme.surfaceSurface))
        .overlay(shape.strokeBorder(theme.brandPrimary, lineWidth: 2).allowsHitTesting(false))
        .compositingGroup()
        .shadow(color: .black.opacity(0.28), radius: 3, y: 3)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Field \(target.canonical)")
    }

    private var connectionLamp: some View {
        HStack(spacing: 4) {
            Circle()
                .fill(fieldLink.connected ? theme.semanticSuccessText : theme.textTertiary.opacity(0.5))
                .frame(width: 6, height: 6)
            Text(fieldLink.connected
                ? language.text("Connected", "接続中", "Verbunden")
                : language.text("Waiting", "待機中", "Wartet"))
                .font(LadylandFont.chip)
                .foregroundColor(fieldLink.connected ? theme.semanticSuccessText : theme.textTertiary)
        }
    }

    private func stemRow(_ part: BandPart, stem: ClubFieldSoundStemPayload?) -> some View {
        let level = AudioMeterMath.meterNormalized(linearPeak: stem?.level ?? 0)
        let peak = CGFloat(AudioMeterMath.meterNormalized(linearPeak: stem?.peak ?? 0))
        return HStack(spacing: 4) {
            Text(part.shortTitle)
                .font(LadylandFont.chipBold)
                .foregroundColor(part.accentColor)
                .frame(width: 34, alignment: .leading)
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    AnalogMeter(
                        levels: [level], axis: .horizontal,
                        gradient: theme.meterGradient(from: part.accentColor),
                        track: theme.surfaceBgBase, cap: theme.textPrimary, thickness: 6)
                        .opacity(stem?.muted == true ? 0.3 : 1)
                    Rectangle()
                        .fill(theme.textSecondary)
                        .frame(width: 1)
                        .offset(x: geo.size.width * peak)
                }
            }
            .frame(height: 6)
            Text("\(stem?.voices ?? 0)")
                .font(LadylandFont.chip)
                .foregroundColor(theme.textTertiary)
                .frame(width: 18, alignment: .trailing)
        }
    }

    private func visionBadge(_ title: String, present: Bool) -> some View {
        Text(title)
            .font(LadylandFont.chipBold)
            .foregroundColor(present ? theme.brandSecondary : theme.textTertiary.opacity(0.6))
    }

    private func pulseText(_ pulse: FloorBurstPulse?) -> String {
        guard let pulse else { return "BPM –" }
        let bpm = pulse.bpm.map { String(format: "%.1f", $0) } ?? "–"
        return "BPM \(bpm) · " + (pulse.playing ? "▶ Playing" : "■ Stopped")
    }

    private func cueText(_ cue: ClubFieldCueEvent?) -> String {
        guard let cue else { return language.text("Cue: –", "Cue: –", "Cue: –") }
        return "Cue #\(cue.seq) \(cue.kind)" + (cue.label.map { " · \($0)" } ?? "")
    }
}
