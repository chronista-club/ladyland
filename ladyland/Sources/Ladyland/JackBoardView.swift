//! Jack 面（spec/09 / design/08）。**幅で姿が変わる**:
//!
//! - 広い版（別ウィンドウ）= **机**（`DeskView`）。結線図の情報は全部机に畳んだ
//!   （mako 2026-10-04「統一させて一つのビューに情報まとめよう」）
//! - サイドバー版 = 結線図（mako 裁定 2026-08-25「b（2 カラム結線）が
//!   わかりやすいね」）。机が十分になったら引退させる
//!
//! 以下は結線図の説明。**左 = 機材セクション、右 = Jack、間をケーブルで結ぶ** —
//! NodeGraph の「ケーブルが見える」楽しさだけを頂き、座標管理は持たない
//! （両端が固定リストなので線は自動で決まる）。
//!
//! 接続は `MIDIInput.plan`（名前 → 経路）の写し。**未知の鍵盤は名前で行になる**
//! （Keystage 不在なら鍵盤 1、居れば鍵盤 2 — mako 裁定 2026-09-26「スタジオの
//! MIDI 鍵盤を Keystage の代わりに」）。操作できるのは Jack 側の束縛（担当
//! Track）と **LPD8 ノブ 8 の刺し先**（ドラム / Track ノブ）。演奏前チェックが
//! 主用途 — 「いま誰がどこ？」が一目で分かること。

import CreoUI
import SwiftUI

struct JackBoardView: View {
    @Environment(\.appLanguage) private var language
    @Environment(\.creoTheme) private var theme
    @EnvironmentObject private var appState: AppState
    /// 広い版の机 — 3D（実寸の機材に部品を載せる）か 2.5D（全機材の結線）か。
    /// 3D が全機材に追いつくまでの切替（2026-10-04）
    @AppStorage("ladyland.desk3d") private var desk3D = true

    // MARK: - 姿（幅で決まる。別ウィンドウに切り離すと広い版になる）

    enum Layout: Equatable {
        /// サイドバー版 — 結線図 2 列（機材 → Jack）、担当は「選択中の席に固定」
        case sidebar
        /// 広い版 — 机（2.5D。弾く・刺し替える・並べ替える）
        case wide
    }

    static let wideThreshold: CGFloat = 720

    static func layout(forWidth width: CGFloat) -> Layout {
        width >= wideThreshold ? .wide : .sidebar
    }

    /// 担当ピッカーの見出し — 席番号 + 名前（名前が無ければ番号だけ）
    static func trackLabel(index: Int, name: String) -> String {
        name.isEmpty ? "T\(index + 1)" : "T\(index + 1)  \(name)"
    }

    // MARK: - 行モデル（`MIDIInput.plan` の結線と対。機材は**セクション単位**）

    enum JackID: String, CaseIterable {
        case synth1, synth2, miniLab, trackKnobs, drums
    }

    struct GearRow: Identifiable, Equatable {
        let id: String
        let gear: String
        let section: String
        let jack: JackID
        let connected: Bool
    }

