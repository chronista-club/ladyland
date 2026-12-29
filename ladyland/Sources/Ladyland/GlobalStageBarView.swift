//! シン・Main Window `upEdge` — トランスポート・BPM / Key·Scale / Sustain Keep・
//! `Play` 演奏ロック表示・`Produce` WAV バウンス・機材ピル・`Meta Focus` (`🔌 Studio` / `⚙️ Settings`) を集約するグローバルバー (`design/18`)。

import AppKit
import CreoUI
import SwiftUI

struct GlobalStageBarView: View {
    @Environment(\.appLanguage) private var language
    @Environment(\.creoTheme) private var theme
    @EnvironmentObject private var appState: AppState
    @EnvironmentObject private var appDelegate: AppDelegate

    let stage: WorkspaceTab
    @ObservedObject var recorder: MasterAudioRecorder
    /// 現ステージの L-Peek が開いているか（ステージ名ピルの点灯）
    var stagePeekOpen: Bool = false
    /// ステージ名ピルのクリック = 現ステージの L-Peek 開閉トグル（左 Rail の現ステージアイコンと同じ遷移）
    var onStagePillTap: () -> Void = {}
    @State private var showingFloorBurst = false
    @State private var showingRotoVcm = false
    @State private var producePlayheadSeconds: Double = 0
    /// Workspace 名の入力（新規 / 複製 / 名前変更 — design/22）
    @State private var workspacePrompt: WorkspacePrompt?
    @State private var workspaceNameDraft = ""

    private enum WorkspacePrompt: Identifiable {
        case create, duplicate, rename
        var id: Self { self }
    }

    private var hud: WorkspaceHUD {
        WorkspaceHUD(
            clockBPM: appState.clockBPM,
            internalBPM: appState.internalBPM,
            tempoSyncEnabled: appState.tempoSyncEnabled,
            transport: appState.transportReadout,
            latchEngaged: appState.latchEngaged,
            latchSustaining: appState.latchSustaining
        )
    }

