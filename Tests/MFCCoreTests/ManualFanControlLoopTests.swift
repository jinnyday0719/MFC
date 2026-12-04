@testable import FanCtlCore
import XCTest

final class ManualFanControlLoopTests: XCTestCase {
    private let targets = [FanManualTarget(fanIndex: 0, rpm: 3_000), FanManualTarget(fanIndex: 1, rpm: 3_000)]

    func testSelectionWritesOnlyModesThenFtstWithoutWaitingForReadback() throws {
        let (smc, _, loop) = makeLoop()
        smc.ignore = ["F0Md", "F1Md", "Ftst"]
        try loop.apply(targets: targets)
        XCTAssertEqual(smc.writes.map(\.key), ["F0Md", "F1Md", "Ftst"])
        XCTAssertEqual(smc.value("F0Md"), 0)
        XCTAssertEqual(smc.value("F0Tg"), 2_500)
    }

    func testFirstWorkerPassAppliesModesThenTargetsForDeviatingFans() throws {
        let (smc, clock, loop) = makeLoop()
        smc.set("F0Ac", 2_500); smc.set("F1Ac", 2_500)
        try loop.apply(targets: targets)
        smc.writes = []
        clock.time = 1.5
        let result = try loop.maintain()
        XCTAssertEqual(result.attemptedFanIndices, [0, 1])
        XCTAssertEqual(smc.writes.map(\.key), ["F0Md", "F1Md", "Ftst", "F0Tg", "F1Tg"])
    }

    func testGlobalForceFlagIsConsumedByFirstFan() throws {
        let (smc, _, loop) = makeLoop()
        try loop.apply(targets: targets)
        smc.writes = []
        XCTAssertEqual(try loop.maintain().attemptedFanIndices, [0])
        XCTAssertEqual(smc.writes.map(\.key), ["F0Md", "F1Md", "Ftst", "F0Tg"])
        smc.writes = []
        XCTAssertEqual(try loop.maintain().attemptedFanIndices, [])
        XCTAssertTrue(smc.writes.isEmpty)
    }

    func testActualSpeedUsesMFCUnsignedIntegerTolerance() throws {
        let (smc, clock, loop) = makeLoop()
        try loop.apply(targets: targets)
        _ = try loop.maintain()
        smc.writes = []
        smc.set("F0Ac", 3_030.9)
        smc.set("F1Ac", 2_969.9)
        clock.time = 1.5
        XCTAssertEqual(try loop.maintain().attemptedFanIndices, [1])
        XCTAssertEqual(smc.writes.map(\.key), ["F1Tg"])
    }

    func testModeReapplicationUsesSeparate3001MillisecondThrottle() throws {
        let (smc, clock, loop) = makeLoop()
        try loop.apply(targets: targets)
        _ = try loop.maintain()
        smc.writes = []
        smc.set("F0Ac", 2_900)
        clock.time = 3
        _ = try loop.maintain()
        XCTAssertEqual(smc.writes.map(\.key), ["F0Tg"])
        smc.writes = []
        clock.time = 3.001
        _ = try loop.maintain()
        XCTAssertEqual(smc.writes.map(\.key), ["F0Md", "F1Md", "Ftst", "F0Tg"])
    }

    func testTargetModeAndFtstDriftDoNotAddAnUnobservedMFCTrigger() throws {
        let (smc, clock, loop) = makeLoop()
        try loop.apply(targets: targets)
        _ = try loop.maintain()
        smc.writes = []
        smc.set("F0Md", 3); smc.set("F0Tg", 2_500); smc.set("Ftst", 0)
        clock.time = 10
        XCTAssertEqual(try loop.maintain().attemptedFanIndices, [])
        XCTAssertTrue(smc.writes.isEmpty)
    }

    func testModeFailureStopsFanBatchButStillWritesFtst() throws {
        let (smc, _, loop) = makeLoop()
        smc.failureKey = "F0Md"
        try loop.apply(targets: targets)
        XCTAssertEqual(smc.writes.map(\.key), ["F0Md", "Ftst"])
        XCTAssertEqual(loop.lastWriteFailures.count, 1)
    }

