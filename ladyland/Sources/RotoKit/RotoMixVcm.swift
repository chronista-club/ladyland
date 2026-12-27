//! ROTO-CONTROL DAW/MIX（`02 0A 07`）の純粋プロトコル層。
//!
//! 正本は creo-ui `packages/inspector/src/vcm.rs`（FW 3.3.0 の実機で確認済み）。
//! バイト列・CC 番号・握手はあちらと一致させる。画面を送っても Serial Flash には
//! 書かないので、演奏中に何度塗り替えても実機は止まらない。
//!
//! I/O も時計も持たない — 時刻は単調増加の秒を呼ぶ側が渡す。

import Foundation

/// 黒 / 消灯（`Roto.Color.palette[70] == 0x000000`）
public let rotoColorOffIndex: UInt8 = 70

/// DAW/MIX モードの CC 配置（すべて ch16）
public enum RotoMixCC {
    public static let dawMidiChannelStatus: UInt8 = 0xBF
    public static let knobMsbBase: UInt8 = 12
    public static let knobLsbBase: UInt8 = 44
    public static let touchBase: UInt8 = 52
    public static let trackButtonBase: UInt8 = 20
    public static let transportButtonBase: UInt8 = 28
    public static let leftArrowCC: UInt8 = 36
    public static let rightArrowCC: UInt8 = 37
    /// 物理の列数
    public static let columnCount = 8
}

/// MIX 面の 1 列（LCD + モーター + ボタン LED）
public struct RotoMixColumnSpec: Equatable, Sendable {
    public var occupied: Bool
    public var lcdAscii12: String
    public var colorIndex: UInt8
    public var motorNorm: Double?
    public var buttonLit: Bool

    public init(
        occupied: Bool, lcdAscii12: String, colorIndex: UInt8, motorNorm: Double?, buttonLit: Bool
    ) {
        self.occupied = occupied
        self.lcdAscii12 = lcdAscii12
        self.colorIndex = colorIndex
        self.motorNorm = motorNorm
        self.buttonLit = buttonLit
    }

    public static let empty = Self(
        occupied: false, lcdAscii12: "", colorIndex: rotoColorOffIndex, motorNorm: nil, buttonLit: false)

    fileprivate var header: RotoMixHeader {
        occupied
            ? RotoMixHeader(occupied: true, name13: rotoMixName13(lcdAscii12), colorIndex: min(colorIndex, 82))
            : RotoMixHeader(occupied: false, name13: [UInt8](repeating: 0, count: 13), colorIndex: rotoColorOffIndex)
    }
}

/// LCD に出る部分（= 差分判定の単位）。無名で黒い席と空席は見た目が同じなので `occupied` も比べる
private struct RotoMixHeader: Equatable {
    let occupied: Bool
    let name13: [UInt8]
    let colorIndex: UInt8
}

/// 印字 ASCII 12 字 + 0 終端
private func rotoMixName13(_ label: String) -> [UInt8] {
    let bytes = label.utf8.filter { (0x20...0x7E).contains($0) }.prefix(12)
    return Array(bytes) + [UInt8](repeating: 0, count: 13 - bytes.count)
}

private func cc(_ number: UInt8, _ value: UInt8) -> [UInt8] {
    [RotoMixCC.dawMidiChannelStatus, number, value]
}

/// 항상 8 列へ揃える（余りは捨て、不足は空席）
private func eightColumns(_ columns: [RotoMixColumnSpec]) -> [RotoMixColumnSpec] {
    (0..<RotoMixCC.columnCount).map { columns.indices.contains($0) ? columns[$0] : .empty }
}

/// 8 列ぶんの表示バッチ。`04`（仮想列数）→ `05`（仮想先頭）→ `07`×8 → `08`（確定）で 1 組。
///
/// 実機の MIX 面（`0C 01`）は `NUM_TRACKS == 8` だと「前後の窓が無い」とみなして物理 `◀ / ▶` を
/// 沈黙させる。`canPrev / canNext` に応じて前後に 8 枠の仮想余白を宣言することで、MIX 面のまま
/// `◀ / ▶` の押下（`02 0A 06 SET_FIRST_TRACK`）を受け取れる（ノブとボタンの CC 番号は常に物理 8 本固定）。
public func encodeMixTrackBatch(
    _ columns: [RotoMixColumnSpec], canPrev: Bool = false, canNext: Bool = false
) -> [[UInt8]] {
    let firstTrack = canPrev ? RotoMixCC.columnCount : 0
    let numTracks = firstTrack + RotoMixCC.columnCount + (canNext ? RotoMixCC.columnCount : 0)
    var batch = [
        Roto.frame(0x0A, 0x04, [0x00, UInt8(numTracks)]),
        Roto.frame(0x0A, 0x05, [0x00, UInt8(firstTrack)]),
    ]
    for (index, column) in eightColumns(columns).enumerated() {
        let header = column.header
        batch.append(Roto.frame(
            0x0A, 0x07, [0x00, UInt8(firstTrack + index)] + header.name13 + [header.colorIndex & 0x7F, 0x00]))
    }
    batch.append(Roto.frame(0x0A, 0x08))
    return batch
}

