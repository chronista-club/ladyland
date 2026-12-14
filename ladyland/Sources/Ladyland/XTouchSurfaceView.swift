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
                    Text(controller.layer == .tracks
                        ? language.text("Tracks (8ch Bank) + Master", "Tracks (8ch バンク) + Master", "Tracks (8-Kanal-Bank) + Master")
                        : language.text("Buses (B1–B8) + Master", "Buses (B1〜B8) + Master", "Busse (B1–B8) + Master")
                    )
                    .foregroundStyle(theme.textSecondary)
                }
                .font(LadylandFont.deskCaption)

                if showingAssignments {
                    assignments
                } else {
                    if controller.layer == .tracks {
                        navigation
                        StudioRoutingControls()
                    }
                    if let error = controller.error {
                        Text(error).font(LadylandFont.deskCaption).foregroundStyle(theme.semanticError)
                    }
                    mixerStrips
                    if controller.bank.pending != 0 || controller.pendingLayer != nil {
                        Text(language.text(
                            "Release the fader to switch its assigned channel.",
                            "フェーダーから手を離すと担当ストリップが切り替わります",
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
                            ForEach(controller.bank.indices(trackCount: rack.slots.count), id: \.self) { index in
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
                            ForEach(rack.buses) { bus in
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
        VStack(alignment: .leading, spacing: CreoUITokens.spacingS) {
            Text("T\(controller.bank.start + 1)–T\(min(controller.bank.start + 8, rack.slots.count)) / \(rack.slots.count) Tracks")
                .font(LadylandFont.deskHeading)
                .monospacedDigit()
            HStack(spacing: CreoUITokens.spacingM) {
                HStack(spacing: 4) {
                    step("BANK −8", delta: -8)
                    step("BANK +8", delta: 8)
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
            .disabled(delta < 0
                ? controller.bank.start + controller.bank.pending == 0
                : controller.bank.start + controller.bank.pending >= rack.slots.count - 8)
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
                    value: Binding(get: { slot.gain }, set: { slot.gain = $0; onChange() }),
                    label: language.text("T\(slot.index + 1) Volume", "T\(slot.index + 1) 音量", "T\(slot.index + 1) Lautstärke")
                )
                LevelBar(level: slot.level, height: 150)
            }
            Text(String(format: "%.0f%%", slot.gain * 100)).monospacedDigit()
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
        return Menu {
            ForEach(Array(slot.midiFXNodes.enumerated()), id: \.element.id) { idx, node in
                Menu("[MIDI] \(node.name)") {
                    Button(language.text("Open Plug-in Window", "画面を開く", "Fenster öffnen")) {
                        appState.openEditor(for: node, slotIndex: slot.index)
                    }
                    Button(node.bypassed
                        ? language.text("Enable", "有効化", "Aktivieren")
                        : language.text("Bypass", "バイパス", "Bypass")) {
                        appState.togglePluginBypass(node, in: slot)
                    }
                    if !isPerformanceLocked {
                        Divider()
                        Menu(language.text("Insert Before…", "この前に挿入…", "Davor einfügen …")) {
                            catalogSubmenu(appState.rack.midiFXCatalog) { appState.insertMIDIFX($0, into: slot, at: idx) }
                        }
                        Menu(language.text("Insert After…", "この後に挿入…", "Danach einfügen …")) {
                            catalogSubmenu(appState.rack.midiFXCatalog) { appState.insertMIDIFX($0, into: slot, at: idx + 1) }
                        }
                        Divider()
                        Button(role: .destructive) {
                            appState.removePlugin(node, from: slot)
                        } label: {
                            Text(language.text("Remove", "削除", "Entfernen"))
                        }
                    }
                }
            }
            if let inst = slot.instrumentNode {
                Menu("[INST] \(inst.name)") {
                    Button(language.text("Open Plug-in Window", "画面を開く", "Fenster öffnen")) {
                        appState.openEditor(for: inst, slotIndex: slot.index)
                    }
                    if !isPerformanceLocked {
                        Divider()
                        Button(role: .destructive) {
                            appState.removePlugin(inst, from: slot)
                        } label: {
                            Text(language.text("Remove", "削除", "Entfernen"))
                        }
                    }
                }
            }
            ForEach(Array(slot.audioFXNodes.enumerated()), id: \.element.id) { idx, node in
                Menu("[FX] \(node.name)") {
                    Button(language.text("Open Plug-in Window", "画面を開く", "Fenster öffnen")) {
                        appState.openEditor(for: node, slotIndex: slot.index)
                    }
                    Button(node.bypassed
                        ? language.text("Enable", "有効化", "Aktivieren")
                        : language.text("Bypass", "バイパス", "Bypass")) {
                        appState.togglePluginBypass(node, in: slot)
                    }
                    if !isPerformanceLocked {
                        Divider()
                        Menu(language.text("Insert Before…", "この前に挿入…", "Davor einfügen …")) {
                            catalogSubmenu(appState.rack.audioFXCatalog) { appState.insertAudioFX($0, into: slot, at: idx) }
                        }
                        Menu(language.text("Insert After…", "この後に挿入…", "Danach einfügen …")) {
                            catalogSubmenu(appState.rack.audioFXCatalog) { appState.insertAudioFX($0, into: slot, at: idx + 1) }
                        }
                        Divider()
                        Button(role: .destructive) {
                            appState.removePlugin(node, from: slot)
                        } label: {
                            Text(language.text("Remove", "削除", "Entfernen"))
                        }
                    }
                }
            }
            if !isPerformanceLocked {
                Divider()
                Menu(language.text("+ MIDI FX", "+ MIDI FX", "+ MIDI-FX")) {
                    catalogSubmenu(appState.rack.midiFXCatalog) { appState.insertMIDIFX($0, into: slot) }
                }
                Menu(language.text("+ Instrument", "+ 音源", "+ Instrument")) {
                    catalogSubmenu(appState.rack.catalog) { appState.load($0, into: slot) }
                }
                Menu(language.text("+ Audio FX", "+ Audio FX", "+ Audio-FX")) {
                    catalogSubmenu(appState.rack.audioFXCatalog) { appState.insertAudioFX($0, into: slot) }
                }
            }
        } label: {
            Text("FX \(count)")
                .font(LadylandFont.captionNumber)
                .foregroundColor(count > 0 ? theme.textPrimary : theme.textTertiary)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 2)
                .background(RoundedRectangle(cornerRadius: 3).fill(theme.surfaceBgSubtle))
        }
        .menuStyle(.borderlessButton)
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

    @ViewBuilder
    private func catalogSubmenu(_ catalog: [InstrumentComponent], onPick: @escaping (InstrumentComponent) -> Void) -> some View {
        let grouped = Dictionary(grouping: catalog, by: \.manufacturer)
        ForEach(grouped.keys.sorted(), id: \.self) { vendor in
            Menu(vendor) {
                ForEach(grouped[vendor] ?? []) { comp in
                    Button(comp.name) { onPick(comp) }
                }
            }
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
                    value: Binding(get: { bus.gain }, set: { bus.gain = $0; onChange() }),
                    label: language.text("B\(bus.index + 1) Volume", "B\(bus.index + 1) 音量", "B\(bus.index + 1) Lautstärke")
                )
                LevelBar(level: bus.level, height: 150)
            }
            Text(String(format: "%.0f%%", bus.gain * 100)).monospacedDigit()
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
        let grouped = Dictionary(grouping: appState.rack.audioFXCatalog, by: \.manufacturer)
        return Menu {
            ForEach(Array(bus.audioFXNodes.enumerated()), id: \.element.id) { idx, node in
                Menu(node.name) {
                    Button(language.text("Open Plug-in Window", "画面を開く", "Fenster öffnen")) {
                        appState.openEditor(for: node, slotIndex: nil)
                    }
                    Button(node.bypassed
                        ? language.text("Enable", "有効化", "Aktivieren")
                        : language.text("Bypass", "バイパス", "Bypass")) {
                        appState.togglePluginBypass(node, in: bus)
                    }
                    if !isPerformanceLocked {
                        Divider()
                        Menu(language.text("Insert Before…", "この前に挿入…", "Davor einfügen …")) {
                            ForEach(grouped.keys.sorted(), id: \.self) { vendor in
                                Menu(vendor) {
                                    ForEach(grouped[vendor] ?? []) { comp in
                                        Button(comp.name) { appState.insertBusAudioFX(comp, into: bus, at: idx) }
                                    }
                                }
                            }
                        }
                        Menu(language.text("Insert After…", "この後に挿入…", "Danach einfügen …")) {
                            ForEach(grouped.keys.sorted(), id: \.self) { vendor in
                                Menu(vendor) {
                                    ForEach(grouped[vendor] ?? []) { comp in
                                        Button(comp.name) { appState.insertBusAudioFX(comp, into: bus, at: idx + 1) }
                                    }
                                }
                            }
                        }
                        Divider()
                        Button(role: .destructive) {
                            appState.removePlugin(node, from: bus)
                        } label: {
                            Text(language.text("Remove", "削除", "Entfernen"))
                        }
                    }
                }
            }
            if !isPerformanceLocked {
                Divider()
                Menu(language.text("+ Audio FX", "+ Audio FX", "+ Audio-FX")) {
                    ForEach(grouped.keys.sorted(), id: \.self) { vendor in
                        Menu(vendor) {
                            ForEach(grouped[vendor] ?? []) { comp in
                                Button(comp.name) {
                                    appState.insertBusAudioFX(comp, into: bus)
                                }
                            }
                        }
                    }
                }
            }
        } label: {
            Text("FX \(count)")
                .font(LadylandFont.captionNumber)
                .foregroundColor(count > 0 ? theme.textPrimary : theme.textTertiary)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 2)
                .background(RoundedRectangle(cornerRadius: 3).fill(theme.surfaceBgSubtle))
        }
        .menuStyle(.borderlessButton)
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
            Menu {
                let grouped = Dictionary(grouping: rack.audioFXCatalog, by: \.manufacturer)
                ForEach(Array(master.audioFXNodes.enumerated()), id: \.element.id) { idx, node in
                    Menu(node.name) {
                        Button(language.text("Open Plug-in Window", "画面を開く", "Fenster öffnen")) {
                            appState.openEditor(for: node, slotIndex: nil)
                        }
                        Button(node.bypassed
                            ? language.text("Enable", "有効化", "Aktivieren")
                            : language.text("Bypass", "バイパス", "Bypass")) {
                            appState.toggleMasterPluginBypass(node)
                        }
                        if !isPerformanceLocked {
                            Divider()
                            Menu(language.text("Insert Before…", "この前に挿入…", "Davor einfügen …")) {
                                ForEach(grouped.keys.sorted(), id: \.self) { vendor in
                                    Menu(vendor) {
                                        ForEach(grouped[vendor] ?? []) { comp in
                                            Button(comp.name) { appState.insertMasterAudioFX(comp, at: idx) }
                                        }
                                    }
                                }
                            }
                            Menu(language.text("Insert After…", "この後に挿入…", "Danach einfügen …")) {
                                ForEach(grouped.keys.sorted(), id: \.self) { vendor in
                                    Menu(vendor) {
                                        ForEach(grouped[vendor] ?? []) { comp in
                                            Button(comp.name) { appState.insertMasterAudioFX(comp, at: idx + 1) }
                                        }
                                    }
                                }
                            }
                            Divider()
                            Button(role: .destructive) {
                                appState.removeMasterPlugin(node)
                            } label: {
                                Text(language.text("Remove", "削除", "Entfernen"))
                            }
                        }
                    }
                }
                if !isPerformanceLocked {
                    Divider()
                    Menu(language.text("+ Master FX", "+ Master FX", "+ Master-FX")) {
                        ForEach(grouped.keys.sorted(), id: \.self) { vendor in
                            Menu(vendor) {
                                ForEach(grouped[vendor] ?? []) { comp in
                                    Button(comp.name) { appState.insertMasterAudioFX(comp) }
                                }
                            }
                        }
                    }
                }
            } label: {
                Text("FX \(master.audioFXNodes.count)")
                    .font(LadylandFont.captionNumber)
                    .foregroundColor(theme.textSecondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(RoundedRectangle(cornerRadius: 3).fill(theme.surfaceBgSubtle))
            }
            .menuStyle(.borderlessButton)

            Spacer().frame(height: 36)

            HStack(spacing: 6) {
                XTouchFader(
                    value: Binding(get: { rack.masterGain }, set: { controller.setMaster($0) }),
                    label: language.text("Master Volume", "Master 音量", "Master-Lautstärke")
                )
                LevelBar(level: master.level, height: 150)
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
