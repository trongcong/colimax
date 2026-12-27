import XCTest
#if SWIFT_PACKAGE
@testable import ColimaX
#endif

@MainActor
final class MonitorRowTests: XCTestCase {
    private func container(_ name: String, state: String = "running") throws -> DockerContainer {
        let json = #"{"Id":"\#(name)","Names":["/\#(name)"],"Image":"i","ImageID":"sha256:i","Command":"","Created":1,"State":"\#(state)","Status":"","Ports":[],"Labels":{},"Mounts":[]}"#
        return try JSONDecoder().decode(DockerContainer.self, from: Data(json.utf8))
    }

    private func names(_ order: KeyPathComparator<MonitorRow>) throws -> [String] {
        let containers = try [container("web10"), container("db"), container("web2"), container("new"), container("off", state: "exited")]
        let stats = [
            "web10": ContainerLiveStats(cpu: 5, memory: 100, netRx: 1, netTx: 1, blockRead: 9),
            "db": ContainerLiveStats(cpu: 40, memory: 900, netRx: 5, blockWrite: 50),
            "web2": ContainerLiveStats(cpu: 5, memory: 300, netTx: 70),
        ]
        return MonitorRow.rows(containers, stats: stats, order: [order]).map(\.name)
    }

    func testSortsByEachColumn() throws {
        XCTAssertEqual(try names(MonitorRow.byName), ["db", "new", "web2", "web10"], "natural name order, stopped containers left out")
        // Equal CPU falls back to name order; a container without a sample comes last.
        XCTAssertEqual(try names(KeyPathComparator(\.cpu, order: .reverse)), ["db", "web2", "web10", "new"])
        XCTAssertEqual(try names(KeyPathComparator(\.cpu)), ["new", "web2", "web10", "db"])
        XCTAssertEqual(try names(KeyPathComparator(\.memory, order: .reverse)), ["db", "web2", "web10", "new"])
        XCTAssertEqual(try names(KeyPathComparator(\.networkTotal, order: .reverse)), ["web2", "db", "web10", "new"])
        XCTAssertEqual(try names(KeyPathComparator(\.blockTotal, order: .reverse)), ["db", "web10", "web2", "new"])
    }

    /// CPU trend sorts by the average over the history, not by the latest sample or the sum.
    func testSortsByAverageCPU() throws {
        func stats(latest: Double, history: [Double]) -> ContainerLiveStats {
            ContainerLiveStats(cpu: latest, history: history.map { StatSample(date: .now, cpu: $0, memory: 0) })
        }
        let containers = try [container("a"), container("b"), container("c"), container("new")]
        let samples = [
            // By latest sample: a, c, b. By sum: c (140), b (130), a (100). By average: b (43.3), a (33.3), c (20).
            "a": stats(latest: 90, history: [5, 5, 90]),
            "b": stats(latest: 10, history: [50, 70, 10]),
            "c": stats(latest: 20, history: Array(repeating: 20, count: 7)),
        ]
        let order = MonitorRow.rows(containers, stats: samples, order: [KeyPathComparator(\.averageCPU, order: .reverse)])
        XCTAssertEqual(order.map(\.name), ["b", "a", "c", "new"])
    }

    func testStaleSamplesAreDropped() throws {
        let json = #"{"cpu_stats":{"cpu_usage":{"total_usage":1}},"precpu_stats":{"cpu_usage":{"total_usage":0}},"memory_stats":{"usage":10,"limit":100}}"#
        let sample = try JSONDecoder().decode(ContainerStats.self, from: Data(json.utf8))
        let monitor = MonitorStore()
        monitor.record("a", sample)
        monitor.tick(publish: true)
        XCTAssertEqual(monitor.stats.count, 1)
        // The stream went quiet: past `staleAfter` the frozen reading is neither shown nor summed.
        monitor.tick(publish: true, now: .now.addingTimeInterval(MonitorStore.staleAfter + 1))
        XCTAssertTrue(monitor.stats.isEmpty)
        XCTAssertEqual(monitor.totalMemory, 0)
        XCTAssertEqual(monitor.totalHistory.count, 1, "no point is added for a frozen reading")
    }

    func testSamplesArePublishedTogether() throws {
        let json = #"{"cpu_stats":{"cpu_usage":{"total_usage":1}},"precpu_stats":{"cpu_usage":{"total_usage":0}},"memory_stats":{"usage":10,"limit":100}}"#
        let sample = try JSONDecoder().decode(ContainerStats.self, from: Data(json.utf8))
        let monitor = MonitorStore()
        monitor.record("a", sample)
        monitor.record("b", sample)
        monitor.tick(publish: false)
        XCTAssertTrue(monitor.stats.isEmpty, "nothing is shown while the window is hidden")
        XCTAssertTrue(monitor.totalHistory.isEmpty)
        monitor.tick(publish: true)
        XCTAssertEqual(monitor.stats.count, 2)
        XCTAssertEqual(monitor.totalMemory, 20)
        XCTAssertEqual(monitor.totalHistory.count, 2, "totals collected while hidden are kept")
    }

    func testAxisTicks() {
        XCTAssertEqual(LiveChart.ticks(upTo: 0), [0, 1])
        XCTAssertEqual(LiveChart.ticks(upTo: 38.6), [0, 10, 20, 30, 40])
        XCTAssertEqual(LiveChart.ticks(upTo: 4331), [0, 2000, 4000, 6000])
        XCTAssertEqual(LiveChart.ticks(upTo: 0.3).last ?? 0, 0.3, accuracy: 0.0001)
        for maximum in [0.07, 1, 9.9, 100, 101, 777, 12_345] {
            let ticks = LiveChart.ticks(upTo: maximum)
            XCTAssertGreaterThanOrEqual(ticks.last ?? 0, maximum * 0.9999)
            XCTAssertTrue((3...5).contains(ticks.count), "\(maximum): \(ticks)")
        }
    }

    func testSampleLineFitsItsRect() {
        let rect = CGRect(x: 0, y: 0, width: 100, height: 20)
        let bounds = SampleLine(values: [0, 5, 20], top: 10).path(in: rect).boundingRect
        XCTAssertEqual(bounds, rect, "values above the top are clamped")
        XCTAssertTrue(SampleLine(values: [1], top: 10).path(in: rect).isEmpty)
    }
}
