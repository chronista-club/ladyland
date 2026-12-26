// mem_1ChzJnkEHuTGzbit227pHK — Step 1: MIDI FX / Instrument / Audio FX 直列スタック・Bus 1-8・Aux Send・Master スタックの音声統合テスト
import AppKit
import AVFoundation
import CoreAudioKit
import Testing
@testable import Ladyland

/// ノート番号に応じた一定の DC 値（+0.10 * note / 60）を出す決定論的テスト音源（aumu）
final class TestSteadyToneAU: AUAudioUnit, @unchecked Sendable {
    static let manufacturer: OSType = 0x4C4C5453 // LLTS
    static let subtype: OSType = 0x73746479      // stdy
    static let componentDescription = AudioComponentDescription(
        componentType: kAudioUnitType_MusicDevice,
        componentSubType: subtype,
        componentManufacturer: manufacturer,
        componentFlags: 0, componentFlagsMask: 0)

    private static let registration: Void = {
        AUAudioUnit.registerSubclass(
            TestSteadyToneAU.self,
            as: componentDescription,
            name: "Ladyland Steady Tone",
            version: 1)
    }()
    static func register() { _ = registration }
    static var component: InstrumentComponent {
        InstrumentComponent(name: "Ladyland Steady Tone", manufacturer: "LLTS", description: componentDescription)
    }

    private let bus: AUAudioUnitBus
    private var buses: AUAudioUnitBusArray!
    private let lock = NSLock()
    private var activeNote: Int = 0
    private var editorRequested = false

    override init(componentDescription: AudioComponentDescription,
                  options: AudioComponentInstantiationOptions = []) throws {
        bus = try AUAudioUnitBus(format: AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!)
        try super.init(componentDescription: componentDescription, options: options)
        buses = AUAudioUnitBusArray(audioUnit: self, busType: .output, busses: [bus])
    }

    override var outputBusses: AUAudioUnitBusArray { buses }

    override var scheduleMIDIEventBlock: AUScheduleMIDIEventBlock? {
        return { [weak self] _, _, length, bytes in
            guard let self, length >= 1 else { return }
            let status = bytes[0] & 0xF0
            self.lock.lock()
            defer { self.lock.unlock() }
            if status == 0x90, length >= 3, bytes[2] > 0 {
                self.activeNote = Int(bytes[1])
            } else if status == 0x80 || (status == 0x90 && length >= 3 && bytes[2] == 0) {
                if length >= 2, self.activeNote == Int(bytes[1]) {
                    self.activeNote = 0
                }
            } else if status == 0xB0, length >= 2, (bytes[1] == 123 || bytes[1] == 120) {
                self.activeNote = 0
            }
        }
    }

    override var internalRenderBlock: AUInternalRenderBlock {
        return { [weak self] _, _, frames, _, output, _, _ in
            guard let self else { return noErr }
            self.lock.lock()
            let note = self.activeNote
            self.lock.unlock()
            let sample: Float = note > 0 ? (0.10 * Float(note) / 60.0) : 0.0
            for buf in UnsafeMutableAudioBufferListPointer(output) {
                guard let ptr = buf.mData?.assumingMemoryBound(to: Float.self) else { continue }
                let count = Int(frames) * Int(buf.mNumberChannels)
                for i in 0..<count { ptr[i] = sample }
            }
            return noErr
        }
    }

    override func requestViewController(completionHandler: @escaping (NSViewController?) -> Void) {
        Task { @MainActor in
            guard !self.editorRequested else { completionHandler(nil); return }
            self.editorRequested = true
            let vc = NSViewController()
            vc.view = NSView(frame: NSRect(x: 0, y: 0, width: 420, height: 240))
            vc.preferredContentSize = NSSize(width: 420, height: 240)
            completionHandler(vc)
        }
    }
}

/// 決定論的テスト Audio FX（aufx）: Gain 倍率（afxG）または ±Limit クランプ（afxC）
final class TestAudioFXAU: AUAudioUnit, @unchecked Sendable {
    static let manufacturer: OSType = 0x4C4C5453 // LLTS
    static let gainSubtype: OSType = 0x61667847  // afxG
    static let clampSubtype: OSType = 0x61667843 // afxC

