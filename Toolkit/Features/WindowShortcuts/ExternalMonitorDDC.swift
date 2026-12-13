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
        let service: CFTypeRef
        var brightness: Int
        var maximum: Int
    }

    private static let chipAddress: UInt32 = 0x37
    private static let hostAddress: UInt32 = 0x51
    private static let brightnessCode: UInt8 = 0x10
    /// The monitor's own buttons can change brightness, so re-read it after a pause between presses.
    private static let cacheLifetime: TimeInterval = 5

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
    private var pendingPercent = 0
    private var available = false

    // Only touched on `queue`.
    private var monitors: [Monitor] = []
    private var lastAdjustment = Date.distantPast

    /// Whether a monitor answered a brightness request at the last refresh.
    var isAvailable: Bool {
        lock.withLock { available }
    }

    /// Looks for monitors again. Call when displays change.
    func refresh() {
        queue.async { self.reloadMonitors() }
    }

    /// Changes brightness by a percentage of the monitor's range. Presses that arrive while a write
    /// is in progress are combined. `completion` gets the new level (0...1) on the main queue.
    func adjust(byPercent percent: Int, completion: @escaping @MainActor (Double) -> Void) {
        lock.withLock { pendingPercent += percent }
        queue.async {
            let delta = self.lock.withLock {
                defer { self.pendingPercent = 0 }
                return self.pendingPercent
            }
            guard delta != 0, let level = self.apply(percent: delta) else { return }
            DispatchQueue.main.async { completion(level) }
        }
    }

    private func apply(percent: Int) -> Double? {
        if monitors.isEmpty || Date().timeIntervalSince(lastAdjustment) > Self.cacheLifetime {
            reloadMonitors()
        }
        if let level = writeBrightness(changedBy: percent) { return level }
        // The service goes stale after a reconnect or sleep.
        reloadMonitors()
        return writeBrightness(changedBy: percent)
    }

    private func writeBrightness(changedBy percent: Int) -> Double? {
        var level: Double?
        for index in monitors.indices {
            let monitor = monitors[index]
            let change = Int((Double(monitor.maximum * percent) / 100).rounded())
            let target = min(max(monitor.brightness + change, 0), monitor.maximum)
            guard setBrightness(target, on: monitor.service) else { continue }
            monitors[index].brightness = target
            level = level ?? Double(target) / Double(monitor.maximum)
        }
        if level != nil { lastAdjustment = Date() }
        return level
    }

    private func reloadMonitors() {
        monitors = externalServices().compactMap { service in
            guard let value = readBrightness(from: service) else { return nil }
            return Monitor(service: service, brightness: value.current, maximum: value.maximum)
        }
        let found = !monitors.isEmpty
        lock.withLock { available = found }
    }

    private func externalServices() -> [CFTypeRef] {
        guard let functions = Self.functions else { return [] }
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(
            kIOMainPortDefault, IOServiceMatching("DCPAVServiceProxy"), &iterator
        ) == KERN_SUCCESS else { return [] }
        defer { IOObjectRelease(iterator) }

        var services: [CFTypeRef] = []
        while case let entry = IOIteratorNext(iterator), entry != 0 {
            defer { IOObjectRelease(entry) }
            let location = IORegistryEntryCreateCFProperty(
                entry, "Location" as CFString, kCFAllocatorDefault, 0
            )?.takeRetainedValue() as? String
            guard location == "External",
                  let service = functions.create(kCFAllocatorDefault, entry)?.takeRetainedValue()
            else { continue }
            services.append(service)
        }
        return services
    }

    private func readBrightness(from service: CFTypeRef) -> (current: Int, maximum: Int)? {
        guard let functions = Self.functions else { return nil }
        for _ in 0..<3 {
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