    func testTargetFailureDoesNotRollBackOrBlockOtherFans() throws {
        let (smc, _, loop) = makeLoop()
        smc.set("F0Ac", 2_500); smc.set("F1Ac", 2_500)
        try loop.apply(targets: targets)
        smc.failureKey = "F0Tg"
        smc.writes = []
        let result = try loop.maintain()
        XCTAssertEqual(result.attemptedFanIndices, [0, 1])
        XCTAssertEqual(result.failures.count, 1)
        XCTAssertEqual(smc.value("F1Tg"), 3_000)
        XCTAssertFalse(smc.writes.contains { ($0.key == "Ftst" || $0.key.hasSuffix("Md")) && $0.bytes == [0] })
    }

    func testIgnoredTargetHasNoFifteenSecondReadbackTimeout() throws {
        let (smc, clock, loop) = makeLoop()
        smc.set("F0Ac", 2_500); smc.set("F1Ac", 2_500)
        smc.ignore = ["F0Tg", "F1Tg"]
        try loop.apply(targets: targets)
        for i in 1...30 { clock.time = Double(i) * 1.5; _ = try loop.maintain() }
        XCTAssertEqual(smc.value("F0Md"), 1)
        XCTAssertEqual(smc.value("Ftst"), 1)
    }

    func testAutomaticAlwaysWritesModeSetThenFtstWithoutPolling() throws {
        let (smc, _, loop) = makeLoop()
        smc.set("F0Md", 3); smc.set("F1Md", 3)
        smc.ignore = ["F0Md", "F1Md"]
        try loop.setAutomatic()
        XCTAssertEqual(smc.writes.map(\.key), ["F0Md", "F1Md", "Ftst"])
        XCTAssertTrue(smc.writes.allSatisfy { $0.bytes == [0] })
        XCTAssertEqual(smc.value("F0Md"), 3)
    }

    func testStaleEnabledFtstIsNeverClearedDuringManualSelection() throws {
        let (smc, _, loop) = makeLoop()
        smc.set("Ftst", 1)
        try loop.apply(targets: targets)
        XCTAssertEqual(smc.writes.filter { $0.key == "Ftst" }.map(\.bytes), [[1]])
    }

    func testMissingActualReadRetainsLastCachedSpeed() throws {
        let (smc, clock, loop) = makeLoop()
        try loop.apply(targets: targets)
        _ = try loop.maintain()
        smc.writes = []
        smc.values.removeValue(forKey: "F0Ac")
        clock.time = 100
        XCTAssertEqual(try loop.maintain().attemptedFanIndices, [])
        XCTAssertTrue(smc.writes.isEmpty)
    }

    func testSeparateSensorWorkerOwnsActualRPMCache() throws {
        let smc = LoopSMC()
        let loop = ManualFanControlLoop(smc: smc, now: { 0 }, usesExternalRPMCache: true)
        try loop.apply(targets: targets)
        loop.updateActualSpeeds()
        _ = try loop.maintain()
        smc.set("F0Ac", 2_500)
        XCTAssertEqual(try loop.maintain().attemptedFanIndices, [])
        loop.updateActualSpeeds()
        XCTAssertEqual(try loop.maintain().attemptedFanIndices, [0])
    }

    func testLegacyModeMaskAndMissingFtst() throws {
        let (smc, _, loop) = makeLoop()
        for key in ["F0Md", "F1Md", "Ftst"] { smc.values.removeValue(forKey: key) }
        smc.values["FS! "] = SMCValue(key: "FS! ", dataType: "ui16", dataSize: 2, bytes: [0, 0])
        try loop.apply(targets: targets)
        XCTAssertEqual(smc.writes.map(\.key), ["FS! "])
        XCTAssertEqual(smc.writes.first?.bytes, [0, 3])
        smc.writes = []
        try loop.setAutomatic()
        XCTAssertEqual(smc.writes.first?.bytes, [0, 0])
    }

    func testAllTargetsPreflightBeforeAnyWrite() {
        let (smc, _, loop) = makeLoop()
        smc.values.removeValue(forKey: "F1Tg")
        XCTAssertThrowsError(try loop.apply(targets: targets))
        XCTAssertTrue(smc.writes.isEmpty)
    }

    func testIncompleteOrNonIntegralTargetsCannotWrite() {
        for invalid in [[targets[0]], [targets[0], targets[0]], [FanManualTarget(fanIndex: 0, rpm: 3_000.5), targets[1]]] {
            let (smc, _, loop) = makeLoop()
            XCTAssertThrowsError(try loop.apply(targets: invalid))
            XCTAssertTrue(smc.writes.isEmpty)
        }
    }