    static let gainDescription = AudioComponentDescription(
        componentType: kAudioUnitType_Effect,
        componentSubType: gainSubtype,
        componentManufacturer: manufacturer,
        componentFlags: 0, componentFlagsMask: 0)
    static let clampDescription = AudioComponentDescription(
        componentType: kAudioUnitType_Effect,
        componentSubType: clampSubtype,
        componentManufacturer: manufacturer,
        componentFlags: 0, componentFlagsMask: 0)

    private static let registration: Void = {
        AUAudioUnit.registerSubclass(TestAudioFXAU.self, as: gainDescription, name: "Ladyland Test FX Gain", version: 1)
        AUAudioUnit.registerSubclass(TestAudioFXAU.self, as: clampDescription, name: "Ladyland Test FX Clamp", version: 1)
    }()
    static func register() { _ = registration }
    static var gainComponent: InstrumentComponent {
        InstrumentComponent(name: "Ladyland Test FX Gain", manufacturer: "LLTS", description: gainDescription)
    }
    static var clampComponent: InstrumentComponent {
        InstrumentComponent(name: "Ladyland Test FX Clamp", manufacturer: "LLTS", description: clampDescription)
    }

    private let inBus: AUAudioUnitBus
    private let outBus: AUAudioUnitBus
    private var inBuses: AUAudioUnitBusArray!
    private var outBuses: AUAudioUnitBusArray!
    private var parameters: AUParameterTree!
    private let lock = NSLock()
    private let isClamp: Bool
    private var amount: Float
    private var editorRequested = false

    override init(componentDescription: AudioComponentDescription,
                  options: AudioComponentInstantiationOptions = []) throws {
        let fmt = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
        inBus = try AUAudioUnitBus(format: fmt)
        outBus = try AUAudioUnitBus(format: fmt)
        isClamp = componentDescription.componentSubType == Self.clampSubtype
        amount = isClamp ? 0.15 : 2.0
        try super.init(componentDescription: componentDescription, options: options)
        inBuses = AUAudioUnitBusArray(audioUnit: self, busType: .input, busses: [inBus])
        outBuses = AUAudioUnitBusArray(audioUnit: self, busType: .output, busses: [outBus])

        let param = AUParameterTree.createParameter(
            withIdentifier: "amount", name: isClamp ? "Limit" : "Gain",
            address: 0, min: 0.01, max: 8.0, unit: .generic, unitName: nil,
            flags: [.flag_IsReadable, .flag_IsWritable], valueStrings: nil, dependentParameters: nil)
        parameters = AUParameterTree.createTree(withChildren: [param])
        parameters.implementorValueObserver = { [weak self] _, v in
            guard let self else { return }
            self.lock.lock(); self.amount = v; self.lock.unlock()
        }
        parameters.implementorValueProvider = { [weak self] _ in
            guard let self else { return 1 }
            self.lock.lock(); defer { self.lock.unlock() }; return self.amount
        }
        param.value = amount
    }

    override var inputBusses: AUAudioUnitBusArray { inBuses }
    override var outputBusses: AUAudioUnitBusArray { outBuses }
    override var parameterTree: AUParameterTree? {
        get { parameters }
        set { parameters = newValue }
    }

    override var fullState: [String: Any]? {
        get {
            var s = super.fullState ?? [:]
            lock.lock(); s["amount"] = amount; lock.unlock()
            return s
        }
        set {
            super.fullState = newValue
            if let v = newValue?["amount"] as? NSNumber {
                parameters.parameter(withAddress: 0)?.value = v.floatValue
                lock.lock(); amount = v.floatValue; lock.unlock()
            }
        }
    }

    override var internalRenderBlock: AUInternalRenderBlock {
        let isClamp = self.isClamp
        return { [weak self] flags, timestamp, frames, _, output, _, pullInput in
            guard let pullInput else { return kAudioUnitErr_NoConnection }
            var pullFlags = AudioUnitRenderActionFlags()
            let status = pullInput(&pullFlags, timestamp, frames, 0, output)
            guard status == noErr, let self else { return status }
            if self.shouldBypassEffect { return noErr }
            self.lock.lock(); let val = self.amount; self.lock.unlock()
            for buf in UnsafeMutableAudioBufferListPointer(output) {
                guard let ptr = buf.mData?.assumingMemoryBound(to: Float.self) else { continue }
                let count = Int(frames) * Int(buf.mNumberChannels)
                if isClamp {
                    for i in 0..<count { ptr[i] = min(val, max(-val, ptr[i])) }
                } else {
                    for i in 0..<count { ptr[i] *= val }
                }
            }
            return noErr
        }
    }