    /// 行を組む（純関数 — テスト対象）。汎用鍵盤は名前で行になり、結線先は
    /// 接続表どおり（Keystage 不在なら鍵盤 1、居れば鍵盤 2）。
    /// LPD8 のノブ 8 は `lpd8KnobJack` で刺し先が変わる
    static func gearRows(
        sources: [MIDIConnectedSource], lpd8KnobJack: Lpd8KnobJack, language: AppLanguage = .ja
    ) -> [GearRow] {
        let has: (MIDISourceRoute) -> Bool = { route in sources.contains { $0.route == route } }
        let keystage = has(.keystage)
        let lpd8 = has(.drums)
        var rows: [GearRow] = [
            GearRow(id: "keystage.keys", gear: "Keystage", section: language.text("Keyboard", "鍵盤", "Tastatur"), jack: .synth1, connected: keystage),
            GearRow(id: "keystage.knobs", gear: "Keystage", section: language.text(
                "8 Knobs",
                "ノブ 8",
                "8 Regler"
            ), jack: .trackKnobs, connected: keystage),
            GearRow(id: "pckb", gear: language.text(
                "Computer Keyboard",
                "PC キーボード",
                "Computertastatur"
            ), section: language.text(
                "Tab Play Mode",
                "Tab 演奏モード",
                "Tab Spielmodus"
            ), jack: .synth1, connected: true),
        ]
        // 汎用鍵盤（挿さっているものだけ。抜けば行ごと消える）
        // id は名前ではなく通し番号 — 同じ名前で 2 ポート持つ鍵盤が居ても行が衝突しない
        for (i, source) in sources.enumerated() where source.route == .genericKeyboard {
            rows.append(GearRow(id: "generic.\(i)", gear: source.name, section: language.text(
                "Keyboard (Generic)",
                "鍵盤（汎用）",
                "Tastatur (allgemein)"
            ), jack: .synth1, connected: true))
        }
        let minilab = has(.miniLab)
        let ncxse = sources.contains { $0.route == .secondKeyboard && $0.name.contains("NCXse") }
        rows.append(GearRow(id: "minilab", gear: "MiniLab mkII", section: language.text(
            "Keyboard",
            "鍵盤",
            "Tastatur"
        ), jack: .miniLab, connected: minilab))
        rows.append(GearRow(id: "ncxse", gear: "NCXse", section: language.text("Keyboard", "鍵盤", "Tastatur"), jack: .synth2, connected: ncxse))
        for (i, source) in sources.enumerated()
        where source.route == .secondKeyboard && !source.name.contains("MiniLab") && !source.name.contains("NCXse") {
            rows.append(GearRow(id: "generic.\(i)", gear: source.name, section: language.text(
                "Keyboard (Generic)",
                "鍵盤（汎用）",
                "Tastatur (allgemein)"
            ), jack: .synth2, connected: true))
        }
        rows.append(GearRow(id: "lpd8.pads", gear: "LPD8", section: language.text("Pads", "パッド", "Pads"), jack: .drums, connected: lpd8))
        rows.append(
            GearRow(
                id: "lpd8.knobs", gear: "LPD8", section: language.text("8 Knobs", "ノブ 8", "8 Regler"),
                jack: lpd8KnobJack == .face ? .trackKnobs : .drums, connected: lpd8))
        // FGDP-50（26 パッド）は LPD8 と同じドラムの演奏先へ刺さる（ノブは無い）
        rows.append(GearRow(
            id: "fgdp.pads", gear: "FGDP-50", section: language.text("26 Pads", "26 パッド", "26 Pads"),
            jack: .drums, connected: has(.fgdp)))
        return rows
    }

