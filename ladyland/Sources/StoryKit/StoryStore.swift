import AVFoundation
import Darwin
import Foundation

package final class StoryStore {
    package static let defaultURL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("ladyland/story.kdl")

    package let url: URL
    package private(set) var document = StoryDocument.starter
    private var data: Data?

    package init(url: URL = StoryStore.defaultURL) {
        self.url = url
    }

    @discardableResult
    package func reloadIfChanged() throws -> Bool {
        let contents = try read()
        guard contents != data else { return false }
        document = try decode(contents)
        data = contents
        return true
    }

    // Re-read under a lock shared by Ladyland and RigBench. Atomic replacement
    // keeps file readers (including editors that do not take the lock) consistent.
    @discardableResult
    package func update<T>(_ change: (inout StoryDocument) throws -> T) throws -> T {
        try withWriteLock {
            let currentData = try read()
            var next = try decode(currentData)
            let result = try change(&next)
            try write(next, replacing: currentData)
            return result
        }
    }

    /// First launch preserves even an unreadable existing file. Explicit replacement
    /// can overwrite one after the user has confirmed.
    package func install(_ next: StoryDocument, replacingExisting: Bool) throws -> Bool {
        try withWriteLock {
            let currentData = try read()
            guard replacingExisting || currentData == nil else { return false }
            try write(next, replacing: currentData)
            return true
        }
    }

    private func withWriteLock<T>(_ operation: () throws -> T) throws -> T {
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let fd = open(url.appendingPathExtension("lock").path, O_RDWR | O_CREAT, 0o600)
        guard fd >= 0 else { throw failure() }
        defer { close(fd) }
        while flock(fd, LOCK_EX) != 0 {
            if errno != EINTR { throw failure() }
        }
        // Closing the descriptor releases the lock, including on decode/write failure.
        return try operation()
    }

    private func write(_ next: StoryDocument, replacing currentData: Data?) throws {
        try next.validate()
        let encoded = Data(next.encodeKDL().utf8)
        if encoded != currentData { try encoded.write(to: url, options: .atomic) }
        document = next
        data = encoded
    }

    package static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return encoder
    }

    private func read() throws -> Data? {
        do { return try Data(contentsOf: url) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return nil }
    }

    private func decode(_ bytes: Data?) throws -> StoryDocument {
        guard let bytes else { return .starter }
        guard let text = String(data: bytes, encoding: .utf8) else {
            throw StoryCLI.Error("story.kdl is not valid UTF-8.")
        }
        let decoded = try StoryDocument.decodeKDL(text)
        try decoded.validate()
        return decoded
    }

    private func failure() -> POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
}

extension StoryDocument {
    package func encodeKDL() -> String {
        var lines: [String] = []
        for pattern in patterns {
            let head = "pattern \(Self.kdlQuote(pattern.id)) name=\(Self.kdlQuote(pattern.name)) track=\(Self.kdlTrack(pattern.trackIndex)) beats=\(Self.kdlNumber(pattern.lengthBeats)) {"
            lines.append(head)
            switch pattern.kind {
            case let .midi(notes):
                if notes.isEmpty {
                    lines.append("    midi")
                } else {
                    lines.append("    midi {")
                    for n in notes {
                        lines.append("        note beat=\(Self.kdlNumber(n.beat)) duration=\(Self.kdlNumber(n.durationBeats)) note=\(n.note) velocity=\(n.velocity)")
                    }
                    lines.append("    }")
                }
            case let .parametric(rule, points):
                let ruleProps = "knob=\(rule.knob + 1) waveform=\(Self.kdlQuote(rule.waveform.rawValue)) cycles=\(Self.kdlNumber(rule.cyclesPerPattern)) min=\(Self.kdlNumber(rule.minValue)) max=\(Self.kdlNumber(rule.maxValue)) phase=\(Self.kdlNumber(rule.phase)) skew=\(Self.kdlNumber(rule.skew)) steps=\(rule.steps)"
                if points.isEmpty {
                    lines.append("    parametric \(ruleProps)")
                } else {
                    lines.append("    parametric \(ruleProps) {")
                    for p in points {
                        lines.append("        point beat=\(Self.kdlNumber(p.beat)) value=\(Self.kdlNumber(p.value))")
                    }
                    lines.append("    }")
                }
            case let .rawAudio(clip):
                var props = "duration=\(Self.kdlNumber(clip.durationSeconds))"
                if let path = clip.filePath {
                    props = "path=\(Self.kdlQuote(path)) " + props
                }
                if clip.peaks.isEmpty {
                    lines.append("    raw-audio \(props)")
                } else {
                    lines.append("    raw-audio \(props) {")
                    for peak in clip.peaks {
                        lines.append("        peak \(Self.kdlNumber(peak))")
                    }
                    lines.append("    }")
                }
            }
            lines.append("}")
        }
        lines.append("story {")
        for step in steps {
            lines.append("    step \(Self.kdlQuote(step.id)) pattern=\(Self.kdlQuote(step.patternID))")
        }
        for region in overrides {
            lines.append("    override \(Self.kdlQuote(region.id)) start-beat=\(Self.kdlNumber(region.startBeat)) beats=\(Self.kdlNumber(region.lengthBeats)) pattern=\(Self.kdlQuote(region.overridePatternID)) mode=\(Self.kdlQuote(region.mode.rawValue))")
        }
        lines.append("}")
        return lines.joined(separator: "\n") + "\n"
    }