    override func requestViewController(completionHandler: @escaping (NSViewController?) -> Void) {
        Task { @MainActor in
            guard !self.editorRequested else { completionHandler(nil); return }
            self.editorRequested = true
            let vc = NSViewController()
            vc.view = NSView(frame: NSRect(x: 0, y: 0, width: 420, height: 240))
            vc.preferredContentSize = NSSize(width: 420, height: 240)
            completionHandler(vc)
        }
    }
}

/// 決定論的テスト MIDI FX（aumi）: Transpose +N 半音（mfxT）または Note >= Min ゲート（mfxG）
final class TestMIDIFXAU: AUAudioUnit, @unchecked Sendable {
    static let manufacturer: OSType = 0x4C4C5453 // LLTS
    static let transposeSubtype: OSType = 0x6d667854 // mfxT
    static let gateSubtype: OSType = 0x6d667847      // mfxG

    static let transposeDescription = AudioComponentDescription(
        componentType: kAudioUnitType_MIDIProcessor,
        componentSubType: transposeSubtype,
        componentManufacturer: manufacturer,
        componentFlags: 0, componentFlagsMask: 0)
    static let gateDescription = AudioComponentDescription(
        componentType: kAudioUnitType_MIDIProcessor,
        componentSubType: gateSubtype,
        componentManufacturer: manufacturer,
        componentFlags: 0, componentFlagsMask: 0)

    private static let registration: Void = {
        AUAudioUnit.registerSubclass(TestMIDIFXAU.self, as: transposeDescription, name: "Ladyland Test MIDI Transpose", version: 1)
        AUAudioUnit.registerSubclass(TestMIDIFXAU.self, as: gateDescription, name: "Ladyland Test MIDI Gate", version: 1)
    }()
    static func register() { _ = registration }
    static var transposeComponent: InstrumentComponent {
        InstrumentComponent(name: "Ladyland Test MIDI Transpose", manufacturer: "LLTS", description: transposeDescription)
    }
    static var gateComponent: InstrumentComponent {
        InstrumentComponent(name: "Ladyland Test MIDI Gate", manufacturer: "LLTS", description: gateDescription)
    }

    private var parameters: AUParameterTree!
    private let lock = NSLock()
    private let isGate: Bool
    private var paramValue: Int
    private var pendingEvents: [[UInt8]] = []
    private var editorRequested = false

    override init(componentDescription: AudioComponentDescription,
                  options: AudioComponentInstantiationOptions = []) throws {
        isGate = componentDescription.componentSubType == Self.gateSubtype
        paramValue = isGate ? 65 : 12
        try super.init(componentDescription: componentDescription, options: options)
        let param = AUParameterTree.createParameter(
            withIdentifier: "value", name: isGate ? "MinNote" : "Semitones",
            address: 0, min: -24, max: 127, unit: .generic, unitName: nil,
            flags: [.flag_IsReadable, .flag_IsWritable], valueStrings: nil, dependentParameters: nil)
        parameters = AUParameterTree.createTree(withChildren: [param])
        parameters.implementorValueObserver = { [weak self] _, v in
            guard let self else { return }
            self.lock.lock(); self.paramValue = Int(v.rounded()); self.lock.unlock()
        }
        parameters.implementorValueProvider = { [weak self] _ in
            guard let self else { return 0 }
            self.lock.lock(); defer { self.lock.unlock() }; return AUValue(self.paramValue)
        }
        param.value = AUValue(paramValue)
    }

    override var canProcessInPlace: Bool { true }
    override var midiOutputNames: [String] { ["MIDI Out"] }
    override var parameterTree: AUParameterTree? {
        get { parameters }
        set { parameters = newValue }
    }

    override var fullState: [String: Any]? {
        get {
            var s = super.fullState ?? [:]
            lock.lock(); s["value"] = paramValue; lock.unlock()
            return s
        }
        set {
            super.fullState = newValue
            if let v = newValue?["value"] as? NSNumber {
                parameters.parameter(withAddress: 0)?.value = v.floatValue
                lock.lock(); paramValue = v.intValue; lock.unlock()
            }
        }
    }

