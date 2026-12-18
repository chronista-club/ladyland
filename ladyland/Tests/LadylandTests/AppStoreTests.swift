// mem_1ChjJcKJWi4fM4KsYKVJnf — 配布モードを切り替えても内蔵音源と通常開発を保つ。
import AVFoundation
import Foundation
import Testing
@testable import Ladyland

struct AppStoreTests {
    @Test("外部 AU だけを opt-in で別プロセスへ")
    func externalAudioUnit() {
        let external = AudioComponentDescription(componentType: kAudioUnitType_MusicDevice,
            componentSubType: 1234, componentManufacturer: 5678, componentFlags: 0, componentFlagsMask: 0)
        #expect(AudioUnitLoading.options(for: external, environment: [:]).isEmpty)
        #expect(AudioUnitLoading.options(for: external, environment: ["LADYLAND_AU_OUT_OF_PROCESS": "0"]).isEmpty)
        #expect(AudioUnitLoading.options(for: external, environment: ["LADYLAND_AU_OUT_OF_PROCESS": "1"]) == .loadOutOfProcess)
        #expect(AudioUnitLoading.options(for: external, environment: ["LADYLAND_AU_OUT_OF_PROCESS": "0"],
                                         outOfProcessRequired: true) == .loadOutOfProcess)
        for builtIn in [LadySynth.registeredDescription, LadyFM.registeredDescription, LadySampler.registeredDescription] {
            #expect(AudioUnitLoading.options(for: builtIn, environment: ["LADYLAND_AU_OUT_OF_PROCESS": "1"],
                                             outOfProcessRequired: true).isEmpty)
        }
    }

    #if LADYLAND_APP_STORE
    @MainActor @Test("Store 版はアプリ内更新を提供しない")
    func noUpdater() {
        let delegate = AppDelegate()
        #expect(!delegate.canCheckForUpdates)
        #expect(delegate.availableUpdateVersion == nil)
    }
    #endif
}
