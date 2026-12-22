//! **Finger Sampler 50 の画面**（Calm Tone / 非チカチカ）。
//!
//! - パッドが鳴っても**カードの背景・枠・寸法は動かさない**。動くのは小さなドットの輝度だけ
//! - 区画（外枠・ペイン境界）は直角 0pt、押せるもの（ボタン・パッド・チップ）だけ角丸
//!
//! 上段 = モードと A1–A8 の状態・読み込み、中段 = 波形スライサーと 26 パッド、
//! 下段 = フォーカス中（Last-Hit 追従）Zone の編集。

import CreoUI
import SwiftUI
import UniformTypeIdentifiers

struct LadyMultiSamplerView: View {
    @Environment(\.appLanguage) private var language
    @Environment(\.creoTheme) private var theme
    let sampler: LadyMultiSampler

    @State private var importing = false
    @State private var importTarget: FgdpPadID?
    @State private var message: String?
    @State private var loading = false
    @State private var dragAnchor: Double?

    var body: some View {
        // 20fps の写し。毎 tick 動くのは波形カーソル・選択範囲・パッドのドット輝度だけ。
        // 操作コントロール（上段・Snap・下段の Zone 編集）は Equatable な子 View にして、
        // 自分の状態が変わった tick にしか body を回さない（メニュー / ピッカー / スライダーを 20fps で組み直さない）
        TimelineView(.periodic(from: .now, by: 0.05)) { _ in
            let snap = sampler.snapshot()
            VStack(alignment: .leading, spacing: 0) {
                SamplerTopBar(
                    state: SamplerTopBar.State(snap, message: message),
                    sampler: sampler,
                    onLoadBounce: { load($0, to: nil) },
                    onOpen: { importTarget = nil; importing = true },
                    onMessage: { message = $0 }
                )
                .equatable()
                divider
                HStack(alignment: .top, spacing: 0) {
                    VStack(alignment: .leading, spacing: CreoUITokens.spacingXs) {
                        slicer(snap)
                        SamplerSnapPicker(markSnap: sampler.markSnap, sampler: sampler).equatable()
                    }
                    .padding(CreoUITokens.spacingS)
                    .frame(maxWidth: .infinity)
                    Rectangle().fill(theme.surfaceBorder).frame(width: 1)
                    padMap(snap).frame(width: 360)
                }
                divider
                SamplerZoneEditor(
                    state: SamplerZoneEditor.State(snap),
                    sampler: sampler,
                    onMessage: { message = $0 }
                )
                .equatable()
            }
            .overlay(Rectangle().stroke(theme.surfaceBorder, lineWidth: 1))
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.audio], allowsMultipleSelection: false) { result in
            guard case let .success(urls) = result, let url = urls.first else { return }
            load(url, to: importTarget)
        }
    }

    private var divider: some View { Rectangle().fill(theme.surfaceBorder).frame(height: 1) }

    /// 長尺は変換に時間がかかるので main の外で読む
    private func load(_ url: URL, to pad: FgdpPadID?) {
        loading = true
        message = language.text("Loading \(url.lastPathComponent)…", "\(url.lastPathComponent) を読み込み中…",
                                "Lade \(url.lastPathComponent)…")
        let sampler = sampler
        Task.detached {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            let failure: String?
            do {
                if let pad { try sampler.assignFile(url: url, to: pad) } else { try sampler.loadSessionSource(url: url) }
                failure = nil
            } catch {
                failure = error.localizedDescription
            }
            await MainActor.run {
                loading = false
                message = failure ?? url.deletingPathExtension().lastPathComponent
            }
        }
    }

    // MARK: - 中段: 波形スライサー

    private func slicer(_ snap: LadyMultiSampler.Snapshot) -> some View {
        VStack(alignment: .leading, spacing: CreoUITokens.spacingXs) {
            HStack {
                Text(snap.sessionName ?? language.text("No session source — open a recording or pick from Bounces",
                                                      "セッション音源なし — 録音を開くか Bounces から選ぶ",
                                                      "Keine Session-Quelle"))
                    .font(LadylandFont.caption)
                    .foregroundColor(snap.sessionName == nil ? theme.textTertiary : theme.textPrimary)
                    .lineLimit(1)
                Spacer(minLength: 0)
                if let selection = snap.selection {
                    Text(String(format: "%.3f – %.3f s", selection.start, selection.end))
                        .font(LadylandFont.captionNumber).foregroundColor(theme.textSecondary)
                }
                Button(snap.auditionSeconds == nil ? "▶︎ A1" : "■ A1") {
                    if snap.auditionSeconds == nil { sampler.startAudition() } else { sampler.stopAudition() }
                }
                .controlSize(.small)
                .disabled(snap.sessionName == nil)
            }
            waveform(snap)
                .frame(height: 120)
        }
    }

    private func waveform(_ snap: LadyMultiSampler.Snapshot) -> some View {
        GeometryReader { geo in
            let width = max(1, geo.size.width)
            let duration = max(0.0001, snap.sessionDuration)
            ZStack(alignment: .topLeading) {
                Rectangle().fill(theme.surfaceBgSubtle)
                if let envelope = snap.sessionEnvelope, !envelope.isEmpty {
                    Canvas { context, size in
                        let count = envelope.lows.count
                        let mid = size.height / 2
                        var path = Path()
                        for index in 0..<count {
                            let x = size.width * CGFloat(index) / CGFloat(count)
                            path.move(to: CGPoint(x: x, y: mid - CGFloat(envelope.highs[index]) * mid))
                            path.addLine(to: CGPoint(x: x, y: mid - CGFloat(envelope.lows[index]) * mid))
                        }
                        context.stroke(path, with: .color(theme.textSecondary), lineWidth: 1)
                    }
                    .drawingGroup()
                    .allowsHitTesting(false)
                }
                if let selection = snap.selection {
                    let x0 = width * selection.start / duration, x1 = width * selection.end / duration
                    Rectangle().fill(theme.brandPrimary.opacity(0.18))
                        .frame(width: max(1, x1 - x0)).offset(x: x0)
                    handle.offset(x: x0)
                    handle.offset(x: x1 - 2)
                }
                if let start = snap.markStartSeconds {
                    Rectangle().fill(theme.semanticWarningText).frame(width: 1).offset(x: width * start / duration)
                }
                if let end = snap.markEndSeconds {
                    Rectangle().fill(theme.semanticWarningText).frame(width: 1).offset(x: width * end / duration)
                }
                if let cursor = snap.auditionSeconds {
                    Rectangle().fill(theme.semanticSuccessText).frame(width: 1)
                        .offset(x: width * min(1, cursor / duration))
                }
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 2).onChanged { value in
                let seconds = { (x: CGFloat) in min(max(0, Double(x / width)), 1) * duration }
                let anchor = dragAnchor ?? seconds(value.startLocation.x)
                dragAnchor = anchor
                let current = seconds(value.location.x)
                sampler.setSelection(start: min(anchor, current), end: max(anchor, current))
            }.onEnded { _ in dragAnchor = nil })
        }
        .clipShape(Rectangle())
    }

    private var handle: some View {
        Rectangle().fill(theme.brandPrimary).frame(width: 2)
    }

    // MARK: - 中段: 26 パッド

    private static let rows: [[FgdpPadID]] = [
        FgdpPadID.topRow,
        [.c1, .h1, .h2, .h3, .c2],
        [.r1, .s1, .r2],
        [.t1, .t2, .t3, .s2, .t4, .t5, .t6],
        [.m1, .k, .m2],
    ]

    private func padMap(_ snap: LadyMultiSampler.Snapshot) -> some View {
        VStack(spacing: CreoUITokens.spacingXs) {
            ForEach(Array(Self.rows.enumerated()), id: \.offset) { index, row in
                HStack(spacing: CreoUITokens.spacingXs) {
                    ForEach(row) { pad in
                        if let info = snap.pads.first(where: { $0.pad == pad }) {
                            padButton(info, snap: snap)
                        }
                    }
                }
                if index == 0 { Rectangle().fill(theme.surfaceBorder).frame(height: 1) }
            }
            Spacer(minLength: 0)
        }
        .padding(CreoUITokens.spacingS)
    }

    private func padButton(_ info: LadyMultiSampler.PadInfo, snap: LadyMultiSampler.Snapshot) -> some View {
        let focused = snap.focusedPad == info.pad
        let learning = snap.learningPad == info.pad
        let control = snap.mode == .flow && info.pad.isTopRow
        return Button { sampler.focus(info.pad) } label: {
            VStack(spacing: 1) {
                HStack(spacing: 3) {
                    // ⚠️ 動くのはこのドットの輝度だけ（背景・枠・寸法は静止）
                    Circle().fill(theme.semanticSuccessText)
                        .opacity(0.15 + 0.85 * Double(min(1, info.level * 1.5)))
                        .frame(width: 5, height: 5)
                    Text(info.pad.rawValue).font(LadylandFont.chipBold)
                }
                Text(control ? (info.pad.flowTitle ?? "") : (info.sourceName ?? "—"))
                    .font(LadylandFont.chip)
                    .foregroundColor(theme.textTertiary)
                    .lineLimit(1)
            }
            .frame(width: 38, height: 34)
            .background(RoundedRectangle(cornerRadius: 5).fill(control ? theme.surfaceBgSubtle : theme.surfaceBgBase))
            .overlay(RoundedRectangle(cornerRadius: 5).stroke(
                learning ? theme.semanticWarningText : (focused ? theme.brandPrimary : theme.surfaceBorder),
                lineWidth: focused || learning ? 1.5 : 1))
        }
        .buttonStyle(.plain)
        .help("\(info.pad.rawValue) — note \(info.note)\(info.chokeGroup > 0 ? " / choke \(info.chokeGroup)" : "")")
        .contextPopUpMenu { [sampler, language] in
            [
                .action(language.text("Assign File…", "ファイルを割り当て…", "Datei zuweisen…")) {
                    importTarget = info.pad; importing = true
                },
                .action(language.text("Clear", "空にする", "Leeren")) { sampler.clearPad(info.pad) },
            ]
        }
    }
}

