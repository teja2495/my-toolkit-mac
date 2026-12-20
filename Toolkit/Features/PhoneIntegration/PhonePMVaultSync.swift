import CryptoKit
import Foundation
import OSLog

/// Copies the PM vault to a paired phone once a day, or when asked to from either side.
///
/// The vault leaves this Mac exactly as PM stores it, encrypted with the master password, inside the
/// bridge's own encryption. Toolkit never sees the password or anything in the vault. Off until turned
/// on for a phone, which is remembered by its pairing key: a device that pairs later, even one
/// claiming the same ID, gets nothing.
@MainActor
final class PhonePMVaultSync {
    /// What the phone needs to derive the key. Names, dates and counts in `vault.json` stay here.
    private nonisolated struct KeyParameters: Codable {
        let encryption_algo: String
        let kdf_algo: String
        let kdf_iter: Int
        let have_keyfile: Int
    }

    private nonisolated struct Stamp: Equatable {
        let size: Int
        let modified: Date
    }

    private nonisolated struct Snapshot {
        let data: Data
        let sha256: String
        let parameters: KeyParameters
    }

    private struct Peer {
        let grantID = UUID()
        let connectionID: String
        let publicKey: String
        let send: ([String: Any]) -> Void
    }

    enum Status {
        case idle, syncing, failed
    }

    private static let enabledKeysKey = "phoneIntegration.\(PMCompatibility.namespace)VaultPhoneKeys"
    private static let supportedKeysKey = "phoneIntegration.\(PMCompatibility.namespace)VaultSupportedKeys"
    private static let lastSyncedKey = "phoneIntegration.\(PMCompatibility.namespace)VaultLastSynced"
    private static let syncInterval: TimeInterval = 24 * 60 * 60
    /// How often a connected phone is checked for being due; also how soon a failed sync is tried again.
    private static let dueCheckInterval: Duration = .seconds(60 * 60)
    private static let confirmationTimeout: Duration = .seconds(60)
    private nonisolated static let chunkSize = 256 * 1024
    private nonisolated static let maxVaultSize = 64 * 1024 * 1024
    private nonisolated static let logger = Logger(subsystem: "com.tk.toolkit", category: "PMVaultSync")

    var onChange: () -> Void = {}
    private(set) var status = Status.idle {
        didSet { onChange() }
    }

    private let defaults: UserDefaults
    private var peer: Peer?
    private var dailyTask: Task<Void, Never>?
    private var timeoutTask: Task<Void, Never>?
    private var offered: Snapshot?
    private var awaitedSHA256: String?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    nonisolated static var isPMInstalled: Bool { vaultFolder() != nil }

    func isEnabled(publicKey: String) -> Bool {
        enabledKeys.contains(publicKey)
    }

    /// Whether the phone said it takes a vault, which only the author's own build of Toolkit does.
    func isSupported(publicKey: String) -> Bool {
        (defaults.stringArray(forKey: Self.supportedKeysKey) ?? []).contains(publicKey)
    }

    func setSupported(_ isSupported: Bool, publicKey: String) {
        var keys = Set(defaults.stringArray(forKey: Self.supportedKeysKey) ?? [])
        if isSupported { keys.insert(publicKey) } else { keys.remove(publicKey) }
        defaults.set(keys.sorted(), forKey: Self.supportedKeysKey)
    }

    func setEnabled(_ isEnabled: Bool, publicKey: String) {
        var keys = enabledKeys
        if isEnabled { keys.insert(publicKey) } else { keys.remove(publicKey) }
        defaults.set(keys.sorted(), forKey: Self.enabledKeysKey)
        if !isEnabled { setLastSynced(nil, publicKey: publicKey) }
    }

    /// When the phone last confirmed that it has the current vault.
    func lastSynced(publicKey: String) -> Date? {
        defaults.dictionary(forKey: Self.lastSyncedKey)?[publicKey] as? Date
    }

    private func setLastSynced(_ date: Date?, publicKey: String) {
        var dates = defaults.dictionary(forKey: Self.lastSyncedKey) ?? [:]
        dates[publicKey] = date
        defaults.set(dates, forKey: Self.lastSyncedKey)
    }

    /// Call once the phone is authenticated. A phone that is turned off is told to delete its copy.
    func connect(connectionID: String, publicKey: String, send: @escaping ([String: Any]) -> Void) {
        disconnect()
        guard isEnabled(publicKey: publicKey), isSupported(publicKey: publicKey) else {
            send(["type": PhoneBridgeProtocol.vaultRemove])
            return
        }
        peer = Peer(connectionID: connectionID, publicKey: publicKey, send: send)
        dailyTask = Task { [weak self] in
            while !Task.isCancelled {
                if let self, self.isDue(publicKey: publicKey) { await self.sync() }
                try? await Task.sleep(for: Self.dueCheckInterval)
            }
        }
    }

    func disconnect() {
        dailyTask?.cancel()
        dailyTask = nil
        peer = nil
        finish(.idle)
    }

    private func isDue(publicKey: String) -> Bool {
        guard let last = lastSynced(publicKey: publicKey) else { return true }
        return abs(last.timeIntervalSinceNow) >= Self.syncInterval
    }

