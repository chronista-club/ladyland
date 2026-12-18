// Action: mem_1Ci8fp2w8X3KR1aG2bWehK (Epic: mem_1Ci8fi2Qxccmv5pxCt61hn)
// club-field (namespace: club.chronista.field) の Swift クライアント入場契約とエンティティ型。
// wire 正本: club-field/schemas/field.kdl および club-unison/proto/sync.proto

import Foundation
import UnisonClient

/// ladyland.tracks slot に載せる各トラックの姿（1-64）。
struct FieldEntity: Codable, Sendable, Equatable {
    /// トラック番号（1-64）
    var id: Int
    var name: String
    /// トラックカラー "#RRGGBB"（nil = 未設定）
    var color: String?
    var selected: Bool
    /// 出音 peak 0.0-1.0
    var level: Float
}

/// 入場した club-field の名札と代（club-field `FieldInfo` 対応）。
struct ClubFieldInfo: Codable, Sendable, Equatable {
    var owner: String
    var name: String
    /// "local" | "cloud"
    var place: String
    /// 何代めか（起動時刻ミリ秒）
    var life: UInt64
}

/// `club.chronista.field` プロトコル（presence + feed）の入場ヘルパー。
enum ClubFieldProtocol {
    static let presenceChannel = "presence"
    static let feedChannel = "feed"

    private struct JoinPayload: Encodable {
        let owner: String
        let name: String
    }

    private struct RefusalProbe: Decodable {
        let error: String?
    }

    static func encodeJoinRequest(target: ClubFieldTarget) throws -> Data {
        try JSONEncoder().encode(JoinPayload(owner: target.owner, name: target.name))
    }

    static func decodeJoinReply(_ data: Data) throws -> (info: ClubFieldInfo, snapshot: Snapshot) {
        if let refusal = try? JSONDecoder().decode(RefusalProbe.self, from: data),
           let reason = refusal.error, !reason.isEmpty
        {
            throw SyncError.refused(reason)
        }
        let info: ClubFieldInfo
        do {
            info = try JSONDecoder().decode(ClubFieldInfo.self, from: data)
        } catch {
            throw UnisonError.codec("ClubFieldInfo decode 失敗: \(error)")
        }
        let snapshot = try Snapshot(jsonData: data)
        return (info, snapshot)
    }

    /// club-field に Join し、手元の自動同期 `ConnectedSlave` を組み立てる（Rust `FieldSlave::join` と同手順）。
    /// ⚠️ `Join` 応答より先にサーバから `feed` stream が開かれるため、必ず `FeedAcceptor.register` を先行させる。
    static func join(
        connection: Connection,
        target: ClubFieldTarget,
        feedPatience: Duration = UnisonSync.feedPatience
    ) async throws -> (info: ClubFieldInfo, slave: ConnectedSlave) {
        let acceptor = await FeedAcceptor.register(on: connection, channel: feedChannel)
        let presence = try await connection.openRawChannel(presenceChannel)
        do {
            let requestData = try encodeJoinRequest(target: target)
            let replyData = try await presence.requestRaw(
                method: UnisonSync.joinMethod,
                payload: requestData
            )
            let (info, snapshot) = try decodeJoinReply(replyData)
            let feed = try await acceptor.wait(timeout: feedPatience)
            let connected = ConnectedSlave.attach(
                snapshot: snapshot,
                controlChannel: presence,
                feedStream: feed
            )
            return (info, connected)
        } catch {
            await presence.close()
            throw error
        }
    }
}