// MARK: - 上段（Equatable — 自分の状態が変わった tick だけ組み直す）

private struct SamplerTopBar: View, Equatable {
    struct State: Equatable {
        var mode: SamplerSurfaceMode
        var statusText: String
        var waitingForPad: Bool
        var resampling: Bool
        var localControlOn: Bool
        var learningPad: FgdpPadID?
        var message: String?

        init(_ snap: LadyMultiSampler.Snapshot, message: String?) {
            mode = snap.mode
            statusText = snap.statusText
            waitingForPad = snap.waitingForPad
            resampling = snap.resampling
            localControlOn = snap.localControlOn
            learningPad = snap.learningPad
            self.message = message
        }
    }

    @Environment(\.appLanguage) private var language
    @Environment(\.creoTheme) private var theme
    let state: State
    let sampler: LadyMultiSampler
    let onLoadBounce: (URL) -> Void
    let onOpen: () -> Void
    let onMessage: (String) -> Void

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.state == rhs.state && lhs.sampler === rhs.sampler
    }

    var body: some View {
        HStack(spacing: CreoUITokens.spacingS) {
            Text(LadyMultiSampler.displayName).font(LadylandFont.bodyBold)
            Picker("", selection: Binding(get: { state.mode }, set: { sampler.setMode($0) })) {
                Text("FLOW").tag(SamplerSurfaceMode.flow)
                Text("PLAY").tag(SamplerSurfaceMode.play)
            }
            .pickerStyle(.segmented)
            .frame(width: 140)
            Text(state.statusText)
                .font(LadylandFont.caption)
                .foregroundColor(state.waitingForPad || state.resampling ? theme.semanticWarningText : theme.textSecondary)
                .lineLimit(1)
            if state.waitingForPad {
                Button(language.text("Cancel", "取り消し", "Abbrechen")) { sampler.cancelWaiting() }
                    .controlSize(.small)
            }
            Spacer(minLength: 0)
            if let message = state.message {
                Text(message).font(LadylandFont.caption).foregroundColor(theme.textTertiary).lineLimit(1)
            }
            bouncesButton
            Button(language.text("Open…", "開く…", "Öffnen…"), action: onOpen)
            Button("Starter Kit") { sampler.loadStarterKit() }
            Toggle("FGDP Local Off", isOn: Binding(
                get: { !state.localControlOn },
                set: { off in
                    if !sampler.setFGDPLocalControl(on: !off) {
                        onMessage(language.text("Finger Drum Pad is not connected", "Finger Drum Pad が見つかりません",
                                                "Finger Drum Pad nicht verbunden"))
                    }
                }))
                .toggleStyle(.button)
                .help(language.text("Send CC 122 (Local Control) to the FGDP-50. Sent only when you toggle.",
                                    "FGDP-50 へ CC 122（Local Control）を送ります。トグルしたときだけ送ります。",
                                    "Sendet CC 122 (Local Control) an das FGDP-50 – nur beim Umschalten."))
            Button(state.learningPad == nil ? "Pad Learn" : language.text("Stop Learn", "学習をやめる", "Lernen stoppen")) {
                if state.learningPad == nil { sampler.startPadLearn() } else { sampler.cancelPadLearn() }
            }
        }
        .controlSize(.small)
        .padding(CreoUITokens.spacingS)
    }

    /// `Bounces/` 直下 + 全 Workspace サブフォルダ（`Bounces/<slug>/`）を横断（design/22）。
    /// ディスクを見るのはクリックした瞬間の 1 回だけ（平時の 20fps 写しではスキャンしない）
    private var bouncesButton: some View {
        Button {} label: {
            HStack(spacing: 4) {
                Text(language.text("Bounces", "Bounces", "Bounces"))
                Spacer(minLength: 0)
                PopUpMenuIndicator()
            }
        }
        .frame(width: 96)
        .popUpMenu { [language, onLoadBounce] in
            let files = BounceScanner.scan(MultiSamplerWAV.bouncesDirectory)
            guard !files.isEmpty else {
                return [.label(language.text("No recordings in ~/Music/Ladyland/Bounces",
                                             "~/Music/Ladyland/Bounces に録音がありません",
                                             "Keine Aufnahmen in ~/Music/Ladyland/Bounces"))]
            }
            return files.map { entry in .action(entry.title) { onLoadBounce(entry.url) } }
        }
    }
}

