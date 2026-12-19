//! Meta Module — `MetaLayerContainer` (`design/18`)。
//!
//! `center` の現在の `Stage` を Z 軸の奥 (`Z = -1`) へ縮小・被写界深度ブラー・減光退避させ、
//! 手前 (`Z = +1`) にメタ視点カード (`MetaLayer`) を浮かべる汎用 SwiftUI コンテナ。
//! カード外周に見えている奥のステージ余白をクリックすると即座に元の `Stage` が手前へ復帰する。

import CreoUI
import SwiftUI

struct MetaLayerContainer<StageContent: View, MetaContent: View>: View {
    @Environment(\.appLanguage) private var language
    @Environment(\.creoTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.ladylandRhythm) private var rhythm

    let focus: MetaFocusState
    var margin: CGFloat = MetaFocusState.defaultMargin
    let onDismiss: () -> Void
    @ViewBuilder let stageContent: () -> StageContent
    @ViewBuilder let metaContent: () -> MetaContent

    /// 拍同期（design/19）。Meta Focus は手で開閉する応答なので interaction（入り 0.5 拍 / 抜け 0.25 拍）。
    /// presence（3.25 拍）は 82.7 BPM で 2.4 秒になり、開閉の応答としては重すぎる
    private var motionAnimation: Animation? {
        rhythm.animation(.interaction, entering: focus.isFocused, reduceMotion: reduceMotion)
    }

    var body: some View {
        let resolvedMargin = MetaFocusState.clampedMargin(margin)
        let cardRadius = MetaFocusState.cardCornerRadius(
            forMargin: resolvedMargin,
            defaultRadius: CreoUITokens.radiusL
        )

        ZStack {
            // ── Z = -1 / 0: Stage Layer（MetaFocus 展開時は奥へ退く） ──
            stageContent()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .scaleEffect(reduceMotion ? 1.0 : focus.stageScale)
                .blur(radius: reduceMotion ? 0 : focus.stageBlurRadius)
                .saturation(focus.stageSaturation)
                .opacity(focus.stageOpacity)
                .clipShape(
                    RoundedRectangle(
                        cornerRadius: focus.isFocused ? CreoUITokens.radiusL : 0,
                        style: .continuous
                    )
                )
                .overlay {
                    // ⚠️ 非展開時 (focus.isFocused == false) は一切の overlay を置かない
                    // （AUv3 WebView のヒットテストを妨げない不変条件 — FocusPane.swift 参照）
                    if focus.isFocused {
                        RoundedRectangle(cornerRadius: CreoUITokens.radiusL, style: .continuous)
                            .stroke(theme.surfaceBorderSubtle, lineWidth: 1)
                            .allowsHitTesting(false)
                    }
                }
                .allowsHitTesting(!focus.isFocused)

            // ── Z = 0.5: 奥へ退いたステージ外周のクリック復帰スクリム ──
            if focus.isFocused {
                Color.black.opacity(0.16)
                    .contentShape(Rectangle())
                    .onTapGesture(perform: onDismiss)
                    .accessibilityLabel(language.text(
                        "Return to Stage",
                        "ステージへ戻る",
                        "Zurück zur Bühne"
                    ))
                    .accessibilityAddTraits(.isButton)
                    .transition(.opacity)

                // ── Z = +1: 手前に浮かぶ Meta Layer コンソールカード（外周 margin: 0...32 pt） ──
                metaContent()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(
                        RoundedRectangle(cornerRadius: cardRadius, style: .continuous)
                            .fill(theme.surfaceSurface)
                    )
                    .clipShape(
                        RoundedRectangle(cornerRadius: cardRadius, style: .continuous)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: cardRadius, style: .continuous)
                            .stroke(theme.surfaceBorder, lineWidth: cardRadius > 0 ? 1 : 0)
                    )
                    .shadow(
                        color: .black.opacity(resolvedMargin > 0 ? 0.42 : 0),
                        radius: resolvedMargin > 0 ? 28 : 0,
                        y: resolvedMargin > 0 ? 14 : 0
                    )
                    .padding(resolvedMargin)
                    .transition(
                        reduceMotion
                            ? .opacity
                            : .asymmetric(
                                insertion: .scale(scale: 0.965).combined(with: .opacity),
                                removal: .scale(scale: 0.975).combined(with: .opacity)
                            )
                    )
                    .zIndex(1)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
        .animation(motionAnimation, value: focus.isFocused)
    }
}
