// mem_1ChzJnkEHuTGzbit227pHK, mem_1CiX5JqV8QVpVunbcAJfBx — Moody Blues 回帰テスト & 外部シェル型 AU 復元ガード（RED → GREEN）
import AVFoundation
import Testing
@testable import Ladyland

/// iZotope Ozone 11（`PluginHooksAU` → `iZOzone11Core.bundle` 遅延初期化型 AU）と同じ契約を再現するテスト用外部 Audio FX。
/// `allocateRenderResources()`（`AudioUnitInitialize`）が一度も走る前に `fullState` を読み書きすると、
/// 読み出しは未初期化スタブを返し、書き込みは未初期化 Core 違反として記録して拒否する。
final class TestShellHookAudioFXAU: AUAudioUnit, @unchecked Sendable {
    static let manufacturer: OSType = 0x4C4C5453 // LLTS（非 CLAD = 外部 AU 扱い）
    static let subtype: OSType = 0x73686C46      // shlF
    static let componentDescription = AudioComponentDescription(
        componentType: kAudioUnitType_Effect,
        componentSubType: subtype,
        componentManufacturer: manufacturer,
        componentFlags: 0, componentFlagsMask: 0)

    private static let registration: Void = {
        AUAudioUnit.registerSubclass(
            TestShellHookAudioFXAU.self,
            as: componentDescription,
            name: "Ladyland Shell Hook FX",
            version: 1)
    }()
    static func register() { _ = registration }
    static var component: InstrumentComponent {
        InstrumentComponent(name: "Ladyland Shell Hook FX", manufacturer: "LLTS", description: componentDescription)
    }

    private static let violationLock = NSLock()
    nonisolated(unsafe) private static var _uninitializedWriteCount: Int = 0
    nonisolated(unsafe) private static var _uninitializedReadCount: Int = 0
    static var uninitializedWriteCount: Int {
        violationLock.lock(); defer { violationLock.unlock() }
        return _uninitializedWriteCount
    }
    static var uninitializedReadCount: Int {
        violationLock.lock(); defer { violationLock.unlock() }
        return _uninitializedReadCount
    }
    static func resetViolationCounts() {
        violationLock.lock()
        _uninitializedWriteCount = 0
        _uninitializedReadCount = 0
        violationLock.unlock()
    }

    private let inBus: AUAudioUnitBus
    private let outBus: AUAudioUnitBus
    private var inBuses: AUAudioUnitBusArray!
    private var outBuses: AUAudioUnitBusArray!
    private let lock = NSLock()
    private var coreInitialized = false
    private var gain: Float = 1.0

    override init(componentDescription: AudioComponentDescription,
                  options: AudioComponentInstantiationOptions = []) throws {
        let fmt = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 2)!
        inBus = try AUAudioUnitBus(format: fmt)
        outBus = try AUAudioUnitBus(format: fmt)
        try super.init(componentDescription: componentDescription, options: options)
        inBuses = AUAudioUnitBusArray(audioUnit: self, busType: .input, busses: [inBus])
        outBuses = AUAudioUnitBusArray(audioUnit: self, busType: .output, busses: [outBus])
    }

    override var inputBusses: AUAudioUnitBusArray { inBuses }
    override var outputBusses: AUAudioUnitBusArray { outBuses }

    override func allocateRenderResources() throws {
        if outBus.format.sampleRate != inBus.format.sampleRate
            || outBus.format.channelCount != inBus.format.channelCount {
            try outBus.setFormat(inBus.format)
        }
        try super.allocateRenderResources()
        lock.lock()
        coreInitialized = true
        lock.unlock()
    }

    override var fullState: [String: Any]? {
        get {
            lock.lock()
            let ready = coreInitialized
            let currentGain = gain
            lock.unlock()
            var dict = super.fullState ?? [:]
            guard ready else {
                Self.violationLock.lock()
                Self._uninitializedReadCount += 1
                Self.violationLock.unlock()
                dict["stub"] = true
                return dict
            }
            dict["gain"] = currentGain
            return dict
        }
        set {
            lock.lock()
            let ready = coreInitialized
            lock.unlock()
            guard ready else {
                Self.violationLock.lock()
                Self._uninitializedWriteCount += 1
                Self.violationLock.unlock()
                return
            }
            if let num = newValue?["gain"] as? NSNumber {
                lock.lock()
                gain = num.floatValue
                lock.unlock()
            }
        }
    }

    func setGainForTest(_ value: Float) {
        lock.lock()
        gain = value
        lock.unlock()
    }

    override var internalRenderBlock: AUInternalRenderBlock {
        return { [weak self] _, timestamp, frames, _, output, _, pullInput in
            guard let self, let pullInput else { return kAudioUnitErr_NoConnection }
            var flags = AudioUnitRenderActionFlags()
            let status = pullInput(&flags, timestamp, frames, 0, output)
            guard status == noErr else { return status }
            self.lock.lock()
            let g = self.gain
            self.lock.unlock()
            for buf in UnsafeMutableAudioBufferListPointer(output) {
                guard let ptr = buf.mData?.assumingMemoryBound(to: Float.self) else { continue }
                let count = Int(frames) * Int(buf.mNumberChannels)
                for i in 0..<count { ptr[i] *= g }
            }
            return noErr
        }
    }
}