    package static func decodeKDL(_ text: String) throws -> StoryDocument {
        let nodes = try KDLNode.parseDocument(text)
        var patterns: [Pattern] = []
        var steps: [StoryStep] = []
        var overrides: [StoryOverride] = []
        var sawStory = false

        for node in nodes {
            switch node.name {
            case "pattern":
                guard let id = node.args.first,
                      let name = node.props["name"],
                      let track = node.props["track"].flatMap(Self.decodeKDLTrack),
                      let beats = node.props["beats"].flatMap(Double.init),
                      node.children.count == 1,
                      let kindNode = node.children.first else {
                    throw StoryCLI.Error("Invalid pattern node in story.kdl.")
                }
                let kind: PatternKind
                switch kindNode.name {
                case "midi":
                    var notes: [MIDINoteEvent] = []
                    for child in kindNode.children {
                        guard child.name == "note",
                              let beat = child.props["beat"].flatMap(Double.init),
                              let duration = child.props["duration"].flatMap(Double.init),
                              let note = child.props["note"].flatMap(UInt8.init),
                              let velocity = child.props["velocity"].flatMap(UInt8.init) else {
                            throw StoryCLI.Error("Invalid midi note node in pattern \(id).")
                        }
                        notes.append(MIDINoteEvent(beat: beat, durationBeats: duration, note: note, velocity: velocity))
                    }
                    kind = .midi(notes: notes)
                case "parametric":
                    guard let knob1 = kindNode.props["knob"].flatMap(Int.init),
                          let waveRaw = kindNode.props["waveform"],
                          let waveform = ParametricWaveform(rawValue: waveRaw),
                          let cycles = kindNode.props["cycles"].flatMap(Double.init),
                          let minValue = kindNode.props["min"].flatMap(Float.init),
                          let maxValue = kindNode.props["max"].flatMap(Float.init),
                          let phase = kindNode.props["phase"].flatMap(Double.init),
                          let skew = kindNode.props["skew"].flatMap(Double.init),
                          let stepsCount = kindNode.props["steps"].flatMap(Int.init) else {
                        throw StoryCLI.Error("Invalid parametric rule in pattern \(id).")
                    }
                    var points: [ParametricPoint] = []
                    for child in kindNode.children {
                        guard child.name == "point",
                              let beat = child.props["beat"].flatMap(Double.init),
                              let value = child.props["value"].flatMap(Float.init) else {
                            throw StoryCLI.Error("Invalid parametric point in pattern \(id).")
                        }
                        points.append(ParametricPoint(beat: beat, value: value))
                    }
                    let rule = ParametricRule(
                        knob: knob1 - 1, waveform: waveform, cyclesPerPattern: cycles,
                        minValue: minValue, maxValue: maxValue, phase: phase, skew: skew, steps: stepsCount)
                    kind = .parametric(rule: rule, points: points)
                case "raw-audio":
                    guard let duration = kindNode.props["duration"].flatMap(Double.init) else {
                        throw StoryCLI.Error("Invalid raw-audio node in pattern \(id).")
                    }
                    let path = kindNode.props["path"]
                    var peaks: [Float] = []
                    for child in kindNode.children {
                        guard child.name == "peak",
                              let value = child.args.first.flatMap(Float.init) else {
                            throw StoryCLI.Error("Invalid audio peak in pattern \(id).")
                        }
                        peaks.append(value)
                    }
                    kind = .rawAudio(clip: RawAudioClip(filePath: path, durationSeconds: duration, peaks: peaks))
                default:
                    throw StoryCLI.Error("Unknown pattern kind \(kindNode.name) in pattern \(id).")
                }
                patterns.append(Pattern(id: id, name: name, trackIndex: track, lengthBeats: beats, kind: kind))
            case "story":
                sawStory = true
                for child in node.children {
                    switch child.name {
                    case "step":
                        guard let id = child.args.first,
                              let patternID = child.props["pattern"] else {
                            throw StoryCLI.Error("Invalid story step node in story.kdl.")
                        }
                        steps.append(StoryStep(id: id, patternID: patternID))
                    case "override":
                        guard let id = child.args.first,
                              let startBeat = child.props["start-beat"].flatMap(Double.init),
                              let lengthBeats = child.props["beats"].flatMap(Double.init),
                              let patternID = child.props["pattern"],
                              let modeRaw = child.props["mode"],
                              let mode = OverrideMode(rawValue: modeRaw) else {
                            throw StoryCLI.Error("Invalid story override node in story.kdl.")
                        }
                        overrides.append(StoryOverride(
                            id: id, startBeat: startBeat, lengthBeats: lengthBeats,
                            overridePatternID: patternID, mode: mode))
                    default:
                        throw StoryCLI.Error("Unknown node \(child.name) inside story block.")
                    }
                }
            default:
                throw StoryCLI.Error("Unknown top-level node \(node.name) in story.kdl.")
            }
        }
        guard sawStory || !patterns.isEmpty else {
            throw StoryCLI.Error("story.kdl is empty.")
        }
        let doc = StoryDocument(patterns: patterns, steps: steps, overrides: overrides)
        try doc.validate()
        return doc
    }