    var body: some View {
        HStack(spacing: CreoUITokens.spacingS) {
            workspacePill
            stageNamePill

            if stage.isPerformanceLocked {
                Label(
                    language.text("Locked", "ロック中", "Gesperrt"),
                    systemImage: "lock.fill"
                )
                .font(LadylandFont.caption.bold())
                .foregroundColor(theme.semanticSuccessText)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(Capsule().fill(theme.semanticSuccessSubtle))
                .help(language.text(
                    "Play stage locks plug-in edits, rewiring, and text fields.",
                    "Play ステージ中はプラグイン追加・削除・再配線とテキスト入力をロックしています",
                    "Play sperrt Plug-in-Änderungen, Routing und Textfelder."
                ))

                Divider().frame(height: 18)
            }

            // ── トランスポート & 音楽コンテキスト ──
            if stage.isProduceStage {
                Divider().frame(height: 18)
                produceTransportCluster
                if let latchText = hud.latchText(in: language) {
                    Label(latchText, systemImage: "hand.raised.fill")
                        .font(LadylandFont.caption.bold())
                        .foregroundColor(theme.semanticWarningText)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(Capsule().fill(theme.semanticWarningSubtle))
                }
                if recorder.isRecording {
                    Divider().frame(height: 18)
                    produceBounceCluster
                }
            } else {
                transportCluster
                musicalContextPills
                if recorder.isRecording {
                    Divider().frame(height: 18)
                    produceBounceCluster
                }
            }

            Spacer(minLength: 4)

            // ── 右: Tab 鍵盤演奏モード (独立トグル) / 出力警告 / 機材ピル / システム操作 ──
            playModeTogglePill
            liveOutputWarning
            hardwarePills

            Divider().frame(height: 18)

            systemActions
        }
        .padding(.horizontal, CreoUITokens.spacingM)
        .padding(.vertical, 6)
        .frame(minHeight: 40)
        .background(theme.surfaceSurface)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(theme.surfaceBorder)
                .frame(height: 1)
        }
        .onAppear {
            producePlayheadSeconds = appState.rack.stemTransport.currentPositionSeconds
        }
        .onChange(of: stage) { _, _ in
            producePlayheadSeconds = appState.rack.stemTransport.currentPositionSeconds
        }
        .onChange(of: appState.produceSessions.activeSessionID) { _, _ in
            producePlayheadSeconds = appState.rack.stemTransport.currentPositionSeconds
        }
        .onReceive(ProduceDeckTimers.playhead30Hz) { _ in
            guard stage.isProduceStage else { return }
            let clock = appState.rack.stemTransport
            let current = clock.currentPositionSeconds
            if abs(current - producePlayheadSeconds) > 1e-4 {
                producePlayheadSeconds = current
            }
            let maxEnd = appState.rack.maxStemTimelineSeconds
            if clock.isPlaying, !clock.loopEnabled, maxEnd > 0.05, current >= maxEnd + 0.15 {
                clock.pause()
                producePlayheadSeconds = clock.currentPositionSeconds
            }
        }
    }

    // MARK: - Workspace Pill（design/22 — `[ ⌂ hq ▾ ] [ Compose ]`）

    /// 切替・新規・複製・アーカイブは `Play` ロック中と録音中は押せない（誤切替・録音の分断を防ぐ）
    private var workspaceLocked: Bool { stage.isPerformanceLocked || recorder.isRecording }
    private var canChangeWorkspace: Bool { !workspaceLocked && appState.canChangeWorkspace }

    private var workspacePill: some View {
        let active = appState.activeWorkspace
        // カプセル全体（padding・枠込み）を AppKit NSMenu のクリック受けにする。SwiftUI Menu + 外側 padding だと
        // カプセル端が反応せず、展開中の再描画で「アーカイブ済み ▸ ws ▸」の二段目以降が閉じていた
        return HStack(spacing: 4) {
            Image(systemName: active?.isArchived == true ? "archivebox" : "house")
                .font(.system(size: 10, weight: .semibold))
            Text(active?.name ?? "—")
                .font(LadylandFont.caption.bold())
                .lineLimit(1)
            PopUpMenuIndicator()
        }
        .fixedSize()
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(Capsule().fill(theme.surfaceBgSubtle))
        .overlay(Capsule().strokeBorder(theme.surfaceBorder, lineWidth: 1).allowsHitTesting(false))
        .popUpMenu(help: language.text(
            "Workspace — each has its own tracks, mix, BPM/key and story. Drafts shelf is shared.",
            "Workspace — トラック・ミックス・BPM/Key・Story を Workspace ごとに分けます（棚は共有）",
            "Workspace — eigene Spuren, Mix, BPM/Tonart und Story. Das Entwurfsregal ist geteilt.")) {
            workspaceMenuItems()
        }
        .opacity(appState.isSwitchingWorkspace ? 0.6 : 1)
        .accessibilityLabel("Workspace \(active?.name ?? "")")
        .alert(workspacePromptTitle, isPresented: Binding(
            get: { workspacePrompt != nil },
            set: { if !$0 { workspacePrompt = nil } }
        )) {
            TextField(language.text("Name", "名前", "Name"), text: $workspaceNameDraft)
            Button(language.text("OK", "OK", "OK")) { commitWorkspacePrompt() }
            Button(language.text("Cancel", "キャンセル", "Abbrechen"), role: .cancel) { workspacePrompt = nil }
        }
    }

    /// クリックの瞬間に 1 回だけ組む（状態はその時点のもの）
    private func workspaceMenuItems() -> [PopUpMenuItem] {
        let appState = appState, language = language
        let active = appState.activeWorkspace
        let canChange = canChangeWorkspace, locked = workspaceLocked, performanceLocked = stage.isPerformanceLocked
        var items: [PopUpMenuItem] = appState.activeWorkspaces.map { workspace in
            .action(workspace.name, checked: workspace.id == active?.id,
                    enabled: workspace.id == active?.id || canChange) {
                Task { await appState.switchWorkspace(to: workspace.id) }
            }
        }
        if let active, active.isArchived {
            var current = PopUpMenuItem.label(language.text(
                "\(active.name) (archived, open)", "\(active.name)（アーカイブ済み・閲覧中）", "\(active.name) (archiviert, geöffnet)"))
            current.isChecked = true
            items.append(current)
        }
        items.append(.separator)
        items.append(.action(language.text("New Workspace…", "新規 Workspace…", "Neuer Workspace…"), enabled: canChange) {
            presentWorkspacePrompt(.create, name: "")
        })
        items.append(.action(
            language.text("Duplicate Current Workspace…", "現在の Workspace を複製…", "Aktuellen Workspace duplizieren…"),
            enabled: canChange && active != nil
        ) {
            presentWorkspacePrompt(.duplicate, name: "\(active?.name ?? "workspace") Copy")
        })
        items.append(.action(language.text("Rename…", "名前を変更…", "Umbenennen…"), enabled: !performanceLocked && active != nil) {
            presentWorkspacePrompt(.rename, name: active?.name ?? "")
        })
        items.append(.action(
            language.text("Archive This Workspace", "この Workspace をアーカイブ", "Diesen Workspace archivieren"),
            enabled: !locked && appState.canArchiveActiveWorkspace
        ) {
            guard let id = active?.id else { return }
            Task { await appState.archiveWorkspace(id) }
        })
        let archived: [PopUpMenuItem] = appState.archivedWorkspaces.isEmpty
            ? [.label(language.text("(None)", "（なし）", "(Keine)"))]
            : appState.archivedWorkspaces.map { workspace in
                .submenu(workspace.name, checked: workspace.id == active?.id, [
                    .action(language.text("Open", "開く", "Öffnen"), enabled: workspace.id != active?.id && canChange) {
                        Task { await appState.switchWorkspace(to: workspace.id) }
                    },
                    .action(language.text("Unarchive", "アーカイブ解除", "Wiederherstellen"), enabled: !performanceLocked) {
                        appState.unarchiveWorkspace(workspace.id)
                    },
                ])
            }
        items.append(.submenu(language.text("Archived", "アーカイブ済み", "Archiviert"), archived))
        return items
    }

    private var workspacePromptTitle: String {
        switch workspacePrompt {
        case .create: language.text("New Workspace (empty)", "新規 Workspace（0 トラック）", "Neuer Workspace (leer)")
        case .duplicate: language.text("Duplicate Workspace", "Workspace を複製", "Workspace duplizieren")
        case .rename: language.text("Rename Workspace", "Workspace の名前を変更", "Workspace umbenennen")
        case nil: ""
        }
    }

    private func presentWorkspacePrompt(_ prompt: WorkspacePrompt, name: String) {
        workspaceNameDraft = name
        workspacePrompt = prompt
    }

    private func commitWorkspacePrompt() {
        let name = workspaceNameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        let prompt = workspacePrompt
        workspacePrompt = nil
        guard !name.isEmpty, let prompt else { return }
        switch prompt {
        case .create:
            Task { await appState.createWorkspace(named: name) }
        case .duplicate:
            Task { await appState.duplicateActiveWorkspace(named: name) }
        case .rename:
            if let id = appState.activeWorkspace?.id { appState.renameWorkspace(id, to: name) }
        }
    }

    // MARK: - Stage Name Pill

    /// L-Peek を畳んでいても「いまどのステージか」を常時テキストで見せる。クリックで現ステージの L-Peek を開閉
    private var stageNamePill: some View {
        Button(action: onStagePillTap) {
            HStack(spacing: 5) {
                Image(systemName: stage.icon)
                    .font(.system(size: 11, weight: .semibold))
                Text(stage.localizedTitle(in: language))
                    .font(LadylandFont.caption.bold())
                    .lineLimit(1)
            }
            .foregroundColor(stagePeekOpen ? theme.brandPrimary : theme.textPrimary)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(Capsule().fill(stagePeekOpen ? theme.brandPrimarySubtle : theme.surfaceBgSubtle))
            .overlay(Capsule().strokeBorder(stagePeekOpen ? theme.brandPrimary : theme.surfaceBorder, lineWidth: 1)
                .allowsHitTesting(false))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help(stage.localizedTooltip(in: language))
        .accessibilityLabel(stage.localizedTitle(in: language))
    }

    // MARK: - Transport

    /// `Produce` ステージ統合トランスポート（先頭/Loop頭戻し・Play/Pause トグル Space・Stop Esc・時刻・Loop）
    private var produceTransportCluster: some View {
        let clock = appState.rack.stemTransport
        let isPlaying = clock.isPlaying
        let hasStems = appState.rack.hasLoadedStems
        let loopRange = clock.loopRange
        let isLoopOn = clock.loopEnabled && loopRange != nil

        return HStack(spacing: 5) {
            transportButton(
                "backward.end.fill",
                help: language.text("Return to Start (or Loop Start)", "先頭（またはループ頭）へ戻る", "Zum Anfang (oder Loop-Start)")
            ) {
                appState.rewindProduceStemToStart()
                producePlayheadSeconds = clock.currentPositionSeconds
            }

            Button {
                appState.toggleProduceStemPlayback()
                producePlayheadSeconds = clock.currentPositionSeconds
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundColor(isPlaying ? theme.brandPrimary : (hasStems ? theme.textPrimary : theme.textTertiary))
                    ShortcutHint("Space")
                }
                .padding(.horizontal, 7)
                .frame(minWidth: 28, minHeight: 24)
                .background(
                    RoundedRectangle(cornerRadius: CreoUITokens.radiusXs)
                        .fill(isPlaying ? theme.brandPrimarySubtle : theme.surfaceBgSubtle)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: CreoUITokens.radiusXs)
                        .strokeBorder(isPlaying ? theme.brandPrimary : Color.clear, lineWidth: 1)
                )
                .contentShape(RoundedRectangle(cornerRadius: CreoUITokens.radiusXs))
            }
            .buttonStyle(.plain)
            .disabled(!hasStems)
            .help(language.text(
                "Play / Pause Stems (Space)",
                "パート同時再生 / 一時停止（Space）",
                "Stems abspielen / pausieren (Space)"
            ))

            transportButton(
                "stop.fill",
                shortcut: "Esc",
                help: language.text("Stop & Panic (Esc: panic only)", "停止・全消音（Esc は全消音のみ）", "Stopp (Esc: nur Panik)")
            ) {
                appState.stopProduceStemPlayback()
                producePlayheadSeconds = clock.currentPositionSeconds
            }

            Text("\(SessionTimeFormat.clock(producePlayheadSeconds)) / \(SessionTimeFormat.clock(appState.rack.maxStemTimelineSeconds))")
                .font(LadylandFont.captionNumber)
                .monospacedDigit()
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .foregroundColor(theme.textPrimary)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(
                    RoundedRectangle(cornerRadius: CreoUITokens.radiusXs)
                        .fill(theme.surfaceBgBase)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: CreoUITokens.radiusXs)
                        .strokeBorder(theme.surfaceBorderSubtle, lineWidth: 1)
                )

            HStack(spacing: 3) {
                Button {
                    appState.toggleProduceStemLoop()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "repeat")
                            .font(.system(size: 10, weight: .bold))
                        Text("Loop")
                            .font(LadylandFont.caption.bold())
                            .lineLimit(1)
                        if let loopRange {
                            Text("\(SessionTimeFormat.clock(loopRange.start))–\(SessionTimeFormat.clock(loopRange.end))")
                                .font(LadylandFont.captionNumber)
                                .monospacedDigit()
                                .lineLimit(1)
                        }
                    }
                    .foregroundColor(isLoopOn ? theme.brandPrimary : theme.textSecondary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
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
                    "Toggle Loop (drag on time ruler to select range)",
                    "Loop ON/OFF（時間ルーラー上をドラッグすると区間指定できます）",
                    "Loop umschalten (auf dem Zeitlineal ziehen für Bereich)"
                ))

                if loopRange != nil {
                    Button {
                        appState.clearProduceStemLoop()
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
        .fixedSize(horizontal: true, vertical: false)
    }

    private var transportCluster: some View {
        HStack(spacing: 4) {
            transportButton("backward.end.fill", help: language.text("Previous Bar", "前の小節", "Vorheriger Takt")) {
                appState.transport(.rewind)
            }
            transportButton("play.fill", emphasized: appState.isTransportPlaying, help: language.text("Play / Downbeat", "再生・小節頭宣言", "Wiedergabe")) {
                appState.transport(.play)
            }
            transportButton("stop.fill", shortcut: "Esc", help: language.text("Stop & Panic (Esc: panic only)", "停止・全消音（Esc は全消音のみ）", "Stopp (Esc: nur Panik)")) {
                appState.transport(.stop)
            }
            Button {
                appState.transport(.record)
            } label: {
                Image(systemName: "record.circle")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(hud.transport?.recordArmed == true ? theme.semanticError : theme.textSecondary)
                    .frame(width: 24, height: 24)
                    .background(
                        RoundedRectangle(cornerRadius: CreoUITokens.radiusXs)
                            .fill(hud.transport?.recordArmed == true ? theme.semanticErrorSubtle : theme.surfaceBgSubtle)
                    )
                    .contentShape(RoundedRectangle(cornerRadius: CreoUITokens.radiusXs))
            }
            .buttonStyle(.plain)
            .help(language.text("Story Take Record", "Story テイク録音", "Story-Aufnahme"))

            transportButton("forward.end.fill", help: language.text("Next Bar", "次の小節", "Nächster Takt")) {
                appState.transport(.fastForward)
            }

            if let transportText = hud.transportText {
                Text(transportText)
                    .font(LadylandFont.captionNumber)
                    .foregroundColor(theme.textPrimary)
                    .monospacedDigit()
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(theme.surfaceBgEmphasis))
            }
        }
    }

    private func transportButton(
        _ icon: String,
        emphasized: Bool = false,
        shortcut: String? = nil,
        help: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 3) {
                Image(systemName: icon)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(emphasized ? theme.brandPrimary : theme.textSecondary)
                if let shortcut {
                    ShortcutHint(shortcut)
                }
            }
            .padding(.horizontal, 6)
            .frame(minWidth: 24, minHeight: 24)
            .background(
                RoundedRectangle(cornerRadius: CreoUITokens.radiusXs)
                    .fill(emphasized ? theme.brandPrimarySubtle : theme.surfaceBgSubtle)
            )
            .contentShape(RoundedRectangle(cornerRadius: CreoUITokens.radiusXs))
        }
        .buttonStyle(.plain)
        .help(help)
    }

    // MARK: - Musical Context (BPM / Key·Scale / Sustain Keep)

    @ViewBuilder
    private var musicalContextPills: some View {
        HStack(spacing: 4) {
            Label("\(hud.effectiveBPMText) BPM", systemImage: "metronome")
                .monospacedDigit()
            if hud.clockBPM == nil {
                Stepper(
                    value: Binding(
                        get: { appState.internalBPM },
                        set: { appState.setInternalBPM($0) }
                    ),
                    in: AppState.internalBPMRange
                ) {
                    Text(language.text("Internal tempo", "内部テンポ", "Internes Tempo"))
                }
                .labelsHidden()
                .controlSize(.mini)
            }
        }
        .font(LadylandFont.captionNumber)
        .foregroundColor(hud.clockBPM != nil && !hud.tempoSyncEnabled ? theme.textTertiary : theme.textSecondary)
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(Capsule().fill(theme.surfaceBgSubtle))
        .help(tempoHelp)

        keyScaleMenu

        if let latchText = hud.latchText(in: language) {
            Label(latchText, systemImage: "hand.raised.fill")
                .font(LadylandFont.caption.bold())
                .foregroundColor(theme.semanticWarningText)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(Capsule().fill(theme.semanticWarningSubtle))
        }
    }

    private var tempoHelp: String {
        guard hud.clockBPM != nil else {
            return language.text(
                "Adjust internal tempo for Story and plug-ins",
                "Story とプラグインの内部テンポを変更",
                "Internes Tempo für Story und Plug-ins einstellen"
            )
        }
        return hud.tempoSyncEnabled
            ? language.text(
                "Keystage MIDI Clock, synced to plug-ins",
                "Keystage の MIDI Clock。プラグインも同期",
                "Keystage MIDI Clock, mit Plug-ins synchronisiert"
            )
            : language.text(
                "Keystage MIDI Clock. Plug-in sync is off.",
                "Keystage の MIDI Clock。プラグイン同期はオフ",
                "Keystage MIDI Clock. Plug-in-Sync ist aus."
            )
    }

    private var keyScaleMenu: some View {
        let rootName = KeyScale.noteNames[(appState.keyScale.root % 12 + 12) % 12]
        let scaleTitle = appState.keyScale.scale.localizedName(in: language)
        return Menu {
            Section(language.text("Root Note", "ルート音", "Grundton")) {
                ForEach(0..<12, id: \.self) { idx in
                    Button {
                        appState.keyScale.root = idx
                    } label: {
                        if appState.keyScale.root == idx {
                            Label(KeyScale.noteNames[idx], systemImage: "checkmark")
                        } else {
                            Text(KeyScale.noteNames[idx])
                        }
                    }
                }
            }
            Divider()
            Section(language.text("Scale", "スケール", "Skala")) {
                ForEach(ScaleKind.allCases, id: \.self) { kind in
                    Button {
                        appState.keyScale.scale = kind
                    } label: {
                        if appState.keyScale.scale == kind {
                            Label(kind.localizedName(in: language), systemImage: "checkmark")
                        } else {
                            Text(kind.localizedName(in: language))
                        }
                    }
                }
            }
        } label: {
            HStack(spacing: 3) {
                Image(systemName: "music.note")
                    .font(.system(size: 10))
                Text("\(rootName) \(scaleTitle)")
                    .font(LadylandFont.caption)
                    .lineLimit(1)
            }
            .foregroundColor(theme.textSecondary)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(Capsule().fill(theme.surfaceBgSubtle))
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .disabled(stage.isPerformanceLocked)
        .help(language.text("Key & Scale", "キー・スケール", "Tonart & Skala"))
    }

    // MARK: - Produce Master WAV Bounce Cluster

    private var produceBounceCluster: some View {
        HStack(spacing: 5) {
            if recorder.isRecording {
                Button {
                    appState.stopMasterBounce(revealInFinder: false)
                } label: {
                    HStack(spacing: 4) {
                        Circle()
                            .fill(theme.semanticError)
                            .frame(width: 7, height: 7)
                        Text(String(format: "WAV %.1fs", recorder.elapsedSeconds))
                            .font(LadylandFont.captionNumber.bold())
                            .monospacedDigit()
                        Image(systemName: "stop.fill")
                            .font(.system(size: 9))
                    }
                    .foregroundColor(theme.semanticErrorText)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Capsule().fill(theme.semanticErrorSubtle))
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .help(language.text(
                    "Stop Master WAV Bounce and save file",
                    "Master WAV バウンス録音を停止して保存",
                    "Master-WAV-Bounce stoppen und speichern"
                ))
            } else {
                Button {
                    _ = appState.startMasterBounce(bitDepth: appState.masterBounceBitDepth)
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "waveform.badge.mic")
                            .font(.system(size: 11))
                        Text(language.text("Bounce WAV", "WAV 録音", "WAV-Bounce"))
                            .font(LadylandFont.caption.bold())
                    }
                    .foregroundColor(theme.brandSecondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Capsule().fill(theme.brandSecondarySubtle))
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .help(language.text(
                    "Record Master output directly to ~/Music/Ladyland/Bounces/<workspace> (.wav)",
                    "Master 最終出力を ~/Music/Ladyland/Bounces/<Workspace> に WAV 録音",
                    "Master-Ausgang als WAV in ~/Music/Ladyland/Bounces/<Workspace> aufnehmen"
                ))

                Menu {
                    ForEach(MasterBounceBitDepth.allCases, id: \.self) { depth in
                        Button {
                            appState.masterBounceBitDepth = depth
                        } label: {
                            if appState.masterBounceBitDepth == depth {
                                Label(depth.localizedTitle(in: language), systemImage: "checkmark")
                            } else {
                                Text(depth.localizedTitle(in: language))
                            }
                        }
                    }
                    if let saved = recorder.lastSavedURL {
                        Divider()
                        Button(language.text("Reveal Last Bounce in Finder", "直近の WAV を Finder で開く", "Letzten Bounce im Finder zeigen")) {
                            NSWorkspace.shared.activateFileViewerSelecting([saved])
                        }
                    }
                } label: {
                    Text(appState.masterBounceBitDepth == .pcm24Bit ? "24bit" : "32f")
                        .font(LadylandFont.captionNumber)
                        .foregroundColor(theme.textTertiary)
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
            }
        }
    }

    // MARK: - Right Side Pills & System Actions

    private var playModeTogglePill: some View {
        Button {
            appState.togglePlayMode()
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "pianokeys")
                    .font(.system(size: 11))
                if appState.playModeOn {
                    Text("C\(appState.keyPlay.octave)")
                        .font(LadylandFont.captionNumber)
                }
                ShortcutHint("Tab")
            }
            .foregroundColor(appState.playModeOn ? theme.brandPrimary : theme.textTertiary)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(
                Capsule().fill(appState.playModeOn ? theme.brandPrimarySubtle : theme.surfaceBgSubtle)
            )
            .overlay(
                Capsule().stroke(appState.playModeOn ? theme.brandPrimary : Color.clear, lineWidth: 1)
            )
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help(language.text(
            "Toggle Mac Keyboard Play Mode (Tab; Z/X octave). Independent of Play stage.",
            "Mac キーボード演奏モード切替（Tab / Z・X オクターブ。Play ステージとは独立）",
            "Mac-Tastatur-Spielmodus umschalten (Tab; Z/X Oktave, unabhängig von Play)."
        ))
    }

    @ViewBuilder
    private var liveOutputWarning: some View {
        if let output = appState.currentOutputInfo,
           appState.keystage.connected || appState.roto.connected,
           !OutputDevice.isExpectedLiveOutput(name: output.name) {
            Button(action: { appState.openSettings(tab: .audioOutput) }) {
                Label(
                    language.text("Out: \(output.name)", "出力: \(output.name)", "Ausg.: \(output.name)"),
                    systemImage: "speaker.badge.exclamationmark"
                )
                .font(LadylandFont.caption)
                .foregroundColor(theme.semanticWarningText)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(Capsule().fill(theme.semanticWarningSubtle))
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .help(language.text(
                "Output is routed outside Zenith 2 / L6max. Click to open Settings.",
                "Zenith 2 / L6max 以外に出力中 — クリックで設定を開く",
                "Ausgang läuft außerhalb von Zenith 2 / L6max. Klicken für Einstellungen."
            ))
        }
    }

    private enum FloorBurstCue: String, CaseIterable {
        case drop = "Drop"
        case breakCue = "Break"
        case blackout = "Blackout"
        case downbeat = "Downbeat"

        func localizedTitle(in language: AppLanguage) -> String {
            switch self {
            case .drop: return language.text("Drop", "ドロップ", "Drop")
            case .breakCue: return language.text("Break", "ブレイク", "Break")
            case .blackout: return language.text("Blackout", "暗転", "Blackout")
            case .downbeat: return language.text("Downbeat", "小節頭", "Taktanfang")
            }
        }
    }

    private var rotoStatusSummary: (warning: Bool, help: String) {
        let device = appState.midiUse.devices.first { $0.gearID == "roto" }
        if device?.present != true {
            return (false, language.text("ROTO: Disconnected", "ROTO: 未接続", "ROTO: Getrennt"))
        }
        if device?.configuring == true || appState.midiUse.rotoConfiguring {
            return (false, language.text("ROTO: Configuring…", "ROTO: 設定中…", "ROTO: Wird eingerichtet …"))
        }
        if device?.configError != nil || appState.midiUse.rotoSetupError != nil {
            return (true, language.text("ROTO: Setup Error (see Settings > MIDI Gear)", "ROTO: 設定エラー（設定 > MIDI 機材を確認）", "ROTO: Einrichtungsfehler (siehe Einstellungen)"))
        }
        if case .failed = appState.rotoSetupSync.status {
            let detail = appState.rotoSetupSync.message(in: language) ?? ""
            return (true, language.text("ROTO: Write Error \(detail)", "ROTO: 書き込みエラー \(detail)", "ROTO: Schreibfehler \(detail)"))
        }
        let ready = appState.rotoSetupSync.message(in: language) ?? language.text("Ready", "待機中", "Bereit")
        return (false, "ROTO: \(ready)")
    }

    private var hardwarePills: some View {
        let rotoInfo = rotoStatusSummary
        return HStack(spacing: 4) {
            gearPill("XT", connected: appState.xtouch.connected)
            Button {
                showingRotoVcm.toggle()
            } label: {
                gearPill("ROTO", connected: appState.roto.connected, warning: rotoInfo.warning)
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .help(rotoInfo.help)
            .popover(isPresented: $showingRotoVcm, arrowEdge: .bottom) {
                VStack(alignment: .leading, spacing: CreoUITokens.spacingS) {
                    RotoVirtualSurfaceView(roto: appState.roto)
                    Divider()
                    HStack(spacing: CreoUITokens.spacingS) {
                        Button(language.text("Open Separate Window", "別ウィンドウで常駐", "In eigenem Fenster öffnen")) {
                            showingRotoVcm = false
                            if let pane = PaneID(surface: .roto) {
                                appState.panes.open(pane, appState: appState)
                            }
                        }
                        Spacer(minLength: 0)
                        Button(language.text("MIDI Gear Settings…", "MIDI 機材設定…", "MIDI-Geräteeinstellungen …")) {
                            showingRotoVcm = false
                            appState.openSettings(tab: .midiGear)
                        }
                    }
                    .font(LadylandFont.deskCaption)
                }
                .frame(width: 420)
                .padding(CreoUITokens.spacingM)
            }
            gearPill("KS", connected: appState.keystage.connected)
            Button {
                showingFloorBurst.toggle()
            } label: {
                HStack(spacing: 3) {
                    Circle()
                        .fill(appState.floorBurst.connected ? theme.semanticSuccessText : theme.textTertiary.opacity(0.5))
                        .frame(width: 5, height: 5)
                    Text("FB")
                        .font(LadylandFont.captionNumber)
                        .foregroundColor(appState.floorBurst.connected ? theme.textPrimary : theme.textTertiary)
                }
                .padding(.horizontal, 5)
                .padding(.vertical, 2)
                .background(Capsule().fill(theme.surfaceBgSubtle))
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .help(language.floorBurstStatus(enabled: appState.floorBurst.enabled, connected: appState.floorBurst.connected))
            .popover(isPresented: $showingFloorBurst, arrowEdge: .bottom) {
                VStack(alignment: .leading, spacing: CreoUITokens.spacingS) {
                    Toggle(
                        language.text("Send FloorBurst", "FloorBurst 送出", "FloorBurst senden"),
                        isOn: Binding(
                            get: { appState.floorBurst.enabled },
                            set: { appState.floorBurst.setEnabled($0) }
                        )
                    )
                    .disabled(!appState.floorBurst.canEnable)
                    Divider()
                    ForEach(FloorBurstCue.allCases, id: \.self) { cue in
                        Button("Cue: \(cue.localizedTitle(in: language))") {
                            appState.sendFloorBurstCue(cue.rawValue.lowercased(), label: cue.rawValue)
                            showingFloorBurst = false
                        }
                        .disabled(!appState.floorBurst.connected)
                    }
                }
                .padding(CreoUITokens.spacingM)
            }
        }
    }

    private func gearPill(_ label: String, connected: Bool, warning: Bool = false) -> some View {
        HStack(spacing: 3) {
            Circle()
                .fill(warning ? theme.semanticWarning : (connected ? theme.semanticSuccessText : theme.textTertiary.opacity(0.45)))
                .frame(width: 5, height: 5)
            Text(label)
                .font(LadylandFont.captionNumber)
                .foregroundColor(warning ? theme.semanticWarningText : (connected ? theme.textPrimary : theme.textTertiary))
        }
        .padding(.horizontal, 5)
        .padding(.vertical, 2)
        .background(Capsule().fill(warning ? theme.semanticWarningSubtle : theme.surfaceBgSubtle))
    }

    private var systemActions: some View {
        HStack(spacing: 6) {
            Button {
                appState.editorModeOn.toggle()
            } label: {
                HStack(spacing: 2.5) {
                    Image(systemName: "slider.horizontal.2.square")
                        .foregroundColor(appState.editorModeOn ? theme.brandPrimary : theme.textSecondary)
                    ShortcutHint("⌘E")
                }
            }
            .buttonStyle(.borderless)
            .keyboardShortcut("e", modifiers: .command)
            .help(language.text(
                "Editor Mode (⌘E)",
                "Editor Mode（⌘E）",
                "Editormodus (⌘E)"
            ))

            Button(action: { appState.openDebug() }) {
                HStack(spacing: 2.5) {
                    Image(systemName: "ladybug")
                        .foregroundColor(theme.textSecondary)
                    ShortcutHint("⌘D")
                }
            }
            .buttonStyle(.borderless)
            .keyboardShortcut("d", modifiers: .command)
            .help(language.text("Debug Log (⌘D)", "Debug ログ（⌘D）", "Debug-Protokoll (⌘D)"))

            #if !LADYLAND_APP_STORE
            if let version = appDelegate.availableUpdateVersion {
                Button(action: appDelegate.checkForUpdates) {
                    Image(systemName: "arrow.down.circle.fill")
                        .foregroundColor(theme.brandPrimary)
                }
                .buttonStyle(.borderless)
                .disabled(!appDelegate.canCheckForUpdates)
                .help(language.text(
                    "Update Available (\(version))",
                    "更新あり (\(version))",
                    "Update verfügbar (\(version))"
                ))
            }
            #endif

            Menu {
                ForEach(AppLanguage.allCases) { option in
                    Button {
                        appState.windowPlacement.language = option
                    } label: {
                        if option == language {
                            Label(option.displayName, systemImage: "checkmark")
                        } else {
                            Text(option.displayName)
                        }
                    }
                }
            } label: {
                Text(language.rawValue.uppercased())
                    .font(LadylandFont.caption)
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help(language.text("Language", "言語", "Sprache"))

            let studioFocused = appState.metaFocus.activeSurface == .studio
            Button(action: { appState.toggleStudio() }) {
                HStack(spacing: 3) {
                    Image(systemName: "cable.connector")
                        .font(.system(size: 12, weight: studioFocused ? .semibold : .regular))
                        .foregroundColor(studioFocused ? theme.brandPrimary : theme.textSecondary)
                    ShortcutHint("⌘J")
                }
                .padding(.horizontal, 5)
                .frame(minWidth: 24, minHeight: 24)
                .background(
                    RoundedRectangle(cornerRadius: CreoUITokens.radiusXs)
                        .fill(studioFocused ? theme.brandPrimarySubtle : Color.clear)
                )
                .contentShape(RoundedRectangle(cornerRadius: CreoUITokens.radiusXs))
            }
            .buttonStyle(.plain)
            .help(language.text(
                "Toggle Studio (Wiring & Desk) in Meta Focus (⌘J)",
                "Studio（結線・機材机）を Meta Focus で開閉（⌘J）",
                "Studio (Verkabelung & Tisch) im Meta Focus ein-/ausblenden (⌘J)"
            ))

            let settingsFocused = appState.metaFocus.activeSurface == .settings
            Button(action: { appState.toggleSettings() }) {
                HStack(spacing: 3) {
                    Image(systemName: settingsFocused ? "gearshape.fill" : "gearshape")
                        .font(.system(size: 12, weight: settingsFocused ? .semibold : .regular))
                        .foregroundColor(settingsFocused ? theme.brandPrimary : theme.textSecondary)
                    ShortcutHint("⌘,")
                }
                .padding(.horizontal, 5)
                .frame(minWidth: 24, minHeight: 24)
                .background(
                    RoundedRectangle(cornerRadius: CreoUITokens.radiusXs)
                        .fill(settingsFocused ? theme.brandPrimarySubtle : Color.clear)
                )
                .contentShape(RoundedRectangle(cornerRadius: CreoUITokens.radiusXs))
            }
            .buttonStyle(.plain)
            .help(language.text(
                "Toggle Settings in Meta Focus (⌘,)",
                "設定を Meta Focus で開閉（⌘,）",
                "Einstellungen im Meta Focus ein-/ausblenden (⌘,)"
            ))
        }
    }
}
