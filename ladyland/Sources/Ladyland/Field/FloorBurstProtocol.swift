import Foundation
import Network
import Security
import UnisonClient
import os

struct FloorBurstAddress: Equatable, Sendable {
    static let defaultValue = "127.0.0.1:7880"
    let host: String
    let port: UInt16

    init?(_ value: String) {
        let value = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let colon = value.lastIndex(of: ":"),
              let port = UInt16(value[value.index(after: colon)...]), port > 0 else { return nil }
        let host = value[..<colon]
        if host.hasPrefix("["), host.hasSuffix("]"), host.count > 2 {
            self.host = String(host.dropFirst().dropLast())
        } else {
            guard !host.isEmpty, !host.contains(":"), !host.contains(where: \.isWhitespace) else {
                return nil
            }
            self.host = String(host)
        }
        self.port = port
    }

    var unison: Endpoint { .host(host, port: port) }
}

struct FloorBurstControlChannel: StreamChannelMeta {
    static let name = "burst.control"
    struct Event: Decodable, Sendable {}
}

struct FloorBurstTimeline: UnisonRequest {
    static let method = "SetTimeline"
    static let defaultBPM: Double = 120

    struct Tempo: Encodable, Sendable {
        let microsPerBeat: Int64
        enum CodingKeys: String, CodingKey { case microsPerBeat = "micros_per_beat" }
    }

    let tempo: Tempo
    let beatOrigin: Int64 = 0
    let timeOriginUs: Int64

    enum CodingKeys: String, CodingKey {
        case tempo
        case beatOrigin = "beat_origin"
        case timeOriginUs = "time_origin_us"
    }

    init(bpm: Double?, timeOriginUs: Int64) {
        let defaultPeriod = Int64(60_000_000 / Self.defaultBPM)
        let period = Int64(exactly: (60_000_000 / (bpm ?? Self.defaultBPM)).rounded())
        tempo = Tempo(microsPerBeat: period.flatMap { $0 > 0 ? $0 : nil } ?? defaultPeriod)
        self.timeOriginUs = timeOriginUs
    }

    func beats(at timeUs: Int64) -> Int64 {
        let delta = Int128(timeUs) - Int128(timeOriginUs)
        return Int64(clamping: delta * 1_000_000 / Int128(tempo.microsPerBeat))
    }

    struct Response: Decodable, Sendable { let ok: Bool }
}

struct FloorBurstFeed<Value: Codable & Sendable>: UnisonRequest {
    static var method: String { "FeedState" }
    let slot: String
    let atTimeUs: Int64
    let value: Value

    enum CodingKeys: String, CodingKey {
        case slot, value
        case atTimeUs = "at_time_us"
    }

    struct Response: Decodable, Sendable {
        let entry: Entry

        struct Entry: Decodable, Sendable {
            let atTimeUs: Int64
            let value: Value

            enum CodingKeys: String, CodingKey {
                case atTimeUs = "at_time_us"
                case value
            }
        }
    }
}

struct FloorBurstEnergy: Codable, Sendable {
    struct Track: Codable, Sendable {
        let track: Int
        let name: String
        let level: Double
        let color: String?
    }

    let rms: Double
    let peak: Double
    let selectedTrack: Int
    let activeTracks: [Track]

    enum CodingKeys: String, CodingKey {
        case rms, peak
        case selectedTrack = "selected_track"
        case activeTracks = "active_tracks"
    }
}

struct FloorBurstPulse: Codable, Equatable, Sendable {
    let bpm: Double?
    let playing: Bool
    let storyBeat: Double?

    enum CodingKeys: String, CodingKey {
        case bpm, playing
        case storyBeat = "story_beat"
    }
}

struct FloorBurstCue: Codable, Equatable, Sendable {
    let kind: String
    let label: String
}

enum FloorBurstConnectionError: Error {
    case disconnected, timeout, rejected, invalidFrame
}

/// The SDK handles JSON control. Its public StreamChannel has no Raw API, so this
/// connection opens just the audio ingest stream with Unison's fixed open envelope.
final class FloorBurstRawAudioStream: Sendable {
    private let group: NWConnectionGroup
    private let stream: NWConnection

    private init(group: NWConnectionGroup, stream: NWConnection) {
        self.group = group
        self.stream = stream
    }

    deinit { close() }

    static func open(_ address: FloorBurstAddress) async throws -> FloorBurstRawAudioStream {
        guard let port = NWEndpoint.Port(rawValue: address.port) else {
            throw FloorBurstConnectionError.disconnected
        }
        let queue = DispatchQueue(label: "club.chronista.ladyland.floor-burst.quic")
        let quic = NWProtocolQUIC.Options(alpn: ["unison"])
        sec_protocol_options_set_verify_block(quic.securityProtocolOptions, { _, _, complete in
            complete(true)
        }, queue)
        let endpoint = NWEndpoint.hostPort(host: NWEndpoint.Host(address.host), port: port)
        let group = NWConnectionGroup(with: NWMultiplexGroup(to: endpoint), using: NWParameters(quic: quic))
        group.newConnectionHandler = { $0.cancel() }  // This connection has no server-initiated channels.

        do {
            try await withTaskCancellationHandler {
                try await ready(on: queue) { complete in
                    group.stateUpdateHandler = { state in
                        switch state {
                        case .ready: complete(.success(()))
                        case .failed(let error): complete(.failure(error))
                        case .cancelled: complete(.failure(FloorBurstConnectionError.disconnected))
                        default: break
                        }
                    }
                    group.start(queue: queue)
                }
            } onCancel: { group.cancel() }

            guard let stream = NWConnection(from: group) else {
                throw FloorBurstConnectionError.disconnected
            }
            let raw = FloorBurstRawAudioStream(group: group, stream: stream)
            try await withTaskCancellationHandler {
                try await ready(on: queue) { complete in
                    stream.stateUpdateHandler = { state in
                        switch state {
                        case .ready: complete(.success(()))
                        case .failed(let error): complete(.failure(error))
                        case .cancelled: complete(.failure(FloorBurstConnectionError.disconnected))
                        default: break
                        }
                    }
                    stream.start(queue: queue)
                }
            } onCancel: { stream.cancel() }

            try await raw.sendFrame(Self.openFrame)
            try await floorBurstTimeout(.seconds(2)) {
                let prefix = try await raw.receive(exactly: 4)
                let length = Int(prefix.withUnsafeBytes { UInt32(bigEndian: $0.loadUnaligned(as: UInt32.self)) })
                guard (6...1_024).contains(length) else { throw FloorBurstConnectionError.invalidFrame }
                let body = try await raw.receive(exactly: length)
                guard Self.acceptsOpenAck(body) else { throw FloorBurstConnectionError.rejected }
            }
            try Task.checkCancellation()
            return raw
        } catch {
            group.cancel()
            throw error
        }
    }

