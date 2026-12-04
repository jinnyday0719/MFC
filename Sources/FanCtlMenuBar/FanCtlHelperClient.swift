import CryptoKit
import Dispatch
import FanCtlCore
import FanCtlHelperXPC
import FanCtlPrivilegeBridge
import Foundation
import OSLog
import Security
import ServiceManagement
import XPC
import IOKit.ps

enum FanCtlHelperClient {
    static let fanCommandTimeout: TimeInterval = 120
    static let automaticFallbackTimeout: TimeInterval = 20
    private static let worker = AppFanControlWorker()

    enum Error: LocalizedError {
        case unavailable
        case rejected(code: String?, message: String)
        case invalidResponse
        case incompatibleHelper
        var errorDescription: String? {
            switch self {
            case .unavailable: L10n.helperUnavailable
            case .rejected(_, let message): message
            case .invalidResponse: L10n.invalidHelperResponse
            case .incompatibleHelper: L10n.incompatibleHelper
            }
        }
    }

    static func nextMutationSequence() -> Int64 {
        Int64(min(DispatchTime.now().uptimeNanoseconds, UInt64(Int64.max)))
    }

    static func waitUntilAvailable(timeout: TimeInterval) async throws {
        let end = Date().addingTimeInterval(timeout)
        repeat {
            try Task.checkCancellation()
            do { _ = try await worker.execute("GET_VERSION"); return }
            catch let error as Error {
                if case .rejected = error { throw error }
                if Date() >= end { throw error }
            }
            try await Task.sleep(for: .milliseconds(100))
        } while Date() < end
        throw Error.unavailable
    }

    static func send(_ command: String, timeout: TimeInterval = 5, mutationSequence: Int64? = nil) async throws -> String {
        try Task.checkCancellation()
        return try await worker.execute(command)
    }

    static func invalidateConnection() { worker.disconnect() }
}

private final class SMCWriteTransport: @unchecked Sendable {
    private let lock = NSRecursiveLock()
    private let events = DispatchQueue(label: "MFC.smcwrite.events")
    private var connection: xpc_connection_t?

    func open() throws {
        lock.lock()
        defer { lock.unlock() }
        if connection != nil { return }
        let peer = xpc_connection_create_mach_service(FanCtlHelperConstants.machServiceName, events,
            UInt64(XPC_CONNECTION_MACH_SERVICE_PRIVILEGED))
        xpc_connection_set_event_handler(peer) { _ in }
        xpc_connection_resume(peer)
        let message = request("open")
        var response = xpc_connection_send_message_with_reply_sync(peer, message)
        for delay in [0.15, 0.30] where response === XPC_ERROR_CONNECTION_INTERRUPTED {
            Thread.sleep(forTimeInterval: delay)
            response = xpc_connection_send_message_with_reply_sync(peer, message)
        }
        do { try check(response); connection = peer }
        catch { xpc_connection_cancel(peer); throw error }
    }

    func write(_ key: String, bytes: [UInt8]) throws {
        lock.lock()
        defer { lock.unlock() }
        try open()
        guard let connection else { throw FanCtlHelperClient.Error.unavailable }
        let message = request("write")
        xpc_dictionary_set_string(message, "key", key)
        xpc_dictionary_set_string(message, "value", bytes.map { String(format: "%02x", $0) }.joined())
        let response = xpc_connection_send_message_with_reply_sync(connection, message)
        do { try check(response) }
        catch {
            if xpc_get_type(response) == XPC_TYPE_ERROR { self.connection = nil; xpc_connection_cancel(connection) }
            throw error
        }
    }

    func close() {
        lock.lock()
        defer { lock.unlock() }
        guard let connection else { return }
        _ = xpc_connection_send_message_with_reply_sync(connection, request("close"))
        xpc_connection_cancel(connection)
        self.connection = nil
    }

    private func request(_ command: String) -> xpc_object_t {
        let message = xpc_dictionary_create(nil, nil, 0)
        xpc_dictionary_set_string(message, "command", command)
        return message
    }

    private func check(_ response: xpc_object_t) throws {
        guard xpc_get_type(response) == XPC_TYPE_DICTIONARY,
              let command = xpc_dictionary_get_string(response, "command"), String(cString: command) == "reply",
              let message = xpc_dictionary_get_string(response, "msg") else { throw FanCtlHelperClient.Error.unavailable }
        if xpc_dictionary_get_int64(response, "type") != 0 {
            throw FanCtlHelperClient.Error.rejected(code: "smc_write_failed", message: String(cString: message))
        }
    }
}