@Suite("Step 1 Moody Blues 回帰検証", .serialized)
@MainActor
struct PluginStackMoodyRegressionTests {
    init() {
        TestSteadyToneAU.register()
        TestAudioFXAU.register()
        TestMIDIFXAU.register()
        TestShellHookAudioFXAU.register()
    }

    private func peak(_ rack: InstrumentRack, frames: AVAudioFrameCount = 256) throws -> Float {
        for _ in 0..<6 { _ = try rack.renderOffline(frames: frames) }
        let buffer = try rack.renderOffline(frames: frames)
        guard let ch0 = buffer.floatChannelData?[0] else { return 0 }
        var p: Float = 0
        for i in 0..<Int(buffer.frameLength) { p = max(p, abs(ch0[i])) }
        return p
    }

    @Test("Issue #1: MIDIRouter 実演奏経路（routeKeyboard / routeDrums）が前段 MIDI FX スタックを直列に通る")
    func midiRouterLiveInputFlowsThroughMIDIFXStack() async throws {
        let rack = InstrumentRack()
        rack.clearMasterAudioFX()
        try rack.startOffline(sampleRate: 48_000, maximumFrames: 512)
        defer { rack.engine.stop() }

        let slot = rack.slots[0]
        slot.gain = AudioGainMath.unityFader
        try await rack.load(TestSteadyToneAU.component, into: slot)
        _ = try await rack.insertMIDIFX(TestMIDIFXAU.transposeComponent, into: slot) // +12

        let drum = rack.drumSlot
        drum.gain = AudioGainMath.unityFader
        try await rack.load(TestSteadyToneAU.component, into: drum)
        _ = try await rack.insertMIDIFX(TestMIDIFXAU.gateComponent, into: drum) // >= 65 のみ通過

        let router = MIDIRouter()
        router.setKeyboardTarget(delivery: slot.midiDeliveryTarget(), track: 0)
        router.setDrumsTarget(delivery: drum.midiDeliveryTarget())

        // Keystage 経路で Note 60 -> Transpose +12 -> Note 72 (振幅 0.12)
        router.routeKeyboard(0x90, 60, 100)
        #expect(abs(try peak(rack) - 0.12) < 0.002)

        // ダンパーキープ中に鍵を離し、ターゲットを切り替えたとき変換後の孤児ノートも消音されること
        router.routeKeyboard(0xB0, 64, 127)
        router.routeKeyboard(0x80, 60, 0)
        #expect(abs(try peak(rack) - 0.12) < 0.002)
        router.setKeyboardTarget(delivery: nil, track: nil)
        #expect(try peak(rack) < 0.001)

        // Drum 経路で Note 60 -> Gate >= 65 で遮断 -> 無音、Note 66 -> 通過 (0.11)
        router.routeDrums(0x90, 60, 100)
        #expect(try peak(rack) < 0.001)
        router.routeDrums(0x90, 66, 100)
        #expect(abs(try peak(rack) - 0.11) < 0.002)
    }