// MARK: - Snap（Equatable）

private struct SamplerSnapPicker: View, Equatable {
    @Environment(\.appLanguage) private var language
    @Environment(\.creoTheme) private var theme
    let markSnap: LadyMultiSampler.MarkSnap
    let sampler: LadyMultiSampler

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.markSnap == rhs.markSnap && lhs.sampler === rhs.sampler
    }

    var body: some View {
        HStack {
            Text(language.text("Drag to select, then A2 (or click a pad) to assign.",
                               "ドラッグで範囲を選び、A2 → 下のパッドで割り当て。",
                               "Bereich ziehen, dann A2 und ein Pad."))
                .font(LadylandFont.caption).foregroundColor(theme.textTertiary)
            Spacer(minLength: 0)
            Picker("Snap", selection: Binding(get: { markSnap }, set: { sampler.markSnap = $0 })) {
                Text("Off").tag(LadyMultiSampler.MarkSnap.off)
                Text("Zero").tag(LadyMultiSampler.MarkSnap.zeroCross)
                Text("Transient").tag(LadyMultiSampler.MarkSnap.transient)
            }
            .frame(width: 180)
            .controlSize(.small)
        }
    }
}

// MARK: - 下段: Zone 編集（Equatable — フォーカス Zone が変わったときだけ組み直す）