    private var rows: [GearRow] {
        Self.gearRows(sources: appState.midiConnected, lpd8KnobJack: appState.lpd8KnobJack, language: language)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Button {
                    appState.closeMetaFocus()
                    appState.windowPlacement.showWorkspace(.mix)
                } label: {
                    Label("X-Touch → Mixer Surface", systemImage: "slider.horizontal.3")
                }
                .help(language.text(
                    "Open eight channels, Master and hardware assignments.",
                    "8ch + Masterの操作と、実機ボタンの割当一覧を開く",
                    "Acht Kanäle, Master und Tastenbelegung öffnen."
                ))
                .controlSize(.small)
                Spacer(minLength: 0)
            }
            .padding(CreoUITokens.spacingS)
            Divider()
        GeometryReader { geometry in
            switch Self.layout(forWidth: geometry.size.width) {
            case .wide:
                Group {
                    if desk3D { Desk3DView() } else { DeskView() }
                }
                    .overlay(alignment: .topTrailing) {
                        Picker("", selection: $desk3D) {
                            Text("3D").tag(true)
                            Text("2.5D").tag(false)
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .controlSize(.small)
                        .frame(width: 110)
                        .padding(CreoUITokens.spacingS)
                    }
            case .sidebar: board
            }
        }
        }
    }

    private var board: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: CreoUITokens.spacingL) {
                HStack(alignment: .top, spacing: 0) {
                    // 左列 — 機材セクション
                    VStack(alignment: .leading, spacing: CreoUITokens.spacingM) {
                        ForEach(rows) { row in
                            gearCard(row)
                                .anchorPreference(
                                    key: JackAnchorKey.self, value: .trailing
                                ) { ["gear.\(row.id)": $0] }
                        }
                    }
                    Spacer(minLength: 36)
                    // 右列 — Jack
                    VStack(alignment: .leading, spacing: CreoUITokens.spacingM) {
                        ForEach(JackID.allCases, id: \.self) { jack in
                            jackCard(jack)
                                .anchorPreference(key: JackAnchorKey.self, value: .leading) {
                                    ["jack.\(jack.rawValue)": $0]
                                }
                        }
                    }
                }
            }
            .padding(CreoUITokens.spacingM)
            // ケーブル — 両端のアンカーを集めて描く
            .backgroundPreferenceValue(JackAnchorKey.self) { anchors in
                GeometryReader { proxy in
                    ForEach(rows) { row in
                        if let from = anchors["gear.\(row.id)"],
                            let to = anchors["jack.\(row.jack.rawValue)"] {
                            cable(
                                from: proxy[from], to: proxy[to],
                                lit: row.connected)
                        }
                    }
                }
            }
        }
    }

    // MARK: - 部品

    private func gearCard(_ row: GearRow) -> some View {
        let connected = row.connected
        return VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: CreoUITokens.spacingS) {
                Circle()
                    .fill(connected ? theme.semanticSuccessText : theme.textTertiary)
                    .frame(width: 7, height: 7)
                Text(row.gear)
                    .font(LadylandFont.deskHeading)
            }
            Text(row.section)
                .font(LadylandFont.deskCaption)
                .foregroundColor(theme.textSecondary)
            // LPD8 のノブ 8 だけ刺し替えられる（Keystage のつまみの代役。
            // mako 裁定 2026-09-26）。ページは ROTO / Keystage の現ページに追従
            if row.id == "lpd8.knobs" {
                Picker(
                    "",
                    selection: Binding(
                        get: { appState.lpd8KnobJack },
                        set: { appState.lpd8KnobJack = $0 })
                ) {
                    Text(language.text("Drums", "ドラム", "Drums")).tag(Lpd8KnobJack.drums)
                    Text(language.text("Track Knobs", "Track ノブ", "Track-Regler")).tag(Lpd8KnobJack.face)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .controlSize(.small)
                .padding(.top, 2)
            }
        }
        .padding(CreoUITokens.spacingS)
        .frame(width: 150, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: CreoUITokens.radiusM)
                .fill(theme.surfaceSurface)
        )
        .overlay(
            RoundedRectangle(cornerRadius: CreoUITokens.radiusM)
                .stroke(theme.surfaceBorderSubtle, lineWidth: 1)
        )
        .opacity(connected ? 1 : 0.6)
        .help(connected ? language.text(
            "Connected",
            "接続中",
            "Verbunden"
        ) : language.text(
            "Disconnected (connect to light the cable)",
            "未接続（挿すと線が点く）",
            "Getrennt (verbinden, damit das Kabel leuchtet)"
        ))
    }

    @ViewBuilder
    private func jackCard(_ jack: JackID) -> some View {
        switch jack {
        case .synth1:
            bindableJackCard(
                title: language.text("Keyboard 1", "鍵盤 1", "Tastatur 1"), slot: appState.synthInput1Slot,
                fix: { appState.synthInput1Slot = $0 })
        case .synth2:
            bindableJackCard(
                title: "Numa", slot: appState.secondKeyboardSlot,
                fix: { appState.secondKeyboardSlot = $0 })
        case .miniLab:
            bindableJackCard(title: "MiniLab", slot: appState.miniLabSlot,
                             fix: { appState.miniLabSlot = $0 })
        case .trackKnobs:
            VStack(alignment: .leading, spacing: 2) {
                Text(language.text("Track Knobs", "Track ノブ", "Track-Regler"))
                    .font(LadylandFont.deskHeading)
                Text(language.text(
                    "Target: Selected Track (P\((appState.activeKnobPage ?? appState.rotoPage) + 1))",
                    "担当: 選択中の Track（P\((appState.activeKnobPage ?? appState.rotoPage) + 1)）",
                    "Ziel: Ausgewählter Track (P\((appState.activeKnobPage ?? appState.rotoPage) + 1))"
                ))
                    .font(LadylandFont.deskCaption)
                    .foregroundColor(theme.textSecondary)
            }
            .padding(CreoUITokens.spacingS)
            .frame(minWidth: 140, maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: CreoUITokens.radiusM)
                    .fill(theme.surfaceSurface))
            .overlay(
                RoundedRectangle(cornerRadius: CreoUITokens.radiusM)
                    .stroke(theme.surfaceBorderSubtle, lineWidth: 1))
        case .drums:
            VStack(alignment: .leading, spacing: 2) {
                Text(language.text("Sampler Pads", "サンプラ打面", "Sampler-Pads"))
                    .font(LadylandFont.deskHeading)
                Text(language.text("Target: Drums (Fixed)", "担当: ドラム席（固定）", "Ziel: Drums (fest)"))
                    .font(LadylandFont.deskCaption)
                    .foregroundColor(theme.textSecondary)
            }
            .padding(CreoUITokens.spacingS)
            .frame(minWidth: 140, maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: CreoUITokens.radiusM)
                    .fill(theme.surfaceSurface))
            .overlay(
                RoundedRectangle(cornerRadius: CreoUITokens.radiusM)
                    .stroke(theme.surfaceBorderSubtle, lineWidth: 1))
        }
    }

    /// 担当 Track を持つ Jack（シンセ入力）のカード。
    /// 操作は「選択中の席に固定 / 解除」— タイル右クリックの対になる第 2 の口
    private func bindableJackCard(
        title: String, slot: Int?, fix: @escaping (Int?) -> Void
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(LadylandFont.deskHeading)
            Text(slot.map { language.text(
                "Target: T\($0 + 1)",
                "担当: T\($0 + 1)",
                "Ziel: T\($0 + 1)"
            ) } ?? language.text(
                "Target: Follow Selection",
                "担当: 選択に追従",
                "Ziel: Auswahl folgen"
            ))
                .font(LadylandFont.deskCaption)
                .foregroundColor(slot == nil ? theme.textSecondary : theme.brandPrimary)
            // ボタンは 2 行目 — 1 行に詰めると sidebar 幅で見切れる
            // （実機スクショ 2026-08-25）。広い版は机のプラグで刺し替える
            if slot == nil {
                Button(language.text("Pin to Selected Track", "選択中の席に固定", "An ausgewählten Track binden")) { fix(appState.rack.selected) }
                    .font(LadylandFont.deskCaption)
            } else {
                Button(language.text("Unpin and Follow Selection", "解除（選択に追従）", "Bindung lösen und Auswahl folgen")) { fix(nil) }
                    .font(LadylandFont.deskCaption)
            }
        }
        .padding(CreoUITokens.spacingS)
        .frame(minWidth: 140, maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: CreoUITokens.radiusM)
                .fill(theme.surfaceSurface))
        .overlay(
            RoundedRectangle(cornerRadius: CreoUITokens.radiusM)
                .stroke(theme.surfaceBorderSubtle, lineWidth: 1))
    }

    /// ケーブル 1 本（水平ベジェ — パッチベイの垂れたケーブルの気持ちで
    /// 少しだけ撓ませる）
    private func cable(from: CGPoint, to: CGPoint, lit: Bool) -> some View {
        Path { path in
            path.move(to: from)
            let sag: CGFloat = 12  // 撓み
            let mid = (from.x + to.x) / 2
            path.addCurve(
                to: to,
                control1: CGPoint(x: mid, y: from.y + sag),
                control2: CGPoint(x: mid, y: to.y + sag))
        }
        .stroke(
            lit ? theme.brandPrimary : theme.textTertiary.opacity(0.4),
            style: StrokeStyle(
                lineWidth: lit ? 2 : 1.5, lineCap: .round,
                dash: lit ? [] : [4, 4]))
    }
}

/// 結線図のアンカー収集（両端の点。InstMatrix の cellFrames と同じ流儀）
private struct JackAnchorKey: PreferenceKey {
    static let defaultValue: [String: Anchor<CGPoint>] = [:]
    static func reduce(
        value: inout [String: Anchor<CGPoint>],
        nextValue: () -> [String: Anchor<CGPoint>]
    ) {
        value.merge(nextValue()) { _, new in new }
    }
}
