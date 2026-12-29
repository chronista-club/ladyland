// Action: mem_1CiSW2faGLtUneqfUTJT5x（Design: design/24-produce-stem-deck.md）
//! Produce ステージ中央のマルチトラック波形デッキ（パート別録音の一括配置・サンプル同期同時再生・Air 頭合わせ・ヴォリューム調整）。

import AppKit
import CreoUI
import SwiftUI
import UniformTypeIdentifiers

enum ProduceCenterMode: String, CaseIterable {
    case stems
    case plugin

    func title(in language: AppLanguage) -> String {
        switch self {
        case .stems:
            return language.text("Stems", "波形デッキ", "Stems")
        case .plugin:
            return language.text("Plug-in", "プラグイン", "Plug-in")
        }
    }

    var icon: String {
        switch self {
        case .stems: return "waveform.path.ecg"
        case .plugin: return "slider.horizontal.below.rectangle"
        }
    }
}

struct ProduceStageView<PluginStageContent: View>: View {
    @Environment(\.creoTheme) private var theme
    @Environment(\.appLanguage) private var language
    @EnvironmentObject private var appState: AppState

    @State private var mode: ProduceCenterMode = .stems
    @ViewBuilder let pluginStageContent: () -> PluginStageContent

    var body: some View {
        VStack(spacing: 0) {
            switch mode {
            case .stems:
                ProduceStemDeckView(mode: $mode)
            case .plugin:
                VStack(spacing: 0) {
                    pluginModeTopBar
                    Rectangle()
                        .fill(theme.surfaceBorder)
                        .frame(height: 1)
                    pluginStageContent()
                }
            }
        }
        .onAppear {
            appState.setProduceCenterMode(mode)
        }
        .onChange(of: mode) { _, next in
            appState.setProduceCenterMode(next)
        }
    }

    private var pluginModeTopBar: some View {
        HStack(spacing: CreoUITokens.spacingS) {
            ProduceModeSwitcher(mode: $mode)
            Spacer()
            if appState.rack.hasLoadedStems {
                Button {
                    appState.rack.stemTransport.togglePlayPause()
                } label: {
                    Label(
                        appState.rack.stemTransport.isPlaying
                            ? language.text("Pause Stems", "ステム一時停止", "Stems pausieren")
                            : language.text("Play Stems", "ステム再生", "Stems abspielen"),
                        systemImage: appState.rack.stemTransport.isPlaying ? "pause.fill" : "play.fill"
                    )
                    .font(LadylandFont.caption.bold())
                    .lineLimit(1)
                }
                .controlSize(.small)
                .fixedSize(horizontal: true, vertical: false)
            }
        }
        .padding(.horizontal, CreoUITokens.spacingM)
        .padding(.vertical, 6)
        .background(theme.surfaceSurface)
    }
}

private enum ProduceDeckTimers {
    // View 再評価・再初期化のたびに TimerPublisher インスタンスが張り直されて購読が餓死するのを防ぐ共有クロック
    static let playhead30Hz = Timer.publish(every: 1.0 / 30.0, on: .main, in: .common).autoconnect()
}

private struct ProduceModeSwitcher: View {
    @Environment(\.creoTheme) private var theme
    @Environment(\.appLanguage) private var language
    @Binding var mode: ProduceCenterMode
    var onToolbarHeightChange: ((CGFloat) -> Void)? = nil

    var body: some View {
        HStack(spacing: 2) {
            ForEach(ProduceCenterMode.allCases, id: \.self) { item in
                let selected = mode == item
                Button {
                    mode = item
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: item.icon)
                            .font(.system(size: 10, weight: .semibold))
                        Text(item.title(in: language))
                            .font(LadylandFont.caption.bold())
                            .lineLimit(1)
                    }
                    .foregroundColor(selected ? theme.brandPrimary : theme.textSecondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(
                        RoundedRectangle(cornerRadius: CreoUITokens.radiusXs)
                            .fill(selected ? theme.brandPrimarySubtle : Color.clear)
                    )
                    .contentShape(RoundedRectangle(cornerRadius: CreoUITokens.radiusXs))
                }
                .buttonStyle(.plain)
            }
        }
        .fixedSize(horizontal: true, vertical: false)
        .padding(2)
        .background(
            RoundedRectangle(cornerRadius: CreoUITokens.radiusS)
                .fill(theme.surfaceBgSubtle)
        )
        .overlay(
            RoundedRectangle(cornerRadius: CreoUITokens.radiusS)
                .strokeBorder(theme.surfaceBorder, lineWidth: 1)
        )
    }
}

// MARK: - Produce マルチトラック波形デッキ本体

struct ProduceStemDeckView: View {
    @Environment(\.creoTheme) private var theme
    @Environment(\.appLanguage) private var language
    @EnvironmentObject private var appState: AppState

    @Binding var mode: ProduceCenterMode
    var onToolbarHeightChange: ((CGFloat) -> Void)? = nil

    static let leftHeaderWidth: CGFloat = 348
    static let rowHeight: CGFloat = 118

    @State private var customViewport: ZoomViewport?
    @State private var isDropTargeted = false
    @State private var isImporting = false
    @State private var playheadSeconds: Double = 0
    @State private var deckTapeRevision: UInt64 = 0
    @State private var followingPlayhead = true
    @State private var rulerDragStartSeconds: Double?
    @State private var renamingSessionID: UUID?
    @State private var renameDraft: String = ""
    @State private var showingXTouchChannelPopover = false

    private var clock: StemTransportClock { appState.rack.stemTransport }

    private var stemSlots: [InstrumentSlot] {
        appState.rack.loadedStemSlots
    }

    private func computeDeckTapeRevision() -> UInt64 {
        var acc: UInt64 = UInt64(stemSlots.count)
        for slot in stemSlots {
            if let tape = slot.audioUnit?.auAudioUnit as? LadyTape {
                acc = (acc &* 1099511628211) ^ (UInt64(slot.index) &<< 32) ^ tape.snapshot().revision
            }
        }
        return acc
    }

    private var timelineDuration: Double {
        let maxEnd = appState.rack.maxStemTimelineSeconds
        return max(10.0, maxEnd > 0 ? maxEnd + 2.0 : 30.0)
    }

    private var viewport: ZoomViewport {
        guard let custom = customViewport, !custom.isFit else {
            return ZoomViewport(duration: timelineDuration)
        }
        return ZoomViewport(start: custom.start, span: custom.span, duration: timelineDuration)
    }