private final class AppSMCClient: SMCClient, @unchecked Sendable {
    let reader: SMCConnection
    let writer: SMCWriteTransport
    init(writer: SMCWriteTransport) throws { reader = try SMCConnection(); self.writer = writer }
    func read(_ key: String) throws -> SMCValue { try reader.read(key) }
    func numericValue(for key: String) -> Double? { reader.numericValue(for: key) }
    func write(_ key: String, bytes: [UInt8]) throws { try writer.write(key, bytes: bytes) }
    func write(_ key: String, bytes: [UInt8], expectedDataSize: UInt32) throws {
        guard bytes.count == expectedDataSize else {
            throw SMCError.invalidDataSize(key: key, expected: String(expectedDataSize), actual: bytes.count)
        }
        try writer.write(key, bytes: bytes)
    }
}

private final class AppFanControlWorker: @unchecked Sendable {
    private let queue = DispatchQueue(label: "MFC.fan-control", qos: .userInitiated)
    private let writer = SMCWriteTransport()
    private let logger = Logger(subsystem: FanCtlHelperConstants.appBundleIdentifier, category: "fan-control")
    private var smc: AppSMCClient?
    private var controller: ManualFanControlLoop?
    private var timer: DispatchSourceTimer?
    private var activeTargets: [FanManualTarget]?
    private var sleeping = false
    private var sampler: FanRPMSampler?

    func execute(_ command: String) async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                do { continuation.resume(returning: try self.perform(command)) }
                catch { continuation.resume(throwing: error) }
            }
        }
    }

    func disconnect() {
        queue.async {
            self.timer?.cancel()
            self.timer = nil
            self.sampler?.stop()
            self.sampler = nil
            self.controller = nil
            self.smc = nil
            self.writer.close()
        }
    }

    private func perform(_ command: String) throws -> String {
        try writer.open()
        if command == "GET_VERSION" { return String(FanCtlHelperConstants.protocolVersion) }
        if command == "PING" { return "pong" }
        if smc == nil {
            let client = try AppSMCClient(writer: writer)
            smc = client
            controller = ManualFanControlLoop(smc: client, usesExternalRPMCache: true)
        }
        guard let smc, let controller else { throw FanCtlHelperClient.Error.unavailable }
        if command == "ENTER_SLEEP" {
            sleeping = true
            timer?.cancel()
            timer = nil
            sampler?.stop()
            try controller.setAutomatic()
            return "temporary sleep profile applied"
        }
        if command == "WAKE" {
            sleeping = false
            if let activeTargets { try controller.apply(targets: activeTargets) }
            else { try controller.setAutomatic() }
            sampler?.start()
            scheduleNextPass()
            return "active profile resumed"
        }
        if command == "SET_AUTOMATIC" {
            try controller.setAutomatic()
            activeTargets = nil
        } else {
            let count = try FanController(smc: smc).fanCount()
            let targets: [FanManualTarget]
            if command == "SET_MAXIMUM" {
                targets = try (0..<count).map { index in
                    guard let maximum = try smc.read("F\(index)Mx").numericValue else {
                        throw SMCError.invalidNumericValue(key: "F\(index)Mx")
                    }
                    return FanManualTarget(fanIndex: index, rpm: maximum.rounded(.towardZero))
                }
            } else if command.hasPrefix("SET_RPM "), let rpm = Int(command.dropFirst(8)),
                      (FanCtlHelperConstants.minimumRPM...FanCtlHelperConstants.maximumEncodedRPM).contains(rpm) {
                targets = (0..<count).map { FanManualTarget(fanIndex: $0, rpm: Double(rpm)) }
            } else { throw FanCtlHelperClient.Error.invalidResponse }
            try controller.apply(targets: targets)
            activeTargets = targets
        }
        logFailures(controller.lastWriteFailures)
        if sampler == nil { sampler = FanRPMSampler(controller: controller); sampler?.start() }
        if timer == nil { scheduleNextPass() }
        return command == "SET_AUTOMATIC" ? "automatic selected" : "manual profile selected"
    }

    private func scheduleNextPass() {
        timer?.cancel()
        guard !sleeping else { timer = nil; return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + ManualFanControlLoop.updateInterval, leeway: .milliseconds(25))
        timer.setEventHandler { [weak self] in
            guard let self, let controller else { return }
            do {
                let result = try controller.maintain(onBattery: Self.isOnBattery)
                if !result.attemptedFanIndices.isEmpty {
                    let fans = result.attemptedFanIndices.map(String.init).joined(separator: ",")
                    logger.debug("RPM update requested fans=\(fans, privacy: .public)")
                }
                logFailures(result.failures)
            } catch { logger.error("Fan worker: \(error.localizedDescription, privacy: .public)") }
            scheduleNextPass()
        }
        self.timer = timer
        timer.resume()
    }

    private func logFailures(_ failures: [String]) {
        for failure in failures { logger.error("SMC write: \(failure, privacy: .public)") }
    }

    private static var isOnBattery: Bool {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let type = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() else { return false }
        return type as String == kIOPSBatteryPowerValue
    }
}

