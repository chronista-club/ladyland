import CreoUI
import SwiftUI

struct XTouchSurfaceView: View {
    @Environment(\.appLanguage) private var language
    @Environment(\.creoTheme) private var theme
    @EnvironmentObject private var appState: AppState
    @ObservedObject var controller: XTouchController
    @ObservedObject var rack: InstrumentRack
    var isPerformanceLocked: Bool = false
    @State private var showingAssignments = false

    private let channelRoutingHeight: CGFloat = 34

    var body: some View {
        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: CreoUITokens.spacingM) {
                HStack(spacing: CreoUITokens.spacingS) {
                    Text("X-Touch / Mixer Surface").font(LadylandFont.deskHeading)

                    layerToggle

                    Spacer(minLength: CreoUITokens.spacingS)

                    Button {
                        appState.resetAllPeakHolds()
                    } label: {
                        Text(language.text("Reset Peaks", "ピーククリア", "Peaks zurücksetzen"))
                    }
                    .controlSize(.small)

                    Button(showingAssignments ? language.text(
                        "Back to Controls",
                        "操作面に戻る",
                        "Zurück zur Bedienoberfläche"
                    ) : language.text(
                        "Assignments",
                        "割当一覧",
                        "Zuweisungen"
                    )) {
                        showingAssignments.toggle()
                    }
                    .controlSize(.small)
                }

                HStack {
                    Circle().fill(controller.connected ? theme.semanticSuccessText : theme.textTertiary)
                        .frame(width: 7, height: 7)
                    Text(controller.greeting ? language.text(
                        "X-Touch · Connecting…",
                        "X-Touch · 接続中…",
                        "X-Touch · Verbindung wird hergestellt …"
                    ) : controller.connected ? language.text(
                        "X-Touch · Connected",
                        "X-Touch · 接続済み",
                        "X-Touch · Verbunden"
                    ) : language.text(
                        "X-Touch · Disconnected / Off",
                        "X-Touch · 未接続 / 使用OFF",
                        "X-Touch · Getrennt / Aus"
                    ))
                    Spacer()
                    let chCount = controller.pageWidth
                    Text(controller.layer == .tracks
                        ? (controller.isUsingStemBank
                            ? language.text("Produce Stems (\(chCount)ch Bank) + Master", "Produce Stems (\(chCount)ch 直結) + Master", "Produce-Stems (\(chCount)-Kanal-Bank) + Master")
                            : language.text("Tracks (\(chCount)ch Bank) + Master", "Tracks (\(chCount)ch バンク) + Master", "Tracks (\(chCount)-Kanal-Bank) + Master"))
                        : language.text("Buses (B1–B8, \(chCount)ch) + Master", "Buses (B1〜B8, \(chCount)ch) + Master", "Busse (B1–B8, \(chCount)ch) + Master")
                    )
                    .foregroundStyle(theme.textSecondary)
                }
                .font(LadylandFont.deskCaption)

                if showingAssignments {
                    assignments
                } else {
                    if controller.layer == .tracks || controller.pageWidth < 8 {
                        navigation
                    }
                    XTouchChannelMaskControl(controller: controller)
                    if controller.layer == .tracks {
                        StudioRoutingControls()
                    }
                    if let error = controller.error {
                        Text(error).font(LadylandFont.deskCaption).foregroundStyle(theme.semanticError)
                    }
                    mixerStrips
                    if controller.hasPendingBankMove || controller.pendingLayer != nil {
                        Text(language.text(
                            "Release the fader to switch its assigned channel.",
                            "フェーダーから手を離すと担当チャンネルが切り替わります",
                            "Fader loslassen, um den Kanalzug zu wechseln."
                        ))
                        .font(LadylandFont.deskCaption)
                        .foregroundStyle(theme.textSecondary)
                    }
                    Text(language.text(
                        "Hardware: MC / USB · BUSES (0x43): Tracks ⇄ Buses · Turn: Pan · Press: Center",
                        "本体: MC / USB · BUSES (0x43): Tracks ⇄ Buses 1-tap 切替 · ノブ: Pan · 押下: 中央",
                        "Gerät: MC / USB · BUSES (0x43): Tracks ⇄ Busse · Drehen: Pan · Drücken: Mitte"
                    ))
                    .font(LadylandFont.deskCaption)
                    .foregroundStyle(theme.textSecondary)
                }
            }
            .padding(CreoUITokens.spacingM)
        }
    }

    private var layerToggle: some View {
        let effective = controller.pendingLayer ?? controller.layer
        return HStack(spacing: 2) {
            layerButton(
                title: language.text("Tracks (T1–T64)", "Tracks (T1–T64)", "Tracks (T1–T64)"),
                selected: effective == .tracks
            ) {
                controller.setLayer(.tracks)
            }
            layerButton(
                title: language.text("Buses (B1–B8)", "Buses (B1–B8)", "Busse (B1–B8)"),
                selected: effective == .buses
            ) {
                controller.setLayer(.buses)
            }
        }
        .padding(2)
        .background(RoundedRectangle(cornerRadius: CreoUITokens.radiusS).fill(theme.surfaceBgSubtle))
        .overlay(RoundedRectangle(cornerRadius: CreoUITokens.radiusS).stroke(theme.surfaceBorder, lineWidth: 1))
    }

    private func layerButton(title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(LadylandFont.caption.weight(selected ? .semibold : .regular))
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

    private var mixerStrips: some View {
        HStack(alignment: .top, spacing: CreoUITokens.spacingS) {
            GeometryReader { geometry in
                ScrollView(.horizontal) {
                    HStack(alignment: .top, spacing: 6) {
                        let stripWidth = max(92, (geometry.size.width - 42) / 8)
                        if controller.layer == .tracks {
                            ForEach(controller.activeTrackIndices, id: \.self) { index in
                                XTouchChannelStrip(
                                    slot: rack.slots[index],
                                    selected: !appState.isMasterStripFocused && rack.activeStrip == .track(index),
                                    isPerformanceLocked: isPerformanceLocked,
                                    onSelect: { controller.select(index) },
                                    onChange: controller.onChange,
                                    width: stripWidth,
                                    routingHeight: channelRoutingHeight
                                )
                            }
                        } else {
                            ForEach(controller.activeBusIndices, id: \.self) { busIdx in
                                let bus = rack.buses[busIdx]
                                XTouchBusChannelStrip(
                                    bus: bus,
                                    selected: !appState.isMasterStripFocused && rack.activeStrip == .bus(bus.index),
                                    isPerformanceLocked: isPerformanceLocked,
                                    onSelect: { controller.selectBus(bus.index) },
                                    onChange: controller.onChange,
                                    width: stripWidth
                                )
                            }
                        }
                    }
                    .padding(.bottom, 4)
                }
            }
            .frame(height: 492)

            Divider()

            XTouchMasterChannelStrip(
                rack: rack,
                master: rack.masterStrip,
                controller: controller,
                isPerformanceLocked: isPerformanceLocked
            )
        }
    }

    private var assignments: some View {
        VStack(alignment: .leading, spacing: CreoUITokens.spacingM) {
            Text(language.text(
                "BANK / CHANNEL move the left eight strips. Press BUSES to switch Tracks ⇄ Buses.",
                "左8列の担当はBANK / CHANNELで移動し、BUSESボタンで Tracks ⇄ Buses を1タップ切替します。",
                "BANK / CHANNEL verschieben die acht linken Kanalzüge. BUSES wechselt Tracks ⇄ Busse."
            ))
            .font(LadylandFont.deskCaption)
            .foregroundStyle(theme.textSecondary)

            ForEach([true, false], id: \.self) { assigned in
                Text(assigned ? language.text("Assigned", "割当済み", "Zugewiesen") : language.text("Unassigned", "未割当", "Nicht zugewiesen"))
                    .font(LadylandFont.deskHeading)
                ForEach(XTouchAssignments.localized(in: language).filter { $0.assigned == assigned }) { item in
                    VStack(alignment: .leading, spacing: 3) {
                        Text(item.control).font(LadylandFont.deskHeading)
                        Text(item.action).font(LadylandFont.deskCaption)
                            .foregroundStyle(theme.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    Divider()
                }
            }
        }
    }

    private var navigation: some View {
        let w = controller.pageWidth
        return VStack(alignment: .leading, spacing: CreoUITokens.spacingS) {
            Text(controller.navigationHeaderLabel)
                .font(LadylandFont.deskHeading)
                .monospacedDigit()
            HStack(spacing: CreoUITokens.spacingM) {
                HStack(spacing: 4) {
                    step("BANK −\(w)", delta: -8)
                    step("BANK +\(w)", delta: 8)
                }
                HStack(spacing: 4) {
                    step("CH −1", delta: -1)
                    step("CH +1", delta: 1)
                }
            }
            .controlSize(.small)
        }
    }

    private func step(_ title: String, delta: Int) -> some View {
        Button(title) { controller.move(delta) }
            .disabled(delta < 0 ? !controller.canMoveBankBackward : !controller.canMoveBankForward)
    }
}

/// 物理 X-Touch の Ch 1〜Ch 8 を個別に ON / OFF（スキップ）する機材退避コントロール（この Mac ローカルの UserDefaults に保存）
struct XTouchChannelMaskControl: View {
    @Environment(\.appLanguage) private var language
    @Environment(\.creoTheme) private var theme
    @ObservedObject var controller: XTouchController

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(language.text(
                    "Active Faders",
                    "使用フェーダー",
                    "Aktive Fader"
                ))
                .font(LadylandFont.deskCaption.weight(.semibold))
                .foregroundStyle(theme.textSecondary)

                HStack(spacing: 3) {
                    ForEach(0..<8, id: \.self) { ch in
                        let enabled = controller.isChannelEnabled(ch)
                        let isLastRemaining = enabled && controller.pageWidth <= 1
                        Button {
                            controller.setChannelEnabled(ch, !enabled)
                        } label: {
                            Text("Ch \(ch + 1)")
                                .font(LadylandFont.captionNumber.weight(enabled ? .semibold : .regular))
                                .strikethrough(!enabled)
                                .foregroundColor(enabled ? theme.brandPrimary : theme.textTertiary)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 3)
                                .background(
                                    RoundedRectangle(cornerRadius: CreoUITokens.radiusXs)
                                        .fill(enabled ? theme.brandPrimarySubtle : theme.surfaceBgSubtle)
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: CreoUITokens.radiusXs)
                                        .strokeBorder(enabled ? theme.brandPrimary.opacity(0.45) : theme.surfaceBorder, lineWidth: 1)
                                )
                        }
                        .buttonStyle(.plain)
                        .disabled(isLastRemaining)
                        .help(enabled
                            ? language.text("Click to skip physical Ch \(ch + 1) (-∞ park)", "クリックで物理 Ch \(ch + 1) をスキップ（-∞ 待機）", "Klicken, um Kanal \(ch + 1) zu überspringen")
                            : language.text("Click to re-enable physical Ch \(ch + 1)", "クリックで物理 Ch \(ch + 1) を有効に戻す", "Klicken, um Kanal \(ch + 1) zu aktivieren"))
                    }
                }

                if !controller.disabledChannels.isEmpty {
                    Button(language.text("All ON", "全ON", "Alle EIN")) {
                        controller.resetDisabledChannels()
                    }
                    .controlSize(.mini)
                }
            }

            if !controller.disabledChannels.isEmpty {
                Text(language.text(
                    "Skipped channels stay parked at -∞ and ignore input. Tracks pack into \(controller.enabledChannelsShortLabel) (\(controller.pageWidth)ch bank, saved on this Mac only).",
                    "OFF の物理フェーダーは -∞ で待機・入力無視され、\(controller.enabledChannelsShortLabel)（\(controller.pageWidth)本単位）に詰めて割り当てます（この Mac のみ保存）。",
                    "Übersprungene Kanäle parken bei -∞. Spuren nutzen \(controller.enabledChannelsShortLabel) (\(controller.pageWidth)er-Bank, nur auf diesem Mac)."
                ))
                .font(LadylandFont.deskCaption)
                .foregroundStyle(theme.textTertiary)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

// MARK: - Track Strip (T1..T64)

private struct XTouchChannelStrip: View {
    @Environment(\.appLanguage) private var language
    @EnvironmentObject private var appState: AppState
    @Environment(\.creoTheme) private var theme
    @ObservedObject var slot: InstrumentSlot
    let selected: Bool
    let isPerformanceLocked: Bool
    let onSelect: () -> Void
    let onChange: () -> Void
    let width: CGFloat
    let routingHeight: CGFloat
    @State private var showingSends = false

    var body: some View {
        VStack(spacing: 6) {
            Rectangle()
                .fill(slot.rotoColor.map(RotoPaletteMap.color) ?? theme.brandPrimary)
                .frame(height: 3)
            HStack(spacing: 4) {
                Text("T\(slot.index + 1)").font(LadylandFont.deskHeading)
                Spacer(minLength: 0)
                StripPeakHoldBadge(peakHold: slot.peakHold, clipped: slot.clipped) {
                    slot.resetPeakHold()
                }
            }
            Text(slot.trackName ?? language.text("Empty", "空き", "Leer"))
                .lineLimit(1)
                .help(slot.trackName ?? language.text("Empty", "空き", "Leer"))

            keyboardInputMenu
                .frame(height: routingHeight)

            // Inserts / Sends / Output ミニバー
            HStack(spacing: 3) {
                insertsMenu
                sendsButton
            }
            outputControl

            Slider(value: Binding(get: { slot.pan }, set: { slot.pan = $0; onChange() }), in: -1...1)
                .accessibilityLabel("T\(slot.index + 1) Pan")
            Text(abs(slot.pan) < 0.01 ? "C" : String(format: "%@ %.0f", slot.pan < 0 ? "L" : "R", abs(slot.pan) * 100))
                .foregroundStyle(theme.textSecondary)
                .monospacedDigit()

            HStack(spacing: 6) {
                XTouchFader(
                    value: Binding(get: { slot.gain }, set: { appState.setGain(slot, to: $0) }),
                    label: language.text("T\(slot.index + 1) Volume", "T\(slot.index + 1) 音量", "T\(slot.index + 1) Lautstärke")
                )
                LevelBar(
                    levelLeft: slot.levelLeft, levelRight: slot.levelRight, isStereo: slot.isStereo, height: 150, barWidth: 7, gap: 2)
            }
            Text(String(format: "%.0f%%", slot.gain * 100)).monospacedDigit().help(AudioGainMath.faderDBText(slot.gain))
            HStack(spacing: 4) {
                action("M", active: slot.mute) { slot.mute.toggle(); onChange() }
                action("S", active: slot.solo) { slot.solo.toggle(); onChange() }
            }
            action("Select", active: selected, onSelect)
        }
        .font(LadylandFont.deskCaption)
        .padding(.horizontal, 5)
        .padding(.bottom, CreoUITokens.spacingS)
        .frame(width: width)
        .background(selected ? theme.surfaceBgEmphasis : theme.surfaceSurface)
    }

    private var insertsMenu: some View {
        let count = slot.allNodes.count
        return Text("FX \(count)")
            .font(LadylandFont.captionNumber)
            .foregroundColor(count > 0 ? theme.textPrimary : theme.textTertiary)
            .withPopUpMenuIndicator()
            .frame(maxWidth: .infinity)
            .padding(.vertical, 2)
            .background(RoundedRectangle(cornerRadius: 3).fill(theme.surfaceBgSubtle))
            .popUpMenu { [slot, appState, language, isPerformanceLocked] in
                InsertsMenu.track(slot: slot, appState: appState, language: language, isPerformanceLocked: isPerformanceLocked)
            }
    }

    private var sendsButton: some View {
        let activeCount = slot.sends.values.filter { $0 > 0.001 }.count
        return Button {
            showingSends.toggle()
        } label: {
            Text("Snd \(activeCount)")
                .font(LadylandFont.captionNumber)
                .foregroundColor(activeCount > 0 ? theme.brandPrimary : theme.textTertiary)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 2)
                .background(RoundedRectangle(cornerRadius: 3).fill(theme.surfaceBgSubtle))
                .contentShape(RoundedRectangle(cornerRadius: 3))
        }
        .buttonStyle(.plain)
        .popover(isPresented: $showingSends) {
            VStack(alignment: .leading, spacing: 6) {
                Text("T\(slot.index + 1) Aux Sends").font(LadylandFont.deskHeading)
                ForEach(appState.rack.buses) { bus in
                    HStack(spacing: 6) {
                        Text("B\(bus.index + 1)").font(LadylandFont.captionNumber).frame(width: 24, alignment: .leading)
                        Slider(
                            value: Binding(
                                get: { slot.sends[bus.index] ?? 0 },
                                set: { appState.setTrackSend(slot, busIndex: bus.index, level: $0) }
                            ),
                            in: 0...1
                        )
                        .frame(width: 110)
                        Text(String(format: "%.0f%%", (slot.sends[bus.index] ?? 0) * 100))
                            .font(LadylandFont.captionNumber)
                            .monospacedDigit()
                            .frame(width: 34, alignment: .trailing)
                    }
                }
            }
            .padding(CreoUITokens.spacingM)
        }
    }

    private var outputLabel: String {
        switch slot.outputTarget {
        case .master: return "→ Master"
        case .bus(let idx): return "→ B\(idx + 1)"
        }
    }

    @ViewBuilder
    private var outputControl: some View {
        if isPerformanceLocked {
            Text(outputLabel)
                .font(LadylandFont.captionNumber)
                .foregroundColor(theme.textTertiary)
                .frame(maxWidth: .infinity)
        } else {
            Menu {
                Button("Master") { appState.setTrackOutput(slot, to: .master) }
                Divider()
                ForEach(appState.rack.buses) { bus in
                    Button("B\(bus.index + 1): \(bus.busName)") {
                        appState.setTrackOutput(slot, to: .bus(bus.index))
                    }
                }
            } label: {
                Text(outputLabel)
                    .font(LadylandFont.captionNumber)
                    .foregroundColor(theme.textSecondary)
                    .frame(maxWidth: .infinity)
            }
            .menuStyle(.borderlessButton)
        }
    }

    private var keyboardInputMenu: some View {
        let sources = appState.studioInputs(for: slot.index).map { keyboard in
            keyboard.title + (appState.studioKeyboardSlot(keyboard) == nil ? " ↗" : "")
        }
        return Menu {
            ForEach(StudioKeyboard.allCases) { keyboard in
                if appState.studioKeyboardSlot(keyboard) == slot.index {
                    Button(language.text(
                        "\(keyboard.title): Follow Selection",
                        "\(keyboard.title) を選択 Track に追従",
                        "\(keyboard.title): Auswahl folgen"
                    )) {
                        appState.setStudioKeyboard(keyboard, slot: nil)
                    }
                } else {
                    Button(language.text(
                        "Pin \(keyboard.title) to This Track",
                        "\(keyboard.title) をこの Track に固定",
                        "\(keyboard.title) an diesen Track binden"
                    )) {
                        appState.setStudioKeyboard(keyboard, slot: slot.index)
                    }
                }
            }
        } label: {
            VStack(alignment: .leading, spacing: 0) {
                if sources.isEmpty {
                    Text(language.text("Input Source", "入力元", "Eingangsquelle")).foregroundStyle(theme.textSecondary)
                }
                ForEach(sources, id: \.self) { source in
                    Text(source)
                }
            }
            .lineLimit(1)
            .minimumScaleFactor(0.8)
        }
        .menuStyle(.borderlessButton)
        .controlSize(.mini)
        .help(language.text(
            "Choose a keyboard input. ↗ follows the selected Track.",
            "鍵盤入力元を設定。↗ は選択 Track に追従",
            "Tastatureingang wählen. ↗ folgt dem ausgewählten Track."
        ))
        .accessibilityLabel(language.text("T\(slot.index + 1) Keyboard Input", "T\(slot.index + 1) 鍵盤入力元", "T\(slot.index + 1) Tastatureingang"))
        .accessibilityValue(sources.isEmpty ? language.text("None", "なし", "Keine") : sources.joined(separator: "、"))
    }

    private func action(_ title: String, active: Bool, _ callback: @escaping () -> Void) -> some View {
        Button(action: callback) {
            Text(title).frame(maxWidth: .infinity).padding(.vertical, 4)
                .background(active ? theme.brandPrimary.opacity(0.3) : theme.surfaceBgEmphasis)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("T\(slot.index + 1) \(title)")
        .accessibilityValue(active ? "ON" : "OFF")
    }
}

// MARK: - Bus Strip (B1..B8)

private struct XTouchBusChannelStrip: View {
    @Environment(\.appLanguage) private var language
    @EnvironmentObject private var appState: AppState
    @Environment(\.creoTheme) private var theme
    @ObservedObject var bus: BusStrip
    let selected: Bool
    let isPerformanceLocked: Bool
    let onSelect: () -> Void
    let onChange: () -> Void
    let width: CGFloat
    @State private var showingSends = false

    var body: some View {
        VStack(spacing: 6) {
            Rectangle()
                .fill(bus.rotoColor.map(RotoPaletteMap.color) ?? theme.brandSecondary)
                .frame(height: 3)
            HStack(spacing: 4) {
                Text("B\(bus.index + 1)").font(LadylandFont.deskHeading)
                Spacer(minLength: 0)
                StripPeakHoldBadge(peakHold: bus.peakHold, clipped: bus.clipped) {
                    bus.resetPeakHold()
                }
            }
            Text(bus.busName).lineLimit(1)

            HStack(spacing: 3) {
                insertsMenu
                sendsButton
            }
            outputControl

            Slider(value: Binding(get: { bus.pan }, set: { bus.pan = $0; onChange() }), in: -1...1)
            Text(abs(bus.pan) < 0.01 ? "C" : String(format: "%@ %.0f", bus.pan < 0 ? "L" : "R", abs(bus.pan) * 100))
                .foregroundStyle(theme.textSecondary)
                .monospacedDigit()

            HStack(spacing: 6) {
                XTouchFader(
                    value: Binding(get: { bus.gain }, set: { appState.setBusGain(bus, to: $0) }),
                    label: language.text("B\(bus.index + 1) Volume", "B\(bus.index + 1) 音量", "B\(bus.index + 1) Lautstärke")
                )
                LevelBar(
                    levelLeft: bus.levelLeft, levelRight: bus.levelRight, isStereo: bus.isStereo, height: 150, barWidth: 7, gap: 2)
            }
            Text(String(format: "%.0f%%", bus.gain * 100)).monospacedDigit().help(AudioGainMath.faderDBText(bus.gain))
            HStack(spacing: 4) {
                action("M", active: bus.mute) { bus.mute.toggle(); onChange() }
                action("S", active: bus.solo) { bus.solo.toggle(); onChange() }
            }
            action("Select", active: selected, onSelect)
        }
        .font(LadylandFont.deskCaption)
        .padding(.horizontal, 5)
        .padding(.bottom, CreoUITokens.spacingS)
        .frame(width: width)
        .background(selected ? theme.surfaceBgEmphasis : theme.surfaceSurface)
    }

    private var insertsMenu: some View {
        let count = bus.audioFXNodes.count
        return Text("FX \(count)")
            .font(LadylandFont.captionNumber)
            .foregroundColor(count > 0 ? theme.textPrimary : theme.textTertiary)
            .withPopUpMenuIndicator()
            .frame(maxWidth: .infinity)
            .padding(.vertical, 2)
            .background(RoundedRectangle(cornerRadius: 3).fill(theme.surfaceBgSubtle))
            .popUpMenu { [bus, appState, language, isPerformanceLocked] in
                InsertsMenu.bus(bus: bus, appState: appState, language: language, isPerformanceLocked: isPerformanceLocked)
            }
    }

    private var sendsButton: some View {
        let activeCount = bus.sends.values.filter { $0 > 0.001 }.count
        return Button {
            showingSends.toggle()
        } label: {
            Text("Snd \(activeCount)")
                .font(LadylandFont.captionNumber)
                .foregroundColor(activeCount > 0 ? theme.brandPrimary : theme.textTertiary)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 2)
                .background(RoundedRectangle(cornerRadius: 3).fill(theme.surfaceBgSubtle))
                .contentShape(RoundedRectangle(cornerRadius: 3))
        }
        .buttonStyle(.plain)
        .popover(isPresented: $showingSends) {
            VStack(alignment: .leading, spacing: 6) {
                Text("B\(bus.index + 1) Aux Sends").font(LadylandFont.deskHeading)
                ForEach(appState.rack.buses) { target in
                    if target.index != bus.index {
                        let allowed = appState.rack.canRouteBusSend(from: bus.index, to: target.index)
                        HStack(spacing: 6) {
                            Text("B\(target.index + 1)").font(LadylandFont.captionNumber).frame(width: 24, alignment: .leading)
                            Slider(
                                value: Binding(
                                    get: { bus.sends[target.index] ?? 0 },
                                    set: { _ = appState.setBusSend(bus.index, toBus: target.index, level: $0) }
                                ),
                                in: 0...1
                            )
                            .frame(width: 110)
                            .disabled(!allowed)
                            Text(String(format: "%.0f%%", (bus.sends[target.index] ?? 0) * 100))
                                .font(LadylandFont.captionNumber)
                                .monospacedDigit()
                                .frame(width: 34, alignment: .trailing)
                        }
                    }
                }
            }
            .padding(CreoUITokens.spacingM)
        }
    }

    private var outputLabel: String {
        switch bus.outputTarget {
        case .master: return "→ Master"
        case .bus(let idx): return "→ B\(idx + 1)"
        }
    }

    @ViewBuilder
    private var outputControl: some View {
        if isPerformanceLocked {
            Text(outputLabel)
                .font(LadylandFont.captionNumber)
                .foregroundColor(theme.textTertiary)
        } else {
            Menu {
                Button("Master") { _ = appState.setBusOutput(bus.index, to: .master) }
                Divider()
                ForEach(appState.rack.buses) { target in
                    if target.index != bus.index {
                        Button("B\(target.index + 1): \(target.busName)") {
                            _ = appState.setBusOutput(bus.index, to: .bus(target.index))
                        }
                        .disabled(!appState.rack.canRouteBusOutput(from: bus.index, to: target.index))
                    }
                }
            } label: {
                Text(outputLabel)
                    .font(LadylandFont.captionNumber)
                    .foregroundColor(theme.textSecondary)
            }
            .menuStyle(.borderlessButton)
        }
    }

    private func action(_ title: String, active: Bool, _ callback: @escaping () -> Void) -> some View {
        Button(action: callback) {
            Text(title).frame(maxWidth: .infinity).padding(.vertical, 4)
                .background(active ? theme.brandPrimary.opacity(0.3) : theme.surfaceBgEmphasis)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Pinned Master Strip

private struct XTouchMasterChannelStrip: View {
    @Environment(\.appLanguage) private var language
    @EnvironmentObject private var appState: AppState
    @Environment(\.creoTheme) private var theme
    @ObservedObject var rack: InstrumentRack
    @ObservedObject var master: MasterStrip
    let controller: XTouchController
    let isPerformanceLocked: Bool

    var body: some View {
        VStack(spacing: 8) {
            Text("MASTER").font(LadylandFont.deskHeading)
            StripPeakHoldBadge(peakHold: master.peakHold, clipped: master.clipped) {
                master.resetPeakHold()
            }
            Text("FX \(master.audioFXNodes.count)")
                .font(LadylandFont.captionNumber)
                .foregroundColor(theme.textSecondary)
                .withPopUpMenuIndicator()
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(RoundedRectangle(cornerRadius: 3).fill(theme.surfaceBgSubtle))
                .popUpMenu { [master, appState, language, isPerformanceLocked] in
                    InsertsMenu.master(master: master, appState: appState, language: language, isPerformanceLocked: isPerformanceLocked)
                }

            Spacer().frame(height: 36)

            HStack(spacing: 6) {
                XTouchFader(
                    value: Binding(get: { rack.masterGain }, set: { controller.setMaster($0) }),
                    resetValue: 1,
                    label: language.text("Master Volume", "Master 音量", "Master-Lautstärke")
                )
                LevelBar(
                    levelLeft: master.levelLeft, levelRight: master.levelRight, isStereo: master.isStereo, height: 150, barWidth: 7, gap: 2)
            }
            Text(String(format: "%.0f%%", rack.masterGain * 100)).monospacedDigit()

            Button {
                appState.selectMasterStrip()
            } label: {
                Text("Select")
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 4)
                    .background(appState.isMasterStripFocused ? theme.brandSecondary.opacity(0.35) : theme.surfaceBgEmphasis)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .font(LadylandFont.deskCaption)
        .frame(width: 78)
        .padding(.vertical, CreoUITokens.spacingS)
    }
}

private struct XTouchFader: View {
    @Environment(\.creoTheme) private var theme
    @Binding var value: Float
    /// ダブルクリックで戻る位置（0.0 dB）
    var resetValue: Float = AudioGainMath.unityFader
    let label: String
    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .bottom) {
                Capsule().fill(theme.surfaceBgEmphasis).frame(width: 4)
                Capsule().fill(theme.brandPrimary).frame(width: 4, height: geometry.size.height * CGFloat(value))
                RoundedRectangle(cornerRadius: CreoUITokens.radiusXs).fill(theme.textPrimary)
                    .frame(width: 26, height: 10)
                    .offset(y: -(geometry.size.height - 10) * CGFloat(value))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { event in
                value = MixerModel.gain(atY: event.location.y, height: geometry.size.height)
            })
            .simultaneousGesture(TapGesture(count: 2).onEnded { value = resetValue })
        }
        .frame(height: 180)
        .accessibilityElement()
        .accessibilityLabel(label)
        .accessibilityValue("\(Int(value * 100))%")
        .accessibilityAdjustableAction { direction in
            value = min(1, max(0, value + (direction == .increment ? 0.01 : -0.01)))
        }
    }
}