/// 実機本体がいま表示している面（`0A 07` の投影が見えているかどうかの診断用）
public enum RotoHardwareFace: String, Equatable, Sendable {
    case waiting = "Handshake…"
    /// `0C 01`: 通常の MIX 面（VCM の 8 枚 LCD 投影が表示される）
    case mixAll = "MIX (0C 01)"
    /// `0C 02`: `FUNC` 押下による単一トラック Focus 面（本体が `VOLUME / PAN` を固定表示する）
    case mixTrackFocus = "FUNC Focus (0C 02)"
    /// `0A 0A`: `TRANSPORT` サブモード（本体が `PLAY / STOP` 等を表示する）
    case transport = "TRANSPORT (0A 0A)"
    /// `0B 01`: `PLUGIN` 面
    case plugin = "PLUGIN (0B 01)"

    /// ROTO 本体側の固定画面が `02 0A 07` の LCD 投影を覆い隠しているか
    public var hidesVcmProjection: Bool {
        switch self {
        case .mixTrackFocus, .transport, .plugin: true
        case .waiting, .mixAll: false
        }
    }
}

/// DAW/MIX モードの実機から届く操作
public enum RotoMixInputEvent: Equatable, Sendable {
    /// hello / query に答えた
    case protocolHandshake
    /// MIX 面に入った・入り直した（次の投影で全部塗り直す）
    case modeReady
    /// `◀ + ▶` 同時押し（`02 0C 05`）— MIX 面のまま VCM 階層を巡回する
    case cycleLevel
    case knobTurn(slot: Int, norm: Double)
    case knobTouch(slot: Int, pressed: Bool)
    case trackButton(slot: Int, pressed: Bool)
    case transportPress(index: Int)
    /// `◀` = -1 / `▶` = +1
    case stepArrow(delta: Int)
}

/// 握手と差分投影の状態機械。
public struct RotoMixProjector: Sendable {
    /// 手が離れてからモーターを動かし始めるまでの間
    public static let motorHoldSeconds: TimeInterval = 0.3
    /// hello への名乗り（DAW Type = 0x02）
    private static let ping = Roto.frame(0x0A, 0x03, [0x02])
    /// hello に添える VU しきい値。⚠️ `Roto.meterThreshold`（Logic 経路）とは値が違う
    private static let meterThreshold = Roto.frame(0x0C, 0x0B, [0x2F, 0x73])
    /// `0A 0A`（TRANSPORT 状態要求）への定型 8 byte 応答（未応答だと実機が応答待ちで詰まる）
    private static let transportStatusIdle = Roto.frame(0x0A, 0x0B, [UInt8](repeating: 0, count: 8))

    private struct BatchKey: Equatable {
        let headers: [RotoMixHeader]
        let canPrev: Bool
        let canNext: Bool
    }

    private static func perColumn<T>(_ value: T) -> [T] {
        Array(repeating: value, count: RotoMixCC.columnCount)
    }

    private var handshakeSent = false
    public private(set) var isInitialized = false
    public private(set) var hardwareFace: RotoHardwareFace = .waiting
    private var lastBatch: BatchKey?
    private var lastFirstTrack = 0
    private var lastMotor14: [UInt16?] = perColumn(nil)
    private var lastTrackLEDs: [Bool?] = perColumn(nil)
    private var lastTransportLEDs: [Bool?] = perColumn(nil)
    private var lastArrowLEDs: [Bool?] = [nil, nil]
    private var rxMSB: [UInt8?] = perColumn(nil)
    private var touchDown: [Bool] = perColumn(false)
    private var holdUntil: [TimeInterval?] = perColumn(nil)

    public init() {}