private final class FanRPMSampler: @unchecked Sendable {
    private let queue = DispatchQueue(label: "MFC.fan-sensors", qos: .utility)
    private let controller: ManualFanControlLoop
    private var generation: UInt64 = 0
    private var running = false
    init(controller: ManualFanControlLoop) { self.controller = controller }
    func start() {
        queue.async {
            self.generation &+= 1
            self.running = true
            self.sample(generation: self.generation)
        }
    }
    func stop() {
        queue.async { self.generation &+= 1; self.running = false }
    }
    private func sample(generation: UInt64) {
        guard running, self.generation == generation else { return }
        controller.updateActualSpeeds()
        queue.asyncAfter(deadline: .now() + ManualFanControlLoop.updateInterval) { [weak self] in
            self?.sample(generation: generation)
        }
    }
}

enum FanCtlHelperInstaller {
    private static var installedPath: String { "/Library/PrivilegedHelperTools/\(FanCtlHelperConstants.helperBundleIdentifier)" }
    private static var bundledURL: URL {
        Bundle.main.bundleURL.appendingPathComponent("Contents/Library/LaunchServices/\(FanCtlHelperConstants.helperExecutableName)")
    }

    static var serviceStatus: FanCtlHelperServiceStatus {
        guard let job = jobDictionary(), installedProgram(job).hasPrefix("/Library/PrivilegedHelperTools/") else { return .inactive }
        return .enabled
    }

    static func install() async throws { try await install(force: false) }
    static func reinstall() async throws { try await install(force: true) }

    private static func install(force: Bool) async throws {
        guard isTrustedContainingApplication else { throw InstallError.untrustedApplication }
        guard FanCtlApplicationLocation.isInstalledApplication() else { throw InstallError.unstableApplicationLocation }
        guard FileManager.default.isExecutableFile(atPath: bundledURL.path) else { throw InstallError.invalidBundledHelper }
        if !force, serviceStatus == .enabled,
           let installed = try? Data(contentsOf: URL(fileURLWithPath: installedPath)),
           let bundled = try? Data(contentsOf: bundledURL), SHA256.hash(data: installed) == SHA256.hash(data: bundled) { return }
        FanCtlHelperClient.invalidateConnection()
        let failure = await Task.detached {
            var error = [CChar](repeating: 0, count: 2_048)
            let status = fctl_bless_helper(FanCtlHelperConstants.helperBundleIdentifier, &error, error.count)
            return status == 0 ? nil : String(decoding: error.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        }.value
        if let failure { throw InstallError.administratorAuthorizationFailed(failure) }
        guard serviceStatus == .enabled,
              let installed = try? Data(contentsOf: URL(fileURLWithPath: installedPath)),
              let bundled = try? Data(contentsOf: bundledURL), SHA256.hash(data: installed) == SHA256.hash(data: bundled) else {
            throw InstallError.registrationDidNotStart
        }
    }

    private static func jobDictionary() -> [String: Any]? {
        SMJobCopyDictionary(kSMDomainSystemLaunchd, FanCtlHelperConstants.helperBundleIdentifier as CFString)?.takeRetainedValue() as? [String: Any]
    }
    private static func installedProgram(_ job: [String: Any]) -> String {
        (job["Program"] as? String) ?? (job["ProgramArguments"] as? [String])?.first ?? ""
    }
    private static var isTrustedContainingApplication: Bool {
        guard Bundle.main.bundleIdentifier == FanCtlHelperConstants.appBundleIdentifier,
              Bundle.main.object(forInfoDictionaryKey: "FanControlDistributionBuild") as? Bool == true else { return false }
        var code: SecCode?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code else { return false }
        var information: CFDictionary?
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode,
              SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &information) == errSecSuccess,
              let data = information as? [String: Any],
              data[kSecCodeInfoTeamIdentifier as String] as? String == FanCtlHelperConstants.developerTeamIdentifier else { return false }
        return SecCodeCheckValidity(code, [], nil) == errSecSuccess
    }

}

enum FanCtlHelperServiceStatus { case enabled, requiresApproval, inactive }
enum InstallError: LocalizedError {
    case requiresApproval, registrationDidNotStart, untrustedApplication, unstableApplicationLocation, invalidBundledHelper
    case administratorAuthorizationFailed(String)
    var errorDescription: String? {
        switch self {
        case .requiresApproval: L10n.helperRequiresApproval
        case .registrationDidNotStart: L10n.helperRegistrationFailed
        case .untrustedApplication: L10n.signedReleaseRequired
        case .unstableApplicationLocation: L10n.installInApplicationsRequired
        case .invalidBundledHelper: L10n.invalidBundledHelper
        case .administratorAuthorizationFailed(let message): message
        }
    }
}