    /// Offers the vault now. The phone asks for it only if its copy differs.
    func sync() async {
        guard let grantID = peer?.grantID, status != .syncing else { return }
        status = .syncing
        let snapshot = await Task.detached(priority: .userInitiated) {
            Self.vaultFolder().flatMap(Self.snapshot)
        }.value
        guard let peer, peer.grantID == grantID, isEnabled(publicKey: peer.publicKey) else { return }
        guard let snapshot else {
            finish(.failed)
            peer.send(["type": PhoneBridgeProtocol.vaultUnavailable])
            return
        }
        offered = snapshot
        awaitedSHA256 = snapshot.sha256
        timeoutTask = Task { [weak self] in
            try? await Task.sleep(for: Self.confirmationTimeout)
            if !Task.isCancelled { self?.finish(.failed) }
        }
        peer.send([
            "type": PhoneBridgeProtocol.vaultOffer,
            "sha256": snapshot.sha256,
            "size": snapshot.data.count,
            "encryption_algo": snapshot.parameters.encryption_algo,
            "kdf_algo": snapshot.parameters.kdf_algo,
            "kdf_iter": snapshot.parameters.kdf_iter,
            "have_keyfile": snapshot.parameters.have_keyfile,
        ])
    }

    /// The phone has the offered vault, checked and saved.
    func handleSaved(_ json: [String: Any], connectionID: String) {
        guard let peer, peer.connectionID == connectionID, let awaitedSHA256,
              json["sha256"] as? String == awaitedSHA256 else { return }
        setLastSynced(Date(), publicKey: peer.publicKey)
        finish(.idle)
    }

    private func finish(_ status: Status) {
        timeoutTask?.cancel()
        timeoutTask = nil
        offered = nil
        awaitedSHA256 = nil
        self.status = status
    }

    /// The phone doesn't have the offered vault yet.
    func handleRequest(_ json: [String: Any], connectionID: String) {
        guard let peer, peer.connectionID == connectionID, let offered,
              json["sha256"] as? String == offered.sha256 else { return }
        self.offered = nil
        let count = (offered.data.count + Self.chunkSize - 1) / Self.chunkSize
        for index in 0..<count {
            let start = index * Self.chunkSize
            let chunk = offered.data[start..<min(start + Self.chunkSize, offered.data.count)]
            peer.send([
                "type": PhoneBridgeProtocol.vaultChunk,
                "sha256": offered.sha256,
                "chunkIndex": index,
                "data": chunk.base64EncodedString(),
            ])
        }
        Self.logger.debug("Sent the encrypted vault")
    }

    private var enabledKeys: Set<String> {
        Set(defaults.stringArray(forKey: Self.enabledKeysKey) ?? [])
    }

    // MARK: - Files

    /// The primary vault: the App Store app's container, or the website version's Documents folder.
    private nonisolated static func vaultFolder() -> URL? {
        guard !PMCompatibility.product.isEmpty else { return nil }
        let home = FileManager.default.homeDirectoryForCurrentUser
        return [
            "Library/Containers/in.sinew.\(PMCompatibility.product)-Desktop/Data/Documents/Vaults/primary",
            "Documents/\(PMCompatibility.product)/Vaults/primary",
        ]
        .map { home.appendingPathComponent($0, isDirectory: true) }
        .first { FileManager.default.fileExists(atPath: database(in: $0).path) }
    }

    private nonisolated static func database(in folder: URL) -> URL {
        folder.appendingPathComponent("vault.\(PMCompatibility.namespace)db")
    }

    private nonisolated static func stamp(in folder: URL) -> Stamp? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: database(in: folder).path),
              let size = attributes[.size] as? Int, let modified = attributes[.modificationDate] as? Date
        else { return nil }
        return Stamp(size: size, modified: modified)
    }

    private nonisolated static func boundedRead(_ url: URL, limit: Int) throws -> Data {
        guard try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let size = try file.seekToEnd()
        guard size > 0, size <= limit else { throw CocoaError(.fileReadTooLarge) }
        try file.seek(toOffset: 0)
        guard let data = try file.read(upToCount: Int(size) + 1), data.count == size else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return data
    }

    /// nil while PM is saving: a journal is open, or the file changed while it was read.
    private nonisolated static func snapshot(of folder: URL) -> Snapshot? {
        guard let before = stamp(in: folder), before.size > 0, before.size <= maxVaultSize, !isBeingSaved(folder) else { return nil }
        do {
            let parameters = try JSONDecoder().decode(
                KeyParameters.self, from: boundedRead(folder.appendingPathComponent("vault.json"), limit: 1024 * 1024)
            )
            guard parameters.encryption_algo == "aes-256-cbc", parameters.kdf_algo == "pbkdf2",
                  (1...2_000_000).contains(parameters.kdf_iter), parameters.have_keyfile == 0,
                  before.size % 1024 == 0 else { return nil }
            let data = try boundedRead(database(in: folder), limit: maxVaultSize)
            guard data.count == before.size, stamp(in: folder) == before, !isBeingSaved(folder) else { return nil }
            // Only ever send an encrypted file.
            guard !data.starts(with: Data("SQLite format 3\0".utf8)) else {
                logger.error("The vault isn't encrypted; not syncing it")
                return nil
            }
            let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            return Snapshot(data: data, sha256: hash, parameters: parameters)
        } catch {
            logger.error("Reading the vault failed: \(error.localizedDescription, privacy: .private)")
            return nil
        }
    }

    private nonisolated static func isBeingSaved(_ folder: URL) -> Bool {
        let journal = database(in: folder).path + "-journal"
        let size = (try? FileManager.default.attributesOfItem(atPath: journal))?[.size] as? Int
        return (size ?? 0) > 0
    }
}

// Keep the installed application's identifiers and existing on-disk keys stable across the PM rename.
nonisolated enum PMCompatibility {
    // Personal builds bundle the product name. A clean checkout leaves PM disconnected.
    static let product: String = {
        guard let url = Bundle.main.url(forResource: "PMProduct.local", withExtension: "txt"),
              let raw = try? String(contentsOf: url, encoding: .utf8) else { return "" }
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return value.allSatisfy { $0.isASCII && $0.isLetter } ? value : ""
    }()
    static let namespace = product.isEmpty ? "pm" : product.lowercased()
}
