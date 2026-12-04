import Dispatch
import Foundation

public struct FanControlPassResult: Equatable, Sendable {
    public let attemptedFanIndices: [Int]
    public let failures: [String]
}

/// MFC 1.5.22 fixed-RPM policy. This object belongs to the normal app, never
/// the privileged writer. Selection applies modes/Ftst; a separate worker
/// updates cached actual RPM and writes targets. No readback completion gate,
/// per-fan unlock retry, safety lease or target-drift correction is added.
public final class ManualFanControlLoop: @unchecked Sendable {
    public static let updateInterval: TimeInterval = 1.5
    public static let modeReapplicationInterval: TimeInterval = 3.001
    public static let actualRPMTolerance: Double = 30

    private struct Fan {
        let target: FanManualTarget
        let speed: SMCValue
        let speedBytes: [UInt8]
    }

    private let smc: any SMCClient
    private let codec: FanController
    private let lock = NSRecursiveLock()
    private let cacheLock = NSLock()
    private let now: () -> TimeInterval
    private let wait: (TimeInterval) -> Void
    private let batteryWakeWorkaround: Bool
    private let usesExternalRPMCache: Bool
    private var fans: [Fan] = []
    private var modes: [SMCValue] = []
    private var forceTest: SMCValue?
    private var modeFanCount = 0
    private var actualRPM: [Int: UInt16] = [:]
    private var sampledFanIndices: [Int] = []
    private var forceTargetUpdate = false
    private var lastMaintenanceModeApplication: TimeInterval?
    private var failures: [String] = []
    private var lastAutomaticWake: TimeInterval?

    public convenience init(smc: any SMCClient, usesExternalRPMCache: Bool = false) {
        self.init(smc: smc, now: { Double(DispatchTime.now().uptimeNanoseconds) / 1e9 },
            modelIdentifier: HardwareProfile.current.canonicalModelIdentifier,
            usesExternalRPMCache: usesExternalRPMCache)
    }

