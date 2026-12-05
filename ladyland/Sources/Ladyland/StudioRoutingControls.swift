//! nanoKONTROL2 の S → ノブ → S と同じ入力元選択を Mixer に表示する。
import CreoUI
import SwiftUI

struct StudioRoutingControls: View {
    @Environment(\.appLanguage) private var language
    @EnvironmentObject private var appState: AppState
    @Environment(\.creoTheme) private var theme

    var body: some View {
        VStack(alignment: .leading, spacing: CreoUITokens.spacingS) {
            if appState.windowPlacement.docks?[VirtualComponent.mixer.rawValue] == "nanokontrol.faders" {
                Text(language.text("nanoKONTROL2 · S → Knob → S", "nanoKONTROL2 · S → ノブ → S", "nanoKONTROL2 · S → Regler → S"))
                    .foregroundStyle(theme.textSecondary)
            } else {
                Button(language.text("Assign to nanoKONTROL2", "nanoKONTROL2 に割り当て", "nanoKONTROL2 zuweisen")) {
                    appState.windowPlacement.setDock(.mixer, on: "nanokontrol.faders")
                }
            }

            if let pending = appState.studioSelection.pending {
                HStack {
                    Text(language.text("T\(pending.slot + 1) Input Source", "T\(pending.slot + 1) の入力元", "T\(pending.slot + 1) Eingangsquelle"))
                    Picker(language.text("Input Source", "入力元", "Eingangsquelle"), selection: Binding(
                        get: { pending.keyboard },
                        set: { appState.studioSelection.choose($0, for: pending.slot) }
                    )) {
                        ForEach(StudioKeyboard.allCases) { keyboard in
                            Text(keyboard.title).tag(keyboard)
                        }
                    }
                    .labelsHidden()
                    .fixedSize()
                    Button(language.text("Connect", "接続する", "Verbinden")) { appState.pressStudioSelect(pending.slot) }
                    Button(language.text("Cancel", "取消", "Abbrechen")) { appState.studioSelection.cancel() }
                }
            }
        }
        .font(LadylandFont.deskCaption)
        .controlSize(.small)
    }
}
