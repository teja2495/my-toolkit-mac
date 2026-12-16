import AppKit
import Foundation
import IOKit
import IOKit.ps
import os

/// Keeps the Mac running with the lid closed while it is on AC power, so remote sessions stay reachable.
/// macOS ignores power assertions on lid close, so this toggles `pmset disablesleep`, which needs root.
/// A one-time admin prompt installs a sudoers rule that allows only those two pmset commands.
/// On battery (or when stopped / the app quits) sleep is re-enabled; unplugging with the lid
/// already closed puts the Mac to sleep right away.
@MainActor
final class StayAwakeLidClosedFeature: AppFeature {
    let id = "stay-awake-lid-closed"

    private static let sudoersPath = "/etc/sudoers.d/toolkit-stay-awake-lid-closed"
    private static let pmsetPath = "/usr/bin/pmset"
    private static let logger = Logger(subsystem: "Toolkit", category: "StayAwakeLidClosed")

    private var powerSource: CFRunLoopSource?
    private var terminateObserver: NSObjectProtocol?
    private var appliedSleepDisabled: Bool?
    private var hasRequestedInstall = false

    func start() {
        guard powerSource == nil else { return }

        let context = Unmanaged.passUnretained(self).toOpaque()
        if let source = IOPSNotificationCreateRunLoopSource({ context in
            guard let context else { return }
            let feature = Unmanaged<StayAwakeLidClosedFeature>.fromOpaque(context).takeUnretainedValue()
            MainActor.assumeIsolated {
                feature.applyForCurrentPowerSource()
            }
        }, context)?.takeRetainedValue() {
            CFRunLoopAddSource(CFRunLoopGetMain(), source, .defaultMode)
            powerSource = source
        }

        terminateObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil,
            queue: .main
        ) { _ in
            MainActor.assumeIsolated { [weak self] in
                self?.restoreSleepSynchronously()
            }
        }

        applyForCurrentPowerSource()
    }

    func stop() {
        if let powerSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), powerSource, .defaultMode)
        }
        powerSource = nil
        if let terminateObserver {
            NotificationCenter.default.removeObserver(terminateObserver)
        }
        terminateObserver = nil
        restoreSleepSynchronously()
    }

    private func applyForCurrentPowerSource() {
        let shouldDisableSleep = Self.isOnACPower()
        guard shouldDisableSleep != appliedSleepDisabled else { return }

        guard Self.isSudoersRuleInstalled() else {
            // Nothing to undo if the rule was never installed; only ask for it when it is needed.
            guard shouldDisableSleep, !hasRequestedInstall else { return }
            hasRequestedInstall = true
            installSudoersRule { [weak self] installed in
                if installed { self?.applyForCurrentPowerSource() }
            }
            return
        }

        appliedSleepDisabled = shouldDisableSleep
        let sleepNowIfLidClosed = !shouldDisableSleep && Self.isLidClosed()
        Self.logger.notice("Setting disablesleep=\(shouldDisableSleep) (lid closed: \(sleepNowIfLidClosed))")
        DispatchQueue.global(qos: .utility).async {
            Self.setSleepDisabled(shouldDisableSleep)
            if sleepNowIfLidClosed {
                Self.run(Self.pmsetPath, ["sleepnow"])
            }
        }
    }

    private func restoreSleepSynchronously() {
        guard appliedSleepDisabled == true else {
            appliedSleepDisabled = nil
            return
        }
        appliedSleepDisabled = nil
        Self.setSleepDisabled(false)
    }

    private func installSudoersRule(completion: @escaping @MainActor (Bool) -> Void) {
        let user = NSUserName()
        let rule = "\(user) ALL=(root) NOPASSWD: \(Self.pmsetPath) -a disablesleep 0, \(Self.pmsetPath) -a disablesleep 1\n"
        let tempPath = NSTemporaryDirectory() + "toolkit-stay-awake-sudoers"
        do {
            try rule.write(toFile: tempPath, atomically: true, encoding: .utf8)
        } catch {
            completion(false)
            return
        }

        // Validate with visudo before installing so a bad file can never break sudo.
        let shell = "/usr/sbin/visudo -cf '\(tempPath)' && /usr/bin/install -m 0440 -o root -g wheel '\(tempPath)' '\(Self.sudoersPath)'"
        let script = "do shell script \"\(shell)\" with administrator privileges with prompt \"Toolkit needs permission to keep your Mac awake with the lid closed while plugged in.\""

        DispatchQueue.global(qos: .userInitiated).async {
            let succeeded = Self.run("/usr/bin/osascript", ["-e", script])
            try? FileManager.default.removeItem(atPath: tempPath)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    Self.logger.notice("Sudoers rule install succeeded: \(succeeded)")
                    completion(succeeded && Self.isSudoersRuleInstalled())
                }
            }
        }
    }

    nonisolated private static func setSleepDisabled(_ disabled: Bool) {
        run("/usr/bin/sudo", ["-n", pmsetPath, "-a", "disablesleep", disabled ? "1" : "0"])
    }

    @discardableResult
    nonisolated private static func run(_ executable: String, _ arguments: [String]) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus == 0
        } catch {
            return false
        }
    }

    nonisolated private static func isSudoersRuleInstalled() -> Bool {
        FileManager.default.fileExists(atPath: sudoersPath)
    }

    nonisolated private static func isOnACPower() -> Bool {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let type = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() else {
            return false
        }
        return (type as String) == kIOPMACPowerKey
    }

    nonisolated private static func isLidClosed() -> Bool {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard service != 0 else { return false }
        defer { IOObjectRelease(service) }
        let value = IORegistryEntryCreateCFProperty(service, "AppleClamshellState" as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue()
        return (value as? Bool) ?? false
    }
}
