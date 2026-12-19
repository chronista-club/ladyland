//! **3 モード独立 Cue 出力**（`mem_1CiBaMB5TUERsNyDXACFBM` Step 1、design/19）。
//!
//! Roving Signal Probe（`SignalProbe.swift`）が拾った途中信号を、Main を汚さずに耳元へ届ける。
//!
//! | モード | 耳元 | Main への影響 |
//! |---|---|---|
//! | `.inPlaceMain`（既定） | いまのモニター 1 系統 | 出力境界で Main ⇄ Cue を拍クロスフェード（Play / 録音中は禁止） |
//! | `.sameDevicePair(startChannel:)` | 同じ IF の Out 3–4 など | なし（2 本目の HAL 出力をチャンネルマップで 3–4 へ） |
//! | `.separateDevice(uid:)` | 別の IF / ヘッドフォン | なし（別デバイスに独立した HAL 出力） |
//!
//! ⚠️ 内部の Track / Bus / Master の AU チェーンは **2ch ステレオのまま**。マルチ ch を
//! 扱うのは最終ハードウェア境界（CoreAudio の HAL 出力ユニット）だけ — サードパーティ AU の
//! マルチ ch 非対応地雷を踏まない。`AVAudioEngine` のグラフも一切いじらないので、
//! 192kHz `BusFollowing` と `renderOffline` の 2ch 経路はそのまま通る。
//!
//! RT 境界: Producer（Probe の render notify / メーター Tap 分岐）→ `CueStereoRing`
//! （`Synchronization.Atomic` の SPSC）→ Consumer（Main 出力の render notify か Cue 用 HAL の
//! render callback）。Consumer 側の `AdaptiveResampler` が異レートと水晶の微差を吸収する。
//! render 内ではヒープ確保・ロックを一切しない。

import AudioToolbox
import AVFoundation
import CoreAudio
import Synchronization

// MARK: - 出力先

enum CueOutputDestination: Codable, Equatable, Hashable, Sendable {
    /// 現在のモニターで検聴（既定）
    case inPlaceMain
    /// 同一デバイスの別ステレオペア（1-origin。3 → Out 3–4）
    case sameDevicePair(startChannel: Int)
    /// 別デバイス（UID）の Out 1–2
    case separateDevice(uid: String)

    static let `default` = CueOutputDestination.inPlaceMain

    /// `window.kdl` の `cue-output` に入る文字列。⚠️ 改名は危険・追加は安全
    var persistedString: String {
        switch self {
        case .inPlaceMain: return "in-place"
        case .sameDevicePair(let start): return "same-device:\(start)"
        case .separateDevice(let uid): return "device:\(uid)"
        }
    }

    init?(persistedString raw: String?) {
        guard let raw else { return nil }
        if raw == "in-place" {
            self = .inPlaceMain
        } else if raw.hasPrefix("same-device:"), let start = Int(raw.dropFirst("same-device:".count)),
                  start >= 3 {
            self = .sameDevicePair(startChannel: start)
        } else if raw.hasPrefix("device:"), raw.count > "device:".count {
            self = .separateDevice(uid: String(raw.dropFirst("device:".count)))
        } else {
            return nil
        }
    }

    /// Main 出力を差し替えるモードか（= Play / 録音ガードの対象）
    var replacesMain: Bool { self == .inPlaceMain }

    func localizedTitle(in language: AppLanguage, deviceName: String? = nil) -> String {
        switch self {
        case .inPlaceMain:
            return language.text(
                "Current monitors (In-Place)", "現在のモニターで検聴（In-Place）",
                "Aktuelle Monitore (In-Place)")
        case .sameDevicePair(let start):
            let pair = "Out \(start)–\(start + 1)"
            return language.text("Same device: \(pair)", "同一デバイス: \(pair)", "Gleiches Gerät: \(pair)")
        case .separateDevice(let uid):
            let name = deviceName ?? uid
            return language.text("Separate device: \(name)", "別デバイス: \(name)", "Separates Gerät: \(name)")
        }
    }
}

/// Cue を鳴らしてよいか（純関数）。In-Place は Main を差し替えるので、Play ステージと
/// WAV 録音中は禁止（本番事故・バウンス汚染を防ぐ）。独立出力は Main に触らないので常に可
enum CueMonitorGate {
    static func allowsCue(
        destination: CueOutputDestination, performanceLocked: Bool, recording: Bool
    ) -> Bool {
        guard destination.replacesMain else { return true }
        return !performanceLocked && !recording
    }
}