    var body: some View {
        let vp = viewport
        VStack(spacing: 0) {
            deckToolbar(viewport: vp)

            Rectangle()
                .fill(theme.surfaceBorder)
                .frame(height: 1)

            if stemSlots.isEmpty {
                emptyDropStage
            } else {
                rulerRow(viewport: vp)

                Rectangle()
                    .fill(theme.surfaceBorder)
                    .frame(height: 1)

                ScrollView(.vertical) {
                    LazyVStack(spacing: 0) {
                        ForEach(stemSlots) { slot in
                            if let tape = slot.audioUnit?.auAudioUnit as? LadyTape {
                                ProduceStemTrackRow(
                                    slot: slot,
                                    tape: tape,
                                    deckTapeRevision: deckTapeRevision,
                                    viewport: vp,
                                    playheadSeconds: playheadSeconds,
                                    loopRange: clock.loopEnabled ? clock.loopRange : nil,
                                    onSeek: { sec in
                                        seekTo(sec)
                                    }
                                )
                                Rectangle()
                                    .fill(theme.surfaceBorder)
                                    .frame(height: 1)
                            }
                        }

                        addMoreFooterRow
                    }
                }
                .background(theme.surfaceBgBase)
            }
        }
        .background(theme.surfaceBgBase)
        .overlay {
            if isDropTargeted {
                RoundedRectangle(cornerRadius: CreoUITokens.radiusS)
                    .strokeBorder(theme.brandPrimary, style: StrokeStyle(lineWidth: 2, dash: [6, 4]))
                    .background(theme.brandPrimary.opacity(0.06))
                    .padding(4)
                    .allowsHitTesting(false)
            }
        }
        .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
            handleDrop(providers: providers)
        }
        .alert(
            language.text("Rename Session", "セッション名を変更", "Session umbenennen"),
            isPresented: Binding(
                get: { renamingSessionID != nil },
                set: { if !$0 { renamingSessionID = nil } }
            )
        ) {
            TextField(language.text("Session Name", "セッション名", "Session-Name"), text: $renameDraft)
            Button(language.text("Save", "変更", "Speichern")) {
                if let id = renamingSessionID {
                    appState.renameProduceSession(id, to: renameDraft)
                }
                renamingSessionID = nil
            }
            Button(language.text("Cancel", "キャンセル", "Abbrechen"), role: .cancel) {
                renamingSessionID = nil
            }
        }
        .onAppear {
            playheadSeconds = clock.currentPositionSeconds
            deckTapeRevision = computeDeckTapeRevision()
            appState.refreshXTouchProduceFocus()
        }
        .onChange(of: appState.produceSessions.activeSessionID) { _, _ in
            playheadSeconds = clock.currentPositionSeconds
            deckTapeRevision = computeDeckTapeRevision()
            customViewport = nil
            followingPlayhead = true
        }
        .onReceive(ProduceDeckTimers.playhead30Hz) { _ in
            let current = clock.currentPositionSeconds
            if abs(current - playheadSeconds) > 1e-4 {
                playheadSeconds = current
                if clock.isPlaying, followingPlayhead {
                    let curVP = viewport
                    if !curVP.contains(current) {
                        customViewport = curVP.following(current)
                    }
                }
            }
            let latestRevision = computeDeckTapeRevision()
            if latestRevision != deckTapeRevision {
                deckTapeRevision = latestRevision
            }
            // ループ無効で全ステムの末尾を超えたら自動一時停止
            let maxEnd = appState.rack.maxStemTimelineSeconds
            if clock.isPlaying, !clock.loopEnabled, maxEnd > 0.05, current >= maxEnd + 0.15 {
                clock.pause()
                playheadSeconds = clock.currentPositionSeconds
            }
        }
    }

    // MARK: - 上部ツールバー（常時 1 行・縦折り返し禁止）

    private func deckToolbar(viewport vp: ZoomViewport) -> some View {
        ViewThatFits(in: .horizontal) {
            deckToolbarRow(viewport: vp, flexibleSpacer: true)
            ScrollView(.horizontal, showsIndicators: false) {
                deckToolbarRow(viewport: vp, flexibleSpacer: false)
            }
        }
        .padding(.horizontal, CreoUITokens.spacingM)
        .padding(.vertical, 6)
        .background(theme.surfaceSurface)
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.height
        } action: { newHeight in
            onToolbarHeightChange?(newHeight)
        }
    }

    private func deckToolbarRow(viewport vp: ZoomViewport, flexibleSpacer: Bool) -> some View {
        let _ = deckTapeRevision
        return HStack(spacing: 6) {
            ProduceModeSwitcher(mode: $mode)

            produceSessionSwitcher

            Divider().frame(height: 18)

            // トランスポート
            HStack(spacing: 4) {
                Button {
                    clock.rewindToStart()
                    playheadSeconds = clock.currentPositionSeconds
                } label: {
                    Image(systemName: "backward.end.fill")
                        .font(.system(size: 11, weight: .semibold))
                        .frame(width: 24, height: 24)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help(language.text("Return to Start", "先頭（またはループ頭）へ戻る", "Zum Anfang"))

                Button {
                    if !clock.isPlaying {
                        let maxEnd = appState.rack.maxStemTimelineSeconds
                        if maxEnd > 0.05, clock.currentPositionSeconds >= maxEnd {
                            clock.seek(to: 0)
                        }
                    }
                    clock.togglePlayPause()
                    playheadSeconds = clock.currentPositionSeconds
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: clock.isPlaying ? "pause.fill" : "play.fill")
                            .font(.system(size: 11, weight: .bold))
                        Text(clock.isPlaying
                            ? language.text("Pause", "一時停止", "Pause")
                            : language.text("Play", "再生", "Play"))
                            .font(LadylandFont.caption.bold())
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                }
                .buttonStyle(.borderedProminent)
                .tint(theme.brandPrimary)
                .controlSize(.small)
                .fixedSize(horizontal: true, vertical: false)
                .disabled(stemSlots.isEmpty)

                Text("\(SessionTimeFormat.clock(playheadSeconds)) / \(SessionTimeFormat.clock(appState.rack.maxStemTimelineSeconds))")
                    .font(LadylandFont.captionNumber)
                    .monospacedDigit()
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .foregroundColor(theme.textPrimary)
                    .padding(.horizontal, 4)
            }
            .fixedSize(horizontal: true, vertical: false)

            // ループ制御
            loopControls(viewport: vp)

            if flexibleSpacer {
                Spacer(minLength: 4)
            }

            // ズーム＆パン
            zoomControls(viewport: vp)

            if !stemSlots.isEmpty {
                let hasPendingUncachedDecode = stemSlots.contains { slot in
                    guard let tape = slot.audioUnit?.auAudioUnit as? LadyTape else { return false }
                    let s = tape.snapshot()
                    return s.isLoading && !s.hasWaveform
                }
                let hasAnyWaveform = stemSlots.contains { slot in
                    (slot.audioUnit?.auAudioUnit as? LadyTape)?.snapshot().hasWaveform == true
                }
                Menu {
                    Button(language.text(
                        "Normalize All Stems to -6 dBFS + Reset Faders to 0.0 dB",
                        "全パートを -6 dBFS に正規化 ＋ フェーダーを 0.0 dB に揃える",
                        "Alle Stems auf -6 dBFS normalisieren + Fader auf 0,0 dB"
                    )) {
                        appState.normalizeAllProduceStems(targetPeakDB: -6.0, resetFadersToUnity: true)
                    }
                    Button(language.text(
                        "Normalize Clip Gain Only (-6 dBFS, Keep Current Faders)",
                        "Clip Gain のみ -6 dBFS に正規化（現在のフェーダー位置を維持）",
                        "Nur Clip-Gain auf -6 dBFS normalisieren (Fader behalten)"
                    )) {
                        appState.normalizeAllProduceStems(targetPeakDB: -6.0, resetFadersToUnity: false)
                    }
                    Divider()
                    Button(language.text(
                        "Reset All Clip Gains to 0.0 dB",
                        "全パートの Clip Gain を 0.0 dB に戻す",
                        "Alle Clip-Gains auf 0,0 dB zurücksetzen"
                    )) {
                        appState.resetAllProduceClipGains()
                    }
                } label: {
                    Label(
                        language.text("Auto Level (-6dB)", "適正音量 (-6dB)", "Pegel (-6dB)"),
                        systemImage: "waveform.path.ecg"
                    )
                    .font(LadylandFont.caption.bold())
                    .lineLimit(1)
                }
                .controlSize(.small)
                .fixedSize(horizontal: true, vertical: false)
                .disabled(hasPendingUncachedDecode || !hasAnyWaveform)
                .help(language.text(
                    "Scale all stem peaks proportionally to -6.0 dBFS without compression (ideal for hot 32-bit Float or quiet Air tracks)",
                    "音潰れのない等倍スケーリングで全パートの最大ピークを -6.0 dBFS に揃えます（32-bit Float 過大入力や小音量 Air 素材の適正化）",
                    "Skaliert alle Stem-Spitzen verlustfrei auf -6,0 dBFS"
                ))
            }

            Divider().frame(height: 18)

            // 追加・読み込み
            if isImporting {
                HStack(spacing: 4) {
                    ProgressView().controlSize(.small)
                    Text(language.text("Loading…", "読込中…", "Lädt …"))
                        .font(LadylandFont.caption)
                        .lineLimit(1)
                        .foregroundColor(theme.textSecondary)
                }
                .fixedSize(horizontal: true, vertical: false)
            }

            workspaceSessionsMenu

            Button {
                openImportPanel()
            } label: {
                Label(
                    language.text("Add Stems…", "音源追加…", "Stems …"),
                    systemImage: "plus.rectangle.on.folder"
                )
                .font(LadylandFont.caption.bold())
                .lineLimit(1)
            }
            .controlSize(.small)
            .fixedSize(horizontal: true, vertical: false)
        }
    }

    private func loopControls(viewport vp: ZoomViewport) -> some View {
        let range = clock.loopRange
        let isLoopOn = clock.loopEnabled && range != nil
        return HStack(spacing: 4) {
            Button {
                if range == nil {
                    let end = min(timelineDuration, max(vp.start + 4.0, min(vp.end, max(4.0, appState.rack.maxStemTimelineSeconds))))
                    clock.setLoop(start: vp.start, end: end, enabled: true)
                } else {
                    clock.setLoopEnabled(!clock.loopEnabled)
                }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "repeat")
                        .font(.system(size: 10, weight: .bold))
                    Text("Loop")
                        .font(LadylandFont.caption.bold())
                        .lineLimit(1)
                    if let range {
                        Text("\(SessionTimeFormat.clock(range.start))–\(SessionTimeFormat.clock(range.end))")
                            .font(LadylandFont.captionNumber)
                            .monospacedDigit()
                            .lineLimit(1)
                    }
                }
                .foregroundColor(isLoopOn ? theme.brandPrimary : theme.textSecondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(
                    RoundedRectangle(cornerRadius: CreoUITokens.radiusXs)
                        .fill(isLoopOn ? theme.brandPrimarySubtle : theme.surfaceBgSubtle)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: CreoUITokens.radiusXs)
                        .strokeBorder(isLoopOn ? theme.brandPrimary : theme.surfaceBorderSubtle, lineWidth: 1)
                )
            }
            .buttonStyle(.plain)
            .help(language.text(
                "Drag on the time ruler to select a loop range",
                "時間ルーラー上を左右にドラッグするとループ区間を指定できます",
                "Auf dem Zeitlineal ziehen, um einen Loop-Bereich zu wählen"
            ))

            if range != nil {
                Button {
                    clock.clearLoop()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundColor(theme.textTertiary)
                        .frame(width: 18, height: 18)
                }
                .buttonStyle(.plain)
                .help(language.text("Clear Loop", "ループ区間を解除", "Loop löschen"))
            }
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    private func zoomControls(viewport vp: ZoomViewport) -> some View {
        HStack(spacing: 3) {
            Button("◀") {
                let next = vp.panned(by: -vp.span * 0.35)
                customViewport = next
                followingPlayhead = next.contains(playheadSeconds)
            }
            .controlSize(.mini)
            .disabled(vp.start <= 0.001)

            Button("−") {
                customViewport = vp.zoomed(by: 0.5, around: vp.contains(playheadSeconds) ? playheadSeconds : nil)
            }
            .controlSize(.mini)
            .disabled(vp.isFit)
            .help(language.text("Zoom Out", "縮小", "Verkleinern"))

            Button("Fit") {
                customViewport = nil
                followingPlayhead = true
            }
            .controlSize(.mini)
            .disabled(vp.isFit)
            .help(language.text("Fit Entire Timeline", "全体表示", "Gesamte Timeline"))

            Button("+") {
                customViewport = vp.zoomed(by: 2.0, around: vp.contains(playheadSeconds) ? playheadSeconds : nil)
            }
            .controlSize(.mini)
            .disabled(!vp.canZoomIn)
            .help(language.text("Zoom In (down to 250ms for transient alignment)", "拡大（頭合わせ用に 0.25 秒幅まで拡大可）", "Vergrößern"))

            Button("▶") {
                let next = vp.panned(by: vp.span * 0.35)
                customViewport = next
                followingPlayhead = next.contains(playheadSeconds)
            }
            .controlSize(.mini)
            .disabled(vp.end >= vp.duration - 0.001)
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    @ViewBuilder
    private var produceSessionSwitcher: some View {
        let book = appState.produceSessions
        let active = book.activeSession
        let indexLabel = book.sessions.count > 1 ? " (\(book.activeSessionIndex + 1)/\(book.sessions.count))" : ""
        HStack(spacing: 3) {
            HStack(spacing: 5) {
                Image(systemName: "recordingtape")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(theme.brandPrimary)
                Text("\(active.name)\(indexLabel)")
                    .font(LadylandFont.caption.bold())
                    .foregroundColor(theme.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: 160, alignment: .leading)
                PopUpMenuIndicator()
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(
                RoundedRectangle(cornerRadius: CreoUITokens.radiusXs)
                    .fill(theme.surfaceBgSubtle)
            )
            .overlay(
                RoundedRectangle(cornerRadius: CreoUITokens.radiusXs)
                    .strokeBorder(theme.surfaceBorder, lineWidth: 1)
            )
            .popUpMenu(help: language.text(
                "Switch or Manage Recording Sessions in This Workspace (shares EQ/Comp/Bus console)",
                "この Workspace 配下のセッション切替・管理（EQ / Comp / Bus 等の卓設定を共有）",
                "Aufnahme-Sessions in diesem Workspace wechseln"
            )) {
                var items: [PopUpMenuItem] = book.sessions.map { session in
                    let stemCount = session.id == active.id ? stemSlots.count : session.loadedStemCount
                    let title = stemCount > 0 ? "\(session.name)  (\(stemCount) ch)" : session.name
                    return .action(title, checked: session.id == active.id) {
                        appState.switchProduceSession(to: session.id)
                    }
                }
                items.append(.separator)
                items.append(.action(language.text(
                    "+ New Session (Share Console FX / Buses)",
                    "＋ 新規セッション（卓の FX・Bus を共有）",
                    "+ Neue Session (FX/Busse teilen)"
                )) {
                    _ = appState.createProduceSession()
                })
                items.append(.action(language.text(
                    "Duplicate Current Session (Alternate Mix)",
                    "現在のセッションを複製（別ミックス比較）",
                    "Aktuelle Session duplizieren"
                )) {
                    _ = appState.duplicateProduceSession()
                })
                items.append(.action(language.text(
                    "Rename Current Session…",
                    "セッション名を変更…",
                    "Session umbenennen …"
                )) {
                    renameDraft = active.name
                    renamingSessionID = active.id
                })
                if book.sessions.count > 1 {
                    items.append(.separator)
                    items.append(.action(language.text(
                        "Delete Current Session",
                        "このセッションを削除",
                        "Diese Session löschen"
                    )) {
                        _ = appState.deleteProduceSession(active.id)
                    })
                }
                return items
            }

            Button {
                _ = appState.createProduceSession()
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundColor(theme.textSecondary)
                    .frame(width: 22, height: 22)
                    .background(
                        RoundedRectangle(cornerRadius: CreoUITokens.radiusXs)
                            .fill(theme.surfaceBgSubtle)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: CreoUITokens.radiusXs)
                            .strokeBorder(theme.surfaceBorderSubtle, lineWidth: 1)
                    )
            }
            .buttonStyle(.plain)
            .help(language.text(
                "Create a new session in this Workspace (e.g. Session 2) sharing the mixing console",
                "この Workspace に新規セッション（Session 2 等）を追加（卓の FX / Bus 設定はそのまま共有）",
                "Neue Session in diesem Workspace anlegen"
            ))
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    @ViewBuilder
    private var workspaceSessionsMenu: some View {
        let slug = appState.activeWorkspace?.id ?? "hq"
        let sessions = SessionScanner.scan(WorkspacePaths.sessionsDirectory(slug: slug), limit: 40)
        if !sessions.isEmpty {
            HStack(spacing: 4) {
                Image(systemName: "folder")
                    .font(.system(size: 10))
                Text("Sessions")
                    .font(LadylandFont.caption.bold())
                    .lineLimit(1)
                PopUpMenuIndicator()
            }
            .fixedSize(horizontal: true, vertical: false)
            .foregroundColor(theme.textSecondary)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(RoundedRectangle(cornerRadius: CreoUITokens.radiusXs).fill(theme.surfaceBgSubtle))
            .overlay(RoundedRectangle(cornerRadius: CreoUITokens.radiusXs).strokeBorder(theme.surfaceBorderSubtle, lineWidth: 1))
            .popUpMenu(help: language.text("Workspace Sessions", "この Workspace の録音素材", "Workspace-Aufnahmen")) {
                sessions.map { entry in
                    .action(entry.url.lastPathComponent) {
                        importURLs([entry.url])
                    }
                }
            }
        }
    }

    // MARK: - 時間ルーラー（クリック＝シーク、横ドラッグ＝ループ範囲設定）

    private func rulerRow(viewport vp: ZoomViewport) -> some View {
        HStack(spacing: 0) {
            HStack(spacing: 6) {
                Text(language.text(
                    "\(stemSlots.count) Stems",
                    "\(stemSlots.count) パート装填中",
                    "\(stemSlots.count) Stems"
                ))
                .font(LadylandFont.caption.bold())
                .foregroundColor(theme.textSecondary)

                xtouchBankIndicator

                Spacer()

                Text(language.text("Ruler: Click=Seek · Drag=Loop", "クリック:シーク / ドラッグ:Loop", "Klick:Seek · Ziehen:Loop"))
                    .font(.system(size: 9))
                    .foregroundColor(theme.textTertiary)
                    .lineLimit(1)
            }
            .padding(.horizontal, CreoUITokens.spacingS)
            .frame(width: Self.leftHeaderWidth, height: 26)
            .background(theme.surfaceSurface)

            Rectangle()
                .fill(theme.surfaceBorder)
                .frame(width: 1, height: 26)

            GeometryReader { geo in
                let width = max(1, geo.size.width)
                ProduceTimeRulerCanvas(
                    viewport: vp,
                    playheadSeconds: playheadSeconds,
                    loopRange: clock.loopRange,
                    loopEnabled: clock.loopEnabled
                )
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            let sec = vp.seconds(atX: Double(value.location.x), width: Double(width))
                            if abs(value.translation.width) < 4 {
                                if rulerDragStartSeconds == nil {
                                    rulerDragStartSeconds = vp.seconds(atX: Double(value.startLocation.x), width: Double(width))
                                }
                            } else {
                                let anchor = rulerDragStartSeconds ?? vp.seconds(atX: Double(value.startLocation.x), width: Double(width))
                                rulerDragStartSeconds = anchor
                                clock.setLoop(start: anchor, end: sec, enabled: true)
                            }
                        }
                        .onEnded { value in
                            defer { rulerDragStartSeconds = nil }
                            if abs(value.translation.width) < 4 {
                                let sec = vp.seconds(atX: Double(value.location.x), width: Double(width))
                                seekTo(sec)
                            }
                        }
                )
            }
            .frame(height: 26)
        }
    }

    @ViewBuilder
    private var xtouchBankIndicator: some View {
        if appState.xtouch.connected || !appState.xtouch.disabledChannels.isEmpty || stemSlots.count > appState.xtouch.pageWidth {
            let label = appState.xtouch.compactProduceIndicatorLabel(stemCount: stemSlots.count)
            Button {
                showingXTouchChannelPopover.toggle()
            } label: {
                HStack(spacing: 3) {
                    Circle()
                        .fill(appState.xtouch.connected ? theme.semanticSuccessText : theme.textTertiary)
                        .frame(width: 5, height: 5)
                    Text(label)
                        .font(.system(size: 9, weight: .semibold, design: .monospaced))
                        .foregroundColor(appState.xtouch.connected ? theme.brandPrimary : theme.textTertiary)
                }
                .padding(.horizontal, 5)
                .padding(.vertical, 2)
                .background(RoundedRectangle(cornerRadius: 3).fill(theme.surfaceBgSubtle))
            }
            .buttonStyle(.plain)
            .popover(isPresented: $showingXTouchChannelPopover) {
                VStack(alignment: .leading, spacing: CreoUITokens.spacingS) {
                    Text(language.text("X-Touch Fader Channels", "X-Touch 使用チャンネル", "X-Touch Fader-Kanäle"))
                        .font(LadylandFont.deskHeading)
                    XTouchChannelMaskControl(controller: appState.xtouch)
                }
                .padding(CreoUITokens.spacingM)
            }
            .help(language.text(
                "Click to enable/skip physical X-Touch channels (Ch 1–8) on this Mac",
                "クリックで使用する X-Touch 物理チャンネル (Ch 1〜8) を選択（渋いフェーダーの退避用）",
                "Klicken, um physische X-Touch-Kanäle (1–8) zu aktivieren/überspringen"
            ))
        }
    }

    // MARK: - 空状態（ドロップゾーン）

    private var emptyDropStage: some View {
        VStack(spacing: CreoUITokens.spacingM) {
            Spacer()

            VStack(spacing: CreoUITokens.spacingM) {
                Image(systemName: "waveform.badge.plus")
                    .font(.system(size: 36, weight: .light))
                    .foregroundColor(theme.brandPrimary)

                Text(language.text(
                    "Drop Band Part Recordings into “\(appState.produceSessions.activeSession.name)”",
                    "「\(appState.produceSessions.activeSession.name)」のパート別録音ファイル（またはフォルダ）をここにドロップ",
                    "Band-Aufnahmen in „\(appState.produceSessions.activeSession.name)“ ablegen"
                ))
                .font(LadylandFont.deskHeading)
                .foregroundColor(theme.textPrimary)

                if !appState.rack.stemSlots.isEmpty {
                    Text(language.text(
                        "Console channels (\(appState.rack.stemSlots.count) ch) with your Audio FX & Bus Sends are ready to be reused in order.",
                        "この Workspace のミキサー卓（\(appState.rack.stemSlots.count) ch 分の Audio FX・Bus Send 配線）をそのまま引き継いで順番に装填します。",
                        "Konsolenkanäle (\(appState.rack.stemSlots.count) Kanäle inkl. FX & Bus-Sends) werden übernommen."
                    ))
                    .font(LadylandFont.caption.bold())
                    .foregroundColor(theme.brandPrimary)
                }

                Text(language.text(
                    "Supports WAV / AIFF / M4A / CAF / MOV (Air recordings). Auto-assigns tracks & BandPart colors, plays in 0-sample sync, and lets you align Air offsets & adjust volumes live.",
                    "レコーダーの WAV 群も Air 録り（M4A / MOV 等）もまとめてドロップできます。\n空きトラックへ自動配置し、サンプル同期再生・Air 頭合わせ（横ドラッグ / ±ms / Ø 位相）・その場でのヴォリューム調整がすぐ行えます。",
                    "Unterstützt WAV / AIFF / M4A / CAF / MOV. Automatische Spurzuweisung, 0-Sample-Sync, Offset-Ausrichtung & Lautstärke."
                ))
                .font(LadylandFont.caption)
                .foregroundColor(theme.textSecondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 540)

                HStack(spacing: CreoUITokens.spacingS) {
                    Button {
                        openImportPanel()
                    } label: {
                        Label(
                            language.text("Choose Audio Files or Folder…", "ファイル / フォルダを選んで並べる…", "Dateien / Ordner wählen …"),
                            systemImage: "folder.badge.plus"
                        )
                        .font(LadylandFont.bodyBold)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(theme.brandPrimary)
                }
            }
            .padding(28)
            .background(
                RoundedRectangle(cornerRadius: CreoUITokens.radiusM)
                    .fill(theme.surfaceSurface)
            )
            .overlay(
                RoundedRectangle(cornerRadius: CreoUITokens.radiusM)
                    .strokeBorder(theme.surfaceBorder, lineWidth: 1)
            )

            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var addMoreFooterRow: some View {
        HStack {
            Button {
                openImportPanel()
            } label: {
                Label(
                    language.text("Add Another Part / Air Recording…", "さらにパート録音 / Air 音源を追加…", "Weitere Spur hinzufügen …"),
                    systemImage: "plus"
                )
                .font(LadylandFont.caption)
                .foregroundColor(theme.textSecondary)
            }
            .buttonStyle(.plain)
            .padding(.horizontal, CreoUITokens.spacingM)
            .padding(.vertical, 10)

            Spacer()

            let otherSynthCount = appState.rack.slots.filter {
                AppState.isActiveTrack($0) && !($0.audioUnit?.auAudioUnit is LadyTape)
            }.count
            if otherSynthCount > 0 {
                Text(language.text(
                    "+ \(otherSynthCount) synth/FX track(s) active in this Workspace",
                    "（この Workspace に他 \(otherSynthCount) 本の音源トラック稼働中）",
                    "+ \(otherSynthCount) Synth/FX-Spur(en) aktiv"
                ))
                .font(LadylandFont.caption)
                .foregroundColor(theme.textTertiary)
                .padding(.trailing, CreoUITokens.spacingM)
            }
        }
    }

    // MARK: - 操作ヘルパー

    private func seekTo(_ seconds: Double) {
        clock.seek(to: seconds)
        playheadSeconds = clock.currentPositionSeconds
        followingPlayhead = viewport.contains(playheadSeconds)
    }

    private func openImportPanel() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = [.audio, .movie, .quickTimeMovie, .mpeg4Movie, .folder]
        panel.prompt = language.text("Import Stems", "並べる", "Importieren")
        panel.message = language.text(
            "Select part audio/video files or a session folder",
            "パート別の音声・動画ファイル、または録音フォルダを選択してください",
            "Audiodateien oder Ordner auswählen"
        )
        if panel.runModal() == .OK, !panel.urls.isEmpty {
            importURLs(panel.urls)
        }
    }

    private func importURLs(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        isImporting = true
        Task { @MainActor in
            _ = await appState.importStems(urls: urls)
            customViewport = nil
            isImporting = false
        }
    }

    private func handleDrop(providers: [NSItemProvider]) -> Bool {
        let fileProviders = providers.filter { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }
        guard !fileProviders.isEmpty else { return false }
        isImporting = true
        Task.detached {
            var collected: [URL] = []
            for provider in fileProviders {
                if let url = await Self.loadURL(from: provider) {
                    collected.append(url)
                }
            }
            let resolvedURLs = collected
            await MainActor.run {
                if resolvedURLs.isEmpty {
                    isImporting = false
                } else {
                    Task { @MainActor in
                        _ = await appState.importStems(urls: resolvedURLs)
                        customViewport = nil
                        isImporting = false
                    }
                }
            }
        }
        return true
    }

    private static func loadURL(from provider: NSItemProvider) async -> URL? {
        await withCheckedContinuation { continuation in
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                if let data = item as? Data, let url = URL(dataRepresentation: data, relativeTo: nil) {
                    continuation.resume(returning: url)
                } else if let url = item as? URL {
                    continuation.resume(returning: url)
                } else if let str = item as? String, let url = URL(string: str) {
                    continuation.resume(returning: url)
                } else {
                    continuation.resume(returning: nil)
                }
            }
        }
    }
}

// MARK: - 1 トラック行（左コントロールヘッダ + 右タイムライン波形レーン）

private struct ProduceStemTrackRow: View {
    @Environment(\.creoTheme) private var theme
    @Environment(\.appLanguage) private var language
    @EnvironmentObject private var appState: AppState

    @ObservedObject var slot: InstrumentSlot
    let tape: LadyTape
    let deckTapeRevision: UInt64
    let viewport: ZoomViewport
    let playheadSeconds: Double
    let loopRange: (start: Double, end: Double)?
    let onSeek: (Double) -> Void

    @State private var localEditTick: UInt64 = 0
    @State private var dragMode: ClipDragMode?

    private enum ClipDragMode {
        case moveOffset(initialOffset: Double)
        case trimIn(initialTrimIn: Double)
        case trimOut(initialTrimOut: Double)
    }

    private func currentSnapshot() -> LadyTape.Snapshot {
        _ = (deckTapeRevision, localEditTick)
        return tape.snapshot()
    }

    private func noteLocalTapeEdit() {
        localEditTick &+= 1
    }

    private var isSelected: Bool {
        !appState.isMasterStripFocused && appState.rack.selected == slot.index && appState.rack.activeStrip == .track(slot.index)
    }

    private var partColor: Color {
        let rgb = slot.effectivePart.accentRGB
        return Color(red: rgb.red, green: rgb.green, blue: rgb.blue)
    }

    private var isAudiblyMuted: Bool {
        slot.mute || slot.soloSuppressed
    }

    var body: some View {
        let snap = currentSnapshot()
        HStack(spacing: 0) {
            leftHeader(snap: snap)
                .frame(width: ProduceStemDeckView.leftHeaderWidth, height: ProduceStemDeckView.rowHeight)
                .background(isSelected ? theme.surfaceBgEmphasis : theme.surfaceSurface)

            Rectangle()
                .fill(theme.surfaceBorder)
                .frame(width: 1, height: ProduceStemDeckView.rowHeight)

            waveformLane(snap: snap)
                .frame(height: ProduceStemDeckView.rowHeight)
        }
    }

    // MARK: - 左ヘッダ（名前・M/S/Ø・Clip Gain・ヴォリューム・Pan・頭合わせ・ステレオメーター）

    private func leftHeader(snap: LadyTape.Snapshot) -> some View {
        HStack(spacing: 6) {
            VStack(alignment: .leading, spacing: 5) {
                // 1段目: パート色・T番号・トラック名・FX・M / S / Ø / 削除
                HStack(spacing: 4) {
                    partColorDot

                    Button {
                        appState.select(slot.index)
                    } label: {
                        HStack(spacing: 4) {
                            Text("T\(slot.index + 1)")
                                .font(LadylandFont.captionNumber.bold())
                                .foregroundColor(isSelected ? theme.brandPrimary : theme.textTertiary)
                            if let xtChannel = appState.xtouch.assignedChannel(forSlotIndex: slot.index) {
                                let active = appState.xtouch.isChannelActive(xtChannel)
                                Text("XT\(xtChannel + 1)")
                                    .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                                    .foregroundColor(active ? theme.surfaceBgBase : (appState.xtouch.connected ? theme.brandPrimary : theme.textTertiary))
                                    .padding(.horizontal, 3.5)
                                    .padding(.vertical, 1)
                                    .background(
                                        RoundedRectangle(cornerRadius: 3)
                                            .fill(active ? theme.brandPrimary : theme.surfaceBgSubtle)
                                    )
                                    .help("X-Touch Ch \(xtChannel + 1)")
                            }
                            Text(slot.customName ?? snap.fileName ?? "Track \(slot.index + 1)")
                                .font(LadylandFont.caption.bold())
                                .foregroundColor(theme.textPrimary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .layoutPriority(1)
                        }
                    }
                    .buttonStyle(.plain)

                    Spacer(minLength: 2)

                    fxMenuPill

                    headerToggle("M", active: slot.mute, fg: theme.semanticErrorText, bg: theme.semanticErrorSubtle) {
                        appState.toggleMute(slot)
                    }
                    headerToggle("S", active: slot.solo, fg: theme.semanticWarningText, bg: theme.semanticWarningSubtle) {
                        appState.toggleSolo(slot)
                    }
                    headerToggle("Ø", active: snap.phaseInverted, fg: theme.brandPrimary, bg: theme.brandPrimarySubtle) {
                        tape.phaseInverted.toggle()
                        noteLocalTapeEdit()
                    }
                    .help(language.text(
                        "Phase Invert (Ø) — flip polarity when blending Air & direct mics",
                        "位相反転 (Ø) — Air 録りとライン音の位相干渉を切り替えます",
                        "Phasenumkehr (Ø)"
                    ))

                    Button {
                        appState.removeProduceStem(on: slot)
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundColor(theme.textTertiary)
                            .frame(width: 16, height: 18)
                    }
                    .buttonStyle(.plain)
                    .help(language.text("Remove Track", "このパートトラックを外す", "Spur entfernen"))
                }

                // 2段目: 素材 Clip Gain（非破壊等倍スケーリング・32-bit Float / 小音量 Air 対応）+ ワンクリック Norm (-6 dBFS)
                HStack(spacing: 4) {
                    Text("Clip")
                        .font(.system(size: 9, weight: .semibold, design: .monospaced))
                        .foregroundColor(abs(snap.clipGainDB) >= 0.05 ? theme.brandPrimary : theme.textTertiary)
                        .frame(width: 24, alignment: .leading)

                    Slider(
                        value: Binding(
                            get: { Double(snap.clipGainDB) },
                            set: { newVal in
                                tape.clipGainDB = Float(newVal)
                                noteLocalTapeEdit()
                                appState.scheduleAutosave()
                            }
                        ),
                        in: Double(LadyTape.clipGainRangeDB.lowerBound)...Double(LadyTape.clipGainRangeDB.upperBound)
                    )
                    .controlSize(.mini)

                    Button {
                        tape.clipGainDB = 0
                        noteLocalTapeEdit()
                        appState.scheduleAutosave()
                    } label: {
                        Text(AudioGainMath.dbText(snap.clipGainDB))
                            .font(LadylandFont.captionNumber)
                            .monospacedDigit()
                            .foregroundColor(abs(snap.clipGainDB) >= 0.05 ? theme.brandPrimary : theme.textTertiary)
                            .frame(width: 56, alignment: .trailing)
                    }
                    .buttonStyle(.plain)
                    .help(clipGainTooltip(snap: snap))

                    Button {
                        _ = tape.normalizeClipGain(targetPeakDB: -6.0)
                        noteLocalTapeEdit()
                        appState.scheduleAutosave()
                    } label: {
                        Text("Norm")
                            .font(.system(size: 9, weight: .bold, design: .monospaced))
                            .foregroundColor(theme.brandPrimary)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background(RoundedRectangle(cornerRadius: 3).fill(theme.brandPrimarySubtle))
                    }
                    .buttonStyle(.plain)
                    .disabled(!snap.hasWaveform)
                    .help(language.text(
                        "Normalize peak to -6.0 dBFS (pure constant gain — zero compression or distortion)",
                        "素材全体の最大ピークを -6.0 dBFS に等倍揃え（コンプ無し・音潰れゼロ）",
                        "Spitzenpegel verlustfrei auf -6,0 dBFS normalisieren"
                    ))
                }

                // 3段目: ヴォリュームスライダー（0.0 dB 基準）+ dB リセット + Pan
                HStack(spacing: 5) {
                    Image(systemName: slot.mute ? "speaker.slash.fill" : "speaker.wave.2.fill")
                        .font(.system(size: 10))
                        .foregroundColor(slot.mute ? theme.semanticErrorText : theme.textSecondary)
                        .frame(width: 12)

                    Slider(
                        value: Binding(
                            get: { slot.gain },
                            set: { appState.setGain(slot, to: $0) }
                        ),
                        in: 0...1
                    )
                    .controlSize(.mini)

                    Button {
                        appState.setGain(slot, to: AudioGainMath.unityFader)
                    } label: {
                        Text(AudioGainMath.faderDBText(slot.gain))
                            .font(LadylandFont.captionNumber)
                            .foregroundColor(abs(slot.gain - AudioGainMath.unityFader) < 0.005 ? theme.textSecondary : theme.textPrimary)
                            .frame(width: 52, alignment: .trailing)
                    }
                    .buttonStyle(.plain)
                    .help(language.text("Click to reset to 0.0 dB", "クリックで 0.0 dB にリセット", "Klicken für 0.0 dB"))

                    Divider().frame(height: 12)

                    Button {
                        appState.setPan(slot, to: 0)
                    } label: {
                        Text(panText(slot.pan))
                            .font(LadylandFont.captionNumber)
                            .foregroundColor(abs(slot.pan) < 0.02 ? theme.textTertiary : theme.textPrimary)
                            .frame(width: 26, alignment: .center)
                    }
                    .buttonStyle(.plain)
                    .help(language.text("Click to center Pan", "クリックで Pan を中央 (C) にリセット", "Pan zentrieren"))

                    Slider(
                        value: Binding(
                            get: { slot.pan },
                            set: { appState.setPan(slot, to: $0) }
                        ),
                        in: -1...1
                    )
                    .controlSize(.mini)
                    .frame(width: 44)
                }

                // 4段目: Air 頭合わせ（Offset 表示 + ±ms ナッジ + カーソル頭揃え）
                HStack(spacing: 3) {
                    Button {
                        tape.startOffsetSeconds = 0
                        noteLocalTapeEdit()
                    } label: {
                        Text(offsetText(snap.startOffsetSeconds))
                            .font(LadylandFont.captionNumber)
                            .foregroundColor(abs(snap.startOffsetSeconds) > 0.0001 ? theme.brandPrimary : theme.textTertiary)
                            .frame(width: 74, alignment: .leading)
                    }
                    .buttonStyle(.plain)
                    .help(language.text("Click to reset offset to 0.0 ms", "クリックでオフセットを 0.0 ms に戻す", "Offset zurücksetzen"))

                    ForEach([-10.0, -1.0, 1.0, 10.0], id: \.self) { ms in
                        Button(ms > 0 ? "+\(Int(ms))" : "\(Int(ms))") {
                            let fine = NSEvent.modifierFlags.contains(.option) ? 0.1 : 1.0
                            tape.nudgeOffset(byMilliseconds: ms * fine)
                            noteLocalTapeEdit()
                        }
                        .font(.system(size: 9, weight: .medium, design: .monospaced))
                        .controlSize(.mini)
                        .help(language.text("Option-click for 0.1x fine nudge", "Option キー押下で 1/10（±0.1ms / ±1ms）微調整", "Option-Klick für Feinabgleich"))
                    }

                    Spacer(minLength: 2)

                    Button {
                        tape.alignTrimStart(toTimelineSeconds: playheadSeconds)
                        noteLocalTapeEdit()
                    } label: {
                        HStack(spacing: 2) {
                            Image(systemName: "arrow.right.to.line")
                                .font(.system(size: 9, weight: .bold))
                            Text(language.text("Align", "頭揃え", "Ausrichten"))
                                .font(.system(size: 9, weight: .semibold))
                        }
                        .foregroundColor(theme.textSecondary)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(RoundedRectangle(cornerRadius: 3).fill(theme.surfaceBgSubtle))
                    }
                    .buttonStyle(.plain)
                    .help(language.text(
                        "Align this track's start (Trim In) to the current playhead cursor",
                        "現在の再生カーソル位置へこのトラックの頭（Trim In）を一発で揃えます",
                        "Spuranfang am Playhead ausrichten"
                    ))
                }
            }

            LevelBar(
                levelLeft: slot.levelLeft,
                levelRight: slot.levelRight,
                isStereo: slot.isStereo,
                height: ProduceStemDeckView.rowHeight - 16,
                barWidth: 3.5,
                gap: 1.5
            )
        }
        .padding(.leading, 8)
        .padding(.trailing, 6)
        .padding(.vertical, 6)
    }

    private var partColorDot: some View {
        Circle()
            .fill(partColor)
            .frame(width: 9, height: 9)
            .padding(2)
            .contentShape(Rectangle())
            .popUpMenu(help: language.text("Band Part", "パート分類・色", "Band-Part")) {
                BandPart.allCases.map { candidate in
                    .action(candidate.title, checked: slot.effectivePart == candidate) {
                        slot.explicitPart = candidate
                        appState.objectWillChange.send()
                        appState.scheduleAutosave()
                    }
                }
            }
    }

    private var fxMenuPill: some View {
        let fxCount = slot.audioFXNodes.count
        return Text("FX \(fxCount)")
            .font(.system(size: 9, weight: .semibold, design: .monospaced))
            .foregroundColor(fxCount > 0 ? theme.brandPrimary : theme.textTertiary)
            .padding(.horizontal, 4)
            .padding(.vertical, 2)
            .background(RoundedRectangle(cornerRadius: 3).fill(theme.surfaceBgSubtle))
            .popUpMenu(help: language.text("Audio FX Inserts", "このトラックに Audio FX（EQ / Comp 等）を挿す", "Audio-FX-Inserts")) {
                InsertsMenu.track(slot: slot, appState: appState, language: language, isPerformanceLocked: false)
            }
    }

    private func headerToggle(
        _ label: String,
        active: Bool,
        fg: Color,
        bg: Color,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Text(label)
                .font(.system(size: 10, weight: .bold, design: .monospaced))
                .foregroundColor(active ? fg : theme.textTertiary)
                .frame(width: 19, height: 18)
                .background(RoundedRectangle(cornerRadius: 3).fill(active ? bg : theme.surfaceBgSubtle))
                .contentShape(RoundedRectangle(cornerRadius: 3))
        }
        .buttonStyle(.plain)
    }

    // MARK: - 右タイムライン波形レーン（上部グリップ＝横スライド、端ハンドル＝トリム、本体クリック＝シーク）

    private func waveformLane(snap: LadyTape.Snapshot) -> some View {
        GeometryReader { geo in
            let width = max(1, geo.size.width)
            let height = geo.size.height
            let effTrimOut = snap.trimOutSeconds > 0 ? min(snap.fileDuration, snap.trimOutSeconds) : snap.fileDuration
            let clipStart = snap.startOffsetSeconds + snap.trimInSeconds
            let clipEnd = snap.startOffsetSeconds + effTrimOut
            let clipStartX = CGFloat(viewport.x(clipStart, width: Double(width)))
            let clipEndX = CGFloat(viewport.x(clipEnd, width: Double(width)))

            ZStack(alignment: .topLeading) {
                ProduceWaveformStaticCanvas(
                    tape: tape,
                    revision: snap.revision,
                    viewport: viewport,
                    clipStart: clipStart,
                    clipEnd: clipEnd,
                    fileName: snap.fileName ?? "",
                    offsetSeconds: snap.startOffsetSeconds,
                    clipGainDB: snap.clipGainDB,
                    partColor: partColor,
                    isMuted: isAudiblyMuted
                )
                .equatable()

                // ループ範囲オーバーレイ
                if let loopRange {
                    let lx0 = max(0, CGFloat(viewport.x(loopRange.start, width: Double(width))))
                    let lx1 = min(width, CGFloat(viewport.x(loopRange.end, width: Double(width))))
                    if lx1 > lx0 {
                        Rectangle()
                            .fill(theme.brandPrimary.opacity(0.08))
                            .frame(width: lx1 - lx0, height: height)
                            .offset(x: lx0)
                            .allowsHitTesting(false)
                    }
                }

                // 再生ヘッド縦線
                if viewport.contains(playheadSeconds) {
                    let px = CGFloat(viewport.x(playheadSeconds, width: Double(width)))
                    Rectangle()
                        .fill(theme.brandPrimary)
                        .frame(width: 1.5, height: height)
                        .offset(x: px)
                        .allowsHitTesting(false)
                }

                if snap.isLoading, !snap.hasWaveform {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small)
                        Text(language.text("Decoding audio…", "波形を展開中…", "Audio wird geladen …"))
                            .font(LadylandFont.caption)
                            .foregroundColor(theme.textSecondary)
                    }
                    .padding(8)
                }
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        handleWaveformGestureChanged(
                            snap: snap,
                            value: value,
                            width: width,
                            height: height,
                            clipStartX: clipStartX,
                            clipEndX: clipEndX,
                            effTrimOut: effTrimOut
                        )
                    }
                    .onEnded { value in
                        defer { dragMode = nil }
                        if abs(value.translation.width) < 3, abs(value.translation.height) < 3, dragMode == nil {
                            appState.select(slot.index)
                            onSeek(viewport.seconds(atX: Double(value.location.x), width: Double(width)))
                        }
                    }
            )
        }
    }

    private func handleWaveformGestureChanged(
        snap: LadyTape.Snapshot,
        value: DragGesture.Value,
        width: CGFloat,
        height: CGFloat,
        clipStartX: CGFloat,
        clipEndX: CGFloat,
        effTrimOut: Double
    ) {
        if dragMode == nil {
            let sx = value.startLocation.x
            let sy = value.startLocation.y
            let handleHitRadius: CGFloat = 8
            if abs(sx - clipStartX) <= handleHitRadius {
                dragMode = .trimIn(initialTrimIn: snap.trimInSeconds)
            } else if abs(sx - clipEndX) <= handleHitRadius {
                dragMode = .trimOut(initialTrimOut: effTrimOut)
            } else if sy <= 22, sx >= clipStartX - 4, sx <= clipEndX + 4 {
                dragMode = .moveOffset(initialOffset: snap.startOffsetSeconds)
            } else if abs(value.translation.width) >= 4, NSEvent.modifierFlags.contains(.option) {
                dragMode = .moveOffset(initialOffset: snap.startOffsetSeconds)
            } else {
                return
            }
        }

        let precision = NSEvent.modifierFlags.contains(.shift) ? 0.2 : 1.0
        let deltaSeconds = Double(value.translation.width / max(1, width)) * viewport.span * precision

        switch dragMode {
        case .moveOffset(let initialOffset):
            tape.startOffsetSeconds = initialOffset + deltaSeconds
            noteLocalTapeEdit()
        case .trimIn(let initialTrimIn):
            tape.trimInSeconds = initialTrimIn + deltaSeconds
            noteLocalTapeEdit()
        case .trimOut(let initialTrimOut):
            tape.trimOutSeconds = initialTrimOut + deltaSeconds
            noteLocalTapeEdit()
        case nil:
            break
        }
    }

    private func panText(_ pan: Float) -> String {
        let pct = Int((pan * 50).rounded())
        if pct == 0 { return "C" }
        return pct < 0 ? "L\(-pct)" : "R\(pct)"
    }

    private func offsetText(_ sec: Double) -> String {
        let ms = sec * 1000.0
        if abs(ms) < 0.05 { return "0.0 ms" }
        return String(format: "%+.1f ms", ms)
    }

    private func clipGainTooltip(snap: LadyTape.Snapshot) -> String {
        if let pk = snap.sourcePeakDB {
            return language.text(
                String(format: "Raw file peak: %+.1f dBFS · Click to reset Clip Gain to 0.0 dB", pk),
                String(format: "元ファイルのピーク: %+.1f dBFS — クリックで Clip Gain を 0.0 dB に戻す", pk),
                String(format: "Original-Spitzenpegel: %+.1f dBFS · Klicken für 0,0 dB", pk)
            )
        }
        return language.text("Click to reset Clip Gain to 0.0 dB", "クリックで Clip Gain を 0.0 dB に戻す", "Clip-Gain auf 0,0 dB zurücksetzen")
    }
}

