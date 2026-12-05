import SwiftUI
import CreoUI

struct XTouchSurfaceView: View {
    @Environment(\.appLanguage) private var language
    @Environment(\.creoTheme) private var theme
    @ObservedObject var controller: XTouchController
    @ObservedObject var rack: InstrumentRack
    @State private var showingAssignments = false

    private let channelRoutingHeight: CGFloat = 42

    var body: some View {
        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: CreoUITokens.spacingM) {
                HStack {
                    Text("X-Touch / Mixer Surface").font(LadylandFont.deskHeading)
                    Spacer(minLength: CreoUITokens.spacingS)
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
                    }.controlSize(.small)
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
                    Text("8ch + Master").foregroundStyle(theme.textSecondary)
                }.font(LadylandFont.deskCaption)

                if showingAssignments {
                    assignments
                } else {
                    navigation
                    StudioRoutingControls()
                    if let error = controller.error {
                        Text(error).font(LadylandFont.deskCaption).foregroundStyle(theme.semanticError)
                    }
                    mixerStrips
                    if controller.bank.pending != 0 {
                        Text(language.text(
                            "Release the fader to switch its assigned Track.",
                            "フェーダーから手を離すと担当Trackが切り替わります",
                            "Fader loslassen, um den zugewiesenen Track zu wechseln."
                        ))
                            .font(LadylandFont.deskCaption).foregroundStyle(theme.textSecondary)
                    }
                    Text(language.text(
                        "Hardware: MC / USB · Turn: Pan · Press: Center",
                        "本体: MC / USB · ノブ: Pan · ノブ押下: 中央へ",
                        "Gerät: MC / USB · Drehen: Pan · Drücken: Mitte"
                    ))
                        .font(LadylandFont.deskCaption).foregroundStyle(theme.textSecondary)
                }
            }
            .padding(CreoUITokens.spacingM)
        }
    }

    private var mixerStrips: some View {
        HStack(alignment: .top, spacing: CreoUITokens.spacingS) {
            GeometryReader { geometry in
                ScrollView(.horizontal) {
                    HStack(alignment: .top, spacing: 6) {
                        ForEach(controller.bank.indices(trackCount: rack.slots.count), id: \.self) { index in
                            XTouchChannelStrip(
                                slot: rack.slots[index], selected: rack.selected == index,
                                onSelect: { controller.select(index) },
                                onChange: controller.onChange,
                                width: max(80, (geometry.size.width - 42) / 8),
                                routingHeight: channelRoutingHeight)
                        }
                    }.padding(.bottom, 4)
                }
            }.frame(height: 384 + channelRoutingHeight)
            Divider()
            VStack(spacing: 10) {
                Text("MASTER").font(LadylandFont.deskHeading)
                Text(language.text("All Channels", "全体", "Alle Kanäle")).font(LadylandFont.deskCaption).foregroundStyle(theme.textSecondary)
                Spacer().frame(height: 35 + channelRoutingHeight)
                XTouchFader(value: Binding(get: { rack.masterGain }, set: { controller.setMaster($0) }), label: language.text(
                    "Master Volume",
                    "Master 音量",
                    "Master-Lautstärke"
                ))
                Text(String(format: "%.0f%%", rack.masterGain * 100)).monospacedDigit()
            }.font(LadylandFont.deskCaption).frame(width: 64)
                .padding(.vertical, CreoUITokens.spacingS)
        }
    }

    private var assignments: some View {
        VStack(alignment: .leading, spacing: CreoUITokens.spacingM) {
            Text(language.text(
                "BANK / CHANNEL move the left eight strips. Press SELECT to change the selected Track.",
                "左8列の担当はBANK / CHANNELで移動します。SELECTを押すまで選択Trackは変わりません。",
                "BANK / CHANNEL verschieben die acht linken Kanalzüge. SELECT wechselt den ausgewählten Track."
            ))
                .font(LadylandFont.deskCaption).foregroundStyle(theme.textSecondary)
            ForEach([true, false], id: \.self) { assigned in
                Text(assigned ? language.text("Assigned", "割当済み", "Zugewiesen") : language.text("Unassigned", "未割当", "Nicht zugewiesen"))
                    .font(LadylandFont.deskHeading)
                ForEach(XTouchAssignments.localized(in: language).filter { $0.assigned == assigned }) { item in
                    VStack(alignment: .leading, spacing: 3) {
                        Text(item.control).font(LadylandFont.deskHeading)
                        Text(item.action).font(LadylandFont.deskCaption)
                            .foregroundStyle(theme.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }.frame(maxWidth: .infinity, alignment: .leading)
                    Divider()
                }
            }
            Text(language.text(
                "The LCD shows Track name, volume and color. SOLO / MUTE / SELECT LEDs follow their state. Level meters and time display are unavailable.",
                "LCDはTrack名・音量・Trackカラーを表示。SOLO / MUTE / SELECTのLEDは状態に追従します。レベルメーターとタイム表示は未対応です。",
                "Das LCD zeigt Track-Name, Lautstärke und Farbe. Die LEDs für SOLO / MUTE / SELECT zeigen den Status. Pegel- und Zeitanzeige sind nicht verfügbar."
            ))
                .font(LadylandFont.deskCaption).foregroundStyle(theme.textSecondary)
        }
    }
    private var navigation: some View {
        VStack(alignment: .leading, spacing: CreoUITokens.spacingS) {
            Text("T\(controller.bank.start + 1)–T\(min(controller.bank.start + 8, rack.slots.count)) / \(rack.slots.count) Tracks")
                .font(LadylandFont.deskHeading).monospacedDigit()
            HStack(spacing: CreoUITokens.spacingM) {
                HStack(spacing: 4) {
                    step("BANK −8", delta: -8)
                    step("BANK +8", delta: 8)
                }
                HStack(spacing: 4) {
                    step("CH −1", delta: -1)
                    step("CH +1", delta: 1)
                }
            }.controlSize(.small)
        }
    }
    private func step(_ title: String, delta: Int) -> some View {
        Button(title) { controller.move(delta) }
            .disabled(delta < 0 ? controller.bank.start + controller.bank.pending == 0 : controller.bank.start + controller.bank.pending >= rack.slots.count - 8)
    }
}

