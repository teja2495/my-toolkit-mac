import AppKit

/// While an external monitor is connected, the brightness keys change that monitor and
/// Cmd + brightness keys change the built-in display. Otherwise the keys are left to macOS.
@MainActor
final class MonitorBrightnessKeys {
    private enum Key {
        case up
        case down
    }

    private enum Source {
        case media
        case keyboard
    }

    private static let monitorStep = 0.05
    /// Same step size macOS uses.
    private static let builtInStep: Float = 1 / 16
    /// NX_SYSDEFINED, which carries media keys.
    private static let systemDefinedType: UInt32 = 14

    private let ddc = ExternalMonitorDDC()
    private let hud = MonitorBrightnessHUD()
    private lazy var lightSensor = AmbientLightSensor()
    private lazy var autoBrightness = MonitorAutoBrightness(
        readLux: { [weak self] in self?.lightSensor.lux() },
        currentLevel: { [ddc] in ddc.level },
        setLevel: { [ddc] in ddc.setLevel($0) }
    )
    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var screenObserver: NSObjectProtocol?
    /// Keys whose press was swallowed; their release is swallowed too, even if modifiers changed.
    private var heldKeys: Set<Key> = []
    private var lastPress: (source: Source, date: Date)?

    var isAutoBrightnessEnabled = false {
        didSet { updateAutoBrightness() }
    }

    private func updateAutoBrightness() {
        if eventTap != nil, isAutoBrightnessEnabled {
            // After a restart, an attached monitor counts as newly connected; otherwise opening
            // Toolkit leaves the brightness alone.
            autoBrightness.start(
                isConnected: Self.isMonitorConnected,
                setsLevelNow: ProcessInfo.processInfo.systemUptime < 300
            )
        } else {
            autoBrightness.stop()
        }
    }

    func start() {
        guard eventTap == nil else { return }
        installTap()
        guard eventTap != nil else { return }

        ddc.onReady = { [weak self] in self?.autoBrightness.monitorIsReady() }
        updateAutoBrightness()
        ddc.refresh()
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let ddc = self.ddc
                self.autoBrightness.connectionChanged(isConnected: Self.isMonitorConnected)
                ddc.refresh()
                // A newly connected monitor may not answer DDC right away.
                DispatchQueue.main.asyncAfter(deadline: .now() + 3) { ddc.refresh() }
            }
        }
    }

    func stop() {
        if let eventTap {
            CGEvent.tapEnable(tap: eventTap, enable: false)
            CFMachPortInvalidate(eventTap)
        }
        if let runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), runLoopSource, .commonModes)
        }
        eventTap = nil
        runLoopSource = nil
        updateAutoBrightness()
        if let screenObserver {
            NotificationCenter.default.removeObserver(screenObserver)
        }
        screenObserver = nil
        heldKeys.removeAll()
        lastPress = nil
        hud.hide()
    }

    private static var isMonitorConnected: Bool {
        var displays = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(UInt32(displays.count), &displays, &count) == .success else { return false }
        return displays.prefix(Int(count)).contains { CGDisplayIsBuiltin($0) == 0 }
    }

    private func installTap() {
        let mask: CGEventMask =
            (1 << Self.systemDefinedType) |
            (1 << CGEventType.keyDown.rawValue) |
            (1 << CGEventType.keyUp.rawValue)

        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: { _, type, event, userInfo in
                guard let userInfo else { return Unmanaged.passUnretained(event) }
                let keys = Unmanaged<MonitorBrightnessKeys>.fromOpaque(userInfo).takeUnretainedValue()
                let swallow = MainActor.assumeIsolated {
                    keys.shouldSwallow(type: type, event: event)
                }
                return swallow ? nil : Unmanaged.passUnretained(event)
            },
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else {
            return
        }

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        eventTap = tap
        runLoopSource = source
    }

    private func shouldSwallow(type: CGEventType, event: CGEvent) -> Bool {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            heldKeys.removeAll()
            if let eventTap {
                CGEvent.tapEnable(tap: eventTap, enable: true)
            }
            return false
        }

        guard let (key, isDown, source) = brightnessKey(type: type, event: event) else { return false }
        guard isDown else { return heldKeys.remove(key) != nil }

        let modifiers = event.flags.intersection([.maskCommand, .maskAlternate, .maskControl, .maskShift])
        guard modifiers.isEmpty || modifiers == .maskCommand else { return false }
        guard ddc.isAvailable else {
            // Leave this press to macOS, but look again in case a connected monitor was missed.
            ddc.refresh()
            return false
        }
        heldKeys.insert(key)

        // Some keyboards report one press as both a media key and a regular key; count it once.
        let now = Date()
        if let lastPress, lastPress.source != source, now.timeIntervalSince(lastPress.date) < 0.05 {
            return true
        }
        lastPress = (source, now)

        if modifiers == .maskCommand {
            let change = key == .up ? Self.builtInStep : -Self.builtInStep
            if let level = BuiltInDisplayBrightness.adjust(by: change) {
                hud.show(level: level, onBuiltInDisplay: true)
            }
            return true
        }

        if let level = ddc.adjust(by: key == .up ? Self.monitorStep : -Self.monitorStep) {
            hud.show(level: level, onBuiltInDisplay: false)
            autoBrightness.userChangedLevel()
        }
        return true
    }

    /// Brightness keys arrive as media keys (NX_KEYTYPE_BRIGHTNESS_UP/DOWN) or, from some keyboards,
    /// as regular key codes 144 and 145.
    private func brightnessKey(type: CGEventType, event: CGEvent) -> (Key, isDown: Bool, Source)? {
        if type == .keyDown || type == .keyUp {
            switch event.getIntegerValueField(.keyboardEventKeycode) {
            case 144: return (.up, type == .keyDown, .keyboard)
            case 145: return (.down, type == .keyDown, .keyboard)
            default: return nil
            }
        }

        guard type.rawValue == Self.systemDefinedType,
              let nsEvent = NSEvent(cgEvent: event),
              nsEvent.subtype.rawValue == 8 else { return nil }
        let isDown = (nsEvent.data1 & 0xFF00) >> 8 == 0xA
        switch (nsEvent.data1 & 0xFFFF_0000) >> 16 {
        case 2: return (.up, isDown, .media)
        case 3: return (.down, isDown, .media)
        default: return nil
        }
    }
}