    @Test("Issue #2: default / draft と稼働 slot の FX blob が軽い保存で相互上書きされず、promoteActiveDraft で UUID が衝突しない")
    func lightSaveIsolatesOwnerNodeHashesAndPromoteMintsDistinctIDs() async throws {
        let rack = InstrumentRack()
        let slot = rack.slots[0]
        try await rack.load(TestSteadyToneAU.component, into: slot)
        let fx = try await rack.insertAudioFX(TestAudioFXAU.gainComponent, into: slot)

        // 1) amount = 2.0 で既定（defaultSnapshot）を記憶
        fx.auAudioUnit.parameterTree?.parameter(withAddress: 0)?.value = 2.0
        slot.rememberAsDefault()

        // 2) 稼働中の FX を amount = 5.0 に変更して重い保存 -> 直後に音量変更で軽い保存
        fx.auAudioUnit.parameterTree?.parameter(withAddress: 0)?.value = 5.0
        rack.refreshAllStateCaches()
        let db = try RackDatabase.inMemory()
        try db.save(rack.snapshot(), includeBlobs: true)

        slot.gain = 0.45
        // 軽い保存相当: state を再取得せず includeBlobs: false で保存
        var lightSnap = rack.snapshot()
        lightSnap.slots[0].state = nil
        lightSnap.slots[0].audioFX = lightSnap.slots[0].audioFX?.map { var c = $0; c.state = nil; return c }
        try db.save(lightSnap, includeBlobs: false)

        let loaded = try #require(try db.load())
        let rSlot = try #require(loaded.slots.first)
        let liveAmount = (RackStore.decodeState(rSlot.audioFX?.first?.state)?["amount"] as? NSNumber)?.floatValue
        let defAmount = (RackStore.decodeState(rSlot.defaultSnapshot?.audioFX?.first?.state)?["amount"] as? NSNumber)?.floatValue
        #expect(liveAmount == 5.0)
        #expect(defAmount == 2.0, "軽い保存で defaultSnapshot 側の FX stateHash が稼働側の値に潰されないこと")

        // 3) 音源差し替え（暗黙 draft 生成）→ promoteActiveDraft で 2 席の FX UUID が衝突しないこと
        try await rack.load(TestSteadyToneAU.component, into: slot)
        #expect(slot.drafts.count == 1)
        let promotedIndex = try #require(await rack.promoteActiveDraft())
        let workshopIDs = Set(rack.slots[0].allNodes.map(\.id))
        let stageIDs = Set(rack.slots[promotedIndex].allNodes.map(\.id))
        #expect(!workshopIDs.isEmpty && !stageIDs.isEmpty)
        #expect(workshopIDs.isDisjoint(with: stageIDs), "昇格先と着せ直した工房で稼働 PluginNode.id が重複しないこと")
    }

    @Test("Issue #3: Bus Aux Send を >0 から 0 に戻した直後に逆向き Bus Output を張っても AVAudioEngine 閉路例外にならない")
    func dormantZeroBusSendDoesNotCauseEngineGraphCycle() throws {
        let rack = InstrumentRack()
        rack.clearMasterAudioFX()
        try rack.startOffline(sampleRate: 48_000, maximumFrames: 512)
        defer { rack.engine.stop() }

        #expect(rack.setBusSend(0, toBus: 1, level: 0.5) == true)
        _ = try rack.renderOffline(frames: 128)

        // Send を 0 に戻してから逆向き Bus 1 -> Bus 0 を張る
        #expect(rack.setBusSend(0, toBus: 1, level: 0.0) == true)
        #expect(rack.setBusOutput(1, to: .bus(0)) == true)
        _ = try rack.renderOffline(frames: 128)
        #expect(rack.buses[1].outputTarget == .bus(0))
    }

