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

    /// 選んだファイルの行き先
    private enum FilePurpose {
        case session
        /// Workspace の `Sessions/` へコピーしてから開く
        case importedSession
        case pad(FgdpPadID)

        /// 取り込みは一覧（`BounceScanner.audioExtensions`）に出る形式だけ。mp3 等は `開く…` で開ける
        var contentTypes: [UTType] {
            if case .importedSession = self { return BounceScanner.audioExtensions.sorted().compactMap { UTType(filenameExtension: $0) } }
            return [.audio]
        }
    }

    @AppStorage(Fgdp50Silhouette.showLabelsStorageKey) private var showPadLabels = true
    @State private var importing = false
    @State private var purpose: FilePurpose = .session
    @State private var message: String?
    @State private var loading = false

    var body: some View {
        // 20fps の写し。毎 tick 動くのは波形カーソル・選択範囲・パッドのドット輝度だけ。
        // 操作コントロール（上段・Snap・下段の Zone 編集）は Equatable な子 View にして、
        // 自分の状態が変わった tick にしか body を回さない（メニュー / ピッカー / スライダーを 20fps で組み直さない）
        TimelineView(.periodic(from: .now, by: 0.05)) { _ in
            let snap = sampler.snapshot()
            VStack(alignment: .leading, spacing: 0) {
                SamplerTopBar(
                    state: SamplerTopBar.State(snap, message: message, showPadLabels: showPadLabels),
                    sampler: sampler,
                    onLoadSource: { load($0, as: .session) },
                    onOpen: { purpose = .session; importing = true },
                    onImport: { purpose = .importedSession; importing = true },
                    onSetShowPadLabels: { showPadLabels = $0 },
                    onMessage: { message = $0 }
                )
                .equatable()
                divider
                HStack(alignment: .top, spacing: 0) {
                    VStack(alignment: .leading, spacing: CreoUITokens.spacingXs) {
                        SessionSlicerView(snap: snap, sampler: sampler)
                        SamplerSnapPicker(markSnap: sampler.markSnap, sampler: sampler).equatable()
                    }
                    .padding(CreoUITokens.spacingS)
                    .frame(maxWidth: .infinity)
                    Rectangle().fill(theme.surfaceBorder).frame(width: 1)
                    padMap(snap)
                        .frame(width: 420)
                        .frame(minHeight: 296)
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
        .fileImporter(isPresented: $importing, allowedContentTypes: purpose.contentTypes, allowsMultipleSelection: false) { result in
            guard case let .success(urls) = result, let url = urls.first else { return }
            load(url, as: purpose)
        }
    }

    private var divider: some View { Rectangle().fill(theme.surfaceBorder).frame(height: 1) }

    /// 長尺は変換に時間がかかるので main の外で読む
    private func load(_ url: URL, as purpose: FilePurpose) {
        loading = true
        message = language.text("Loading \(url.lastPathComponent)…", "\(url.lastPathComponent) を読み込み中…",
                                "Lade \(url.lastPathComponent)…")
        let sampler = sampler
        let sessions = sampler.sessionsDirectory  // コピー中に Workspace を切り替えても、選んだ時点の置き場へ
        Task.detached {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            let result: String
            do {
                var opened = url
                switch purpose {
                case .session: try sampler.loadSessionSource(url: url)
                case .importedSession:
                    opened = try SessionImporter.importFile(url, into: sessions)
                    try sampler.loadSessionSource(url: opened)
                case let .pad(pad): try sampler.assignFile(url: url, to: pad)
                }
                result = opened.deletingPathExtension().lastPathComponent
            } catch {
                result = error.localizedDescription
            }
            await MainActor.run {
                loading = false
                message = result
            }
        }
    }

    // MARK: - 中段: 実機忠実 26 パッドシルエット盤面（Fgdp50Silhouette 共通ベクター）

    private func padMap(_ snap: LadyMultiSampler.Snapshot) -> some View {
        GeometryReader { proxy in
            let area = Fgdp50Silhouette.fittedRect(in: proxy.size)
            ZStack(alignment: .topLeading) {
                ForEach(snap.pads, id: \.pad) { info in
                    padButton(info, snap: snap, area: area)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .padding(CreoUITokens.spacingS)
    }

    private func padButton(_ info: LadyMultiSampler.PadInfo, snap: LadyMultiSampler.Snapshot, area: CGRect) -> some View {
        let focused = snap.focusedPad == info.pad
        let learning = snap.learningPad == info.pad
        let control = snap.mode == .flow && info.pad.isTopRow
        let bounds = Fgdp50Silhouette.bounds(for: info.pad, in: area)
        let center = Fgdp50Silhouette.center(for: info.pad, in: area)
        let topLeft = Fgdp50Silhouette.topLeftAnchor(for: info.pad, in: area)
        let bottomRight = Fgdp50Silhouette.bottomRightAnchor(for: info.pad, in: area)
        let span = Fgdp50Silhouette.verticalSpan(for: info.pad, in: area)
        let inradius = Fgdp50Silhouette.inradius(for: info.pad, in: area)
        let localOrigin = CGPoint(x: area.minX - bounds.minX, y: area.minY - bounds.minY)
        let localPath = Fgdp50Silhouette.path(for: info.pad, in: CGRect(origin: localOrigin, size: area.size))
        let geometry = Fgdp50Silhouette.samplerPadGeometry(
            for: info.pad, bounds: bounds, center: center,
            topLeft: topLeft, bottomRight: bottomRight,
            padHeight: max(1, span.bottom - span.top), inradius: inradius
        )
        return Button { sampler.focus(info.pad) } label: {
            ZStack(alignment: .topLeading) {
                localPath.fill(control ? theme.surfaceBgSubtle : theme.surfaceBgBase)
                localPath.stroke(
                    learning ? theme.semanticWarningText : (focused ? theme.brandPrimary : theme.surfaceBorder),
                    lineWidth: focused || learning ? 1.5 : 1
                )
                // 発音レベル LED ドット（内側左上隅の固定座標。showPadLabels や文字幅に一切依存しない）
                Circle().fill(theme.semanticSuccessText)
                    .opacity(0.15 + 0.85 * Double(min(1, info.level * 1.5)))
                    .frame(width: geometry.ledDiameter, height: geometry.ledDiameter)
                    .position(geometry.ledCenter)
                // 図（Figure）: 役割 / サンプル名（面積重心ど真ん中 + opacity 切替で再配置ゼロ）
                Text(control ? (info.pad.flowTitle ?? "") : (info.sourceName ?? "—"))
                    .font(.system(size: geometry.figureFontSize, weight: .medium))
                    .foregroundColor(control ? theme.textSecondary : theme.textTertiary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(width: geometry.labelWidth)
                    .opacity(showPadLabels ? 1 : 0)
                    .position(geometry.figureCenter)
                // 地（Ground）: ハードウェア盤面のシルク刻印（内側右下隅 + opacity 切替で再配置ゼロ）
                Text(info.pad.rawValue)
                    .font(.system(size: geometry.groundFontSize, weight: .semibold))
                    .foregroundColor(theme.textTertiary.opacity(0.45))
                    .lineLimit(1)
                    .frame(width: geometry.groundBottomRight.x, height: geometry.groundBottomRight.y, alignment: .bottomTrailing)
                    .opacity(showPadLabels ? 1 : 0)
            }
            .frame(width: bounds.width, height: bounds.height)
            .contentShape(localPath)
        }
        .buttonStyle(.plain)
        .frame(width: bounds.width, height: bounds.height)
        .help("\(info.pad.rawValue) — note \(info.note)\(info.chokeGroup > 0 ? " / choke \(info.chokeGroup)" : "")")
        .contextPopUpMenu(hitPath: localPath) { [sampler, language] in
            [
                .action(language.text("Assign File…", "ファイルを割り当て…", "Datei zuweisen…")) {
                    purpose = .pad(info.pad); importing = true
                },
                .action(language.text("Clear", "空にする", "Leeren")) { sampler.clearPad(info.pad) },
            ]
        }
        .position(x: bounds.midX, y: bounds.midY)
    }
}

// MARK: - 上段（Equatable — 自分の状態が変わった tick だけ組み直す）

private struct SamplerTopBar: View, Equatable {
    struct State: Equatable {
        var mode: SamplerSurfaceMode
        var padMap: FgdpPadMap
        var statusText: String
        var waitingForPad: Bool
        var resampling: Bool
        var localControlOn: Bool
        var learningPad: FgdpPadID?
        var message: String?
        var showPadLabels: Bool

        init(_ snap: LadyMultiSampler.Snapshot, message: String?, showPadLabels: Bool) {
            mode = snap.mode
            padMap = snap.padMap
            statusText = snap.statusText
            waitingForPad = snap.waitingForPad
            resampling = snap.resampling
            localControlOn = snap.localControlOn
            learningPad = snap.learningPad
            self.message = message
            self.showPadLabels = showPadLabels
        }
    }

    @Environment(\.appLanguage) private var language
    @Environment(\.creoTheme) private var theme
    let state: State
    let sampler: LadyMultiSampler
    let onLoadSource: (URL) -> Void
    let onOpen: () -> Void
    let onImport: () -> Void
    let onSetShowPadLabels: (Bool) -> Void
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
            sourcesButton
            Button(language.text("Open…", "開く…", "Öffnen…"), action: onOpen)
            Button("Starter Kit") { sampler.loadStarterKit() }
            Toggle(isOn: Binding(get: { state.showPadLabels }, set: onSetShowPadLabels)) {
                Label(language.text("Text", "テキスト", "Text"), systemImage: "textformat")
            }
            .toggleStyle(.button)
            .help(language.text("Show / hide pad surface text without shifting layout",
                                "盤面上のテキストを表示 / 非表示（要素の位置は変わりません）",
                                "Pad-Text ein- / ausblenden ohne Layout-Verschiebung"))
            Toggle("FGDP Local Off", isOn: Binding(
                get: { !state.localControlOn },
                set: { off in
                    if !sampler.setFGDPLocalControl(on: !off) {
                        onMessage(language.text("Finger Drum Pad is not connected", "Finger Drum Pad が見つかりません",
                                                "Finger Drum Pad nicht verbunden"))
                    }
                }))
                .toggleStyle(.button)
                .help(language.text("Send CC 122 (Local Control) to the FGDP-50. Auto-off on connect unless LADYLAND_FGDP_LOCAL_OFF=0.",
                                    "FGDP-50 へ CC 122（Local Control）を送ります。接続時に自動 Off（退避路 LADYLAND_FGDP_LOCAL_OFF=0）。",
                                    "Sendet CC 122 (Local Control) an das FGDP-50. Auto-Off beim Verbinden (LADYLAND_FGDP_LOCAL_OFF=0)."))
            if state.learningPad != nil {
                Button(language.text("Stop Learn", "学習をやめる", "Lernen stoppen")) {
                    sampler.cancelPadLearn()
                }
            } else {
                padMapButton
            }
        }
        .controlSize(.small)
        .padding(CreoUITokens.spacingS)
    }

    private var padMapButton: some View {
        Button {} label: {
            HStack(spacing: 4) {
                Text("Pad Map")
                Spacer(minLength: 0)
                PopUpMenuIndicator()
            }
        }
        .frame(width: 82)
        .popUpMenu { [sampler, currentMap = state.padMap] in
            [
                .action("P07 Normal Rx (26 Pads)", checked: currentMap == .p07) {
                    sampler.applyPadMap(.p07)
                },
                .action("P01 Normal Tx (GM Drum)", checked: currentMap == .p01NormalTx) {
                    sampler.applyPadMap(.p01NormalTx)
                },
                .separator,
                .action("Pad Learn") {
                    sampler.startPadLearn()
                },
            ]
        }
    }

    /// この Workspace の `Sessions/` + 全 Workspace 横断の `Bounces/` + 取り込み（design/22 §4）。
    /// ディスクを見るのはクリックした瞬間の 1 回だけ（平時の 20fps 写しではスキャンしない）
    private var sourcesButton: some View {
        Button {} label: {
            HStack(spacing: 4) {
                Text(language.text("Sources", "音源", "Quellen"))
                Spacer(minLength: 0)
                PopUpMenuIndicator()
            }
        }
        .frame(width: 96)
        .popUpMenu { [language, sampler, onLoadSource, onImport] in
            SessionSourceMenu.items(
                language: language,
                sessions: SessionScanner.scan(sampler.sessionsDirectory),
                bounces: BounceScanner.scan(MultiSamplerWAV.bouncesDirectory),
                onLoad: onLoadSource, onImport: onImport)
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
            Text(language.text("Click to seek, drag to select, then A2 and a pad to assign.",
                               "クリックでシーク、ドラッグで範囲を選び、A2 → 下のパッドで割り当て。",
                               "Klicken = Position, ziehen = Bereich, dann A2 und ein Pad."))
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
