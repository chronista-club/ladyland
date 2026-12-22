// Action: mem_1Ci8fp2w8X3KR1aG2bWehK (Epic: mem_1Ci8fi2Qxccmv5pxCt61hn)
// club-field (namespace: club.chronista.field) の Swift クライアント入場契約。
// wire 正本: club-field/schemas/field.kdl および club-unison/proto/sync.proto

import Foundation
import UnisonClient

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
    static let listMethod = "List"

    private struct ListReply: Decodable {
        struct Entry: Decodable {
            let owner: String
            let name: String
        }

        let fields: [Entry]
        let error: String?
    }

    static func targetFromListReply(_ data: Data) -> ClubFieldTarget {
        guard let reply = try? JSONDecoder().decode(ListReply.self, from: data),
              reply.error?.isEmpty != false
        else { return .defaultStudio }

        let candidates = reply.fields.filter { !$0.name.isEmpty }
        guard let entry = candidates.first(where: { $0.owner.isEmpty }) ?? candidates.first else {
            return .defaultStudio
        }
        return ClubFieldTarget(owner: entry.owner, name: entry.name)
    }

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
        target explicitTarget: ClubFieldTarget?,
        feedPatience: Duration = UnisonSync.feedPatience
    ) async throws -> (info: ClubFieldInfo, slave: ConnectedSlave) {
        var presence = try await connection.openRawChannel(presenceChannel)
        do {
            let target: ClubFieldTarget
            if let explicitTarget {
                target = explicitTarget
            } else {
                do {
                    // Join にも時間を残せるよう、一覧には別の期限を設ける。
                    let reply = try await presence.requestRaw(
                        method: listMethod, payload: Data("{}".utf8), timeout: .seconds(2)
                    )
                    target = targetFromListReply(reply)
                } catch {
                    // 旧サーバーは未知メソッドで stream を閉じることがある。
                    await presence.close()
                    try Task.checkCancellation()
                    presence = try await connection.openRawChannel(presenceChannel)
                    target = .defaultStudio
                }
            }

            let acceptor = await FeedAcceptor.register(on: connection, channel: feedChannel)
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