    override var scheduleMIDIEventBlock: AUScheduleMIDIEventBlock? {
        return { [weak self] _, _, length, bytes in
            guard let self, length > 0 else { return }
            var copy = [UInt8](repeating: 0, count: length)
            for i in 0..<length { copy[i] = bytes[i] }
            self.lock.lock()
            self.pendingEvents.append(copy)
            self.lock.unlock()
        }
    }

    override var internalRenderBlock: AUInternalRenderBlock {
        let isGate = self.isGate
        return { [weak self] _, _, _, _, _, _, _ in
            guard let self else { return noErr }
            self.lock.lock()
            let events = self.pendingEvents
            self.pendingEvents.removeAll(keepingCapacity: true)
            let val = self.paramValue
            let outBlock = self.midiOutputEventBlock
            let bypassed = self.shouldBypassEffect
            self.lock.unlock()

            guard let outBlock else { return noErr }
            for ev in events {
                if bypassed {
                    _ = ev.withUnsafeBufferPointer { outBlock(AUEventSampleTimeImmediate, 0, ev.count, $0.baseAddress!) }
                    continue
                }
                let status = ev[0] & 0xF0
                if (status == 0x90 || status == 0x80), ev.count >= 3 {
                    let note = Int(ev[1])
                    if isGate {
                        if note < val { continue }
                        _ = ev.withUnsafeBufferPointer { outBlock(AUEventSampleTimeImmediate, 0, ev.count, $0.baseAddress!) }
                    } else {
                        let shifted = UInt8(clamping: max(0, min(127, note + val)))
                        let out: [UInt8] = [ev[0], shifted, ev[2]]
                        _ = out.withUnsafeBufferPointer { outBlock(AUEventSampleTimeImmediate, 0, out.count, $0.baseAddress!) }
                    }
                } else {
                    _ = ev.withUnsafeBufferPointer { outBlock(AUEventSampleTimeImmediate, 0, ev.count, $0.baseAddress!) }
                }
            }
            return noErr
        }
    }

    override func requestViewController(completionHandler: @escaping (NSViewController?) -> Void) {
        Task { @MainActor in
            guard !self.editorRequested else { completionHandler(nil); return }
            self.editorRequested = true
            let vc = NSViewController()
            vc.view = NSView(frame: NSRect(x: 0, y: 0, width: 420, height: 240))
            vc.preferredContentSize = NSSize(width: 420, height: 240)
            completionHandler(vc)
        }
    }
}

@Suite("直列プラグインスタック & Bus / Send / Master オフライン音声検証", .serialized)
@MainActor
struct PluginStackAudioTests {
    init() {
        TestSteadyToneAU.register()
        TestAudioFXAU.register()
        TestMIDIFXAU.register()
    }

    private func peak(_ rack: InstrumentRack, frames: AVAudioFrameCount = 256) throws -> Float {
        // AVAudioMixerNode のクリック防止ゲイン補間（~20ms）が収束するまで回してから定常振幅を計測
        for _ in 0..<6 {
            _ = try rack.renderOffline(frames: frames)
        }
        let buffer = try rack.renderOffline(frames: frames)
        guard let ch0 = buffer.floatChannelData?[0] else { return 0 }
        var p: Float = 0
        for i in 0..<Int(buffer.frameLength) { p = max(p, abs(ch0[i])) }
        return p
    }

