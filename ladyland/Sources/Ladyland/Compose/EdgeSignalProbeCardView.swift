//! **単一エッジ Probe ポップオーバー**（design/20 §5、Step 1 `SignalProbeController` に束縛）。
//!
//! 画面全体で高々 1 個。Probe していない間は**生成すらしない**（描画・タイマー負荷ゼロ —
//! 呼び出し側が `activePoint != nil` のときだけ置く）。波形は Step 1 の SPSC リングから読むだけで、
//! ここから `installTap` などの拾い口は一切足さない（単一オンデマンド契約、Non-goal 4）。

import CreoUI
import SwiftUI

struct EdgeSignalProbeCardView: View {
    @Environment(\.appLanguage) private var language
    @Environment(\.creoTheme) private var theme
    @EnvironmentObject private var appState: AppState
    @ObservedObject var probe: SignalProbeController
    let point: SignalProbePoint
    let title: String

    static let size = CGSize(width: 248, height: 112)

    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: CreoUITokens.radiusM) }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 4) {
                Text("🎧 PROBE")
                    .font(LadylandFont.chipBold)
                    .foregroundColor(theme.brandPrimary)
                Text(title)
                    .font(LadylandFont.chip)
                    .foregroundColor(theme.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 0)
                Button { probe.select(nil) } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundColor(theme.textTertiary)
                }
                .buttonStyle(.plain)
                .help(language.text("Stop probing", "プローブを外す", "Abhören beenden"))
            }

            // 30fps の単一 Canvas（Probe 中のこの 1 枚だけ）
            TimelineView(.animation(minimumInterval: 1.0 / 30)) { _ in
                Canvas { context, size in
                    if point.isMIDI {
                        drawMIDI(probe.readMIDISnapshot(), in: &context, size: size)
                    } else {
                        drawWaveform(probe.readWaveformSnapshot(frames: 512), in: &context, size: size)
                    }
                }
            }
            .frame(height: 40)
            .background(RoundedRectangle(cornerRadius: CreoUITokens.radiusXs).fill(theme.surfaceBgBase))

            HStack(spacing: 6) {
                cueToggle
                destinationBadge
                Spacer(minLength: 0)
                statusNote
            }
        }
        .padding(8)
        .frame(width: Self.size.width, height: Self.size.height, alignment: .topLeading)
        .background(shape.fill(theme.surfaceSurface))
        .overlay(shape.strokeBorder(theme.brandPrimary, lineWidth: 1.6).allowsHitTesting(false))
        .compositingGroup()
        .shadow(color: .black.opacity(0.32), radius: 3, y: 3)
    }

    // MARK: - Cue

    private var cueToggle: some View {
        Button {
            probe.isCueMonitoring.toggle()
        } label: {
            Text(probe.isCueMonitoring ? "🎧 Cue ON" : "🎧 Cue")
                .font(LadylandFont.chipBold)
                .foregroundColor(probe.isCueMonitoring ? theme.surfaceBgBase : theme.textPrimary)
                .padding(.horizontal, 8)
                .frame(height: 18)
                .background(Capsule().fill(probe.isCueMonitoring ? theme.brandPrimary : theme.surfaceBgBase))
                .overlay(Capsule().strokeBorder(theme.brandPrimary, lineWidth: 1))
        }
        .buttonStyle(.plain)
        .disabled(point.isMIDI || cueBlocked)
        .help(cueHelp)
    }

    /// In-Place は Main を差し替えるので Play ロック・WAV 録音中は塞がる（Step 1 のガード）
    private var cueBlocked: Bool {
        !CueMonitorGate.allowsCue(
            destination: probe.destination, performanceLocked: probe.performanceLocked, recording: probe.recording)
    }

    private var cueHelp: String {
        if point.isMIDI {
            return language.text("MIDI edges cannot be monitored as audio", "MIDI エッジは音として検聴できません", "MIDI-Kanten sind nicht hörbar")
        }
        if cueBlocked {
            return probe.recording
                ? language.text("In-Place Cue is blocked while recording WAV", "WAV 録音中は In-Place Cue を使えません", "In-Place-Cue ist während der WAV-Aufnahme gesperrt")
                : language.text("In-Place Cue is blocked on the Play stage", "Play ステージでは In-Place Cue を使えません", "In-Place-Cue ist auf der Play-Bühne gesperrt")
        }
        return language.text("Listen to this edge", "このエッジを検聴", "Diese Kante abhören")
    }

    private var destinationBadge: some View {
        Text(destinationLabel)
            .font(LadylandFont.chip)
            .foregroundColor(theme.textSecondary)
            .lineLimit(1)
            .padding(.horizontal, 5)
            .frame(height: 16)
            .background(RoundedRectangle(cornerRadius: CreoUITokens.radiusXs).fill(theme.surfaceBgSubtle))
            .help(probe.destination.localizedTitle(in: language, deviceName: deviceName))
    }

    private var deviceName: String? {
        guard case .separateDevice(let uid) = probe.destination else { return nil }
        return appState.outputDevices.first { $0.uid == uid }?.name
    }

    private var destinationLabel: String {
        switch probe.destination {
        case .inPlaceMain: return "In-Place"
        case .sameDevicePair(let start): return "Out \(start)–\(start + 1)"
        case .separateDevice(let uid): return deviceName ?? uid
        }
    }

    @ViewBuilder
    private var statusNote: some View {
        if probe.cueRouteStatus == .unavailable {
            Text(language.text("⚠︎ Unavailable", "⚠︎ 出力できません", "⚠︎ Nicht verfügbar"))
                .font(LadylandFont.chipBold)
                .foregroundColor(theme.semanticWarningText)
                .help(language.text(
                    "The Cue output is not available (missing channels or device). Main output is unaffected.",
                    "Cue の出力先が使えません（ch 不足・デバイス不在）。Main は影響を受けません。",
                    "Der Cue-Ausgang ist nicht verfügbar (fehlende Kanäle oder Gerät). Der Hauptausgang bleibt unberührt."))
        } else if cueBlocked && !point.isMIDI {
            Text(probe.recording
                ? language.text("● REC guard", "● 録音中ガード", "● REC-Sperre")
                : language.text("Play lock", "Play ロック", "Play-Sperre"))
                .font(LadylandFont.chip)
                .foregroundColor(theme.textTertiary)
        }
    }

    // MARK: - 描画

    private func drawWaveform(_ snapshot: ProbeWaveformSnapshot, in context: inout GraphicsContext, size: CGSize) {
        let mid = size.height / 2
        var axis = Path()
        axis.move(to: CGPoint(x: 0, y: mid))
        axis.addLine(to: CGPoint(x: size.width, y: mid))
        context.stroke(axis, with: .color(theme.surfaceBorder), lineWidth: 0.5)
        for (samples, color) in [(snapshot.left, theme.brandPrimary), (snapshot.right, theme.textSecondary)] {
            guard samples.count > 1 else { continue }
            var path = Path()
            let step = size.width / CGFloat(samples.count - 1)
            for (i, sample) in samples.enumerated() {
                let point = CGPoint(x: CGFloat(i) * step, y: mid - CGFloat(max(-1, min(1, sample))) * (mid - 2))
                if i == 0 { path.move(to: point) } else { path.addLine(to: point) }
            }
            context.stroke(path, with: .color(color.opacity(color == theme.brandPrimary ? 1 : 0.6)), lineWidth: 1.2)
        }
    }

    /// 通過ノート粒（直近 2 秒を右端 = 今として流す）
    private func drawMIDI(_ events: [ProbeMIDIEvent], in context: inout GraphicsContext, size: CGSize) {
        let now = DispatchTime.now().uptimeNanoseconds / 1_000_000
        let window: Double = 2000
        for event in events where event.isNoteOn {
            let age = Double(now &- event.timestampMillis)
            guard age >= 0, age <= window else { continue }
            let x = size.width * CGFloat(1 - age / window)
            let y = size.height * CGFloat(1 - Double(event.note) / 127)
            let r = 1.5 + CGFloat(event.velocity) / 127 * 2.5
            context.fill(
                Path(ellipseIn: CGRect(x: x - r, y: y - r, width: r * 2, height: r * 2)),
                with: .color(theme.brandPrimary.opacity(0.35 + 0.65 * (1 - age / window))))
        }
    }
}

extension SignalProbePoint {
    /// Probe ポップオーバーの見出し
    func localizedTitle(in language: AppLanguage, trackName: (Int) -> String, busName: (Int) -> String) -> String {
        switch self {
        case .trackMIDIInput(let t): return "\(trackName(t)) · MIDI In"
        case .trackMIDIFXOutput(let t, _): return "\(trackName(t)) · MIDI FX Out"
        case .trackInstrumentMIDIInput(let t): return "\(trackName(t)) · → Inst"
        case .trackInstrumentOutput(let t): return "\(trackName(t)) · Inst Out"
        case .trackAudioFXOutput(let t, _): return "\(trackName(t)) · FX Out"
        case .trackPostFader(let t): return "\(trackName(t)) · Post-Fader"
        case .busAudioFXOutput(let b, _): return "\(busName(b)) · FX Out"
        case .busPostFader(let b): return "\(busName(b)) · Post-Fader"
        case .masterAudioFXOutput: return "Master · FX Out"
        case .masterOutput: return language.text("Master Out", "Master 出口", "Master-Ausgang")
        }
    }
}
