import Foundation

struct XTouchAssignment: Identifiable {
    let id: String
    let control: String
    let action: String
    let notes: ClosedRange<UInt8>?
    let assigned: Bool
}

enum XTouchAssignments {
    static let all = localized(in: .ja)

    static func localized(in language: AppLanguage) -> [XTouchAssignment] {
        [
            .init(
                id: "solo", control: "SOLO ×8",
                action: language.text(
                    "Toggle Solo for the assigned Track. Solo multiple Tracks to silence the remaining Tracks and drums.",
                    "担当TrackのSoloを切替。複数選択でき、他のTrackとドラムを消音",
                    "Solo für den zugewiesenen Track umschalten. Mehrere Tracks lassen sich gleichzeitig solo schalten; übrige Tracks und Drums werden stumm."
                ),
                notes: 0x08...0x0f, assigned: true
            ),
            .init(
                id: "mute", control: "MUTE ×8",
                action: language.text(
                    "Toggle Mute for the assigned Track. Unmuting restores its previous level.",
                    "担当TrackのMuteを切替。解除すると元の音量へ戻る",
                    "Mute für den zugewiesenen Track umschalten. Beim Aufheben wird der vorherige Pegel wiederhergestellt."
                ),
                notes: 0x10...0x17, assigned: true
            ),
            .init(
                id: "select", control: "SELECT ×8",
                action: language.text(
                    "Select the assigned Track for editing and any inputs that follow selection.",
                    "担当Trackを選択。選択に追従する演奏入力と編集対象を切替",
                    "Zugewiesenen Track zur Bearbeitung und für Eingänge wählen, die der Auswahl folgen."
                ),
                notes: 0x18...0x1f, assigned: true
            ),
            .init(
                id: "bank", control: "FADER BANK ◀ ▶",
                action: language.text(
                    "Move by eight Tracks across the 64-Track rack.",
                    "64Track内を8Trackずつ移動",
                    "In Schritten von acht Tracks durch das Rack mit 64 Tracks wechseln."
                ),
                notes: 0x2e...0x2f, assigned: true
            ),
            .init(
                id: "channel", control: "CHANNEL ◀ ▶",
                action: language.text(
                    "Move by one Track across the 64-Track rack.",
                    "64Track内を1Trackずつ移動",
                    "In Einzelschritten durch das Rack mit 64 Tracks wechseln."
                ),
                notes: 0x30...0x31, assigned: true
            ),
            .init(
                id: "buses", control: "BUSES",
                action: language.text(
                    "Toggle the eight strips between Tracks (T1–T64) and Buses (B1–B8). Master stays pinned.",
                    "左8列を Tracks (T1–T64) と Buses (B1–B8) で1タップ切替。Masterは常設固定",
                    "Die acht Kanalzüge mit einem Tipp zwischen Tracks (T1–T64) und Buses (B1–B8) umschalten. Master bleibt fest."
                ),
                notes: 0x43...0x43, assigned: true
            ),
            .init(
                id: "pan", control: language.text("Knob: Turn", "ノブ：回す", "Regler: Drehen"),
                action: language.text(
                    "Adjust Pan for the assigned Track. The LED ring follows the value.",
                    "担当TrackのPanを調整。LEDリングも追従",
                    "Pan für den zugewiesenen Track einstellen. Der LED-Ring folgt dem Wert."
                ),
                notes: nil, assigned: true
            ),
            .init(
                id: "centerPan", control: language.text("Knob: Press", "ノブ：押す", "Regler: Drücken"),
                action: language.text(
                    "Return Pan to center.",
                    "Panを中央へ戻す",
                    "Pan in die Mitte zurücksetzen."
                ),
                notes: 0x20...0x27, assigned: true
            ),
            .init(
                id: "fader", control: language.text("Fader ×8", "フェーダー ×8", "Fader ×8"),
                action: language.text(
                    "Adjust the assigned Track level. The motor follows onscreen changes and saved values.",
                    "担当Trackの音量を調整。画面や保存値にモーターが追従",
                    "Pegel des zugewiesenen Tracks einstellen. Der Motor folgt der Anzeige und gespeicherten Werten."
                ),
                notes: nil, assigned: true
            ),
            .init(
                id: "master", control: "MASTER",
                action: language.text(
                    "Adjust the overall level, including drums, across all banks.",
                    "ドラムを含む全体音量。Bankを移動しても担当は変わらない",
                    "Gesamtpegel einschließlich Drums für alle Banks einstellen."
                ),
                notes: nil, assigned: true
            ),
            .init(
                id: "touch", control: language.text("Fader Touch", "フェーダータッチ", "Fader-Berührung"),
                action: language.text(
                    "While touched, suspend motor updates and defer bank changes.",
                    "触れている間はモーター送信を止め、Bank移動を保留",
                    "Bei Berührung Motorsteuerung aussetzen und Bankwechsel zurückstellen."
                ),
                notes: nil, assigned: true
            ),
            .init(
                id: "rec", control: "REC ×8",
                action: language.text(
                    "Unassigned. These buttons do not arm or start recording.",
                    "役割は検討中。録音待機・録音開始はまだ行わない",
                    "Ohne Zuweisung. Diese Tasten schalten die Aufnahme nicht scharf und starten sie nicht."
                ),
                notes: 0x00...0x07, assigned: false
            ),
            .init(
                id: "transport", control: "Transport",
                action: language.text(
                    "Story & Produce Stems: Rewind, Fast-Forward, Stop, Play and Story Record.",
                    "Story の小節移動・停止・再生・録音、および Produce ステムの同時再生・停止・シーク",
                    "Story & Produce-Stems: Navigation, Stop, Play und Story-Aufnahme."
                ),
                notes: Transport.mackieNotes, assigned: true
            ),
            .init(
                id: "cycle", control: "CYCLE",
                action: language.text(
                    "Toggle Loop playback for Produce Stems (creates a loop range if unset).",
                    "Produce ステム再生の Loop ON/OFF を切替（未設定時は全体ループを作成）",
                    "Loop-Wiedergabe für Produce-Stems umschalten."
                ),
                notes: 0x56...0x56, assigned: true
            ),
            .init(
                id: "jog", control: language.text("Jog Wheel", "ジョグダイヤル", "Jog-Rad"),
                action: language.text(
                    "Scrub the Produce Stems playhead forward or backward.",
                    "Produce ステムの再生カーソルを前後へスクラブ移動",
                    "Playhead der Produce-Stems vor- oder zurückbewegen."
                ),
                notes: nil, assigned: true
            ),
            .init(
                id: "assign", control: "ASSIGN / F1–F8",
                action: language.text(
                    "Knob modes and function keys.",
                    "ノブの役割切替・機能キー",
                    "Reglermodi und Funktionstasten."
                ),
                notes: nil, assigned: false
            ),
            .init(
                id: "automation", control: language.text("Automation / Modifiers", "Automation / 修飾キー", "Automation / Modifikatortasten"),
                action: language.text(
                    "READ / WRITE, SHIFT / OPTION and related keys.",
                    "READ / WRITEなど・SHIFT / OPTIONなど",
                    "READ / WRITE, SHIFT / OPTION und weitere Tasten."
                ),
                notes: nil, assigned: false
            ),
            .init(
                id: "navigation", control: language.text("Cursor / Jog", "カーソル / ジョグ", "Cursor / Jog"),
                action: language.text(
                    "Navigation, including ZOOM / SCRUB.",
                    "ZOOM / SCRUBを含む移動操作",
                    "Navigation einschließlich ZOOM / SCRUB."
                ),
                notes: nil, assigned: false
            ),
        ]
    }
}