// MARK: - SPSC ステレオリング

/// ロックフリー SPSC ステレオリング（`MasterAudioRecorder` の SPSC パターンと同形）。
/// 書き手 1・読み手 1。容量は 2 の冪に切り上げる。満杯時は書かずに数える（待たない）
final class CueStereoRing: @unchecked Sendable {
    let capacityFrames: Int
    private let mask: Int
    private let left: UnsafeMutablePointer<Float>
    private let right: UnsafeMutablePointer<Float>
    private let writeCount = Atomic<Int>(0)
    private let readCount = Atomic<Int>(0)
    private let dropped = Atomic<Int>(0)
    private let rateBits = Atomic<UInt64>(0)
    private let chunkFrames = Atomic<Int>(0)

    init(capacityFrames requested: Int) {
        var capacity = 1
        while capacity < max(2, requested) { capacity <<= 1 }
        capacityFrames = capacity
        mask = capacity - 1
        left = .allocate(capacity: capacity)
        right = .allocate(capacity: capacity)
        left.initialize(repeating: 0, count: capacity)
        right.initialize(repeating: 0, count: capacity)
    }

    deinit {
        left.deallocate()
        right.deallocate()
    }

    /// 書き手のサンプルレート（0 = 不明）
    var sourceSampleRate: Double {
        get { Double(bitPattern: rateBits.load(ordering: .acquiring)) }
        set { rateBits.store(newValue.bitPattern, ordering: .releasing) }
    }

    /// 直近の書き込みブロック長（Consumer の目標残量の下限に使う）
    var lastChunkFrames: Int { chunkFrames.load(ordering: .relaxed) }

    var availableFrames: Int {
        writeCount.load(ordering: .acquiring) - readCount.load(ordering: .acquiring)
    }

    var droppedFrames: Int { dropped.load(ordering: .relaxed) }

    /// Producer: 非インターリーブ L/R を書く（stride で interleaved も読める）。NaN / ∞ は 0 に潰す
    @discardableResult
    func write(
        left srcL: UnsafePointer<Float>, right srcR: UnsafePointer<Float>, frames: Int,
        stride: Int = 1, gain: Float = 1
    ) -> Int {
        guard frames > 0 else { return 0 }
        chunkFrames.store(frames, ordering: .relaxed)
        let written = writeCount.load(ordering: .relaxed)
        let consumed = readCount.load(ordering: .acquiring)
        let free = capacityFrames - (written - consumed)
        let count = min(frames, max(0, free))
        if count < frames { _ = dropped.wrappingAdd(frames - count, ordering: .relaxed) }
        guard count > 0 else { return 0 }
        for i in 0..<count {
            let index = (written + i) & mask
            let l = srcL[i * stride] * gain
            let r = srcR[i * stride] * gain
            left[index] = l.isFinite ? l : 0
            right[index] = r.isFinite ? r : 0
        }
        writeCount.store(written + count, ordering: .releasing)
        return count
    }

    /// Consumer: 読めた分だけ書き出す（足りない分は触らない）
    @discardableResult
    func read(left dstL: UnsafeMutablePointer<Float>, right dstR: UnsafeMutablePointer<Float>, frames: Int) -> Int {
        let consumed = readCount.load(ordering: .relaxed)
        let count = min(frames, writeCount.load(ordering: .acquiring) - consumed)
        guard count > 0 else { return 0 }
        for i in 0..<count {
            let index = (consumed + i) & mask
            dstL[i] = left[index]
            dstR[i] = right[index]
        }
        readCount.store(consumed + count, ordering: .releasing)
        return count
    }

    /// Consumer: 1 フレーム読む（リサンプラ用）
    @inline(__always)
    fileprivate func popFrame(_ l: inout Float, _ r: inout Float) -> Bool {
        let consumed = readCount.load(ordering: .relaxed)
        guard writeCount.load(ordering: .acquiring) > consumed else { return false }
        let index = consumed & mask
        l = left[index]
        r = right[index]
        readCount.store(consumed + 1, ordering: .releasing)
        return true
    }

    /// Consumer: 溜まっている分を捨てる（Probe 先の切替時）
    func discardAll() {
        readCount.store(writeCount.load(ordering: .acquiring), ordering: .releasing)
    }
}

