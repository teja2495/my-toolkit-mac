import Foundation
import Network

enum PhoneBridgeProtocol {
    static let version = 2
    static let serviceType = "_tk-toolkit-phone._tcp"

    static let pairHello = "pair.hello"
    static let pairChallenge = "pair.challenge"
    static let pairDecision = "pair.decision"
    static let pairComplete = "pair.complete"
    static let error = "error"
    static let listFiles = "files.list"
    static let listFilesResult = "files.list.result"
    static let readFile = "file.read"
    static let readFileResult = "file.read.result"
    static let shareFileChunk = "file.share.chunk"
    static let shareFileResult = "file.share.result"
    static let setClipboard = "clipboard.set"
    static let setClipboardResult = "clipboard.set.result"
    static let captureScreen = "screen.capture"
    static let captureScreenResult = "screen.capture.result"
    static let vaultOffer = "vault.offer"
    static let vaultRequest = "vault.request"
    static let vaultChunk = "vault.chunk"
    static let vaultSaved = "vault.saved"
    static let vaultUnavailable = "vault.unavailable"
    static let vaultSync = "vault.sync"
    static let vaultRemove = "vault.remove"
}

struct PhoneTrustedDevice: Identifiable, Codable, Equatable {
    let id: String
    var name: String
    var publicKeyBase64: String
    var pairedAt: Date
    var lastSeenAt: Date
}

struct DiscoveredPhoneDevice: Identifiable, Equatable {
    let id: String
    let name: String
    let endpoint: NWEndpoint
    let advertisedDeviceId: String?
    let advertisedDeviceName: String?
}

struct PendingPhonePairing: Identifiable, Equatable {
    let id: String
    let deviceId: String
    let deviceName: String
    let verificationCode: String
}

enum PhoneConnectionState: Equatable {
    case idle
    case browsing
    case pairing
    case connected(String)
    case error(String)

    var label: String {
        switch self {
        case .idle: return "Idle"
        case .browsing: return "Looking for Android phones"
        case .pairing: return "Pairing"
        case .connected(let name): return "Connected to \(name)"
        case .error(let message): return message
        }
    }
}

nonisolated enum PhoneFileCategory: String, CaseIterable, Identifiable, Sendable {
    case photosVideos = "photos_videos"
    case documents
    case music
    case other

    static var allCases: [PhoneFileCategory] {
        [.photosVideos, .documents]
    }

    var id: String { rawValue }

    var title: String {
        switch self {
        case .photosVideos: return "Photos & Videos"
        case .documents: return "Other"
        case .music: return "Audio"
        case .other: return "Other"
        }
    }
}

nonisolated struct PhoneFileItem: Identifiable, Equatable, Sendable {
    let id: String
    let filename: String
    let documentURI: String
    let size: Int64
    let modifiedDate: Date
    let mimeType: String
    let isDirectory: Bool
    let thumbnailData: Data?
    /// Absolute path on the phone, set when the item was listed over ADB.
    var adbPath: String? = nil

    func withThumbnailData(_ data: Data?) -> PhoneFileItem {
        PhoneFileItem(
            id: id,
            filename: filename,
            documentURI: documentURI,
            size: size,
            modifiedDate: modifiedDate,
            mimeType: mimeType,
            isDirectory: isDirectory,
            thumbnailData: data,
            adbPath: adbPath
        )
    }
}

enum MacSharedFileCategory: String, CaseIterable {
    case desktop = "mac_desktop"
    case downloads = "mac_downloads"

    var directory: FileManager.SearchPathDirectory {
        switch self {
        case .desktop:
            return .desktopDirectory
        case .downloads:
            return .downloadsDirectory
        }
    }
}
