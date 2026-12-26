//! INST 出口 Trim のコンパクトな操作子（-12…+18 dB）。横ドラッグで調整、ダブルクリックで 0.0 dB。
//! Compose のカード・Play のチェーンバー・Track 面で同じ 1 個を使う。

import CreoUI
import SwiftUI

struct TrimControl: View {
    @Environment(\.appLanguage) private var language
    @Environment(\.creoTheme) private var theme
    @EnvironmentObject private var appState: AppState
    @ObservedObject var slot: InstrumentSlot
    var width: CGFloat = 78

    /// 掴んだ位置と、そのときの値（中断されたドラッグの開始値を次のドラッグへ持ち越さない）
    @State private var dragStart: (origin: CGPoint, db: Float)?

    /// ドラッグ 1pt あたりの dB
    static let dbPerPoint: Float = 0.2

    static func dragged(from start: Float, translation: CGFloat) -> Float {
        let raw = start + Float(translation) * dbPerPoint
        return AudioGainMath.clampedTrimDB((raw * 10).rounded() / 10)
    }

    private var position: CGFloat {
        let range = AudioGainMath.trimRange
        return CGFloat((slot.trimDB - range.lowerBound) / (range.upperBound - range.lowerBound))
    }

    var body: some View {
        HStack(spacing: 3) {
            Text("Trim").foregroundColor(theme.textTertiary)
            Spacer(minLength: 0)
            Text(AudioGainMath.dbText(slot.trimDB))
                .monospacedDigit()
                .foregroundColor(slot.trimDB == 0 ? theme.textSecondary : theme.brandPrimary)
        }
        .font(LadylandFont.chip)
        .lineLimit(1)
        .padding(.horizontal, 4)
        .frame(width: width, height: 14)
        .background(alignment: .leading) {
            theme.surfaceBgEmphasis
            theme.brandPrimary.opacity(0.18).frame(width: width * min(1, max(0, position)))
        }
        .clipShape(RoundedRectangle(cornerRadius: CreoUITokens.radiusXs))
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 2)
                .onChanged { value in
                    if dragStart?.origin != value.startLocation { dragStart = (value.startLocation, slot.trimDB) }
                    guard let start = dragStart?.db else { return }
                    appState.setTrim(slot, to: Self.dragged(from: start, translation: value.translation.width))
                }
                .onEnded { _ in dragStart = nil }
        )
        .simultaneousGesture(TapGesture(count: 2).onEnded { appState.setTrim(slot, to: 0) })
        .help(language.text(
            "Instrument output trim. Drag to adjust, double-click for 0.0 dB.",
            "音源出口の Trim。横ドラッグで調整、ダブルクリックで 0.0 dB",
            "Instrument-Ausgangstrim. Ziehen zum Anpassen, Doppelklick für 0,0 dB."))
        .accessibilityElement()
        .accessibilityLabel("T\(slot.index + 1) Trim")
        .accessibilityValue(AudioGainMath.dbText(slot.trimDB))
        .accessibilityAdjustableAction { direction in
            appState.setTrim(slot, to: slot.trimDB + (direction == .increment ? 0.5 : -0.5))
        }
    }
}