// MARK: - 適応フラクショナル・リサンプラ

/// 4 点 Hermite（Catmull-Rom）補間 + リング残量に応じた微小ピッチ比補正。
/// Consumer スレッド専有の値型（ロックなし）。
///
/// - 比 = 書き手レート / 出力レート ×（1 + 補正）。補正は残量の目標からのずれに比例し、
///   ±0.5% にクランプ（耳に分からない範囲で水晶クロックの微差を吸収する）
/// - 目標残量に達するまでは無音でプライミング。途中で枯れたらゼロ埋めしてプライミングに戻る
struct AdaptiveResampler {
    /// 目標残量（秒）。Probe の書き込みブロックが大きいときはその 2 倍まで伸ばす
    static let targetLatencySeconds = 0.02
    static let maxCorrection = 0.005
    static let correctionGain = 0.002

    private(set) var isPrimed = false
    private(set) var currentRatio = 1.0
    private var position = 0.0
    private var historyL: (Float, Float, Float, Float) = (0, 0, 0, 0)
    private var historyR: (Float, Float, Float, Float) = (0, 0, 0, 0)

    mutating func reset() {
        isPrimed = false
        position = 0
        historyL = (0, 0, 0, 0)
        historyR = (0, 0, 0, 0)
    }

    /// 出力 `frames` を書く。戻り値 = 実信号を書いたフレーム数（残りはゼロ埋め）
    @discardableResult
    mutating func render(
        from ring: CueStereoRing,
        left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>,
        frames: Int, outputRate: Double
    ) -> Int {
        let sourceRate = ring.sourceSampleRate
        guard frames > 0, sourceRate > 0, outputRate > 0 else {
            zero(left, right, from: 0, to: frames)
            return 0
        }
        let target = max(sourceRate * Self.targetLatencySeconds, Double(ring.lastChunkFrames * 2))
        let fill = Double(ring.availableFrames)
        if !isPrimed {
            guard fill >= target else {
                zero(left, right, from: 0, to: frames)
                return 0
            }
            isPrimed = true
            position = 0
        }
        let error = (fill - target) / target
        let correction = min(Self.maxCorrection, max(-Self.maxCorrection, error * Self.correctionGain))
        let ratio = sourceRate / outputRate * (1 + correction)
        currentRatio = ratio

        for i in 0..<frames {
            while position >= 1 {
                var l: Float = 0
                var r: Float = 0
                guard ring.popFrame(&l, &r) else {
                    // アンダーラン: 残りは無音、次回はプライミングからやり直す
                    zero(left, right, from: i, to: frames)
                    reset()
                    return i
                }
                historyL = (historyL.1, historyL.2, historyL.3, l)
                historyR = (historyR.1, historyR.2, historyR.3, r)
                position -= 1
            }
            let t = Float(position)
            left[i] = Self.hermite(historyL, t)
            right[i] = Self.hermite(historyR, t)
            position += ratio
        }
        return frames
    }

    /// x0 = history.1 と x1 = history.2 の間を t ∈ [0,1) で補間
    @inline(__always)
    private static func hermite(_ h: (Float, Float, Float, Float), _ t: Float) -> Float {
        let (xm1, x0, x1, x2) = h
        let c1 = 0.5 * (x1 - xm1)
        let c2 = xm1 - 2.5 * x0 + 2 * x1 - 0.5 * x2
        let c3 = 0.5 * (x2 - xm1) + 1.5 * (x0 - x1)
        return ((c3 * t + c2) * t + c1) * t + x0
    }

    private func zero(_ l: UnsafeMutablePointer<Float>, _ r: UnsafeMutablePointer<Float>, from: Int, to: Int) {
        guard to > from else { return }
        for i in from..<to {
            l[i] = 0
            r[i] = 0
        }
    }
}

// MARK: - 拍クロスフェード

/// Main ⇄ Cue（独立出力では 無音 ⇄ Cue）の拍クロスフェード。曲線は `CreoRhythm.smoothPresence`。
/// Consumer スレッド専有の値型
struct CueCrossfade {
    /// 0 = Main、1 = Cue（線形の進行度。曲線は適用時に掛ける）
    private(set) var progress = 0.0

    var isIdle: Bool { progress <= 0 }
    var isFullyCue: Bool { progress >= 1 }

