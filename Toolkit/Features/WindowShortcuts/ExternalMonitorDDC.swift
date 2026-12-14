import Foundation
import IOKit

/// Reads and writes external monitor brightness over DDC/CI. macOS has no public API for this on
/// Apple Silicon, so it uses IOKit's private IOAVService functions, resolved at runtime.
/// All I2C traffic runs on a private serial queue because each exchange needs delays.
nonisolated final class ExternalMonitorDDC: @unchecked Sendable {
    private typealias CreateFunction = @convention(c) (CFAllocator?, io_service_t) -> Unmanaged<CFTypeRef>?
    private typealias TransferFunction = @convention(c) (
        CFTypeRef, UInt32, UInt32, UnsafeMutableRawPointer, UInt32
    ) -> IOReturn

    private struct Functions {
        let create: CreateFunction
        let write: TransferFunction
        let read: TransferFunction
    }

    private struct Monitor {
        let entryID: UInt64
        let service: CFTypeRef
        let maximum: Int
    }

    private static let chipAddress: UInt32 = 0x37
    private static let hostAddress: UInt32 = 0x51
    private static let brightnessCode: UInt8 = 0x10
    /// Monitors can return garbage for several reads in a row, so reads are retried in short bursts.
    private static let readAttempts = 4
    private static let maximumRetries = 40
    private static let retryInterval: TimeInterval = 0.5

    private static let functions: Functions? = {
        guard let handle = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LAZY),
              let create = dlsym(handle, "IOAVServiceCreateWithService"),
              let write = dlsym(handle, "IOAVServiceWriteI2C"),
              let read = dlsym(handle, "IOAVServiceReadI2C") else { return nil }
        return Functions(
            create: unsafeBitCast(create, to: CreateFunction.self),
            write: unsafeBitCast(write, to: TransferFunction.self),
            read: unsafeBitCast(read, to: TransferFunction.self)
        )
    }()

    private let queue = DispatchQueue(label: "Toolkit.ExternalMonitorDDC", qos: .userInitiated)

    // Guarded by `lock`.
    private let lock = NSLock()
    /// Brightness (0...1) the monitor has or is being set to; nil until a monitor has answered.
    private var targetLevel: Double?
    private var writeQueued = false
    private var refreshQueued = false

    // Only touched on `queue`.
    private var monitors: [Monitor] = []
    private var retriesLeft = 0
    private var retryScheduled = false

    /// Called on the main queue after looking for monitors, when one can be controlled.
    @MainActor var onReady: (() -> Void)?

    /// Looks for monitors again and reads their brightness. Call when displays change.
    func refresh() {
        let alreadyQueued = lock.withLock {
            defer { refreshQueued = true }
            return refreshQueued
        }
        guard !alreadyQueued else { return }
        queue.async {
            self.lock.withLock { self.refreshQueued = false }
            self.retriesLeft = Self.maximumRetries
            self.reloadMonitors()
        }
    }

    /// Changes brightness by a fraction of the full range and returns the new level right away; the
    /// monitor is updated in the background. Returns nil if no connected monitor has answered yet.
    func adjust(by change: Double) -> Double? {
        changeLevel { $0 + change }
    }

    /// Sets brightness (0...1) in the background. Does nothing if no monitor has answered yet.
    func setLevel(_ level: Double) {
        _ = changeLevel { _ in level }
    }

    private func changeLevel(_ newLevel: (Double) -> Double) -> Double? {
        let (level, needsWrite) = lock.withLock { () -> (Double?, Bool) in
            guard let current = targetLevel else { return (nil, false) }
            let level = min(max(newLevel(current), 0), 1)
            targetLevel = level
            defer { writeQueued = true }
            return (level, !writeQueued)
        }
        if needsWrite {
            queue.async { self.writeTargetLevel() }
        }
        return level
    }

    /// Whether a connected monitor has answered a brightness request.
    var isAvailable: Bool {
        level != nil
    }

    /// Brightness (0...1) the monitor has or is being set to.
    var level: Double? {
        lock.withLock { targetLevel }
    }

    /// Writes the latest level, so presses that arrive during a write are combined into the next one.
    private func writeTargetLevel() {
        let target = lock.withLock {
            writeQueued = false
            return targetLevel
        }
        guard let target else { return }
        if !write(target) {
            // The service goes stale after a reconnect or sleep.
            reloadMonitors(keepingLevel: true)
            _ = write(target)
        }
        // Writes aren't acknowledged and can get lost, so repeat the last one once presses stop.
        queue.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            guard let self, self.lock.withLock({ self.targetLevel == target && !self.writeQueued }) else { return }
            _ = self.write(target)
        }
    }

    private func write(_ level: Double) -> Bool {
        var succeeded = !monitors.isEmpty
        for monitor in monitors {
            let value = Int((level * Double(monitor.maximum)).rounded())
            if !setBrightness(value, on: monitor.service) { succeeded = false }
        }
        return succeeded
    }

    private func reloadMonitors(keepingLevel: Bool = false) {
        let levelBefore = lock.withLock { targetLevel }
        var level: Double?
        let services = externalServices()
        monitors = services.compactMap { entryID, service in
            if let value = readBrightness(from: service) {
                level = level ?? Double(value.current) / Double(value.maximum)
                return Monitor(entryID: entryID, service: service, maximum: value.maximum)
            }
            // A monitor that answered before stays usable even if it returns garbage now.
            return monitors.first { $0.entryID == entryID }.map {
                Monitor(entryID: entryID, service: service, maximum: $0.maximum)
            }
        }
        lock.withLock {
            if monitors.isEmpty {
                targetLevel = nil
            } else if targetLevel == nil || (!keepingLevel && targetLevel == levelBefore) {
                // Don't undo presses made while reading.
                targetLevel = level ?? targetLevel
            }
        }
        if monitors.count < services.count { scheduleRetry() }
        if !monitors.isEmpty {
            DispatchQueue.main.async { self.onReady?() }
        }
    }

    /// Looks again later for a connected monitor that hasn't answered yet.
    private func scheduleRetry() {
        guard !retryScheduled, retriesLeft > 0 else { return }
        retryScheduled = true
        retriesLeft -= 1
        queue.asyncAfter(deadline: .now() + Self.retryInterval) { [weak self] in
            guard let self else { return }
            self.retryScheduled = false
            self.reloadMonitors()
        }
    }

    private func externalServices() -> [(entryID: UInt64, service: CFTypeRef)] {
        guard let functions = Self.functions else { return [] }
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(
            kIOMainPortDefault, IOServiceMatching("DCPAVServiceProxy"), &iterator
        ) == KERN_SUCCESS else { return [] }
        defer { IOObjectRelease(iterator) }

        var services: [(entryID: UInt64, service: CFTypeRef)] = []
        while case let entry = IOIteratorNext(iterator), entry != 0 {
            defer { IOObjectRelease(entry) }
            let location = IORegistryEntryCreateCFProperty(
                entry, "Location" as CFString, kCFAllocatorDefault, 0
            )?.takeRetainedValue() as? String
            guard location == "External",
                  let service = functions.create(kCFAllocatorDefault, entry)?.takeRetainedValue()
            else { continue }
            var entryID: UInt64 = 0
            IORegistryEntryGetRegistryEntryID(entry, &entryID)
            services.append((entryID, service))
        }
        return services
    }

    private func readBrightness(from service: CFTypeRef) -> (current: Int, maximum: Int)? {
        guard let functions = Self.functions else { return nil }
        for _ in 0..<Self.readAttempts {
            guard send([0x82, 0x01, Self.brightnessCode], to: service) else { continue }
            var reply = [UInt8](repeating: 0, count: 11)
            let result = functions.read(
                service, Self.chipAddress, Self.hostAddress, &reply, UInt32(reply.count)
            )
            usleep(20_000)
            // Reply: source, length, 0x02, result code, VCP code, type, max (2), current (2), checksum.
            let maximum = Int(reply[6]) << 8 | Int(reply[7])
            let current = Int(reply[8]) << 8 | Int(reply[9])
            guard result == KERN_SUCCESS,
                  reply[0..<10].reduce(0x50, ^) == reply[10],
                  reply[2] == 0x02, reply[3] == 0, reply[4] == Self.brightnessCode,
                  maximum > 0 else { continue }
            return (min(current, maximum), maximum)
        }
        return nil
    }

    private func setBrightness(_ value: Int, on service: CFTypeRef) -> Bool {
        send(
            [0x84, 0x03, Self.brightnessCode, UInt8(value >> 8 & 0xFF), UInt8(value & 0xFF)],
            to: service
        )
    }

    private func send(_ message: [UInt8], to service: CFTypeRef) -> Bool {
        guard let functions = Self.functions else { return false }
        var packet = message
        packet.append(message.reduce(0x6E ^ 0x51, ^))
        let result = functions.write(
            service, Self.chipAddress, Self.hostAddress, &packet, UInt32(packet.count)
        )
        // DDC/CI monitors need about 50 ms before the next exchange.
        usleep(50_000)
        return result == KERN_SUCCESS
    }
}