// MARK: - 波形静止 Canvas（Playhead の 30fps 更新では再計算しない）

private struct ProduceWaveformStaticCanvas: View, Equatable {
    @Environment(\.creoTheme) private var theme

    let tape: LadyTape
    let revision: UInt64
    let viewport: ZoomViewport
    let clipStart: Double
    let clipEnd: Double
    let fileName: String
    let offsetSeconds: Double
    let clipGainDB: Float
    let partColor: Color
    let isMuted: Bool

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.revision == rhs.revision
            && lhs.viewport == rhs.viewport
            && lhs.clipStart == rhs.clipStart
            && lhs.clipEnd == rhs.clipEnd
            && lhs.fileName == rhs.fileName
            && abs(lhs.clipGainDB - rhs.clipGainDB) < 1e-4
            && lhs.partColor == rhs.partColor
            && lhs.isMuted == rhs.isMuted
    }

    var body: some View {
        GeometryReader { geo in
            let cols = max(1, min(2400, Int(geo.size.width.rounded(.up))))
            let peaks = tape.waveformPeaks(
                timelineStart: viewport.start,
                timelineEnd: viewport.end,
                columns: cols
            )
            Canvas { ctx, size in
                ctx.fill(Path(CGRect(origin: .zero, size: size)), with: .color(theme.surfaceBgBase))

                // 背景目盛り線
                let step = ProduceTimeRulerCanvas.majorTickStep(span: viewport.span, width: size.width)
                let firstTick = (viewport.start / step).rounded(.up) * step
                var tick = firstTick
                while tick <= viewport.end {
                    let x = CGFloat(viewport.x(tick, width: Double(size.width)))
                    var line = Path()
                    line.move(to: CGPoint(x: x, y: 0))
                    line.addLine(to: CGPoint(x: x, y: size.height))
                    ctx.stroke(line, with: .color(theme.surfaceBorderSubtle.opacity(0.45)), lineWidth: 1)
                    tick += step
                }

                let x0 = CGFloat(viewport.x(clipStart, width: Double(size.width)))
                let x1 = CGFloat(viewport.x(clipEnd, width: Double(size.width)))
                let visX0 = max(0, min(size.width, x0))
                let visX1 = max(0, min(size.width, x1))

                if visX1 > visX0 {
                    let clipRect = CGRect(x: visX0, y: 3, width: max(2, visX1 - visX0), height: size.height - 6)
                    let rounded = Path(roundedRect: clipRect, cornerRadius: 4)
                    let tint = isMuted ? theme.textTertiary : partColor
                    ctx.fill(rounded, with: .color(tint.opacity(isMuted ? 0.08 : 0.14)))

                    // 上部ドラッググリップ帯（↔ 横ドラッグで頭合わせスライド）
                    let gripRect = CGRect(x: clipRect.minX, y: clipRect.minY, width: clipRect.width, height: 17)
                    ctx.fill(Path(gripRect), with: .color(tint.opacity(isMuted ? 0.16 : 0.26)))

                    if clipRect.width > 48 {
                        let offsetBadge = abs(offsetSeconds) >= 0.0001
                            ? String(format: "  (%+.1f ms)", offsetSeconds * 1000)
                            : ""
                        let clipBadge = abs(clipGainDB) >= 0.05
                            ? String(format: "  [Clip %+.1f dB]", clipGainDB)
                            : ""
                        let label = Text("↔ \(fileName)\(offsetBadge)\(clipBadge)")
                            .font(.system(size: 10, weight: .semibold, design: .monospaced))
                            .foregroundColor(theme.textPrimary)
                        ctx.draw(label, at: CGPoint(x: clipRect.minX + 6, y: gripRect.midY), anchor: .leading)
                    }

                    // 波形本体（クリップ可視範囲内のみ描画）
                    if !peaks.highs.isEmpty {
                        let waveTop = gripRect.maxY + 2
                        let waveHeight = max(10, clipRect.maxY - waveTop - 2)
                        let midY = waveTop + waveHeight * 0.5
                        let colW = size.width / CGFloat(peaks.highs.count)
                        var wavePath = Path()
                        let minCol = max(0, Int((visX0 / colW).rounded(.down)))
                        let maxCol = min(peaks.highs.count - 1, Int((visX1 / colW).rounded(.up)))
                        if minCol <= maxCol {
                            for idx in minCol...maxCol {
                                let x = CGFloat(idx) * colW
                                guard x + colW >= visX0, x <= visX1 else { continue }
                                let hi = CGFloat(min(1, max(0, peaks.highs[idx])))
                                let lo = CGFloat(max(-1, min(0, peaks.lows[idx])))
                                let top = midY - hi * (waveHeight * 0.48)
                                let bottom = midY - lo * (waveHeight * 0.48)
                                wavePath.addRect(CGRect(
                                    x: max(visX0, x),
                                    y: top,
                                    width: max(1, min(visX1, x + colW) - max(visX0, x)),
                                    height: max(1, bottom - top)
                                ))
                            }
                        }
                        ctx.fill(wavePath, with: .color(tint.opacity(isMuted ? 0.38 : 0.85)))
                    }

                    ctx.stroke(rounded, with: .color(tint.opacity(isMuted ? 0.3 : 0.65)), lineWidth: 1)

                    // 左右トリムハンドル目印
                    if x0 >= 0, x0 <= size.width {
                        let leftGrip = CGRect(x: x0, y: clipRect.minY + 18, width: 3, height: max(8, clipRect.height - 22))
                        ctx.fill(Path(leftGrip), with: .color(tint))
                    }
                    if x1 >= 0, x1 <= size.width {
                        let rightGrip = CGRect(x: max(0, x1 - 3), y: clipRect.minY + 18, width: 3, height: max(8, clipRect.height - 22))
                        ctx.fill(Path(rightGrip), with: .color(tint))
                    }
                }
            }
        }
    }
}

