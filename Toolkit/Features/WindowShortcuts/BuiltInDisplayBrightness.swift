import CoreGraphics
import Foundation

/// Changes the built-in display's brightness through the private DisplayServices framework,
/// resolved at runtime.
@MainActor
enum BuiltInDisplayBrightness {
    private typealias GetFunction = @convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Float>) -> Int32
    private typealias SetFunction = @convention(c) (CGDirectDisplayID, Float) -> Int32

    private static let functions: (get: GetFunction, set: SetFunction)? = {
        let path = "/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices"
        guard let handle = dlopen(path, RTLD_LAZY),
              let get = dlsym(handle, "DisplayServicesGetBrightness"),
              let set = dlsym(handle, "DisplayServicesSetBrightness") else { return nil }
        return (unsafeBitCast(get, to: GetFunction.self), unsafeBitCast(set, to: SetFunction.self))
    }()

    /// Returns the new level (0...1), or nil if there is no active built-in display (lid closed).
    static func adjust(by change: Float) -> Double? {
        guard let functions, let display = builtInDisplay() else { return nil }
        var current: Float = 0
        guard functions.get(display, &current) == 0 else { return nil }
        let target = min(max(current + change, 0), 1)
        guard functions.set(display, target) == 0 else { return nil }
        return Double(target)
    }

    private static func builtInDisplay() -> CGDirectDisplayID? {
        var displays = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(UInt32(displays.count), &displays, &count) == .success else { return nil }
        return displays.prefix(Int(count)).first { CGDisplayIsBuiltin($0) != 0 }
    }
}
