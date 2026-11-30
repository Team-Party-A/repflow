import WatchKit
import XCTest

@testable import RepFlowWatch

final class WorkoutExtrasTests: XCTestCase {
    func testWindowedHeartStatisticsAndCurve() {
        let start = Date(timeIntervalSince1970: 100)
        var samples = HeartReadings()
        for (seconds, bpm) in [(0, 90), (4, 80), (5, 140), (5, 180), (12, 110)] {
            samples.append(date: start.addingTimeInterval(Double(seconds)), bpm: Double(bpm))
        }
        let set = samples.summary(
            from: start.addingTimeInterval(4), through: start.addingTimeInterval(5))
        XCTAssertEqual(set.average, 110)
        XCTAssertEqual(set.maximum, 140)
        XCTAssertTrue(set.points.isEmpty)
        let all = samples.summary(
            from: start, through: start.addingTimeInterval(12), includeCurve: true)
        XCTAssertEqual(all.average, 105)
        XCTAssertEqual(all.points.map(\.second), [0, 5, 12])
        XCTAssertEqual(all.points.map(\.bpm), [90, 140, 110])
        XCTAssertTrue(
            samples.summary(from: start, through: start.addingTimeInterval(-1)).fields.isEmpty)
    }

    func testRestUsesSavedDeadlineAndClampsAdjustments() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let training = ManualTraining(fileURL: url)
        let start = Date()
        training.startSet(exerciseID: "dumbbell_curl", at: start)
        training.endSet(at: start)
        training.adjustReps(by: 1)
        let vitals = WorkoutVitals(average: 111, maximum: 123)
        training.saveSet(estimatedRepCount: 1, vitals: vitals, at: start)
        var rest = try XCTUnwrap(ManualTraining(fileURL: url).current?.rest)
        XCTAssertEqual(rest.remaining(at: start), 90)
        XCTAssertEqual(rest.remaining(at: start.addingTimeInterval(80)), 10)
        XCTAssertEqual(rest.remaining(at: start.addingTimeInterval(120)), 0)
        for _ in 0..<30 { rest.adjust(-15) }
        XCTAssertEqual(rest.duration, 15)
        for _ in 0..<30 { rest.adjust(15) }
        XCTAssertEqual(rest.duration, 300)
        training.adjustRest(by: 15)
        let adjusted = try XCTUnwrap(training.current?.rest)
        training.deliverRestAlert(for: adjusted, at: adjusted.deadline.addingTimeInterval(-10))
        XCTAssertEqual(ManualTraining(fileURL: url).current?.rest?.duration, 105)
        XCTAssertEqual(ManualTraining(fileURL: url).current?.rest?.warned, true)
        training.clearRest()
        XCTAssertNil(training.current?.rest)
        let set = try XCTUnwrap(training.current?.sets.first?.message)
        let fields = try XCTUnwrap(
            JSONSerialization.jsonObject(with: set.payload) as? [String: Any])
        XCTAssertEqual(fields["avg_heart_rate_bpm"] as? Int, 111)
        XCTAssertEqual(fields["max_heart_rate_bpm"] as? Int, 123)
        XCTAssertNil(fields["heart_rate_series"])
        training.finishWorkout(
            at: start.addingTimeInterval(90),
            vitals: .init(average: 120, maximum: 140, kcal: 9, points: [.init(second: 5, bpm: 123)])
        )
        let end = try XCTUnwrap(training.current?.endMessage)
        let ended = try XCTUnwrap(JSONSerialization.jsonObject(with: end.payload) as? [String: Any])
        XCTAssertEqual(ended["active_energy_kcal"] as? Int, 9)
        XCTAssertEqual(ended["heart_rate_series"] as? [[Int]], [[5, 123]])
    }

    @MainActor func testRestAlertsFireTwiceOnEachCrossingAfterExtension() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        var alerts: [WKHapticType] = []
        let secondTap = expectation(description: "第二下轻触")
        let repeatedPair = expectation(description: "加时后再次双击")
        let training = ManualTraining(
            fileURL: url,
            playRestAlert: { type in
                alerts.append(type)
                if alerts.count == 2 { secondTap.fulfill() }
                if alerts.count == 4 { repeatedPair.fulfill() }
            })
        let start = Date()
        training.startSet(exerciseID: "dumbbell_curl", at: start)
        training.endSet(at: start)
        training.adjustReps(by: 1)
        training.saveSet(at: start)
        let initial = try XCTUnwrap(training.current?.rest)
        training.adjustRest(by: -15)
        let adjusted = try XCTUnwrap(training.current?.rest)
        training.deliverRestAlert(for: initial, at: initial.deadline)
        training.deliverRestAlert(for: adjusted, at: adjusted.deadline.addingTimeInterval(-11))
        XCTAssertTrue(alerts.isEmpty)
        training.deliverRestAlert(for: adjusted, at: adjusted.deadline.addingTimeInterval(-10))
        training.deliverRestAlert(for: adjusted, at: adjusted.deadline.addingTimeInterval(-9))
        XCTAssertEqual(alerts, [.click])
        training.adjustRest(by: 15)
        let extended = try XCTUnwrap(training.current?.rest)
        XCTAssertFalse(extended.warned)
        await fulfillment(of: [secondTap], timeout: 3)
        XCTAssertEqual(alerts, [.click, .click])
        training.deliverRestAlert(for: adjusted, at: adjusted.deadline)
        training.deliverRestAlert(for: extended, at: extended.deadline.addingTimeInterval(-11))
        XCTAssertEqual(alerts.count, 2)
        training.deliverRestAlert(for: extended, at: extended.deadline.addingTimeInterval(-10))
        await fulfillment(of: [repeatedPair], timeout: 3)
        let restored = ManualTraining(fileURL: url, playRestAlert: { alerts.append($0) })
        let warned = try XCTUnwrap(restored.current?.rest)
        restored.deliverRestAlert(for: warned, at: warned.deadline.addingTimeInterval(-2))
        XCTAssertEqual(alerts, [.click, .click, .click, .click])
        restored.deliverRestAlert(for: warned, at: warned.deadline)
        restored.deliverRestAlert(for: warned, at: warned.deadline)
        XCTAssertEqual(alerts, [.click, .click, .click, .click, .notification])
        XCTAssertNil(restored.current?.rest)
    }

    @MainActor func testReplayUsesSampleDeadlinesFinishesAndCanBeCancelled() async throws {
        let replay = CurlReplaySource()
        var times: [Double] = []
        let id = UUID()
        let sampling = CurlSampling()
        sampling.reset(for: id)
        try await replay.play(
            waitUntil: { times.append($0) }, consume: { sampling.append($0, for: id) })
        sampling.stop()
        XCTAssertEqual(times.count, 450)
        XCTAssertEqual(times, replay.samples.map(\.timestamp))
        XCTAssertEqual(times[1] - times[0], 0.02, accuracy: 0.0001)
        XCTAssertEqual(sampling.count, 5)
        XCTAssertEqual(sampling.metrics.map(\.index), [1, 2, 3, 4, 5])
        var delivered = 0
        let task = Task {
            try await replay.play(
                waitUntil: { _ in
                    if delivered == 3 { withUnsafeCurrentTask { $0?.cancel() } }
                }, consume: { _ in delivered += 1 })
        }
        do {
            try await task.value
            XCTFail("退出后必须停止交付样本")
        } catch is CancellationError { XCTAssertEqual(delivered, 3) }
    }
}
