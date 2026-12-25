import AppKit

enum PhoneScreenshot {
    private enum CaptureError: LocalizedError {
        case adbMissing
        case noPhone
        case captureFailed
        case invalidImage

        var errorDescription: String? {
            switch self {
            case .adbMissing:
                return "ADB was not found. Install Android SDK Platform-Tools."
            case .noPhone:
                return "No phone is connected over ADB."
            case .captureFailed:
                return "ADB screen capture failed. Check that the phone is connected and authorized."
            case .invalidImage:
                return "The phone did not return a valid PNG screenshot."
            }
        }
    }

    @MainActor private static var copyTask: Task<Void, Never>?

    /// Captures the phone's screen and puts the image on the clipboard. Uses ADB when it works,
    /// otherwise asks the companion app over the network bridge.
    /// Ignored while a previous capture is still in flight.
    @MainActor
    static func copyToPasteboard(bridge: PhoneBridgeController) {
        guard copyTask == nil else { return }
        copyTask = Task { @MainActor in
            defer { copyTask = nil }
            do {
                let imageData = try await capture(bridge: bridge)
                let item = NSPasteboardItem()
                item.setData(imageData.png, forType: .png)
                item.setData(imageData.tiff, forType: .tiff)

                let pasteboard = NSPasteboard.general
                pasteboard.clearContents()
                if !pasteboard.writeObjects([item]) {
                    NSSound.beep()
                }
            } catch {
                NSLog("Phone screenshot: %@", error.localizedDescription)
                NSSound.beep()
            }
        }
    }

    @MainActor
    private static func capture(bridge: PhoneBridgeController) async throws -> (png: Data, tiff: Data) {
        do {
            return try await capture()
        } catch {
            guard bridge.isBridgeConnected else {
                // Kick off a reconnect so the next attempt can use the companion app.
                bridge.refreshConnectionData()
                throw error
            }
            let png = try await withCheckedThrowingContinuation { continuation in
                bridge.requestScreenCapture { continuation.resume(with: $0) }
            }
            return try decodedPNG(png)
        }
    }

    static func capture() async throws -> (png: Data, tiff: Data) {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(with: Result { try captureWithADB() })
            }
        }
    }

    private static func captureWithADB() throws -> (png: Data, tiff: Data) {
        guard let adb = adbExecutable() else { throw CaptureError.adbMissing }
        guard let serial = PhoneADBClient.phoneSerial() else { throw CaptureError.noPhone }

        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: adb)
        process.arguments = ["-s", serial, "exec-out", "screencap", "-p"]
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()

        let timeout = DispatchWorkItem {
            if process.isRunning {
                process.terminate()
            }
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + 10, execute: timeout)
        defer { timeout.cancel() }

        // Drain stdout before waiting for the process. A screenshot can exceed the pipe's capacity.
        let png = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationReason == .exit, process.terminationStatus == 0 else {
            throw CaptureError.captureFailed
        }
        return try decodedPNG(png)
    }

    private static func decodedPNG(_ png: Data) throws -> (png: Data, tiff: Data) {
        guard png.starts(with: [137, 80, 78, 71, 13, 10, 26, 10]),
              let bitmap = NSBitmapImageRep(data: png),
              let tiff = bitmap.tiffRepresentation else {
            throw CaptureError.invalidImage
        }
        return (png, tiff)
    }

    nonisolated static func adbExecutable() -> String? {
        let environment = ProcessInfo.processInfo.environment
        let sdkPaths = [environment["ANDROID_HOME"], environment["ANDROID_SDK_ROOT"]]
            .compactMap { $0 }
            .filter { !$0.isEmpty }
            .map { "\($0)/platform-tools/adb" }
        let pathExecutables = (environment["PATH"] ?? "")
            .split(separator: ":")
            .filter { $0.hasPrefix("/") }
            .map { "\($0)/adb" }
        let commonPaths = [
            "\(NSHomeDirectory())/Library/Android/sdk/platform-tools/adb",
            "/opt/homebrew/bin/adb",
            "/usr/local/bin/adb"
        ]
        return (sdkPaths + pathExecutables + commonPaths).first {
            FileManager.default.isExecutableFile(atPath: $0)
        }
    }
}