    func testHealthyVirtualHourHasNoPeriodicReset() throws {
        let (smc, clock, loop) = makeLoop()
        try loop.apply(targets: targets)
        _ = try loop.maintain()
        smc.writes = []
        for i in 1...2_400 { clock.time = Double(i) * 1.5; _ = try loop.maintain() }
        XCTAssertTrue(smc.writes.isEmpty)
    }

    func testBatteryWorkaroundMatchesRecoveredModelGateAndCooldown() throws {
        for model in ["MacBookAir6,2", "MacBookAir7,1", "MacBookAir7,2", "MacBookPro12,1"] {
            XCTAssertTrue(MFCModelPolicy.requiresAutomaticBatteryWakeWorkaround(modelIdentifier: model))
        }
        XCTAssertFalse(MFCModelPolicy.requiresAutomaticBatteryWakeWorkaround(modelIdentifier: "Mac16,8"))
        let smc = LoopSMC(), clock = LoopClock()
        var waits: [Double] = []
        let loop = ManualFanControlLoop(smc: smc, now: { clock.time }, wait: { waits.append($0) }, modelIdentifier: "MacBookAir7,2")
        try loop.setAutomatic(); smc.writes = []
        _ = try loop.maintain(onBattery: false)
        XCTAssertTrue(smc.writes.isEmpty)
        _ = try loop.maintain(onBattery: true)
        XCTAssertEqual(waits, [0.5])
        XCTAssertEqual(smc.writes.map(\.key), ["F0Md", "F1Md", "Ftst", "F0Md", "F1Md", "Ftst"])
        smc.writes = []; clock.time = 10
        _ = try loop.maintain(onBattery: true)
        XCTAssertTrue(smc.writes.isEmpty)
        clock.time = 10.001
        _ = try loop.maintain(onBattery: true)
        XCTAssertEqual(waits, [0.5, 0.5])
    }

    private func makeLoop() -> (LoopSMC, LoopClock, ManualFanControlLoop) {
        let smc = LoopSMC(), clock = LoopClock()
        return (smc, clock, ManualFanControlLoop(smc: smc, now: { clock.time }))
    }
}

private final class LoopClock { var time: TimeInterval = 0 }
private final class LoopSMC: SMCClient, @unchecked Sendable {
    var values: [String: SMCValue] = ["FNum": byte("FNum", 2), "Ftst": byte("Ftst", 0)]
    var writes: [(key: String, bytes: [UInt8])] = []
    var ignore: Set<String> = []
    var failureKey: String?
    init() {
        for i in 0...1 {
            values["F\(i)Mn"] = floating("F\(i)Mn", 2_000)
            values["F\(i)Mx"] = floating("F\(i)Mx", 8_000)
            values["F\(i)Ac"] = floating("F\(i)Ac", 3_000)
            values["F\(i)Tg"] = floating("F\(i)Tg", 2_500)
            values["F\(i)Md"] = byte("F\(i)Md", 0)
        }
    }
    func read(_ key: String) throws -> SMCValue {
        guard let value = values[key] else { throw SMCError.firmwareRejected(key: key, 0x84) }
        return value
    }
    func numericValue(for key: String) -> Double? { values[key]?.numericValue }
    func value(_ key: String) -> Double? { numericValue(for: key) }
    func set(_ key: String, _ value: Double) {
        values[key] = values[key]?.dataType == "ui8 " ? byte(key, UInt8(value)) : floating(key, Float(value))
    }
    func write(_ key: String, bytes: [UInt8]) throws {
        writes.append((key, bytes))
        if failureKey == key { throw SMCError.writeFailed(key: key, -1) }
        if ignore.contains(key) { return }
        let old = try read(key)
        values[key] = SMCValue(key: key, dataType: old.dataType, dataSize: old.dataSize, bytes: bytes)
    }
}
private func byte(_ key: String, _ value: UInt8) -> SMCValue {
    SMCValue(key: key, dataType: "ui8 ", dataSize: 1, bytes: [value])
}
private func floating(_ key: String, _ number: Float) -> SMCValue {
    var value = number
    return SMCValue(key: key, dataType: "flt ", dataSize: 4, bytes: withUnsafeBytes(of: &value) { Array($0) })
}
