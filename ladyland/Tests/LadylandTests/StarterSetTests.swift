// mem_1ChmKGw49LvSYi9ZR6XRfw
import AVFoundation
import StoryKit
import Testing
@testable import Ladyland

@MainActor
@Suite(.serialized)
struct StarterSetTests {
    private func withSession(
        autoLoad: Bool = true,
        _ test: @MainActor (AppState, RackDatabase, URL) async throws -> Void
    ) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        // Story は Workspace ごと（design/22）— 空 DB のアクティブは hq
        let storyURL = WorkspacePaths.storyURL(slug: "hq", supportDirectory: directory)
        let app = AppState(automaticallyLoadsStarterSet: autoLoad, supportDirectory: directory)
        let database = try RackDatabase.inMemory()
        try await test(app, database, storyURL)
    }

    @Test func demoLayersFourTracksAndCutoff() throws {
        let story = StarterSet.story
        #expect(story.totalStoryBeats == 16)
        #expect(try StoryDocument.decodeKDL(story.encodeKDL()) == story)
        let opening = story.resolve(atStoryBeat: 0)
        #expect(Set(opening.midi.map(\.trackIndex)) == Set(0...3))
        #expect(opening.parameters.first?.trackIndex == 1)
        #expect(opening.parameters.first?.knob == StarterSet.padCutoffKnob)
        let drums = try #require(story.patterns.first { $0.trackIndex == 3 })
        guard case let .midi(notes) = drums.kind else {
            Issue.record("Drums must use MIDI")
            return
        }
        #expect(Set(notes.compactMap { LadySampler.padIndex(forNote: Int($0.note)) }) == Set(0..<8))
        #expect(notes.allSatisfy { LadySampler.padIndex(forNote: Int($0.note)) != nil })
        #expect(opening.midi.contains { $0.trackIndex == 3 && $0.note == 40 && $0.velocity == 100 })
    }

    @Test func freshSessionLoadsAndSavesTheRackAndStory() async throws {
        try await withSession { app, database, storyURL in
            #expect(try database.load() == nil)
            await (try app.restoreSession(from: database))?.value
            #expect(app.startupError == nil)
            #expect(app.windowPlacement.workspaceTab == .compose)
            #expect(!app.windowPlacement.stageShell.isDestructiveEditLocked)
            #expect(app.rack.selected == 0)
            #expect(app.rack.slots.prefix(4).map(\.customName) == ["E.Piano", "Warm Pad", "Sub Bass", "Drums"])
            #expect(app.rack.slots.prefix(4).map(\.gain) == [0.78, 0.68, 0.75, 0.82])
            let units = app.rack.slots.prefix(4).map { $0.audioUnit?.auAudioUnit }
            #expect(units[0] is LadyFM)
            #expect(units[1] is LadySynth)
            #expect(units[2] is LadySynth)
            #expect(units.prefix(3).map { $0?.currentPreset?.name } == ["Stage E.Piano", "Warm Pad", "Fat Sub Bass"])
            let sampler = try #require(units[3] as? LadySampler)
            #expect(sampler.sampleNames == StarterDrumKit.names)
            #expect(sampler.padStates().allSatisfy { $0.loaded })
            #expect(app.rack.slots[1].knobMappings.first { $0.knob == StarterSet.padCutoffKnob }?.address
                    == UInt64(SynthParameter.cutoff.rawValue))
            let snapshot = try #require(try database.load())
            #expect(snapshot.slots.count == 4)
            #expect(snapshot.slots.allSatisfy { $0.state != nil })
            #expect(try StoryDocument.decodeKDL(String(contentsOf: storyURL, encoding: .utf8)) == StarterSet.story)
            #expect(app.storyController.loop)
        }
    }

    @Test func emptySavedRackIsAnExistingSession() async throws {
        try await withSession { app, database, storyURL in
            try database.save(RackSnapshot(slots: [], selected: 6), includeBlobs: false)
            await (try app.restoreSession(from: database))?.value
            #expect(app.rack.selected == 6)
            #expect(app.rack.slots.allSatisfy { $0.audioUnit == nil })
            #expect(!FileManager.default.fileExists(atPath: storyURL.path))
        }
    }

    @Test func freshRackKeepsAnExistingStory() async throws {
        try await withSession { app, database, storyURL in
            let existing = StoryDocument.starter
            let store = StoryStore(url: storyURL)
            try store.update { $0 = existing }
            await (try app.restoreSession(from: database))?.value
            #expect(app.rack.slots[0].audioUnit != nil)
            #expect(try StoryDocument.decodeKDL(String(contentsOf: storyURL, encoding: .utf8)) == existing)
            #expect(app.storyController.document == existing)
        }
    }

    @Test func manualLoadKeepsDraftsAndOtherTracks() async throws {
        try await withSession(autoLoad: false) { app, database, storyURL in
            await (try app.restoreSession(from: database))?.value
            #expect(app.rack.slots.allSatisfy { $0.audioUnit == nil })
            let oldStory = StoryStore(url: storyURL)
            try oldStory.update { $0 = StoryDocument() }
            try await app.rack.load(LadySynth.catalogEntry, into: app.rack.slots[0])
            try await app.rack.load(LadySampler.catalogEntry, into: app.rack.slots[4])
            let fifth = try #require(app.rack.slots[4].audioUnit)
            let firstEffect = app.rack.engine.outputConnectionPoints(for: fifth, outputBus: 0).first?.node
            app.windowPlacement.workspaceTab = .edit
            await app.loadStarterSet()
            #expect(app.windowPlacement.workspaceTab == .compose)
            #expect(!app.windowPlacement.stageShell.isDestructiveEditLocked)
            #expect(app.rack.slots[0].drafts.last?.componentSubType == LadySynth.componentSubType)
            #expect(app.rack.slots[4].audioUnit === fifth)
            #expect(app.storyController.document == StarterSet.story)
            let drums = try #require(app.rack.slots[3].audioUnit)
            let starterEffect = try #require(app.rack.engine.outputConnectionPoints(for: drums, outputBus: 0).first?.node)
            #expect(firstEffect != nil)
            #expect(firstEffect !== starterEffect)
            #expect(app.rack.engine.outputConnectionPoints(for: fifth, outputBus: 0).first?.node === firstEffect)
        }
    }

    @Test func manualLoadBlockedDuringPerformanceLock() async throws {
        try await withSession(autoLoad: false) { app, database, _ in
            await (try app.restoreSession(from: database))?.value
            app.windowPlacement.stageShell.selectStage(.play)
            #expect(app.windowPlacement.stageShell.isDestructiveEditLocked)
            await app.loadStarterSet()
            #expect(app.rack.slots.allSatisfy { $0.audioUnit == nil })
        }
    }

    @Test func transportStartsAtOneWithNoExternalClock() async throws {
        try await withSession { app, _, _ in
            defer { app.transport(.stop) }
            #expect(app.rack.hostTempo.bpm == 120)
            app.setInternalBPM(96)
            #expect(app.rack.hostTempo.bpm == 96)
            var storyBPM: Double?
            app.storyController.updateAudio = { _, bpm in storyBPM = bpm }
            app.transport(.play)
            #expect(storyBPM == 96)
            #expect(app.transportReadout?.barBeatText == "1.1")
            #expect(app.storyController.isPlaying)
            app.transport(.stop)
            #expect(app.transportReadout == nil)
            #expect(!app.storyController.isPlaying)
        }
    }

    @Test func freshSessionRendersWithPlayAndComputerKeyboard() async throws {
        try await withSession { app, database, _ in
            try app.rack.startOffline(sampleRate: 48000, maximumFrames: 4096)
            defer { app.rack.engine.stop() }
            await (try app.restoreSession(from: database))?.value

            @MainActor
            func renderPeak() throws -> Float {
                let buffer = try app.rack.renderOffline(frames: 4096)
                let samples = try #require(buffer.floatChannelData)[0]
                return (0..<Int(buffer.frameLength)).reduce(0) { max($0, abs(samples[$1])) }
            }

            app.toggleTransport()
            #expect(try renderPeak() > 0.001)
            let sampler = try #require(app.rack.slots[3].audioUnit?.auAudioUnit as? LadySampler)
            #expect(sampler.padStates()[0].isPlaying)
            app.toggleTransport()
            #expect(!app.storyController.isPlaying)
            #expect(sampler.padStates().allSatisfy { !$0.isPlaying })
            // Release envelopes and chorus can decay naturally after STOP.
            for _ in 0..<18 { _ = try renderPeak() }
            #expect(try renderPeak() < 0.0001)

            app.togglePlayMode()
            #expect(app.playKeyDown(0)) // A key
            #expect(try renderPeak() > 0.001)
            app.togglePlayMode()
            _ = try renderPeak()
            let piano = try #require(app.rack.slots[0].audioUnit?.auAudioUnit as? LadyFM)
            #expect(piano.voiceStates().allSatisfy { !$0.isOn })
        }
    }
}