private struct XTouchChannelStrip: View {
    @Environment(\.appLanguage) private var language
    @EnvironmentObject private var appState: AppState
    @Environment(\.creoTheme) private var theme
    @ObservedObject var slot: InstrumentSlot
    let selected: Bool
    let onSelect: () -> Void
    let onChange: () -> Void
    let width: CGFloat
    let routingHeight: CGFloat

    var body: some View {
        VStack(spacing: CreoUITokens.spacingS) {
            Rectangle().fill(slot.rotoColor.map(RotoPaletteMap.color) ?? theme.brandPrimary).frame(height: 3)
            Text("T\(slot.index + 1)").font(LadylandFont.deskHeading)
            Text(slot.trackName ?? language.text("Empty", "空き", "Leer")).lineLimit(1).help(slot.trackName ?? language.text("Empty", "空き", "Leer"))
            keyboardInputMenu
                .frame(height: routingHeight)
            Slider(value: Binding(get: { slot.pan }, set: { slot.pan = $0; onChange() }), in: -1...1)
                .accessibilityLabel("T\(slot.index + 1) Pan")
            Text(abs(slot.pan) < 0.01 ? "C" : String(format: "%@ %.0f", slot.pan < 0 ? "L" : "R", abs(slot.pan) * 100))
                .foregroundStyle(theme.textSecondary).monospacedDigit()
            XTouchFader(value: Binding(get: { slot.gain }, set: { slot.gain = $0; onChange() }), label: language.text(
                "T\(slot.index + 1) Volume",
                "T\(slot.index + 1) 音量",
                "T\(slot.index + 1) Lautstärke"
            ))
            Text(String(format: "%.0f%%", slot.gain * 100)).monospacedDigit()
            HStack(spacing: 4) {
                action("M", active: slot.mute) { slot.mute.toggle(); onChange() }
                action("S", active: slot.solo) { slot.solo.toggle(); onChange() }
            }
            action("Select", active: selected, onSelect)
        }
        .font(LadylandFont.deskCaption)
        .padding(.horizontal, 5).padding(.bottom, CreoUITokens.spacingS)
        .frame(width: width)
        .background(selected ? theme.surfaceBgEmphasis : theme.surfaceSurface)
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
        }.buttonStyle(.plain)
            .accessibilityLabel("T\(slot.index + 1) \(title)")
            .accessibilityValue(active ? "ON" : "OFF")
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
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0).onChanged { event in
                    value = MixerModel.gain(atY: event.location.y, height: geometry.size.height)
                })
        }.frame(height: 180)
            .accessibilityElement().accessibilityLabel(label)
            .accessibilityValue("\(Int(value * 100))%")
            .accessibilityAdjustableAction { direction in
                value = min(1, max(0, value + (direction == .increment ? 0.01 : -0.01)))
            }
    }
}