    @Test("Issue #4: 稼働中ラックへの restore で旧 FX / 音源が engine にリークせず、resetGlobals フラグで Bus/Master リセットを制御できる")
    func liveRestoreDetachesOldNodesAndHonorsResetGlobals() async throws {
        let rack = InstrumentRack()
        try rack.startOffline(sampleRate: 48_000, maximumFrames: 512)
        defer { rack.engine.stop() }

        let slot0 = rack.slots[0]
        try await rack.load(TestSteadyToneAU.component, into: slot0)
        let oldInstUnit = try #require(slot0.audioUnit)
        let oldFX = try await rack.insertAudioFX(TestAudioFXAU.gainComponent, into: slot0)
        let oldFXUnit = try #require(oldFX.avAudioUnit)
        let busFX = try await rack.insertAudioFX(TestAudioFXAU.clampComponent, into: rack.buses[0])
        let busFXUnit = try #require(busFX.avAudioUnit)
        rack.clearMasterAudioFX()
        #expect(rack.masterStrip.audioFXNodes.isEmpty)

        // 1) resetGlobals: false（席単体の部分ロード）では Bus 0 や Master は維持される
        var partialSlot1 = SlotSnapshot(
            index: 1, componentType: TestSteadyToneAU.componentDescription.componentType,
            componentSubType: TestSteadyToneAU.componentDescription.componentSubType,
            componentManufacturer: TestSteadyToneAU.componentDescription.componentManufacturer,
            name: "Steady", gain: 0.6, state: nil)
        partialSlot1.outputTarget = .master
        var partialSnap = RackSnapshot(slots: [partialSlot1], selected: 1)
        partialSnap.trackCount = 64
        await rack.restore(from: partialSnap, resetGlobals: false)
        #expect(rack.buses[0].audioFXNodes.count == 1, "席のみの部分ロードでは既存の Bus FX を消さない")
        #expect(rack.masterStrip.audioFXNodes.isEmpty, "席のみの部分ロードでは既存の Master FX を変えない")

        // 2) resetGlobals: true で slot 0 を空席（componentType=0, customName のみ）・buses=nil・masterFX=nil に復元
        var emptySlot0 = SlotSnapshot(
            index: 0, componentType: 0, componentSubType: 0, componentManufacturer: 0,
            name: "", gain: 0.8, state: nil)
        emptySlot0.customName = "Cleared"
        var fullResetSnap = RackSnapshot(slots: [emptySlot0], selected: 0)
        fullResetSnap.trackCount = 64
        await rack.restore(from: fullResetSnap, resetGlobals: true)

        #expect(slot0.audioUnit == nil)
        #expect(slot0.audioFXNodes.isEmpty)
        #expect(oldInstUnit.engine == nil, "旧音源が engine から確実に detach されること")
        #expect(oldFXUnit.engine == nil, "旧 Track FX が engine から確実に detach されること")
        #expect(rack.buses[0].audioFXNodes.isEmpty, "snapshot.buses に無い Bus が既定へリセットされること")
        #expect(busFXUnit.engine == nil, "旧 Bus FX が engine から確実に detach されること")
        #expect(rack.masterStrip.audioFXNodes.count == 1, "snapshot.masterFX == nil なら初期 PeakLimiter に戻ること")
    }

    @Test("Issue #5 & #6: MIDIFXStageBox の非ブロッキング量子駆動と、内蔵音源不在時の followOutputRate 生存")
    func nonBlockingQuantumTickAndThirdPartyFollowOutputRate() async throws {
        let rack = InstrumentRack()
        let mfx1 = try await rack.insertMIDIFX(TestMIDIFXAU.transposeComponent, into: rack.slots[0])
        let mfx2 = try await rack.insertMIDIFX(TestMIDIFXAU.gateComponent, into: rack.slots[0])
        var ts = AudioTimeStamp()
        ts.mFlags = .sampleTimeValid
        ts.mSampleTime = 0
        let stage1 = try #require(mfx1.midiStage)
        let stage2 = try #require(mfx2.midiStage)
        let out1 = stage1.tickRenderQuantum(
            inputs: [[0x90, 60, 100]], timestamp: &ts, frameCount: 256)
        let out2 = stage2.tickRenderQuantum(
            inputs: out1, timestamp: &ts, frameCount: 256)
        #expect(out2 == [[0x90, 72, 100]])

        // EngineRateFollowing 非適合の AU（TestSteadyToneAU）のみを載せた live engine で followOutputRate が完走する
        let liveRack = InstrumentRack()
        try liveRack.start()
        defer { liveRack.engine.stop() }
        liveRack.engine.mainMixerNode.outputVolume = 0.01
        try await liveRack.load(TestSteadyToneAU.component, into: liveRack.slots[0])
        liveRack.followOutputRate()
        #expect(liveRack.engine.isRunning)
    }