    /// KDL の `track=`: 通常トラックは 1 始まりの番号、Drum 席は `"drum"`（既存の `1..64` はそのまま）
    private static func kdlTrack(_ index: Int) -> String {
        index == drumTrackIndex ? kdlQuote(drumTrackKDL) : String(index + 1)
    }

    static let drumTrackKDL = "drum"

    /// `track=` を 0 始まりの index へ。`"drum"` と `65` はどちらも Drum 席
    package static func decodeKDLTrack(_ raw: String) -> Int? {
        if raw == drumTrackKDL { return drumTrackIndex }
        return Int(raw).map { $0 - 1 }
    }

    private static func kdlQuote(_ string: String) -> String {
        var out = "\""
        for char in string {
            switch char {
            case "\\": out += "\\\\"
            case "\"": out += "\\\""
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            default: out.append(char)
            }
        }
        out += "\""
        return out
    }

    private static func kdlNumber(_ value: Double) -> String {
        value.truncatingRemainder(dividingBy: 1) == 0 && abs(value) < Double(Int64.max)
            ? String(Int64(value))
            : String(value)
    }

    private static func kdlNumber(_ value: Float) -> String {
        value.truncatingRemainder(dividingBy: 1) == 0 && abs(value) < Float(Int32.max)
            ? String(Int32(value))
            : String(value)
    }

    fileprivate func validate() throws {
        guard Set(patterns.map(\.id)).count == patterns.count,
              Set(steps.map(\.id)).count == steps.count,
              Set(overrides.map(\.id)).count == overrides.count else {
            throw StoryCLI.Error("Pattern, Step, and Override IDs must be unique within their lists.")
        }
        for pattern in patterns {
            guard Self.trackIndices.contains(pattern.trackIndex),
                  pattern.lengthBeats.isFinite, pattern.lengthBeats > 0 else {
                throw StoryCLI.Error("Invalid track or beat length for pattern \(pattern.id).")
            }
            switch pattern.kind {
            case let .midi(notes):
                guard notes.allSatisfy({
                    $0.beat >= 0 && $0.beat < pattern.lengthBeats && $0.durationBeats > 0
                        && ($0.beat + $0.durationBeats).isFinite && $0.note < 128 && (1...127).contains($0.velocity)
                }) else { throw StoryCLI.Error("Invalid note in pattern \(pattern.id).") }
            case let .parametric(rule, points):
                guard (0..<Self.knobCount).contains(rule.knob), rule.cyclesPerPattern > 0,
                      rule.cyclesPerPattern.isFinite, (0...1).contains(rule.minValue),
                      (rule.minValue...1).contains(rule.maxValue), (0...1).contains(rule.phase),
                      (-1...1).contains(rule.skew), (0...32).contains(rule.steps),
                      points.allSatisfy({
                          (0...pattern.lengthBeats).contains($0.beat) && (0...1).contains($0.value)
                      }) else { throw StoryCLI.Error("Invalid parametric rule or point in pattern \(pattern.id).") }
            case let .rawAudio(clip):
                guard clip.durationSeconds >= 0, clip.durationSeconds.isFinite,
                      clip.peaks.allSatisfy({ (0...1).contains($0) }) else {
                    throw StoryCLI.Error("Invalid audio clip in pattern \(pattern.id).")
                }
            }
        }
        let lengths = Dictionary(uniqueKeysWithValues: patterns.map { ($0.id, $0.lengthBeats) })
        var storyLength = 0.0
        for step in steps {
            guard let length = lengths[step.patternID] else {
                throw StoryCLI.Error("Unknown pattern \(step.patternID).")
            }
            storyLength += length
        }
        guard storyLength.isFinite, overrides.allSatisfy({
            lengths[$0.overridePatternID] != nil && $0.startBeat >= 0
                && $0.lengthBeats > 0 && ($0.startBeat + $0.lengthBeats).isFinite
        }) else { throw StoryCLI.Error("Invalid Story length, override range or pattern reference.") }
    }
}