    /// `main*` を in-place で書き換える
    mutating func process(
        mainLeft: UnsafeMutablePointer<Float>, mainRight: UnsafeMutablePointer<Float>,
        cueLeft: UnsafePointer<Float>, cueRight: UnsafePointer<Float>,
        frames: Int, towardCue: Bool, fadeFrames: Double
    ) {
        let step = 1 / max(1, fadeFrames)
        for i in 0..<frames {
            if towardCue {
                progress = min(1, progress + step)
            } else {
                progress = max(0, progress - step)
            }
            let cueGain = Float(LadylandRhythm.crossfadeCurve(progress))
            let mainGain = 1 - cueGain
            mainLeft[i] = mainLeft[i] * mainGain + cueLeft[i] * cueGain
            mainRight[i] = mainRight[i] * mainGain + cueRight[i] * cueGain
        }
    }
}

// MARK: - Consumer（Main 出力 in-place / 独立デバイス）

/// Cue の消費者に共通の作業領域。render 中に確保しないよう事前に取る
private let cueScratchFrames = 8192

/// `.inPlaceMain`: Main 出力（`outputNode` の render notify、または `renderOffline` の戻り）を
/// in-place で Probe 信号へクロスフェードする。⚠️ Master の Tap（WAV / メーター / FloorBurst）より
/// **後ろ**で差し替えるので、それらに Cue は混ざらない
final class CueInPlaceMonitor: @unchecked Sendable {
    let sink: SignalProbeSink
    private var resampler = AdaptiveResampler()
    private var fade = CueCrossfade()
    private let scratchL = UnsafeMutablePointer<Float>.allocate(capacity: cueScratchFrames)
    private let scratchR = UnsafeMutablePointer<Float>.allocate(capacity: cueScratchFrames)

    init(sink: SignalProbeSink) {
        self.sink = sink
    }

    deinit {
        scratchL.deallocate()
        scratchR.deallocate()
    }

    /// RT: ioData（Float32、非インターリーブ 1〜N バッファ or インターリーブ 1 バッファ）を加工
    func process(_ ioData: UnsafeMutablePointer<AudioBufferList>, frames: Int, sampleRate: Double) {
        let wantCue = sink.inPlaceGateOpen
        if sink.consumeFlushRequest(.inPlace) {
            resampler.reset()
        }
        guard wantCue || !fade.isIdle else {
            if !wantCue { resampler.reset() }
            return
        }
        let buffers = UnsafeMutableAudioBufferListPointer(ioData)
        guard let first = buffers.first, let p0 = first.mData?.assumingMemoryBound(to: Float.self) else {
            return
        }
        let fadeFrames = LadylandRhythm.audioCrossfadeSeconds(bpm: sink.tempoBPM) * sampleRate
        var offset = 0
        while offset < frames {
            let n = min(cueScratchFrames, frames - offset)
            resampler.render(from: sink.cueRing, left: scratchL, right: scratchR, frames: n, outputRate: sampleRate)
            if buffers.count >= 2, let p1 = buffers[1].mData?.assumingMemoryBound(to: Float.self) {
                fade.process(
                    mainLeft: p0 + offset, mainRight: p1 + offset, cueLeft: scratchL, cueRight: scratchR,
                    frames: n, towardCue: wantCue, fadeFrames: fadeFrames)
            } else if first.mNumberChannels >= 2 {
                // インターリーブ: 一旦スクラッチへ畳まず、その場で混ぜる
                let channels = Int(first.mNumberChannels)
                for i in 0..<n {
                    var l = p0[(offset + i) * channels]
                    var r = p0[(offset + i) * channels + 1]
                    var cl = scratchL[i]
                    var cr = scratchR[i]
                    fade.process(
                        mainLeft: &l, mainRight: &r, cueLeft: &cl, cueRight: &cr,
                        frames: 1, towardCue: wantCue, fadeFrames: fadeFrames)
                    p0[(offset + i) * channels] = l
                    p0[(offset + i) * channels + 1] = r
                }
            } else {
                // モノラル出力: L だけ
                fade.process(
                    mainLeft: p0 + offset, mainRight: scratchR, cueLeft: scratchL, cueRight: scratchR,
                    frames: n, towardCue: wantCue, fadeFrames: fadeFrames)
            }
            offset += n
        }
    }
}