    @Test("Track 後段 Audio FX がシリアル順に流れ、前後挿入・順序入替・Bypass・削除で結果が変化する")
    func audioFXSerialOrderReorderInsertAndBypass() async throws {
        let rack = InstrumentRack()
        // 振幅を正確に比較するため Master の初期 PeakLimiter を空にして素通しにする
        rack.clearMasterAudioFX()
        try rack.startOffline(sampleRate: 48_000, maximumFrames: 512)
        defer { rack.engine.stop() }

        let slot = rack.slots[0]
        slot.gain = AudioGainMath.unityFader
        try await rack.load(TestSteadyToneAU.component, into: slot)

        // [Gain 4.0] -> [Clamp 0.15]: 0.10 * 4.0 = 0.40 -> clamp 0.15 => 0.15
        let gain4 = try await rack.insertAudioFX(TestAudioFXAU.gainComponent, into: slot)
        gain4.auAudioUnit.parameterTree?.parameter(withAddress: 0)?.value = 4.0
        let clamp = try await rack.insertAudioFX(TestAudioFXAU.clampComponent, into: slot)
        clamp.auAudioUnit.parameterTree?.parameter(withAddress: 0)?.value = 0.15

        slot.sendMIDI([0x90, 60, 100])
        #expect(abs(try peak(rack) - 0.15) < 0.002)

        // 順序入替: [Clamp 0.15] -> [Gain 4.0]: clamp(0.10, 0.15) * 4.0 => 0.40
        rack.moveAudioFX(in: slot, from: 1, to: 0)
        #expect(abs(try peak(rack) - 0.40) < 0.002)

        // 先頭（index 0 = Clamp の前）へ [Gain 0.5] を挿入: clamp(0.10 * 0.5, 0.15) * 4.0 => 0.20
        let preGain = try await rack.insertAudioFX(TestAudioFXAU.gainComponent, into: slot, at: 0)
        preGain.auAudioUnit.parameterTree?.parameter(withAddress: 0)?.value = 0.5
        #expect(abs(try peak(rack) - 0.20) < 0.002)

        // Gain 4.0 を Bypass: clamp(0.10 * 0.5, 0.15) => 0.05
        rack.setPluginBypassed(gain4.id, true, in: slot)
        #expect(abs(try peak(rack) - 0.05) < 0.002)

        // Bypass 解除 & preGain 削除: [Clamp 0.15] -> [Gain 4.0] に戻り 0.40
        rack.setPluginBypassed(gain4.id, false, in: slot)
        rack.removePluginNode(preGain.id, from: slot)
        #expect(abs(try peak(rack) - 0.40) < 0.002)
    }

    @Test("Track 前段 MIDI FX がシリアル順に流れ、順序入替と Bypass が音源に反映される")
    func midiFXSerialOrderReorderAndBypass() async throws {
        let rack = InstrumentRack()
        rack.clearMasterAudioFX()
        try rack.startOffline(sampleRate: 48_000, maximumFrames: 512)
        defer { rack.engine.stop() }

        let slot = rack.slots[0]
        slot.gain = AudioGainMath.unityFader
        try await rack.load(TestSteadyToneAU.component, into: slot)

        // [Transpose +12] -> [Gate >= 65]: Note 60 -> 72 (>=65) -> 振幅 0.12
        let transpose = try await rack.insertMIDIFX(TestMIDIFXAU.transposeComponent, into: slot)
        let gate = try await rack.insertMIDIFX(TestMIDIFXAU.gateComponent, into: slot)

        slot.sendMIDI([0x90, 60, 100])
        #expect(abs(try peak(rack) - 0.12) < 0.002)

        // 順序入替: [Gate >= 65] -> [Transpose +12]: Note 60 は Gate で遮断 -> 0.0
        slot.allNotesOff()
        _ = try peak(rack)
        rack.moveMIDIFX(in: slot, from: 1, to: 0)
        slot.sendMIDI([0x90, 60, 100])
        #expect(try peak(rack) < 0.001)

        // Gate を Bypass すると Note 60 が素通しされ Transpose +12 で 72 -> 0.12
        rack.setPluginBypassed(gate.id, true, in: slot)
        slot.sendMIDI([0x90, 60, 100])
        #expect(abs(try peak(rack) - 0.12) < 0.002)
        _ = transpose
    }