    /// 実機が表示を捨てたので、次は全部送り直す
    public mutating func invalidateProjectionCache() {
        lastBatch = nil
        lastMotor14 = Self.perColumn(nil)
        lastTrackLEDs = Self.perColumn(nil)
        lastTransportLEDs = Self.perColumn(nil)
        lastArrowLEDs = [nil, nil]
    }

    /// 切断・解放。次の接続は握手からやり直す
    public mutating func resetConnection() { self = Self() }

    /// 握手の返らない個体のための安全弁
    public mutating func assumeReady() {
        isInitialized = true
        invalidateProjectionCache()
    }

    public mutating func pendingHandshakeStart() -> [UInt8]? {
        guard !handshakeSent else { return nil }
        handshakeSent = true
        return Roto.dawStart
    }

    public mutating func handleInboundSysEx(
        _ bytes: [UInt8]
    ) -> (replies: [[UInt8]], event: RotoMixInputEvent?) {
        guard bytes.count >= 8, bytes.starts(with: Roto.header), bytes.last == 0xF7 else { return ([], nil) }
        switch (bytes[5], bytes[6]) {
        case (0x0A, 0x02):
            return ([Self.ping, Self.meterThreshold], .protocolHandshake)
        case (0x0A, 0x0C):
            return ([Roto.inquiryReply], .protocolHandshake)
        case (0x0A, 0x0A):
            hardwareFace = .transport
            return ([Self.transportStatusIdle], nil)
        case (0x0A, 0x0E):
            assumeReady()
            return ([], .modeReady)
        case (0x0C, 0x01):
            hardwareFace = .mixAll
            assumeReady()
            return ([], .modeReady)
        case (0x0C, 0x02):
            hardwareFace = .mixTrackFocus
            assumeReady()
            return ([], .modeReady)
        case (0x0B, 0x01):
            hardwareFace = .plugin
            return ([], nil)
        case (0x0A, 0x06) where bytes.count >= 10:
            let requested = Int(bytes[7] & 0x7F) << 7 | Int(bytes[8] & 0x7F)
            let previous = lastFirstTrack
            assumeReady()
            guard requested != previous else { return ([], .modeReady) }
            return ([], .stepArrow(delta: requested > previous ? 1 : -1))
        case (0x0A, 0x14):
            return ([], .stepArrow(delta: -1))
        case (0x0A, 0x15):
            return ([], .stepArrow(delta: 1))
        case (0x0C, 0x05):
            hardwareFace = .mixAll
            assumeReady()
            return ([], .cycleLevel)
        default:
            return ([], nil)
        }
    }

    public mutating func handleInboundShort(
        status: UInt8, data1: UInt8, data2: UInt8, now: TimeInterval
    ) -> RotoMixInputEvent? {
        guard status == RotoMixCC.dawMidiChannelStatus else { return nil }
        let value = data2 & 0x7F
        let pressed = value >= 64
        func slot(from base: UInt8) -> Int? {
            (base..<base + UInt8(RotoMixCC.columnCount)).contains(data1) ? Int(data1 - base) : nil
        }

        if let slot = slot(from: RotoMixCC.touchBase) {
            touchDown[slot] = pressed
            if !pressed { holdUntil[slot] = now + Self.motorHoldSeconds }
            return .knobTouch(slot: slot, pressed: pressed)
        }
        if let slot = slot(from: RotoMixCC.knobMsbBase) {
            isInitialized = true
            rxMSB[slot] = value
            holdUntil[slot] = now + Self.motorHoldSeconds
            return nil
        }
        if let slot = slot(from: RotoMixCC.knobLsbBase) {
            isInitialized = true
            holdUntil[slot] = now + Self.motorHoldSeconds
            guard let msb = rxMSB[slot] else { return nil }
            let value14 = UInt16(msb) << 7 | UInt16(value)
            lastMotor14[slot] = value14
            return .knobTurn(slot: slot, norm: Double(value14) / 16383)
        }
        if let slot = slot(from: RotoMixCC.trackButtonBase) {
            isInitialized = true
            return .trackButton(slot: slot, pressed: pressed)
        }
        guard pressed else { return nil }
        if let index = slot(from: RotoMixCC.transportButtonBase) {
            isInitialized = true
            return .transportPress(index: index)
        }
        if data1 == RotoMixCC.leftArrowCC || data1 == RotoMixCC.rightArrowCC {
            isInitialized = true
            return .stepArrow(delta: data1 == RotoMixCC.leftArrowCC ? -1 : 1)
        }
        return nil
    }