/// `.sameDevicePair` / `.separateDevice` の消費者: 無音 ⇄ Cue の拍フェード付きで L/R を出す
final class CueDeviceConsumer: @unchecked Sendable {
    let sink: SignalProbeSink
    private var resampler = AdaptiveResampler()
    private var fade = CueCrossfade()
    private let silence = UnsafeMutablePointer<Float>.allocate(capacity: cueScratchFrames)
    private let scratchL = UnsafeMutablePointer<Float>.allocate(capacity: cueScratchFrames)
    private let scratchR = UnsafeMutablePointer<Float>.allocate(capacity: cueScratchFrames)

    init(sink: SignalProbeSink) {
        self.sink = sink
        silence.initialize(repeating: 0, count: cueScratchFrames)
    }

    deinit {
        silence.deallocate()
        scratchL.deallocate()
        scratchR.deallocate()
    }

    /// RT: Cue デバイスの render から呼ぶ
    func render(left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>, frames: Int, outputRate: Double) {
        if sink.consumeFlushRequest(.device) {
            resampler.reset()
        }
        let wantCue = sink.deviceGateOpen
        let fadeFrames = LadylandRhythm.audioCrossfadeSeconds(bpm: sink.tempoBPM) * outputRate
        var offset = 0
        while offset < frames {
            let n = min(cueScratchFrames, frames - offset)
            resampler.render(from: sink.cueRing, left: scratchL, right: scratchR, frames: n, outputRate: outputRate)
            // 無音を下地に、Cue へフェード
            (left + offset).update(from: silence, count: n)
            (right + offset).update(from: silence, count: n)
            fade.process(
                mainLeft: left + offset, mainRight: right + offset, cueLeft: scratchL, cueRight: scratchR,
                frames: n, towardCue: wantCue, fadeFrames: fadeFrames)
            offset += n
        }
    }
}

// MARK: - 独立 HAL 出力

/// Cue デバイス出力の行き先
struct CueDeviceRoute: Equatable, Sendable {
    /// 出力デバイスの UID
    let deviceUID: String
    /// 1-origin の先頭チャンネル（1 = Out 1–2）
    let startChannel: Int
}

/// Cue デバイス出力（実体は `CueHALOutput`、テストは偽物を注入する）
@MainActor
protocol CueDeviceOutput: AnyObject {
    func stop()
}

/// OS の機器セット不要で、指定デバイスに **2 本目の HAL 出力ユニット**を立てる。
/// Main の `AVAudioEngine` とは独立 — 開けなくても・抜かれても Main は止めない（fail-open）
@MainActor
final class CueHALOutput: CueDeviceOutput {
    private var unit: AudioUnit?
    private let consumer: CueDeviceConsumer
    private let renderContext: CueHALRenderContext

    /// デバイスの出力 ch 数とペア先頭（1-origin）からチャンネルマップを作る。
    /// マップは「デバイスの ch → こちらの入力 ch（-1 = 鳴らさない）」。
    /// ペアがデバイスに収まらなければ nil（Cue 無音で fail-open）
    nonisolated static func channelMap(deviceChannels: Int, startChannel: Int, allowMain: Bool = false) -> [Int32]? {
        let minimumStart = allowMain ? 1 : 3
        guard startChannel >= minimumStart, startChannel + 1 <= deviceChannels else { return nil }
        var map = [Int32](repeating: -1, count: deviceChannels)
        map[startChannel - 1] = 0
        map[startChannel] = 1
        return map
    }

    /// 開けなければ nil（ログのみ）
    static func make(route: CueDeviceRoute, consumer: CueDeviceConsumer) -> CueHALOutput? {
        guard let device = OutputDevice.all().first(where: { $0.uid == route.deviceUID }) else {
            NSLog("cue: 出力デバイス %@ が見つからない — Cue は無音（Main はそのまま）", route.deviceUID)
            return nil
        }
        let output = CueHALOutput(consumer: consumer)
        guard output.open(deviceID: device.id, route: route) else {
            output.stop()
            NSLog("cue: %@ に Cue 出力を開けない — Cue は無音（Main はそのまま）", device.name)
            return nil
        }
        NSLog("cue: %@ の Out %d–%d へ Cue を出す", device.name, route.startChannel, route.startChannel + 1)
        return output
    }

