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

    private static let monitorStepPercent = 5
    /// Same step size macOS uses.
    private static let builtInStep: Float = 1 / 16
    /// NX_SYSDEFINED, which carries media keys.
    private static let systemDefinedType: UInt32 = 14

    private let ddc = ExternalMonitorDDC()
    private let hud = MonitorBrightnessHUD()
    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var screenObserver: NSObjectProtocol?
    /// Keys whose press was swallowed; their release is swallowed too, even if modifiers changed.
    private var heldKeys: Set<Key> = []
    private var lastPress: (source: Source, date: Date)?

    func start() {
        guard eventTap == nil else { return }
        installTap()
        guard eventTap != nil else { return }

        ddc.refresh()
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let ddc = self?.ddc else { return }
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
        if let screenObserver {
            NotificationCenter.default.removeObserver(screenObserver)
        }
        screenObserver = nil
        heldKeys.removeAll()
        lastPress = nil
        hud.hide()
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
        guard modifiers.isEmpty || modifiers == .maskCommand, ddc.isAvailable else { return false }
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

        let percent = key == .up ? Self.monitorStepPercent : -Self.monitorStepPercent
        ddc.adjust(byPercent: percent) { [weak self] level in
            guard let self, self.eventTap != nil else { return }
            self.hud.show(level: level, onBuiltInDisplay: false)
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