    func close() {
        stream.cancel()
        group.cancel()
    }

    func send(_ chunkBytes: Data) async throws {
        try await sendFrame(Self.frame(tag: 1, payload: chunkBytes))
    }

    func receiveAck() async throws {
        try await floorBurstTimeout(.seconds(2)) {
            let ack = try await self.receive(exactly: 6)
            guard ack == Data([0, 0, 0, 2, 1, 1]) else { throw FloorBurstConnectionError.invalidFrame }
        }
    }

    private func sendFrame(_ bytes: Data) async throws {
        try await floorBurstTimeout(.seconds(2)) {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    self.stream.send(content: bytes, completion: .contentProcessed { error in
                        if let error { continuation.resume(throwing: error) }
                        else { continuation.resume() }
                    })
                }
            } onCancel: { self.stream.cancel() }
        }
    }

    private func receive(exactly count: Int) async throws -> Data {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                stream.receive(minimumIncompleteLength: count, maximumLength: count) { data, _, _, error in
                    if let error { continuation.resume(throwing: error) }
                    else if let data, data.count == count { continuation.resume(returning: data) }
                    else { continuation.resume(throwing: FloorBurstConnectionError.disconnected) }
                }
            }
        } onCancel: { self.stream.cancel() }
    }

    private static func ready(
        on queue: DispatchQueue, start: (@escaping @Sendable (Result<Void, Error>) -> Void) -> Void
    ) async throws {
        try await withCheckedThrowingContinuation { continuation in
            let completed = OSAllocatedUnfairLock(initialState: false)
            let complete: @Sendable (Result<Void, Error>) -> Void = { result in
                let first = completed.withLock { completed in
                    guard !completed else { return false }
                    completed = true
                    return true
                }
                if first { continuation.resume(with: result) }
            }
            start(complete)
            queue.asyncAfter(deadline: .now() + 3) {
                complete(.failure(FloorBurstConnectionError.timeout))
            }
        }
    }

    // Types and field numbers come from Unison protocol.proto. The open is an
    // uncompressed proto3 Request with id = 1 and JSON payload {}.
    static let openFrame: Data = {
        let method = Array("__channel:burst.audio.ingest".utf8)
        var message = Data([0x08, 1, 0x12, UInt8(method.count)])
        message.append(contentsOf: method)
        message.append(contentsOf: [0x22, 2, 0x7b, 0x7d])

        let header: [UInt8] = [0x08, 1, 0x20, UInt8(message.count)]
        var packet = Data([0, 0, 0, UInt8(header.count)])
        packet.append(contentsOf: header)
        packet.append(message)
        return frame(tag: 0, payload: packet)
    }()

    static func acceptsOpenAck(_ body: Data) -> Bool {
        guard body.count > 5, body.first == 0 else { return false }
        let headerLength = Int(body.withUnsafeBytes {
            UInt32(bigEndian: $0.loadUnaligned(fromByteOffset: 1, as: UInt32.self))
        })
        guard headerLength > 0, headerLength <= body.count - 5 else { return false }
        // Small, canonical uncompressed response from write_channel_ack in Unison.
        // Skip the outer PacketHeader, whose metadata (e.g. timestamp) can vary.
        let method = Array("__channel_ack".utf8)
        let response: [UInt8] = [0x08, 1, 0x12, UInt8(method.count)] + method
            + [0x18, 1, 0x22, 2, 0x7b, 0x7d]
        return body.dropFirst(5 + headerLength).elementsEqual(response)
    }

    static func frame(tag: UInt8, payload: Data) -> Data {
        var bytes = Data(capacity: 5 + payload.count)
        bytes.appendInteger(UInt32(1 + payload.count).bigEndian)
        bytes.append(tag)
        bytes.append(payload)
        return bytes
    }
}

func floorBurstTimeout<T: Sendable>(
    _ duration: Duration, operation: @escaping @Sendable () async throws -> T
) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask(operation: operation)
        group.addTask {
            try await Task.sleep(for: duration)
            throw FloorBurstConnectionError.timeout
        }
        defer { group.cancelAll() }
        guard let value = try await group.next() else { throw CancellationError() }
        return value
    }
}

extension Data {
    mutating func appendInteger<T: FixedWidthInteger>(_ value: T) {
        Swift.withUnsafeBytes(of: value) { append(contentsOf: $0) }
    }
}