private struct SamplerZoneEditor: View, Equatable {
    struct State: Equatable {
        var pad: FgdpPadID?
        var zone: MultiZone?
        var sourceName: String?

        init(_ snap: LadyMultiSampler.Snapshot) {
            pad = snap.focusedPad
            zone = snap.focusedZone
            sourceName = snap.focusedPad.flatMap { pad in snap.pads.first { $0.pad == pad }?.sourceName }
        }
    }

    @Environment(\.appLanguage) private var language
    @Environment(\.creoTheme) private var theme
    let state: State
    let sampler: LadyMultiSampler
    let onMessage: (String) -> Void

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.state == rhs.state && lhs.sampler === rhs.sampler
    }

    @ViewBuilder
    var body: some View {
        if let pad = state.pad, let zone = state.zone {
            VStack(alignment: .leading, spacing: CreoUITokens.spacingXs) {
                HStack(spacing: CreoUITokens.spacingS) {
                    Text("\(pad.rawValue)").font(LadylandFont.bodyBold)
                    Text(state.sourceName ?? "—")
                        .font(LadylandFont.caption).foregroundColor(theme.textSecondary).lineLimit(1)
                    Picker("", selection: binding(pad, zone, \.triggerMode)) {
                        ForEach(MultiTriggerMode.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.segmented).frame(width: 200)
                    Stepper("Choke \(zone.chokeGroup == 0 ? "—" : "\(zone.chokeGroup)")",
                            value: binding(pad, zone, \.chokeGroup), in: 0...8)
                    Picker("Poly AT", selection: binding(pad, zone, \.atTarget)) {
                        ForEach(PolyATTarget.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                    .frame(width: 170)
                    Spacer(minLength: 0)
                    Button(language.text("Bounce Slice to WAV", "スライスを WAV に Bounce", "Slice als WAV bouncen")) {
                        do {
                            let url = try sampler.bounceZoneToWAV(pad: pad)
                            onMessage(url.lastPathComponent)
                        } catch {
                            onMessage(error.localizedDescription)
                        }
                    }
                }
                HStack(spacing: CreoUITokens.spacingM) {
                    knob("Start", pad, zone, .startFine, format: "%+.0f ms")
                    knob("End", pad, zone, .endFine, format: "%+.0f ms")
                    knob("Pitch", pad, zone, .pitch, format: "%+.1f st")
                    knob("Cutoff", pad, zone, .cutoff, format: "%.0f Hz")
                    knob("Reso", pad, zone, .resonance, format: "%.2f")
                    knob("Drive", pad, zone, .drive, format: "%.2f")
                    knob("Decay", pad, zone, .decay, format: "%.2f s")
                    knob("Level", pad, zone, .level, format: "%.2f")
                }
                HStack(spacing: CreoUITokens.spacingM) {
                    slider("Attack", pad, zone, \.attack, 0.0005...2, format: "%.3f s")
                    slider("Sustain", pad, zone, \.sustain, 0...1, format: "%.2f")
                    slider("Release", pad, zone, \.release, 0.005...5, format: "%.2f s")
                    slider("Pan", pad, zone, \.pan, -1...1, format: "%+.2f")
                    slider("Fine", pad, zone, \.fineCents, -100...100, format: "%+.0f ct")
                }
            }
            .controlSize(.small)
            .padding(CreoUITokens.spacingS)
        } else {
            Text(language.text("Hit a pad (or click one) to edit its zone.",
                               "パッドを叩く（またはクリック）と、その Zone を編集できます。",
                               "Pad anschlagen oder anklicken, um die Zone zu bearbeiten."))
                .font(LadylandFont.caption).foregroundColor(theme.textTertiary)
                .padding(CreoUITokens.spacingS)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func binding<Value>(_ pad: FgdpPadID, _ zone: MultiZone, _ keyPath: WritableKeyPath<MultiZone, Value>) -> Binding<Value> {
        Binding(get: { zone[keyPath: keyPath] }, set: { value in sampler.updateZone(for: pad) { $0[keyPath: keyPath] = value } })
    }

    private func knob(_ title: String, _ pad: FgdpPadID, _ zone: MultiZone, _ knob: MultiZone.Knob, format: String) -> some View {
        let range = Double(knob.range.lowerBound)...Double(knob.range.upperBound)
        return VStack(alignment: .leading, spacing: 0) {
            Text("\(title) \(String(format: format, zone.value(knob)))")
                .font(LadylandFont.captionNumber).foregroundColor(theme.textSecondary)
            Slider(value: Binding(get: { zone.value(knob) },
                                  set: { value in sampler.updateZone(for: pad) { $0.set(knob, value) } }),
                   in: range)
        }
        .frame(minWidth: 80)
    }

    private func slider(_ title: String, _ pad: FgdpPadID, _ zone: MultiZone, _ keyPath: WritableKeyPath<MultiZone, Double>,
                        _ range: ClosedRange<Double>, format: String) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("\(title) \(String(format: format, zone[keyPath: keyPath]))")
                .font(LadylandFont.captionNumber).foregroundColor(theme.textSecondary)
            Slider(value: binding(pad, zone, keyPath), in: range)
        }
        .frame(minWidth: 80)
    }
}
