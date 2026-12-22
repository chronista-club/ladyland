// Action: mem_1Ci8fp2w8X3KR1aG2bWehK (Epic: mem_1Ci8fi2Qxccmv5pxCt61hn)
// club-field への純粋な Slave 参加（design/07）。
//
// 常駐 club-field は外部プロセスに分離し、Ladyland は `ConnectedSlave` で同じ Field
// （既定 `[::1]:7879`、入場先は明示指定または presence.List で検出）に入る。
// Ladyland が書くのは `sound.{guitar,bass,drums,kbd}` の 4 ステム・`.pulse`・`.cue` だけ（変化した slot だけを `Set`）。
// 同じ Field に入った DarkNight（`vision.camera` / `vision.light`）や lnx の slot 更新は `remoteSlots` に自動合流し、
// `ssot` でデコード済みの投影として UI に渡す。
// club-field が未起動でも Ladyland の音には一切影響せず、5 秒間隔で静かに再試行する。

import Foundation
import UnisonClient

@MainActor
final class FieldLink: ObservableObject {
    struct Supply: Sendable {
        var stems: [BandPart: ClubFieldSoundStemPayload]
        var pulse: FloorBurstPulse
    }

    @Published private(set) var connected = false
    @Published private(set) var fieldInfo: ClubFieldInfo?
    @Published private var lastJoinedTarget: ClubFieldTarget?
    /// 手元の Slave に合流した全 slot の最新状態（DarkNight の `camera` / `ceiling` / `floor` 等もここに入る）。
    @Published private(set) var remoteSlots: [String: SlotState] = [:]

    /// Field SSOT の投影（Compose の Vision ノード・FIELD ノードが読む）
    var ssot: ClubFieldSSOTSnapshot { ClubFieldSSOTSnapshot.extract(from: remoteSlots) }

    let config: ClubFieldConfig
    var effectiveTarget: ClubFieldTarget { lastJoinedTarget ?? config.target }

    private var supply: (() -> Supply)?
    private var runner: Task<Void, Never>?
    private var activeSlave: Slave?
    private var planner = ClubFieldOutboundPlanner()
    private var loggedUnreachable = false

    init(config: ClubFieldConfig = ClubFieldConfig.resolve()) {
        self.config = config
    }

    func recordJoinedField(_ info: ClubFieldInfo) {
        fieldInfo = info
        lastJoinedTarget = ClubFieldTarget(owner: info.owner, name: info.name)
    }

    /// 4 ステム・Pulse を供給して club-field 同期を開始する。
    func startSupply(_ supply: @escaping () -> Supply) {
        guard config.enabled else {
            NSLog("field: 切ってある（LADYLAND_FIELD=0）")
            return
        }
        runner?.cancel()
        runner = nil
        activeSlave = nil
        self.supply = supply
        runner = Task { [weak self] in
            while let self, !Task.isCancelled {
                await self.session()
                self.activeSlave = nil
                self.connected = false
                self.fieldInfo = nil
                self.remoteSlots = [:]
                if Task.isCancelled { break }
                try? await Task.sleep(for: .seconds(5))
            }
        }
    }

    /// 接続を閉じて Field から退室し、QUIC close 完了まで待機する。
    func stop() async {
        let task = runner
        runner?.cancel()
        runner = nil
        activeSlave = nil
        await task?.value
        connected = false
        fieldInfo = nil
        remoteSlots = [:]
    }

    /// 演者の離散 Cue（Drop / Break / Blackout / Downbeat）を接続中の Field へ即時送出する。
    /// 未接続時の過去 Cue は溜め込まず破棄し、再接続後に古い Cue が誤発火するのを防ぐ。
    /// `seq` は Field 上の最新 `.cue`（他ピアが書いたものを含む）を必ず追い越す。
    func sendCue(_ kind: String, label: String? = nil) {
        guard config.enabled, connected, let slave = activeSlave else { return }
        let item = planner.planCue(kind: kind, label: label, remoteSeq: ssot.cue?.seq)
        Task {
            _ = try? await Self.timeout(seconds: 2) {
                try await slave.setBytes(item.slot, item.json)
            }
        }
    }

    private func session() async {
        var connection: Connection?
        var connectedSlave: ConnectedSlave?
        var watchTask: Task<Void, Never>?

        do {
            let conn = try await Self.timeout(seconds: 5) { [address = config.address] in
                try await UnisonClient.connect(to: address.unison, trust: .skipVerify)
            }
            connection = conn

            let (info, joinedSlave) = try await Self.timeout(seconds: 5) { [target = config.explicitTarget] in
                try await ClubFieldProtocol.join(connection: conn, target: target)
            }
            connectedSlave = joinedSlave

            let slave = joinedSlave.slave
            let initialSnapshot = await slave.snapshot()
            planner.reset()
            activeSlave = slave
            recordJoinedField(info)
            remoteSlots = initialSnapshot.slots
            connected = true
            loggedUnreachable = false
            NSLog(
                "field: club-field 接続（%@ @ %@:%d, life=%llu）",
                effectiveTarget.canonical,
                config.address.host,
                Int(config.address.port),
                info.life
            )

            // 裏で Slave の変動通知（他メンバーからの Set 含む）を remoteSlots へ反映し続ける
            let watcher = Task { @MainActor [weak self] in
                while !Task.isCancelled, let updates = await slave.changed() {
                    guard let self else { break }
                    for update in updates {
                        self.remoteSlots[update.slot] = SlotState(rev: update.rev, payload: update.payload)
                    }
                }
            }
            watchTask = watcher

            while !Task.isCancelled {
                if await slave.isClosed {
                    throw SyncError.closed
                }
                if let current = supply?() {
                    let outbound = planner.plan(stems: current.stems, pulse: current.pulse)
                    for item in outbound {
                        _ = try await Self.timeout(seconds: 3) {
                            try await slave.setBytes(item.slot, item.json)
                        }
                    }
                }
                try await Task.sleep(for: .milliseconds(100))
            }
        } catch is CancellationError {
            // stop() による正常終了
        } catch {
            if connected {
                NSLog("field: 切断 — 再接続へ（%@）", String(describing: error))
            } else if !loggedUnreachable {
                NSLog(
                    "field: club-field（%@ @ %@:%d）に届かない — 5 秒ごとに静かに再試行（%@）",
                    config.target.canonical,
                    config.address.host,
                    Int(config.address.port),
                    String(describing: error)
                )
                loggedUnreachable = true
            }
        }

        // ⚠️ 非構造化 Task の defer にしない: stop() が返る前に必ず順序通り退室・切断を完了させる
        watchTask?.cancel()
        if let connectedSlave {
            await connectedSlave.leave()
        }
        if let connection {
            await connection.disconnect()
        }
    }

    private static func timeout<T: Sendable>(
        seconds: Double,
        _ operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await operation() }
            group.addTask {
                try await Task.sleep(for: .seconds(seconds))
                throw UnisonError.timeout
            }
            guard let first = try await group.next() else { throw UnisonError.timeout }
            group.cancelAll()
            return first
        }
    }
}