    private init(consumer: CueDeviceConsumer) {
        self.consumer = consumer
        renderContext = CueHALRenderContext(consumer: consumer)
    }

    private func open(deviceID: AudioDeviceID, route: CueDeviceRoute) -> Bool {
        var description = AudioComponentDescription(
            componentType: kAudioUnitType_Output,
            componentSubType: kAudioUnitSubType_HALOutput,
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0, componentFlagsMask: 0)
        guard let component = AudioComponentFindNext(nil, &description) else { return false }
        var instance: AudioComponentInstance?
        guard AudioComponentInstanceNew(component, &instance) == noErr, let instance else { return false }
        unit = instance

        var device = deviceID
        guard AudioUnitSetProperty(
            instance, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
            &device, UInt32(MemoryLayout<AudioDeviceID>.size)) == noErr
        else { return false }

        // デバイス側（出力スコープ）の形式からレートと ch 数を読む
        var deviceFormat = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        guard AudioUnitGetProperty(
            instance, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 0,
            &deviceFormat, &size) == noErr, deviceFormat.mSampleRate > 0
        else { return false }
        let deviceChannels = max(Int(deviceFormat.mChannelsPerFrame), OutputDevice.outputChannelCount(of: deviceID))
        guard let map = Self.channelMap(
            deviceChannels: deviceChannels, startChannel: route.startChannel, allowMain: route.startChannel == 1)
        else { return false }

        // こちらが渡す形式: Float32 非インターリーブ 2ch @ デバイスのレート
        var clientFormat = AudioStreamBasicDescription(
            mSampleRate: deviceFormat.mSampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved,
            mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4,
            mChannelsPerFrame: 2, mBitsPerChannel: 32, mReserved: 0)
        guard AudioUnitSetProperty(
            instance, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0,
            &clientFormat, UInt32(MemoryLayout<AudioStreamBasicDescription>.size)) == noErr
        else { return false }

        var channelMap = map
        guard AudioUnitSetProperty(
            instance, kAudioOutputUnitProperty_ChannelMap, kAudioUnitScope_Input, 0,
            &channelMap, UInt32(MemoryLayout<Int32>.size * channelMap.count)) == noErr
        else { return false }

        renderContext.sampleRate = deviceFormat.mSampleRate
        var callback = AURenderCallbackStruct(
            inputProc: cueHALRender,
            inputProcRefCon: Unmanaged.passUnretained(renderContext).toOpaque())
        guard AudioUnitSetProperty(
            instance, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0,
            &callback, UInt32(MemoryLayout<AURenderCallbackStruct>.size)) == noErr
        else { return false }

        guard AudioUnitInitialize(instance) == noErr else { return false }
        guard AudioOutputUnitStart(instance) == noErr else { return false }
        return true
    }

    /// 呼び忘れの保険: HAL を止めてから refCon（`renderContext`）を手放す
    deinit {
        if let unit {
            AudioOutputUnitStop(unit)
            AudioUnitUninitialize(unit)
            AudioComponentInstanceDispose(unit)
        }
    }

    func stop() {
        guard let unit else { return }
        AudioOutputUnitStop(unit)
        AudioUnitUninitialize(unit)
        AudioComponentInstanceDispose(unit)
        self.unit = nil
    }
}

/// HAL render callback の refCon（`CueHALOutput` と同寿命。Dispose 後に解放される）
private final class CueHALRenderContext: @unchecked Sendable {
    let consumer: CueDeviceConsumer
    var sampleRate: Double = 48_000
    init(consumer: CueDeviceConsumer) { self.consumer = consumer }
}

private let cueHALRender: AURenderCallback = { refCon, _, _, _, frames, ioData in
    guard let ioData else { return noErr }
    let context = Unmanaged<CueHALRenderContext>.fromOpaque(refCon).takeUnretainedValue()
    let buffers = UnsafeMutableAudioBufferListPointer(ioData)
    guard buffers.count >= 2,
          let l = buffers[0].mData?.assumingMemoryBound(to: Float.self),
          let r = buffers[1].mData?.assumingMemoryBound(to: Float.self)
    else {
        for buffer in buffers where buffer.mData != nil {
            memset(buffer.mData, 0, Int(buffer.mDataByteSize))
        }
        return noErr
    }
    context.consumer.render(left: l, right: r, frames: Int(frames), outputRate: context.sampleRate)
    return noErr
}
