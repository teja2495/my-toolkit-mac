import Foundation
import IOKit

/// Reads the Mac's built-in ambient light sensor in lux. There is no public API for this, so it uses
/// private IOKit HID functions, then CoreBrightness's processed value if those give nothing.
@MainActor
final class AmbientLightSensor {
    private typealias CreateClient = @convention(c) (CFAllocator?) -> Unmanaged<CFTypeRef>?
    private typealias SetMatching = @convention(c) (CFTypeRef, CFDictionary) -> Void
    private typealias CopyServices = @convention(c) (CFTypeRef) -> Unmanaged<CFArray>?
    private typealias CopyEvent = @convention(c) (CFTypeRef, Int64, Int32, Int64) -> Unmanaged<CFTypeRef>?
    private typealias GetFloatValue = @convention(c) (CFTypeRef, Int32) -> Double

    private static let ambientLightEventType: Int32 = 12

    private var client: CFTypeRef?
    private var services: [CFTypeRef] = []
    private var copyEvent: CopyEvent?
    private var getFloatValue: GetFloatValue?
    private var systemClient: NSObject?

    init() {
        setUpSensor()
        if dlopen("/System/Library/PrivateFrameworks/CoreBrightness.framework/CoreBrightness", RTLD_LAZY) != nil,
           let clientClass = NSClassFromString("BrightnessSystemClient") as? NSObject.Type {
            systemClient = clientClass.init()
        }
    }

    /// Current light level, or nil if it can't be measured, such as with the lid closed.
    func lux() -> Double? {
        guard !Self.isLidClosed else { return nil }
        let direct = directLux()
        if let direct, direct > 0 { return direct }
        let processed = processedLux()
        // The processed value stays slightly above 0 in a dark room, so trust the sensor's 0 there.
        if direct != nil, let processed, processed < 5 { return 0 }
        return processed ?? direct
    }

    private func setUpSensor() {
        guard let handle = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LAZY),
              let create = dlsym(handle, "IOHIDEventSystemClientCreate"),
              let setMatching = dlsym(handle, "IOHIDEventSystemClientSetMatching"),
              let copyServices = dlsym(handle, "IOHIDEventSystemClientCopyServices"),
              let copyEvent = dlsym(handle, "IOHIDServiceClientCopyEvent"),
              let getFloatValue = dlsym(handle, "IOHIDEventGetFloatValue"),
              let client = unsafeBitCast(create, to: CreateClient.self)(kCFAllocatorDefault)?.takeRetainedValue()
        else { return }

        // Apple vendor page, ambient light sensor.
        let matching = ["PrimaryUsagePage": 0xFF00, "PrimaryUsage": 4] as CFDictionary
        unsafeBitCast(setMatching, to: SetMatching.self)(client, matching)
        let found = unsafeBitCast(copyServices, to: CopyServices.self)(client)?.takeRetainedValue()
        self.client = client
        services = (found as [AnyObject]?) ?? []
        self.copyEvent = unsafeBitCast(copyEvent, to: CopyEvent.self)
        self.getFloatValue = unsafeBitCast(getFloatValue, to: GetFloatValue.self)
    }

    private func directLux() -> Double? {
        guard let copyEvent, let getFloatValue else { return nil }
        return services.compactMap { service -> Double? in
            guard let event = copyEvent(service, Int64(Self.ambientLightEventType), 0, 0)?.takeRetainedValue()
            else { return nil }
            let value = getFloatValue(event, Self.ambientLightEventType << 16)
            return value.isFinite && value >= 0 ? value : nil
        }.max()
    }

    private func processedLux() -> Double? {
        let selector = NSSelectorFromString("copyPropertyForKey:")
        guard let systemClient, systemClient.responds(to: selector),
              let value = systemClient.perform(selector, with: "AggregatedLux")?.takeRetainedValue() as? NSNumber,
              value.doubleValue.isFinite, value.doubleValue >= 0 else { return nil }
        return value.doubleValue
    }

    /// The sensor sits next to the camera, so it only sees darkness when the lid is closed.
    private static var isLidClosed: Bool {
        let root = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard root != 0 else { return false }
        defer { IOObjectRelease(root) }
        return IORegistryEntryCreateCFProperty(
            root, "AppleClamshellState" as CFString, kCFAllocatorDefault, 0
        )?.takeRetainedValue() as? Bool ?? false
    }
}