    /// 実機を希望の姿へ寄せる差分。変化が無ければ空
    public mutating func pendingProjection(
        columns: [RotoMixColumnSpec], transportLEDs: [Bool], canPrev: Bool, canNext: Bool,
        now: TimeInterval
    ) -> (sysEx: [[UInt8]], rawMIDI: [[UInt8]]) {
        guard isInitialized else { return ([], []) }
        let columns = eightColumns(columns)
        var sysEx: [[UInt8]] = []
        var raw: [[UInt8]] = []

        let batchKey = BatchKey(headers: columns.map(\.header), canPrev: canPrev, canNext: canNext)
        if lastBatch != batchKey {
            sysEx = encodeMixTrackBatch(columns, canPrev: canPrev, canNext: canNext)
            lastBatch = batchKey
            lastFirstTrack = canPrev ? RotoMixCC.columnCount : 0
            // 列の意味が変わった = 値が同じでも置き直す
            lastMotor14 = Self.perColumn(nil)
            lastTrackLEDs = Self.perColumn(nil)
        }

        for (index, column) in columns.enumerated() {
            if touchDown[index] || (holdUntil[index] ?? -.infinity) > now { continue }
            let value14 = UInt16((min(max(column.motorNorm ?? 0, 0), 1) * 16383).rounded())
            guard lastMotor14[index] != value14 else { continue }
            lastMotor14[index] = value14
            raw.append(cc(RotoMixCC.knobMsbBase + UInt8(index), UInt8(value14 >> 7)))
            raw.append(cc(RotoMixCC.knobLsbBase + UInt8(index), UInt8(value14 & 0x7F)))
        }

        func light(_ lit: Bool, _ last: inout Bool?, _ number: UInt8) {
            guard last != lit else { return }
            last = lit
            raw.append(cc(number, lit ? 0x7F : 0x00))
        }
        for (index, column) in columns.enumerated() {
            light(column.occupied && column.buttonLit, &lastTrackLEDs[index],
                  RotoMixCC.trackButtonBase + UInt8(index))
        }
        for index in 0..<RotoMixCC.columnCount {
            light(transportLEDs.indices.contains(index) && transportLEDs[index],
                  &lastTransportLEDs[index], RotoMixCC.transportButtonBase + UInt8(index))
        }
        light(canPrev, &lastArrowLEDs[0], RotoMixCC.leftArrowCC)
        light(canNext, &lastArrowLEDs[1], RotoMixCC.rightArrowCC)
        return (sysEx, raw)
    }

    /// 手を離した列のモーターを次に動かせる時刻。無ければ起きる必要はない
    public func nextMotorRelease(after now: TimeInterval) -> TimeInterval? {
        zip(touchDown, holdUntil)
            .compactMap { touched, until in touched ? nil : until }
            .filter { $0 > now }
            .min()
    }
}

public enum PadGesture: Equatable, Sendable {
    case tap, doubleTap
}

/// 8 ボタンの Tap / DoubleTap。
///
/// ⚠️ 実機 FW 3.3.0（DAW Type 2）の MIX 8 ボタン（`BF 14..1B`）は**押下時に `7F` を 1 通送るだけで、
/// 離したときの `00` を一切送らない**（実測 2026-12-27、`roto-io.1.jsonl` 全 29 打鍵で確認）。
/// `00` 待ちや長押しタイマーを置くと 1 打目で永久に詰まるため、押下エッジ（`pressed == true`）で即発火し、
/// 260ms 以内の 2 打目を `DoubleTap` とする（`00` が届くテスト環境でも無視して同じ挙動になる）。
public struct PadGestureTracker: Sendable {
    public static let doubleTapSeconds: TimeInterval = 0.26

    private var lastTapAt: [TimeInterval?] = Array(repeating: nil, count: RotoMixCC.columnCount)

    public init() {}

    public mutating func reset() { self = Self() }

    public mutating func onButton(slot: Int, pressed: Bool, now: TimeInterval) -> PadGesture? {
        guard lastTapAt.indices.contains(slot), pressed else { return nil }
        if let previous = lastTapAt[slot], now <= previous + Self.doubleTapSeconds {
            lastTapAt[slot] = nil
            return .doubleTap
        }
        lastTapAt[slot] = now
        return .tap
    }
}