// MARK: - 時間ルーラー描画 & ZoomViewport 座標変換

private struct ProduceTimeRulerCanvas: View {
    @Environment(\.creoTheme) private var theme

    let viewport: ZoomViewport
    let playheadSeconds: Double
    let loopRange: (start: Double, end: Double)?
    let loopEnabled: Bool

    static func majorTickStep(span: Double, width: CGFloat) -> Double {
        let targetTicks = max(2.0, Double(width / 95.0))
        let raw = max(0.01, span / targetTicks)
        let steps: [Double] = [0.02, 0.05, 0.1, 0.25, 0.5, 1, 2, 5, 10, 15, 30, 60, 120, 300]
        return steps.first { $0 >= raw } ?? 600
    }

    var body: some View {
        Canvas { ctx, size in
            ctx.fill(Path(CGRect(origin: .zero, size: size)), with: .color(theme.surfaceBgSubtle))

            if let loopRange {
                let lx0 = max(0, CGFloat(viewport.x(loopRange.start, width: Double(size.width))))
                let lx1 = min(size.width, CGFloat(viewport.x(loopRange.end, width: Double(size.width))))
                if lx1 > lx0 {
                    let loopRect = CGRect(x: lx0, y: 0, width: lx1 - lx0, height: size.height)
                    ctx.fill(
                        Path(loopRect),
                        with: .color(theme.brandPrimary.opacity(loopEnabled ? 0.22 : 0.08))
                    )
                    var topBar = Path()
                    topBar.addRect(CGRect(x: lx0, y: 0, width: lx1 - lx0, height: 3))
                    ctx.fill(topBar, with: .color(theme.brandPrimary.opacity(loopEnabled ? 0.9 : 0.35)))
                }
            }

            let step = Self.majorTickStep(span: viewport.span, width: size.width)
            let first = (viewport.start / step).rounded(.up) * step
            var t = first
            while t <= viewport.end {
                let x = CGFloat(viewport.x(t, width: Double(size.width)))
                var tick = Path()
                tick.move(to: CGPoint(x: x, y: size.height - 8))
                tick.addLine(to: CGPoint(x: x, y: size.height))
                ctx.stroke(tick, with: .color(theme.textTertiary), lineWidth: 1)

                let labelText = step < 1.0
                    ? String(format: "%@.%02d", SessionTimeFormat.clock(t).components(separatedBy: ".").first ?? "0:00", Int(((t - floor(t)) * 100).rounded()) % 100)
                    : SessionTimeFormat.clock(t)
                ctx.draw(
                    Text(labelText)
                        .font(.system(size: 9, weight: .medium, design: .monospaced))
                        .foregroundColor(theme.textSecondary),
                    at: CGPoint(x: x + 3, y: 4),
                    anchor: .topLeading
                )
                t += step
            }

            if viewport.contains(playheadSeconds) {
                let px = CGFloat(viewport.x(playheadSeconds, width: Double(size.width)))
                var head = Path()
                head.move(to: CGPoint(x: px - 5, y: 0))
                head.addLine(to: CGPoint(x: px + 5, y: 0))
                head.addLine(to: CGPoint(x: px, y: 8))
                head.closeSubpath()
                ctx.fill(head, with: .color(theme.brandPrimary))

                var line = Path()
                line.move(to: CGPoint(x: px, y: 8))
                line.addLine(to: CGPoint(x: px, y: size.height))
                ctx.stroke(line, with: .color(theme.brandPrimary), lineWidth: 1.5)
            }
        }
    }
}