    @Test("mem_1CiX5JqV8QVpVunbcAJfBx: 未初期化の外部シェル型 AU（Ozone 11 型）でも fullState 読み書き前に一時初期化され、96kHz restore と信号処理が通る")
    func externalShellHookAUInitializesBeforeStateAccessAndConnectsAt96kHz() async throws {
        TestShellHookAudioFXAU.resetViolationCounts()

        // 1) 停止中エンジン・音源未装着席への挿入直後の refreshStateCache でも未初期化スタブを掴まず、終了後は未割当へ戻ること
        let buildRack = InstrumentRack()
        buildRack.clearMasterAudioFX()
        let emptyTrackFX = try await buildRack.insertAudioFX(TestShellHookAudioFXAU.component, into: buildRack.slots[1])
        #expect(TestShellHookAudioFXAU.uninitializedReadCount == 0)
        #expect(emptyTrackFX.auAudioUnit.renderResourcesAllocated == false,
                "一時初期化後は deallocateRenderResources で未割当へ戻し、後続フォーマット接続を妨げないこと")
        let initialDecoded = try #require(RackStore.decodeState(emptyTrackFX.cachedState))
        #expect(initialDecoded["stub"] == nil)
        #expect((initialDecoded["gain"] as? NSNumber)?.floatValue == 1.0)
        buildRack.removePluginNode(emptyTrackFX.id, from: buildRack.slots[1])

        // 2) Track 0 (×3.0) -> Bus 0 (×2.0) -> Master (×0.5) に積んで保存
        let slot0 = buildRack.slots[0]
        slot0.gain = AudioGainMath.unityFader
        buildRack.buses[0].gain = AudioGainMath.unityFader
        buildRack.masterGain = 1.0
        try await buildRack.load(TestSteadyToneAU.component, into: slot0)
        let trackFX = try await buildRack.insertAudioFX(TestShellHookAudioFXAU.component, into: slot0)
        let busFX = try await buildRack.insertAudioFX(TestShellHookAudioFXAU.component, into: buildRack.buses[0])
        let masterFX = try await buildRack.insertMasterAudioFX(TestShellHookAudioFXAU.component)
        buildRack.setTrackOutput(slot0, to: .bus(0))

        (trackFX.auAudioUnit as? TestShellHookAudioFXAU)?.setGainForTest(3.0)
        (busFX.auAudioUnit as? TestShellHookAudioFXAU)?.setGainForTest(2.0)
        (masterFX.auAudioUnit as? TestShellHookAudioFXAU)?.setGainForTest(0.5)
        buildRack.refreshAllStateCaches()
        let savedSnap = buildRack.snapshot()

        // 3) 96kHz 稼働ラックへ丸ごと restore しても未初期化 fullState 書き込みが 0 回で、-10865 例外なく 0.10 * 3.0 * 2.0 * 0.5 = 0.30 が鳴ること
        TestShellHookAudioFXAU.resetViolationCounts()
        let restoredRack = InstrumentRack()
        try restoredRack.startOffline(sampleRate: 96_000, maximumFrames: 512)
        defer { restoredRack.engine.stop() }

        await restoredRack.restore(from: savedSnap, resetGlobals: true, replacingAllSlots: true)
        #expect(TestShellHookAudioFXAU.uninitializedWriteCount == 0,
                "Track / Bus / Master いずれの restore でも allocateRenderResources 前に fullState を書き込まないこと")
        #expect(TestShellHookAudioFXAU.uninitializedReadCount == 0)

        restoredRack.slots[0].sendMIDI([0x90, 60, 100]) // SteadyTone Note 60 -> 0.10
        let outPeak = try peak(restoredRack)
        #expect(abs(outPeak - 0.30) < 0.005, "96kHz 接続後に Track(×3) * Bus(×2) * Master(×0.5) の復元状態がすべて生きていること (got \(outPeak))")
    }
}