    @Test("Bus 1〜8 常設・多段 Bus カスケード・DAG 循環拒否・Bus 経由の Solo が機能する")
    func busOutputRoutingCascadeCycleGuardAndSolo() async throws {
        let rack = InstrumentRack()
        #expect(rack.buses.count == 8)
        rack.clearMasterAudioFX()
        try rack.startOffline(sampleRate: 48_000, maximumFrames: 512)
        defer { rack.engine.stop() }

        let t0 = rack.slots[0]
        let t1 = rack.slots[1]
        t0.gain = AudioGainMath.unityFader
        t1.gain = AudioGainMath.unityFader
        try await rack.load(TestSteadyToneAU.component, into: t0)
        try await rack.load(TestSteadyToneAU.component, into: t1)

        // Track 0 -> Bus 0 ([Gain 3.0]) -> Bus 1 ([Clamp 0.18]) -> Master
        let b0 = rack.buses[0]
        let b1 = rack.buses[1]
        let b2 = rack.buses[2]
        b0.gain = AudioGainMath.unityFader
        b1.gain = AudioGainMath.unityFader
        b2.gain = AudioGainMath.unityFader

        let fxGain = try await rack.insertAudioFX(TestAudioFXAU.gainComponent, into: b0)
        fxGain.auAudioUnit.parameterTree?.parameter(withAddress: 0)?.value = 3.0
        let fxClamp = try await rack.insertAudioFX(TestAudioFXAU.clampComponent, into: b1)
        fxClamp.auAudioUnit.parameterTree?.parameter(withAddress: 0)?.value = 0.18

        rack.setTrackOutput(t0, to: .bus(0))
        #expect(rack.setBusOutput(0, to: .bus(1)) == true)
        // 逆向き Bus 1 -> Bus 0 は閉路になるため拒否される
        #expect(rack.setBusOutput(1, to: .bus(0)) == false)
        #expect(b1.outputTarget == .master)

        // Track 1 -> Bus 2 -> Master
        rack.setTrackOutput(t1, to: .bus(2))

        t0.sendMIDI([0x90, 60, 100]) // 0.10 * 3.0 -> clamp 0.18 => 0.18
        #expect(abs(try peak(rack) - 0.18) < 0.002)

        // Track 1 も鳴らすと合算 0.18 + 0.10 = 0.28
        t1.sendMIDI([0x90, 60, 100])
        #expect(abs(try peak(rack) - 0.28) < 0.003)

        // Track 0 を Solo にすると、Bus 0 -> Bus 1 は開いたまま Track 1 / Bus 2 が抑制され 0.18 に戻る
        t0.solo = true
        #expect(abs(try peak(rack) - 0.18) < 0.002)
    }

    @Test("Post-Fader Aux Send と Master Audio FX スタック（初期 PeakLimiter 含む）が機能する")
    func postFaderAuxSendAndMasterFXStack() async throws {
        let rack = InstrumentRack()
        // 初期状態の Master には Apple PeakLimiter が 1 台入っていること
        #expect(rack.masterStrip.audioFXNodes.count == 1)
        #expect(rack.masterStrip.audioFXNodes.first?.description.componentSubType == kAudioUnitSubType_PeakLimiter)

        rack.clearMasterAudioFX()
        try rack.startOffline(sampleRate: 48_000, maximumFrames: 512)
        defer { rack.engine.stop() }

        let t0 = rack.slots[0]
        t0.gain = 0.8 * powf(0.5, 1 / 1.5) // 実効 0.5 倍: Post-fader 出力 = 0.10 * 0.5 = 0.05
        try await rack.load(TestSteadyToneAU.component, into: t0)

        // 直接出力先を Bus 0（ミュート中）に逃がし、Bus 1 への Aux Send のみを観測する
        rack.buses[0].mute = true
        rack.setTrackOutput(t0, to: .bus(0))

        rack.buses[1].gain = AudioGainMath.unityFader
        let sendBoost = try await rack.insertAudioFX(TestAudioFXAU.gainComponent, into: rack.buses[1])
        sendBoost.auAudioUnit.parameterTree?.parameter(withAddress: 0)?.value = 2.0
        rack.setTrackSend(t0, busIndex: 1, level: 0.5) // 0.05 * 0.5 * 2.0 = 0.05

        t0.sendMIDI([0x90, 60, 100])
        #expect(abs(try peak(rack) - 0.05) < 0.002)

        // Master スタックに [Clamp 0.03] を積むと最終出力が 0.03 に制限される
        let masterClamp = try await rack.insertMasterAudioFX(TestAudioFXAU.clampComponent)
        masterClamp.auAudioUnit.parameterTree?.parameter(withAddress: 0)?.value = 0.03
        #expect(abs(try peak(rack) - 0.03) < 0.002)

        // Track 0 をミュートすると Post-Fader Aux Send も 0 になる
        t0.mute = true
        #expect(try peak(rack) < 0.001)
    }
}