    init(smc: any SMCClient, now: @escaping () -> TimeInterval,
         wait: @escaping (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) },
         modelIdentifier: String = "MacBookPro21,2", usesExternalRPMCache: Bool = false) {
        self.smc = smc
        self.codec = FanController(smc: smc)
        self.now = now
        self.wait = wait
        self.batteryWakeWorkaround = MFCModelPolicy.requiresAutomaticBatteryWakeWorkaround(modelIdentifier: modelIdentifier)
        self.usesExternalRPMCache = usesExternalRPMCache
    }

    public var lastWriteFailures: [String] {
        lock.lock()
        defer { lock.unlock() }
        return failures
    }

    public func apply(targets: [FanManualTarget], cancellationRequested: () -> Bool = { false }) throws {
        lock.lock()
        defer { lock.unlock() }
        try checkCancellation(cancellationRequested)
        let count = try codec.fanCount()
        let sorted = targets.sorted { $0.fanIndex < $1.fanIndex }
        guard count > 0, sorted.map(\.fanIndex) == Array(0..<count) else {
            throw FanControlError.invalidManualTargets("expected exactly one target per fan")
        }
        let prepared = try sorted.map { target -> Fan in
            guard target.rpm.isFinite, target.rpm >= 0,
                  target.rpm.rounded(.towardZero) == target.rpm,
                  target.rpm <= Double(UInt16.max) else {
                throw FanControlError.invalidRPM(target.rpm)
            }
            let minimum = try numeric("F\(target.fanIndex)Mn")
            let maximum = try numeric("F\(target.fanIndex)Mx")
            guard minimum >= 0, maximum >= minimum else {
                throw FanControlError.invalidRPMRange(fanIndex: target.fanIndex, minimum: minimum, maximum: maximum)
            }
            guard (minimum...maximum).contains(target.rpm) else {
                throw FanControlError.invalidManualTargets("fan \(target.fanIndex) target is outside its RPM range")
            }
            let speed = try smc.read("F\(target.fanIndex)Tg")
            return Fan(target: target, speed: speed,
                speedBytes: try codec.encodeRPM(target.rpm, for: speed))
        }
        let preparedModes = try modeSet(count: count)
        let ftst = try optionalForceTest()
        if let ftst { _ = try codec.encodeInteger(1, key: "Ftst", reference: ftst) }
        fans = prepared
        modes = preparedModes
        modeFanCount = count
        cacheLock.withLock { sampledFanIndices = Array(0..<count) }
        forceTest = ftst
        forceTargetUpdate = true
        failures = []
        // changeActiveProfile(...): active policy first, modes/Ftst now, targets
        // in the worker. Its maintenance throttle is not reset by selection.
        applyModes(manual: true, cancellationRequested: cancellationRequested)
    }

    public func setAutomatic(cancellationRequested: () -> Bool = { false }) throws {
        lock.lock()
        defer { lock.unlock() }
        try checkCancellation(cancellationRequested)
        let count = try codec.fanCount()
        guard count > 0 else { throw FanControlError.invalidFanCount(Double(count)) }
        let prepared = try modeSet(count: count)
        let ftst = try optionalForceTest()
        for mode in prepared { _ = try codec.encodeInteger(0, key: mode.key, reference: mode) }
        if let ftst { _ = try codec.encodeInteger(0, key: "Ftst", reference: ftst) }
        fans = []
        modes = prepared
        modeFanCount = count
        cacheLock.withLock { sampledFanIndices = Array(0..<count) }
        forceTest = ftst
        forceTargetUpdate = false
        failures = []
        applyModes(manual: false, cancellationRequested: cancellationRequested)
    }

    public func maintain(onBattery: Bool = false, cancellationRequested: () -> Bool = { false }) throws -> FanControlPassResult {
        lock.lock()
        defer { lock.unlock() }
        try checkCancellation(cancellationRequested)
        failures = []
        if fans.isEmpty, !modes.isEmpty, batteryWakeWorkaround, onBattery,
           lastAutomaticWake == nil || now() - lastAutomaticWake! >= 10.001 {
            applyModes(manual: true, cancellationRequested: cancellationRequested)
            wait(0.5)
            applyModes(manual: false, cancellationRequested: cancellationRequested)
            lastAutomaticWake = now()
        }
        // The MFC sensor worker retains its previous unsigned-16-bit actual
        // speed when a read fails. Target/mode/Ftst are not completion gates.
        if !usesExternalRPMCache { updateActualSpeeds() }
        var attempted: [Int] = []
        for fan in fans {
            try checkCancellation(cancellationRequested)
            let actual = cacheLock.withLock { actualRPM[fan.target.fanIndex] ?? 0 }
            let forced = forceTargetUpdate
            guard abs(Int(actual) - Int(fan.target.rpm)) > 30 || forced else { continue }
            let timestamp = now()
            if lastMaintenanceModeApplication == nil || timestamp - lastMaintenanceModeApplication! >= Self.modeReapplicationInterval {
                applyModes(manual: true, cancellationRequested: cancellationRequested)
                lastMaintenanceModeApplication = now()
            }
            try checkCancellation(cancellationRequested)
            do { try smc.write(fan.speed.key, bytes: fan.speedBytes, expectedDataSize: fan.speed.dataSize) }
            catch { failures.append("\(fan.speed.key): \(error.localizedDescription)") }
            attempted.append(fan.target.fanIndex)
            // MFC's active-profile force flag is global and consumed by the
            // first fan that takes this branch, including a failed write.
            if forced { forceTargetUpdate = false }
        }
        return FanControlPassResult(attemptedFanIndices: attempted, failures: failures)
    }

    /// The sensor worker can update these atomic-equivalent cached values even
    /// while the control worker is blocked in a synchronous helper write.
    public func updateActualSpeeds() {
        let indices = cacheLock.withLock { sampledFanIndices }
        for index in indices {
            if let value = try? numeric("F\(index)Ac"), value >= 0, value <= Double(UInt16.max) {
                cacheLock.withLock { actualRPM[index] = UInt16(value) }
            }
        }
    }

    private func applyModes(manual: Bool, cancellationRequested: () -> Bool) {
        for mode in modes {
            if cancellationRequested() { return }
            do {
                try smc.write(mode.key,
                    bytes: codec.encodeInteger(manual ? (mode.key == "FS! " ? (1 << modeFanCount) - 1 : 1) : 0,
                        key: mode.key, reference: mode),
                    expectedDataSize: mode.dataSize)
            } catch {
                failures.append("\(mode.key): \(error.localizedDescription)")
                break // MFC stops the mode loop on failure, then still writes Ftst.
            }
        }
        if let forceTest, !cancellationRequested() {
            do {
                try smc.write("Ftst", bytes: codec.encodeInteger(manual ? 1 : 0, key: "Ftst", reference: forceTest),
                    expectedDataSize: forceTest.dataSize)
            } catch { failures.append("Ftst: \(error.localizedDescription)") }
        }
    }

    private func optionalForceTest() throws -> SMCValue? {
        do { return try smc.read("Ftst") }
        catch SMCError.firmwareRejected(_, 0x84) { return nil }
    }

    private func modeSet(count: Int) throws -> [SMCValue] {
        do {
            return try (0..<count).map { index in
                let value = try codec.resolveFanMode(fanIndex: index).value
                _ = try codec.encodeInteger(1, key: value.key, reference: value)
                return value
            }
        } catch {
            let original = error
            do {
                let mask = try smc.read("FS! ")
                _ = try codec.encodeInteger((1 << count) - 1, key: mask.key, reference: mask)
                return [mask]
            } catch { throw original }
        }
    }

    private func numeric(_ key: String) throws -> Double {
        let value = try smc.read(key)
        guard let number = value.numericValue, number.isFinite else { throw SMCError.invalidNumericValue(key: key) }
        return number
    }

    private func checkCancellation(_ cancellationRequested: () -> Bool) throws {
        if cancellationRequested() { throw FanControlError.operationSuperseded }
    }
}