private struct KDLNode {
    var name: String
    var args: [String] = []
    var props: [String: String] = [:]
    var children: [KDLNode] = []

    static func parseDocument(_ text: String) throws -> [KDLNode] {
        var rootStack: [[KDLNode]] = [[]]
        var pendingStack: [KDLNode] = []

        for rawLine in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let tokens = try tokenize(String(rawLine))
            guard !tokens.isEmpty else { continue }
            if tokens == ["}"] {
                guard let finished = pendingStack.popLast(), rootStack.count > 1 else {
                    throw StoryCLI.Error("Unexpected closing brace in story.kdl.")
                }
                let children = rootStack.removeLast()
                var node = finished
                node.children = children
                rootStack[rootStack.count - 1].append(node)
                continue
            }
            var slice = tokens[...]
            var opensBlock = false
            if slice.last == "{" {
                opensBlock = true
                slice = slice.dropLast()
            }
            guard let name = slice.first, name != "{", name != "}" else {
                throw StoryCLI.Error("Malformed node in story.kdl.")
            }
            var node = KDLNode(name: name)
            for item in slice.dropFirst() {
                if let eq = item.firstIndex(of: "="), eq != item.startIndex {
                    let key = String(item[..<eq])
                    let value = String(item[item.index(after: eq)...])
                    node.props[key] = value
                } else {
                    node.args.append(item)
                }
            }
            if opensBlock {
                pendingStack.append(node)
                rootStack.append([])
            } else {
                rootStack[rootStack.count - 1].append(node)
            }
        }
        guard pendingStack.isEmpty, rootStack.count == 1 else {
            throw StoryCLI.Error("Unclosed block in story.kdl.")
        }
        return rootStack[0]
    }

    private static func tokenize(_ line: String) throws -> [String] {
        var tokens: [String] = []
        var current = ""
        var inQuotes = false
        var iterator = line.makeIterator()
        var previousSlash = false

        while let ch = iterator.next() {
            if inQuotes {
                if ch == "\\" {
                    guard let escaped = iterator.next() else {
                        throw StoryCLI.Error("Unterminated escape in story.kdl.")
                    }
                    switch escaped {
                    case "\\": current.append("\\")
                    case "\"": current.append("\"")
                    case "n": current.append("\n")
                    case "r": current.append("\r")
                    case "t": current.append("\t")
                    default: current.append(escaped)
                    }
                } else if ch == "\"" {
                    inQuotes = false
                } else {
                    current.append(ch)
                }
                continue
            }
            if previousSlash {
                if ch == "/" {
                    break
                } else {
                    current.append("/")
                    previousSlash = false
                }
            }
            if ch == "/" {
                previousSlash = true
                continue
            }
            if ch == "\"" {
                inQuotes = true
                continue
            }
            if ch.isWhitespace {
                if !current.isEmpty {
                    tokens.append(current)
                    current = ""
                }
                continue
            }
            if ch == "{" || ch == "}" {
                if !current.isEmpty {
                    tokens.append(current)
                    current = ""
                }
                tokens.append(String(ch))
                continue
            }
            current.append(ch)
        }
        if previousSlash { current.append("/") }
        guard !inQuotes else {
            throw StoryCLI.Error("Unterminated string literal in story.kdl.")
        }
        if !current.isEmpty { tokens.append(current) }
        return tokens
    }
}

extension RawAudioClip {
    package static func load(_ url: URL) throws -> RawAudioClip {
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        let totalFrames = file.length
        let rate = file.processingFormat.sampleRate
        guard totalFrames > 0, rate > 0, let buffer = AVAudioPCMBuffer(
            pcmFormat: file.processingFormat, frameCapacity: 8192
        ) else { throw StoryCLI.Error("The clip contains no readable audio.") }
        var peaks = Array(repeating: Float(0), count: 128)
        var offset: AVAudioFramePosition = 0
        while offset < totalFrames {
            try file.read(into: buffer, frameCount: AVAudioFrameCount(min(8192, totalFrames - offset)))
            let count = Int(buffer.frameLength)
            guard count > 0, let channels = buffer.floatChannelData else { break }
            for frame in 0..<count {
                let bin = min(peaks.count - 1, Int(Double(offset + Int64(frame)) / Double(totalFrames) * Double(peaks.count)))
                for channel in 0..<Int(buffer.format.channelCount) {
                    let peak = abs(channels[channel][frame])
                    if peak.isFinite { peaks[bin] = max(peaks[bin], min(peak, 1)) }
                }
            }
            offset += Int64(count)
        }
        return RawAudioClip(filePath: url.standardizedFileURL.path, durationSeconds: Double(offset) / rate, peaks: peaks)
    }
}
