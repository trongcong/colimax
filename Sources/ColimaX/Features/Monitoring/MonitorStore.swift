import Foundation
import Observation

struct StatSample: Sendable {
    let date: Date
    let cpu: Double
    let memory: Int64
}

struct ContainerLiveStats: Sendable {
    var cpu: Double = 0
    var memory: Int64 = 0
    var memoryLimit: Int64 = 0
    var netRx: Int64 = 0
    var netTx: Int64 = 0
    var blockRead: Int64 = 0
    var blockWrite: Int64 = 0
    var history: [StatSample] = []
}

/// One row of the Monitoring table: a running container and its latest stats (nil until the first sample).
struct MonitorRow: Identifiable, Sendable {
    let container: DockerContainer
    let stats: ContainerLiveStats?

    var id: String { container.id }
    var name: String { container.name }
    // Sort keys. Containers without a sample yet sort below idle ones.
    var cpu: Double { stats?.cpu ?? -1 }
    var averageCPU: Double {
        guard let history = stats?.history, !history.isEmpty else { return -1 }
        return history.reduce(0) { $0 + $1.cpu } / Double(history.count)
    }
    var memory: Int64 { stats?.memory ?? -1 }
    var networkTotal: Int64 { stats.map { $0.netRx + $0.netTx } ?? -1 }
    var blockTotal: Int64 { stats.map { $0.blockRead + $0.blockWrite } ?? -1 }

    static let byName = KeyPathComparator(\MonitorRow.name, comparator: .localizedStandard)

    /// Rows for the running containers in `order`; equal values keep name order so rows don't swap at random.
    static func rows(_ containers: [DockerContainer], stats: [String: ContainerLiveStats],
                     order: [KeyPathComparator<MonitorRow>]) -> [MonitorRow] {
        containers.filter(\.isRunning)
            .map { MonitorRow(container: $0, stats: stats[$0.id]) }
            .sorted(using: order + [byName])
    }
}

/// Streams `/containers/{id}/stats` for every running container, only while the Monitoring screen is open.
@MainActor
@Observable
final class MonitorStore {
    static let historyLength = 90
    /// Seconds between screen updates. Samples are still collected every second, so the charts keep their detail.
    static let publishInterval = 2
    /// A container whose stream has sent nothing for this long is treated as having no data.
    static let staleAfter: TimeInterval = 10
    /// Wait before reopening a stats stream that ended or failed.
    static let reconnectDelay: Duration = .seconds(2)

    var stats: [String: ContainerLiveStats] = [:]
    var totalHistory: [StatSample] = []

    /// Latest samples, published to `stats` / `totalHistory` every `publishInterval` seconds: one screen update (and at
    /// most one re-sort) for all containers together, and none while the window can't be seen.
    @ObservationIgnored private var pending: [String: ContainerLiveStats] = [:]
    @ObservationIgnored private var pendingTotals: [StatSample] = []
    private var tasks: [String: Task<Void, Never>] = [:]
    private var aggregateTask: Task<Void, Never>?

    var totalCPU: Double { stats.values.reduce(0) { $0 + $1.cpu } }
    var totalMemory: Int64 { stats.values.reduce(0) { $0 + $1.memory } }

    /// Reconciles the open streams with the currently running containers.
    func sync(containers: [DockerContainer], client: any DockerEngine) {
        let running = Set(containers.filter(\.isRunning).map(\.id))
        for (id, task) in tasks where !running.contains(id) {
            task.cancel()
            tasks[id] = nil
            stats[id] = nil
            pending[id] = nil
        }
        for id in running where tasks[id] == nil {
            tasks[id] = Task { [weak self] in
                // Reopen the stream if it ends or fails while the container still runs; sync() cancels this
                // task once the container stops.
                while !Task.isCancelled {
                    do {
                        for try await sample in client.statsStream(id) {
                            // A sample can still arrive after sync() cancelled this task for a stopped container.
                            guard !Task.isCancelled else { return }
                            self?.record(id, sample)
                        }
                    } catch {}
                    guard !Task.isCancelled else { return }
                    self?.dropSamples(of: id) // don't keep showing the last reading as live
                    try? await Task.sleep(for: Self.reconnectDelay)
                }
            }
        }
        if aggregateTask == nil {
            aggregateTask = Task { [weak self] in
                var second = 0
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(1))
                    second += 1
                    // The first samples show up right away, then every `publishInterval` seconds.
                    let due = second % Self.publishInterval == 0 || self?.stats.isEmpty == true
                    self?.tick(publish: due && WindowVisibility.isMainWindowVisible)
                }
            }
        }
    }

    func stopAll() {
        tasks.values.forEach { $0.cancel() }
        tasks.removeAll()
        aggregateTask?.cancel()
        aggregateTask = nil
        stats.removeAll()
        pending.removeAll()
        pendingTotals.removeAll()
        totalHistory.removeAll()
    }

    func record(_ id: String, _ sample: ContainerStats) {
        var entry = pending[id] ?? ContainerLiveStats()
        entry.cpu = sample.cpuPercent
        entry.memory = sample.memoryUsed
        entry.memoryLimit = sample.memoryLimit
        entry.netRx = sample.networkRx
        entry.netTx = sample.networkTx
        entry.blockRead = sample.blockRead
        entry.blockWrite = sample.blockWrite
        entry.history.append(StatSample(date: .now, cpu: entry.cpu, memory: entry.memory))
        if entry.history.count > Self.historyLength { entry.history.removeFirst(entry.history.count - Self.historyLength) }
        pending[id] = entry
    }

    private func dropSamples(of id: String) {
        pending[id] = nil
    }

    /// Adds a point to the totals (always, so the charts have no gap) and updates the screen if `publish` is set.
    /// Containers whose last sample is older than `staleAfter` (a stream that stopped yielding without ending)
    /// are left out, so a frozen reading is not shown or summed as live.
    func tick(publish: Bool, now: Date = .now) {
        pending = pending.filter { ($0.value.history.last?.date ?? .distantPast) > now.addingTimeInterval(-Self.staleAfter) }
        guard !pending.isEmpty else {
            if publish && !stats.isEmpty { stats = [:] }
            return
        }
        pendingTotals.append(StatSample(date: .now, cpu: pending.values.reduce(0) { $0 + $1.cpu },
                                        memory: pending.values.reduce(0) { $0 + $1.memory }))
        if pendingTotals.count > Self.historyLength { pendingTotals.removeFirst(pendingTotals.count - Self.historyLength) }
        guard publish else { return }
        stats = pending
        totalHistory = pendingTotals
    }
}
