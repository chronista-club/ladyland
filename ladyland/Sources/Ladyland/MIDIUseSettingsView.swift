import CreoUI
import LnxClient
import SwiftUI

/// 機材ごとの使用意思。確認時に見た revision を渡し、他アプリの変更を上書きしない。
struct MIDIUseSettingsView: View {
    @Environment(\.appLanguage) private var language
    @Environment(\.creoTheme) private var theme
    @ObservedObject var session: MIDIUseSession
    var xtouch: XTouchController? = nil
    @State private var takeover: GearView?
    @State private var failure: AppCopy?
    @State private var changing: Set<String> = []

    var body: some View {
        VStack(alignment: .leading, spacing: CreoUITokens.spacingM) {
            Text(language.text("MIDI Gear Used by Ladyland", "このアプリで使う MIDI 機材", "MIDI-Geräte für Ladyland"))
                .font(LadylandFont.deskHeading)
                .foregroundStyle(theme.textPrimary)
            Text(language.text(
                "Turning a device off stops its input, LED feedback and writes. Routing and instrument settings are retained.",
                "OFF にすると、その機材の入力・LED・書き込みを停止します。結線と楽器の設定は保持されます。",
                "Ausschalten stoppt Eingaben, LED-Feedback und Schreibvorgänge für das Gerät. Routing und Instrumenteinstellungen bleiben erhalten."
            ))
                .font(LadylandFont.deskCaption)
                .foregroundStyle(theme.textSecondary)
            if !session.connected {
                Label(language.text(
                    "MIDI Service Disconnected",
                    "MIDI サービスに接続していません",
                    "MIDI-Dienst getrennt"
                ), systemImage: "exclamationmark.triangle")
                    .font(LadylandFont.deskCaption)
                    .foregroundStyle(theme.semanticWarningText)
            }
            if let failure {
                Text(failure.resolve(in: language))
                    .font(LadylandFont.deskCaption)
                    .foregroundStyle(theme.semanticErrorText)
            }
            if let error = session.rotoSetupError {
                Text(language.text("ROTO setup error: \(error)", "ROTO 設定エラー: \(error)", "ROTO-Einrichtungsfehler: \(error)"))
                    .font(LadylandFont.deskCaption)
                    .foregroundStyle(theme.semanticErrorText)
            }
            if session.devices.contains(where: { $0.profileID == "roto" && $0.setupOwners == nil }) {
                Text(language.text(
                    "ROTO requires a newer MIDI service. Update the service, then restart Ladyland.",
                    "ROTO を使うには MIDI サービスの更新が必要です。サービスを更新してから Ladyland を再起動してください。",
                    "ROTO benötigt einen neueren MIDI-Dienst. Dienst aktualisieren und Ladyland neu starten."
                ))
                    .font(LadylandFont.deskCaption)
                    .foregroundStyle(theme.semanticWarningText)
            }
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(session.devices) { device in
                        HStack {
                            VStack(alignment: .leading, spacing: CreoUITokens.spacingXs) {
                                Text(device.name)
                                    .font(LadylandFont.deskBody)
                                    .foregroundStyle(theme.textPrimary)
                                Text(status(device))
                                    .font(LadylandFont.deskCaption)
                                    .foregroundStyle(theme.textSecondary)
                            }
                            Spacer()
                            if changing.contains(device.id) { ProgressView().controlSize(.small) }
                            Toggle(language.text("Use in Ladyland", "Ladyland で使用", "In Ladyland verwenden"), isOn: Binding(
                                get: { device.assignment.clientID == "ladyland" },
                                set: { enabled in
                                    if enabled, let owner = device.assignment.clientID, owner != "ladyland" {
                                        takeover = device
                                    } else { change(device, enabled: enabled) }
                                }))
                                .labelsHidden().toggleStyle(.switch)
                                .accessibilityLabel(language.text(
                                    "Use \(device.name) in Ladyland",
                                    "\(device.name) を Ladyland で使用",
                                    "\(device.name) in Ladyland verwenden"
                                ))
                                .disabled(!session.connected || changing.contains(device.id) || device.phase == "releasing")
                        }.padding(.vertical, CreoUITokens.spacingS)
                        if device.profileID == "xtouch", let xtouch {
                            XTouchChannelMaskControl(controller: xtouch)
                                .padding(.bottom, CreoUITokens.spacingS)
                        }
                        Divider()
                    }
                    if let xtouch, !session.devices.contains(where: { $0.profileID == "xtouch" }) {
                        VStack(alignment: .leading, spacing: CreoUITokens.spacingXs) {
                            Text("X-Touch")
                                .font(LadylandFont.deskBody)
                                .foregroundStyle(theme.textPrimary)
                            XTouchChannelMaskControl(controller: xtouch)
                        }
                        .padding(.vertical, CreoUITokens.spacingS)
                        Divider()
                    }
                }
            }
        }
        .alert(language.text("Switch to Ladyland?", "Ladyland に切り替えますか？", "Zu Ladyland wechseln?"), isPresented: Binding(
            get: { takeover != nil }, set: { if !$0 { takeover = nil } }
        ), presenting: takeover) { device in
            Button(language.text("Switch", "切り替える", "Wechseln")) { change(device, enabled: true, takeover: true) }
            Button(language.text("Cancel", "キャンセル", "Abbrechen"), role: .cancel) {}
        } message: { device in
            Text(language.text(
                "\(device.name) is assigned to \(device.assignment.clientID ?? "another app"). Ladyland will take over when the current operation finishes.",
                "\(device.name) は \(device.assignment.clientID ?? "別のアプリ") に割り当てられています。現在の処理が終了してから切り替えます。",
                "\(device.name) ist \(device.assignment.clientID ?? "einer anderen App") zugewiesen. Ladyland übernimmt nach dem laufenden Vorgang."
            ))
        }
    }
    private func status(_ device: GearView) -> String {
        if let error = device.error { return language.text("Connection error: \(error)", "接続エラー: \(error)", "Verbindungsfehler: \(error)") }
        if device.phase == "releasing" { return language.text("Switching…", "切り替え中…", "Wechsel läuft …") }
        if device.configuring == true || (device.profileID == "roto" && session.rotoConfiguring) { return language.text(
            "Applying Setup…",
            "設定を反映中…",
            "Einrichtung wird angewendet …"
        ) }
        if let error = device.configError { return language.text("Setup error: \(error)", "設定エラー: \(error)", "Einrichtungsfehler: \(error)") }
        if !device.present {
            if ["roto", "lpd8", "nanokontrol"].contains(device.profileID), device.assignment.clientID == "ladyland" {
                return language.text(
                    "Enabled. Connect the device to resume.",
                    "使用 ON・機材が見つかりません。接続すると再開します。",
                    "Aktiviert. Gerät verbinden, um fortzufahren."
                )
            }
            return language.text("Disconnected", "未接続", "Getrennt")
        }
        if session.owns(device) { return language.text("In Use by Ladyland", "Ladyland で使用中", "Von Ladyland verwendet") }
        if let owner = device.assignment.clientID { return language.text("Assigned to \(owner)", "\(owner) に割り当て済み", "\(owner) zugewiesen") }
        return language.text("Off", "使用 OFF", "Aus")
    }
    private func change(_ device: GearView, enabled: Bool, takeover: Bool = false) {
        changing.insert(device.id)
        failure = nil
        Task {
            defer { changing.remove(device.id) }
            do { try await session.setEnabled(device, enabled: enabled, takeover: takeover) }
            catch { failure = AppCopy(
                "Could not switch: \(error.localizedDescription)",
                "切り替えできませんでした: \(error.localizedDescription)",
                "Wechsel fehlgeschlagen: \(error.localizedDescription)"
            ) }
        }
    }
}
