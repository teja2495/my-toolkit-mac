import AppKit
import AVFoundation
import Combine
import CryptoKit
import Foundation
import ImageIO
import Network
import OSLog
import UniformTypeIdentifiers

@MainActor
final class PhoneBridgeController: ObservableObject {
    private static let maxFilesPerCategory = 30
    private static let adbThumbnailBatchSize = 10
    private static let adbGeneratedThumbnailBatchSize = 3
    private static let maxCachedADBThumbnails = 500
    private static let maxShareChunkSizeBytes = 256 * 1024
    private static let nonDocumentFileExtensions: Set<String> = [
        "apk",
        "avif",
        "bmp",
        "data",
        "db",
        "gif",
        "heic",
        "jpeg",
        "jpg",
        "m4a",
        "m4v",
        "mkv",
        "mov",
        "mp3",
        "mp4",
        "png",
        "wav",
        "webm",
        "webp"
    ]

    @Published private(set) var discoveredDevices: [DiscoveredPhoneDevice] = []
    @Published private(set) var trustedDevices: [PhoneTrustedDevice]
    @Published private(set) var pendingPairing: PendingPhonePairing?
    @Published private(set) var connectionState: PhoneConnectionState = .idle {
        didSet {
            updateClipboardMonitoringIfNeeded()
        }
    }
    @Published private(set) var fileItems: [PhoneFileItem] = []
    @Published private(set) var isLoadingFiles: Bool = false
    @Published private(set) var fileBrowserMessage: String = "Pair and connect to an Android phone to browse files."
    @Published private(set) var transferStatusMessage: String = ""
    /// Name of the paired phone when its files are being read over ADB instead of the network bridge.
    @Published private(set) var adbDeviceName: String?
    /// Name of a paired phone that ADB can reach but that stays unused after a manual disconnect.
    @Published private(set) var disconnectedADBDeviceName: String?
    @Published var selectedCategory: PhoneFileCategory = .photosVideos {
        didSet {
            refreshVisibleFileItems()
        }
    }

    /// Pairing keys of the phones that get the encrypted PM vault.
    @Published private(set) var pmVaultPhoneKeys: Set<String> = []

    private let pmVaultSync = PhonePMVaultSync()
    private let store = PhoneBridgeStore()
    private let crypto = PhoneBridgeCrypto()
    private let queue = DispatchQueue(label: "com.tk.toolkit.phone-bridge", qos: .userInitiated)
    private let logger = Logger(subsystem: "com.tk.toolkit", category: "PhoneBridge")
    private var browser: NWBrowser?
    private var connectingConnection: NWConnection?
    private var activePairing: ActivePairing? {
        didSet {
            if oldValue?.id != activePairing?.id {
                latestMediaDownloadTimeout?.cancel()
                latestMediaDownloadTimeout = nil
                latestMediaCopyState = nil
                failScreenCaptures(PhoneBridgeControllerError.connectionClosed)
                pmVaultSync.disconnect()
            }
            updateClipboardMonitoringIfNeeded()
        }
    }
    private var allDiscoveredDevices: [DiscoveredPhoneDevice] = []
    private var connectedServiceName: String?
    private var fileRequestRetryTask: Task<Void, Never>?
    private var reconnectingServiceNames: Set<String> = []
    private var manuallyDisconnectedServiceName: String?
    /// Set by a manual disconnect; keeps ADB and auto-reconnect off until the user connects again.
    private var isManuallyDisconnected = false
    private var cachedFileItemsByCategory: [PhoneFileCategory: [PhoneFileItem]] = [:]
    private var queuedFileCategories: [PhoneFileCategory] = []
    private var activeFileRequestCategory: PhoneFileCategory?
    private var activeFileRequestID: String?
    private var activeFileTransfers: [String: ActiveFileTransfer] = [:]
    private var activeScreenCaptures: [String: ActiveScreenCapture] = [:]
    private enum LatestMediaCopyState {
        case preparing
        case awaitingStaleList
        case awaitingList
        case downloading
    }
    private var latestMediaCopyState: LatestMediaCopyState?
    private var latestMediaCopyStartedAt = Date.distantPast
    private var latestMediaDownloadTimeout: Task<Void, Never>?
    private var queuedOutgoingShareFiles: [OutgoingShareFile] = []
    private var activeOutgoingShareRequestIDs: Set<String> = []
    private var activeIncomingShareTransfers: [String: IncomingShareTransfer] = [:]
    private var isStarted = false
    private var clipboardMonitorTimer: Timer?
    private var isClipboardSyncEnabled = true
    private var lastObservedClipboardChangeCount: Int?
    private var lastSyncedClipboardText: String?
    private var lastConnectionDataRefreshAt = Date.distantPast
    private var adbDevice: PhoneADBDevice?
    private var adbDeviceDetailsBySerial: [String: PhoneADBDevice] = [:]
    private var adbMonitorTask: Task<Void, Never>?
    private var adbListTask: Task<Void, Never>?
    private var adbThumbnailTask: Task<Void, Never>?
    /// Keeps loaded thumbnails across ADB reconnects, which clear the file lists.
    private var adbThumbnailCache: [String: Data] = [:]

    init() {
        trustedDevices = store.trustedDevices()
        refreshPMVaultPhoneKeys()
        pmVaultSync.onChange = { [weak self] in self?.objectWillChange.send() }
    }

    var pmVaultStatus: PhonePMVaultSync.Status { pmVaultSync.status }

    func canSyncPMVault(to device: PhoneTrustedDevice) -> Bool {
        PhonePMVaultSync.isPMInstalled && pmVaultSync.isSupported(publicKey: device.publicKeyBase64)
    }

    func pmVaultLastSynced(for device: PhoneTrustedDevice) -> Date? {
        pmVaultSync.lastSynced(publicKey: device.publicKeyBase64)
    }

    func isConnected(to device: PhoneTrustedDevice) -> Bool {
        guard case .connected = connectionState else { return false }
        return activePairing?.remotePublicKeyBase64 == device.publicKeyBase64
    }

    func syncPMVault() {
        Task { await pmVaultSync.sync() }
    }

    func setPMVaultSyncEnabled(_ isEnabled: Bool, for device: PhoneTrustedDevice) {
        guard !isEnabled || shouldAutoApproveTrustedDevice(deviceId: device.id, remotePublicKeyBase64: device.publicKeyBase64) else { return }
        pmVaultSync.setEnabled(isEnabled, publicKey: device.publicKeyBase64)
        refreshPMVaultPhoneKeys()
        if case .connected = connectionState, let activePairing,
           activePairing.remotePublicKeyBase64 == device.publicKeyBase64 {
            startPMVaultSync(pairing: activePairing)
        }
    }

    private func refreshPMVaultPhoneKeys() {
        pmVaultPhoneKeys = Set(trustedDevices.map(\.publicKeyBase64).filter(pmVaultSync.isEnabled))
    }

    /// Only for a phone that proved it holds its pairing key, so never before `pair.complete`.
    private func startPMVaultSync(pairing: ActivePairing) {
        pmVaultSync.connect(connectionID: pairing.id, publicKey: pairing.remotePublicKeyBase64) { [weak self] payload in
            guard let self, self.activePairing?.id == pairing.id else { return }
            self.sendEncrypted(payload, pairing: pairing)
        }
    }

    func start() {
        startADBMonitoring()
        guard browser == nil else { return }
        isStarted = true
        updateClipboardMonitoringIfNeeded()
        logger.debug("Starting phone bridge browser")
        let browser = NWBrowser(
            for: .bonjourWithTXTRecord(type: PhoneBridgeProtocol.serviceType, domain: nil),
            using: .tcp
        )
        browser.stateUpdateHandler = { [weak self, weak browser] state in
            Task { @MainActor in
                guard let self, let browser, self.browser === browser else { return }
                switch state {
                case .ready:
                    self.logger.debug("Browser ready")
                case .failed(let error):
                    self.logger.error("Browser failed: \(error.localizedDescription, privacy: .public)")
                    self.browser = nil
                    if self.connectingConnection == nil && self.activePairing == nil {
                        self.connectionState = .error(error.localizedDescription)
                        self.transferStatusMessage = error.localizedDescription
                    }
                case .cancelled:
                    self.logger.debug("Browser cancelled")
                default:
                    break
                }
            }
        }
        browser.browseResultsChangedHandler = { [weak self, weak browser] results, _ in
            var devicesByID: [String: DiscoveredPhoneDevice] = [:]
            for result in results {
                guard case let .service(name: name, type: _, domain: _, interface: _) = result.endpoint else {
                    continue
                }
                let advertisedDeviceId: String?
                let advertisedDeviceName: String?
                if case let .bonjour(txtRecord) = result.metadata {
                    advertisedDeviceId = txtRecord.dictionary["deviceId"]
                    advertisedDeviceName = txtRecord.dictionary["deviceName"]
                } else {
                    advertisedDeviceId = nil
                    advertisedDeviceName = nil
                }
                let device = DiscoveredPhoneDevice(
                    id: advertisedDeviceId ?? name,
                    name: name,
                    endpoint: result.endpoint,
                    advertisedDeviceId: advertisedDeviceId,
                    advertisedDeviceName: advertisedDeviceName
                )
                if devicesByID[device.id] == nil {
                    devicesByID[device.id] = device
                }
            }
            let devices = Array(devicesByID.values)
            Task { @MainActor in
                guard let self, let browser, self.browser === browser else { return }
                self.allDiscoveredDevices = devices.sorted {
                    $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
                }
                self.reconnectingServiceNames.formIntersection(Set(devices.map(\.name)))
                self.logger.debug("Discovered devices count=\(devices.count)")
                self.refreshDiscoveredDevices()
                self.attemptAutoReconnectIfPossible()
            }
        }
        self.browser = browser
        if connectingConnection == nil && activePairing == nil {
            connectionState = .browsing
        }
        browser.start(queue: queue)
    }

    func stop() {
        logger.debug("Stopping phone bridge browser and active pairing")
        isStarted = false
        stopClipboardMonitoring()
        browser?.cancel()
        browser = nil
        connectingConnection?.cancel()
        connectingConnection = nil
        activePairing?.connection.cancel()
        activePairing = nil
        pendingPairing = nil
        fileRequestRetryTask?.cancel()
        fileRequestRetryTask = nil
        fileItems = []
        fileBrowserMessage = "Pair and connect to an Android phone to browse files."
        transferStatusMessage = ""
        isLoadingFiles = false
        connectedServiceName = nil
        manuallyDisconnectedServiceName = nil
        isManuallyDisconnected = false
        allDiscoveredDevices = []
        discoveredDevices = []
        reconnectingServiceNames = []
        cachedFileItemsByCategory = [:]
        queuedFileCategories = []
        activeFileRequestCategory = nil
        activeFileTransfers = [:]
        queuedOutgoingShareFiles = []
        activeOutgoingShareRequestIDs = []
        lastObservedClipboardChangeCount = nil
        lastSyncedClipboardText = nil
        cleanupIncomingShareTransfers()
        stopADBMonitoring()
        connectionState = .idle
    }

    func setClipboardSyncEnabled(_ isEnabled: Bool) {
        isClipboardSyncEnabled = isEnabled
        updateClipboardMonitoringIfNeeded()
        if isEnabled, isStarted {
            syncCurrentClipboardIfPossible(force: false)
        }
    }

    func refreshConnectionData(restartDiscovery: Bool = false) {
        let now = Date()
        guard now.timeIntervalSince(lastConnectionDataRefreshAt) >= 0.5 else { return }
        lastConnectionDataRefreshAt = now
        trustedDevices = store.trustedDevices()

        refreshDiscoveredDevices()
        guard activePairing == nil, connectingConnection == nil else { return }
        if restartDiscovery {
            browser?.cancel()
            browser = nil
            allDiscoveredDevices = []
            reconnectingServiceNames = []
            refreshDiscoveredDevices()
        }
        start()
        attemptAutoReconnectIfPossible()
    }

    func pair(with device: DiscoveredPhoneDevice) {
        logger.debug("Pair requested for service=\(device.name, privacy: .public)")
        if let activePairing {
            activePairing.connection.cancel()
            self.activePairing = nil
            connectedServiceName = nil
            let error = PhoneBridgeControllerError.connectionClosed
            failAllShareTransfers(error)
            let transfers = activeFileTransfers
            activeFileTransfers = [:]
            transfers.values.forEach { $0.completion(.failure(error)) }
            finishActiveFileRequest()
            queuedFileCategories = []
            cachedFileItemsByCategory = [:]
            fileItems = []
        }
        pendingPairing = nil
        manuallyDisconnectedServiceName = nil
        isManuallyDisconnected = false
        disconnectedADBDeviceName = nil
        connectionState = .pairing

        connectingConnection?.cancel()
        let connection = NWConnection(to: device.endpoint, using: .tcp)
        connectingConnection = connection
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            Task { @MainActor in
                guard let self, let connection, self.connectingConnection === connection else { return }
                switch state {
                case .ready:
                    self.logger.debug("Connection ready for service=\(device.name, privacy: .public)")
                    self.sendPairHello(to: connection, device: device)
                case .failed(let error):
                    self.failConnectionAttempt(connection, serviceName: device.name, error: error)
                default:
                    break
                }
            }
        }
        Task { @MainActor [weak self, weak connection] in
            try? await Task.sleep(for: .seconds(90))
            guard let self, let connection else { return }
            if self.connectingConnection === connection {
                self.failConnectionAttempt(connection, serviceName: device.name, error: PhoneBridgeControllerError.connectionClosed)
            } else if let pairing = self.activePairing, pairing.connection === connection, pairing.session.state != .connected {
                self.disconnect()
            }
        }
        connection.start(queue: queue)
    }

    func approvePendingPairing() {
        guard let activePairing, pendingPairing?.id == activePairing.id, activePairing.session.approve() else { return }
        // Re-pairing after either side forgot trust must never restore an old vault grant.
        pmVaultSync.setEnabled(false, publicKey: activePairing.remotePublicKeyBase64)
        refreshPMVaultPhoneKeys()
        sendEncrypted(
            ["type": PhoneBridgeProtocol.pairDecision, "approved": true],
            pairing: activePairing
        )
        pendingPairing = nil
        connectionState = .pairing
        receiveEncryptedMessages(pairing: activePairing)
    }

    func rejectPendingPairing() {
        guard let activePairing, pendingPairing?.id == activePairing.id else { return }
        sendEncrypted(
            ["type": PhoneBridgeProtocol.pairDecision, "approved": false],
            pairing: activePairing
        )
        activePairing.connection.cancel()
        self.activePairing = nil
        pendingPairing = nil
        reconnectingServiceNames.remove(activePairing.serviceName)
        connectionState = .browsing
        attemptAutoReconnectIfPossible()
    }

    func removeTrustedDevice(id: String) {
        trustedDevices.filter { $0.id == id }.forEach {
            setPMVaultSyncEnabled(false, for: $0)
            pmVaultSync.setSupported(false, publicKey: $0.publicKeyBase64)
        }
        store.removeTrustedDevice(id: id)
        trustedDevices = store.trustedDevices()
        reconnectingServiceNames.removeAll()

        if let activePairing, activePairing.deviceId == id {
            logger.debug("Removing trusted device for active connection deviceId=\(id, privacy: .public); disconnecting")
            disconnect()
            return
        }

        if let pendingPairing, pendingPairing.deviceId == id {
            logger.debug("Removing trusted device for pending connection deviceId=\(id, privacy: .public); cancelling")
            activePairing?.connection.cancel()
            activePairing = nil
            self.pendingPairing = nil
            connectedServiceName = nil
            fileRequestRetryTask?.cancel()
            fileRequestRetryTask = nil
            fileItems = []
            cachedFileItemsByCategory = [:]
            queuedFileCategories = []
            activeFileRequestCategory = nil
            activeFileTransfers = [:]
            isLoadingFiles = false
            fileBrowserMessage = "Pair and connect to an Android phone to browse files."
            transferStatusMessage = ""
            refreshDiscoveredDevices()
            connectionState = browser == nil ? .idle : .browsing
            return
        }

        attemptAutoReconnectIfPossible()
    }

    /// Disconnects the phone from both the network bridge and ADB.
    func disconnectPhone() {
        isManuallyDisconnected = true
        if let connectingConnection {
            connectingConnection.cancel()
            self.connectingConnection = nil
            connectionState = browser == nil ? .idle : .browsing
        }
        disconnect()
        setADBDevice(nil)
        isLoadingFiles = false
        fileBrowserMessage = "Pair and connect to an Android phone to browse files."
        transferStatusMessage = ""
        restartADBMonitoring()
    }

    func connectViaADB() {
        isManuallyDisconnected = false
        disconnectedADBDeviceName = nil
        restartADBMonitoring()
        attemptAutoReconnectIfPossible()
    }

    func disconnect() {
        guard let activePairing else { return }
        logger.debug("Manually disconnecting from service=\(activePairing.serviceName, privacy: .public)")
        manuallyDisconnectedServiceName = activePairing.serviceName
        reconnectingServiceNames.remove(activePairing.serviceName)
        activePairing.connection.cancel()
        self.activePairing = nil
        pendingPairing = nil
        connectedServiceName = nil
        fileRequestRetryTask?.cancel()
        fileRequestRetryTask = nil
        fileItems = []
        cachedFileItemsByCategory = [:]
        queuedFileCategories = []
        activeFileRequestCategory = nil
        activeFileTransfers = [:]
        isLoadingFiles = false
        fileBrowserMessage = "Pair and connect to an Android phone to browse files."
        transferStatusMessage = ""
        refreshDiscoveredDevices()
        connectionState = browser == nil ? .idle : .browsing
        restartADBMonitoring()
    }

    func refreshFiles() {
        guard canRequestFiles else { return }
        if let adbDevice {
            refreshFilesViaADB(adbDevice)
            return
        }
        queuedFileCategories = orderedRefreshCategories().filter { $0 != activeFileRequestCategory }
        processQueuedFileRequestsIfPossible()
    }

    func copyLatestMedia() {
        if let state = latestMediaCopyState {
            // A list request the phone never answered would otherwise block every later copy.
            guard state != .downloading, Date().timeIntervalSince(latestMediaCopyStartedAt) > 15 else { return }
        }
        latestMediaCopyStartedAt = Date()
        latestMediaCopyState = .preparing
        // Same refresh as opening the Toolkit window: restart discovery/reconnect if idle.
        refreshConnectionData()
        Task { [weak self] in
            guard let self else { return }
            // Pick up a USB phone plugged in since the last ADB poll before choosing a source.
            if self.adbDevice == nil { await self.checkADBDevices() }
            guard self.latestMediaCopyState == .preparing || self.latestMediaCopyState == nil else { return }
            self.latestMediaCopyState = nil
            self.beginLatestMediaCopy()
        }
    }

    private func beginLatestMediaCopy() {
        guard canRequestFiles else {
            failLatestMediaCopy("Connect to your Android phone in Toolkit.")
            return
        }
        if let adbDevice {
            copyLatestMediaViaADB(adbDevice)
            return
        }
        // Always fetch a fresh list first; a request already in flight may predate the newest media.
        latestMediaCopyState = activeFileRequestCategory == .photosVideos ? .awaitingStaleList : .awaitingList
        queuedFileCategories.removeAll { $0 == .photosVideos }
        queuedFileCategories.insert(.photosVideos, at: 0)
        processQueuedFileRequestsIfPossible()
    }

    @discardableResult
    func requestLocalFileURL(
        for file: PhoneFileItem,
        completion: @escaping (Result<URL, Error>) -> Void
    ) -> String? {
        if let adbDevice, let remotePath = file.adbPath {
            return requestLocalFileURLViaADB(for: file, remotePath: remotePath, device: adbDevice, completion: completion)
        }
        guard let activePairing else {
            completion(.failure(PhoneBridgeControllerError.noActiveConnection))
            return nil
        }

        let requestID = UUID().uuidString
        activeFileTransfers[requestID] = ActiveFileTransfer(
            file: file,
            completion: completion
        )
        sendEncrypted(
            [
                "type": PhoneBridgeProtocol.readFile,
                "requestId": requestID,
                "documentUri": file.documentURI
            ],
            pairing: activePairing
        )
        return requestID
    }

    /// Whether the companion app is connected over the network bridge and can answer requests.
    var isBridgeConnected: Bool {
        guard activePairing != nil, case .connected = connectionState else { return false }
        return true
    }

    /// Asks the companion app to capture the phone screen; completes with PNG data.
    func requestScreenCapture(completion: @escaping (Result<Data, Error>) -> Void) {
        guard isBridgeConnected, let activePairing else {
            refreshConnectionData()
            completion(.failure(PhoneBridgeControllerError.noScreenCaptureConnection))
            return
        }
        let requestID = UUID().uuidString
        activeScreenCaptures[requestID] = ActiveScreenCapture(completion: completion)
        sendEncrypted(
            ["type": PhoneBridgeProtocol.captureScreen, "requestId": requestID],
            pairing: activePairing
        )
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(15))
            self?.finishScreenCapture(requestID: requestID, result: .failure(PhoneBridgeControllerError.screenCaptureTimedOut))
        }
    }

    private func handleScreenCaptureResult(_ json: [String: Any]) {
        guard let requestID = json["requestId"] as? String,
              var capture = activeScreenCaptures[requestID] else { return }
        guard let chunkIndex = json["chunkIndex"] as? Int,
              let totalChunks = json["totalChunks"] as? Int,
              let dataString = json["data"] as? String,
              let chunkData = Data(base64Encoded: dataString, options: [.ignoreUnknownCharacters]),
              chunkIndex == capture.nextChunkIndex,
              totalChunks > 0 else {
            finishScreenCapture(requestID: requestID, result: .failure(PhoneBridgeControllerError.invalidFileTransferResponse))
            return
        }
        capture.buffer.append(chunkData)
        capture.nextChunkIndex += 1
        activeScreenCaptures[requestID] = capture
        if capture.nextChunkIndex == totalChunks {
            finishScreenCapture(requestID: requestID, result: .success(capture.buffer))
        }
    }

    private func handleScreenCaptureErrorIfNeeded(_ json: [String: Any]) -> Bool {
        guard let requestID = json["requestId"] as? String,
              activeScreenCaptures[requestID] != nil else { return false }
        let message = (json["message"] as? String) ?? "Android couldn't capture the screen."
        finishScreenCapture(requestID: requestID, result: .failure(PhoneBridgeControllerError.remoteFileTransferFailed(message)))
        return true
    }

    private func finishScreenCapture(requestID: String, result: Result<Data, Error>) {
        activeScreenCaptures.removeValue(forKey: requestID)?.completion(result)
    }

    private func failScreenCaptures(_ error: Error) {
        let captures = activeScreenCaptures
        activeScreenCaptures = [:]
        captures.values.forEach { $0.completion(.failure(error)) }
    }

    func queueFilesForRemoteShare(_ urls: [URL]) {
        let normalizedURLs = urls.filter(\.isFileURL)
        guard !normalizedURLs.isEmpty else { return }
        Task {
            do {
                let preparedFiles = try prepareOutgoingShareFiles(from: normalizedURLs)
                await MainActor.run {
                    queuedOutgoingShareFiles.append(contentsOf: preparedFiles)
                    transferStatusMessage = preparedFiles.count == 1
                        ? "Waiting to send \(preparedFiles[0].filename) to Android."
                        : "Waiting to send \(preparedFiles.count) files to Android."
                    processQueuedOutgoingShareFilesIfPossible()
                }
            } catch {
                await MainActor.run {
                    transferStatusMessage = error.localizedDescription
                }
            }
        }
    }

    func isTrustedDiscoveredDevice(_ device: DiscoveredPhoneDevice) -> Bool {
        if let advertisedDeviceId = device.advertisedDeviceId {
            return trustedDevices.contains { $0.id == advertisedDeviceId }
        }
        return trustedDevices.contains { $0.name == device.name }
    }

    func trustedDeviceName(for device: DiscoveredPhoneDevice) -> String? {
        if let advertisedDeviceId = device.advertisedDeviceId,
           let trustedDevice = trustedDevices.first(where: { $0.id == advertisedDeviceId }) {
            return trustedDevice.name
        }
        return trustedDevices.first(where: { $0.name == device.name })?.name
    }

    private func sendPairHello(to connection: NWConnection, device: DiscoveredPhoneDevice) {
        do {
            let identity = try crypto.getOrCreateIdentityKey()
            let publicKey = crypto.publicKeyBase64(identity.publicKey)
            let challenge = UUID().uuidString
            let payload: [String: Any] = [
                "type": PhoneBridgeProtocol.pairHello,
                "challenge": challenge,
                "protocolVersion": PhoneBridgeProtocol.version,
                "deviceId": store.deviceId(),
                "deviceName": Host.current().localizedName ?? "Mac",
                "platform": "macos",
                "publicKey": publicKey,
                "trustedPeer": isTrustedDiscoveredDevice(device)
            ]
            logger.debug("Sending pair.hello to service=\(device.name, privacy: .public)")
            try sendFrame(json: payload, connection: connection)
            receivePairChallenge(
                connection: connection,
                identity: identity,
                challenge: challenge,
                localPublicKeyBase64: publicKey,
                discoveredServiceName: device.name
            )
        } catch {
            failConnectionAttempt(connection, serviceName: device.name, error: error)
        }
    }

    private func failConnectionAttempt(_ connection: NWConnection, serviceName: String, error: Error) {
        logger.error("Connection failed for service=\(serviceName, privacy: .public): \(error.localizedDescription, privacy: .public)")
        connectingConnection = nil
        connection.cancel()
        reconnectingServiceNames.remove(serviceName)
        connectionState = .error(error.localizedDescription)
        transferStatusMessage = error.localizedDescription
    }

    private func receivePairChallenge(
        connection: NWConnection,
        identity: P256.KeyAgreement.PrivateKey,
        challenge: String,
        localPublicKeyBase64: String,
        discoveredServiceName: String
    ) {
        receiveFrame(connection: connection, limit: 16 * 1024) { [weak self] result in
            guard let self else { return }
            Task { @MainActor in
                guard self.connectingConnection === connection else { return }
                do {
                    let data = try result.get()
                    let json = try Self.jsonObject(from: data)
                    guard json["type"] as? String == PhoneBridgeProtocol.pairChallenge,
                          json["protocolVersion"] as? Int == PhoneBridgeProtocol.version,
                          json["challenge"] as? String == challenge,
                          let remotePublicKeyBase64 = json["publicKey"] as? String,
                          let saltBase64 = json["salt"] as? String,
                          let salt = Data(base64Encoded: saltBase64), salt.count == 32,
                          let deviceId = json["deviceId"] as? String, UUID(uuidString: deviceId) != nil,
                          remotePublicKeyBase64.count <= 256,
                          !self.trustedDevices.contains(where: {
                              ($0.id == deviceId) != ($0.publicKeyBase64 == remotePublicKeyBase64)
                          }) else {
                        throw PhoneBridgeControllerError.invalidPairingResponse
                    }
                    let deviceName = json["deviceName"] as? String ?? "Android Phone"
                    self.logger.debug("Received pair.challenge from deviceId=\(deviceId, privacy: .public) name=\(deviceName, privacy: .public)")
                    let remotePublicKey = try self.crypto.publicKey(fromBase64: remotePublicKeyBase64)
                    guard self.crypto.publicKeyBase64(remotePublicKey) == remotePublicKeyBase64,
                          deviceName.utf8.count <= 256 else { throw PhoneBridgeControllerError.invalidPairingResponse }
                    let context = "\(challenge):\(self.store.deviceId()):\(deviceId)"
                    let sessionKey = try self.crypto.deriveSessionKey(
                        localPrivateKey: identity,
                        remotePublicKey: remotePublicKey,
                        salt: salt + Data(context.utf8)
                    )
                    let code = self.crypto.verificationCode(
                        localPublicKeyBase64: localPublicKeyBase64,
                        remotePublicKeyBase64: remotePublicKeyBase64
                    )
                    let pairing = ActivePairing(
                        id: UUID().uuidString,
                        connection: connection,
                        sessionKey: sessionKey,
                        session: BridgeSession(),
                        deviceId: deviceId,
                        deviceName: deviceName,
                        remotePublicKeyBase64: remotePublicKeyBase64,
                        serviceName: discoveredServiceName
                    )
                    self.connectingConnection = nil
                    self.activePairing = pairing
                    self.connectionState = .pairing
                    let remoteTrustsThisMac = json["trustedPeer"] as? Bool ?? false
                    if remoteTrustsThisMac, self.shouldAutoApproveTrustedDevice(
                        deviceId: deviceId,
                        remotePublicKeyBase64: remotePublicKeyBase64
                    ) {
                        guard pairing.session.approve() else { return }
                        self.logger.debug("Auto-approving trusted deviceId=\(deviceId, privacy: .public)")
                        self.pendingPairing = nil
                        self.sendEncrypted(
                            ["type": PhoneBridgeProtocol.pairDecision, "approved": true],
                            pairing: pairing
                        )
                        self.receiveEncryptedMessages(pairing: pairing)
                    } else {
                        self.pendingPairing = PendingPhonePairing(
                            id: pairing.id,
                            deviceId: deviceId,
                            deviceName: deviceName,
                            verificationCode: code
                        )
                    }
                } catch {
                    self.failConnectionAttempt(connection, serviceName: discoveredServiceName, error: error)
                }
            }
        }
    }

    private func receiveEncryptedMessages(pairing: ActivePairing) {
        receiveFrame(connection: pairing.connection) { [weak self] result in
            guard let self else { return }
            Task { @MainActor in
                guard self.activePairing?.id == pairing.id else { return }
                do {
                    let encrypted = try result.get()
                    let decrypted = try self.crypto.decrypt(encrypted, key: pairing.sessionKey)
                    let json = try Self.jsonObject(from: decrypted)
                    guard pairing.session.receive(json) else { throw PhoneBridgeControllerError.invalidPairingResponse }
                    let messageType = json["type"] as? String
                    if messageType == PhoneBridgeProtocol.pairComplete {
                        self.logger.debug("Received pair.complete from deviceId=\(pairing.deviceId, privacy: .public)")
                        let now = Date()
                        let trusted = PhoneTrustedDevice(
                            id: pairing.deviceId,
                            name: pairing.deviceName,
                            publicKeyBase64: pairing.remotePublicKeyBase64,
                            pairedAt: now,
                            lastSeenAt: now
                        )
                        self.store.saveTrustedDevice(trusted)
                        self.trustedDevices = self.store.trustedDevices()
                        self.connectedServiceName = pairing.serviceName
                        self.reconnectingServiceNames.remove(pairing.serviceName)
                        self.refreshDiscoveredDevices()
                        self.connectionState = .connected(pairing.deviceName)
                        self.transferStatusMessage = ""
                        self.fileBrowserMessage = "Loading files from \(pairing.deviceName)..."
                        self.syncCurrentClipboardIfPossible(force: false)
                        self.restartADBMonitoring()
                        self.refreshFiles()
                        self.processQueuedOutgoingShareFilesIfPossible()
                        self.pmVaultSync.setSupported(
                            json["\(PMCompatibility.namespace)Vault"] as? Bool == true, publicKey: pairing.remotePublicKeyBase64
                        )
                        self.startPMVaultSync(pairing: pairing)
                    } else if messageType == PhoneBridgeProtocol.vaultRequest {
                        self.pmVaultSync.handleRequest(json, connectionID: pairing.id)
                    } else if messageType == PhoneBridgeProtocol.vaultSaved {
                        self.pmVaultSync.handleSaved(json, connectionID: pairing.id)
                    } else if messageType == PhoneBridgeProtocol.vaultSync {
                        self.syncPMVault()
                    } else if messageType == PhoneBridgeProtocol.listFilesResult {
                        let count = (json["files"] as? [[String: Any]] ?? []).count
                        self.logger.debug("Received files.list.result from deviceId=\(pairing.deviceId, privacy: .public) count=\(count)")
                        self.handleListFilesResult(json)
                    } else if messageType == PhoneBridgeProtocol.listFiles {
                        self.handleIncomingListFilesRequest(json, pairing: pairing)
                    } else if messageType == PhoneBridgeProtocol.readFileResult {
                        self.handleReadFileResult(json)
                    } else if messageType == PhoneBridgeProtocol.readFile {
                        self.handleIncomingReadFileRequest(json, pairing: pairing)
                    } else if messageType == PhoneBridgeProtocol.shareFileChunk {
                        self.handleIncomingShareChunk(json, pairing: pairing)
                    } else if messageType == PhoneBridgeProtocol.shareFileResult {
                        self.handleOutgoingShareResult(json)
                    } else if messageType == PhoneBridgeProtocol.setClipboard {
                        self.handleSetClipboardMessage(json, pairing: pairing)
                    } else if messageType == PhoneBridgeProtocol.setClipboardResult {
                        self.handleSetClipboardResult(json)
                    } else if messageType == PhoneBridgeProtocol.captureScreenResult {
                        self.handleScreenCaptureResult(json)
                    } else if messageType == PhoneBridgeProtocol.error {
                        if self.handleScreenCaptureErrorIfNeeded(json)
                            || self.handleFileTransferErrorIfNeeded(json)
                            || self.handleShareTransferErrorIfNeeded(json) {
                            self.receiveEncryptedMessages(pairing: pairing)
                            return
                        }
                        self.logger.error("Received bridge error from deviceId=\(pairing.deviceId, privacy: .public): \((json["message"] as? String) ?? "unknown", privacy: .public)")
                        self.finishActiveFileRequest()
                        self.processQueuedFileRequestsIfPossible()
                        self.fileBrowserMessage = (json["message"] as? String) ?? "Android reported a file browsing error."
                        self.transferStatusMessage = (json["message"] as? String) ?? "Android reported a bridge error."
                    }
                    self.receiveEncryptedMessages(pairing: pairing)
                } catch {
                    self.logger.error("Receive/decrypt failed for deviceId=\(pairing.deviceId, privacy: .public): \(error.localizedDescription, privacy: .public)")
                    pairing.connection.cancel()
                    self.failAllShareTransfers(error)
                    self.activePairing = nil
                    self.pendingPairing = nil
                    self.connectedServiceName = nil
                    self.reconnectingServiceNames.remove(pairing.serviceName)
                    self.fileRequestRetryTask?.cancel()
                    self.fileRequestRetryTask = nil
                    self.fileItems = []
                    self.cachedFileItemsByCategory = [:]
                    self.queuedFileCategories = []
                    self.activeFileRequestCategory = nil
                    let activeTransfers = self.activeFileTransfers
                    self.activeFileTransfers = [:]
                    self.isLoadingFiles = false
                    self.refreshDiscoveredDevices()
                    self.connectionState = .error(error.localizedDescription)
                    self.transferStatusMessage = error.localizedDescription
                    activeTransfers.values.forEach { transfer in
                        transfer.completion(.failure(error))
                    }
                }
            }
        }
    }

    private func sendEncrypted(_ payload: [String: Any], pairing: ActivePairing) {
        do {
            if let type = payload["type"] as? String {
                logger.debug("Sending encrypted message type=\(type, privacy: .public) to deviceId=\(pairing.deviceId, privacy: .public)")
            }
            guard activePairing?.id == pairing.id,
                  pairing.session.state == .connected || payload["type"] as? String == PhoneBridgeProtocol.pairDecision else { return }
            var frame = payload
            frame["_frame"] = pairing.session.outgoing()
            let jsonData = try JSONSerialization.data(withJSONObject: frame)
            let encrypted = try crypto.encrypt(jsonData, key: pairing.sessionKey)
            guard encrypted.count <= 2 * 1024 * 1024 else { throw PhoneBridgeControllerError.invalidFrameSize }
            sendFrame(data: encrypted, connection: pairing.connection)
        } catch {
            pairing.connection.cancel()
            logger.error("Failed to send encrypted message to deviceId=\(pairing.deviceId, privacy: .public): \(error.localizedDescription, privacy: .public)")
            connectionState = .error(error.localizedDescription)
            transferStatusMessage = error.localizedDescription
        }
    }

    private func startClipboardMonitoringIfNeeded() {
        guard isStarted else { return }
        guard isClipboardSyncEnabled else { return }
        guard activePairing != nil else { return }
        guard case .connected = connectionState else { return }
        guard clipboardMonitorTimer == nil else { return }
        let pasteboard = NSPasteboard.general
        lastObservedClipboardChangeCount = pasteboard.changeCount
        clipboardMonitorTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.pollClipboardIfNeeded()
            }
        }
        if let clipboardMonitorTimer {
            RunLoop.main.add(clipboardMonitorTimer, forMode: .common)
        }
    }

    private func updateClipboardMonitoringIfNeeded() {
        let isConnected: Bool
        if case .connected = connectionState {
            isConnected = activePairing != nil
        } else {
            isConnected = false
        }

        if isStarted, isClipboardSyncEnabled, isConnected {
            startClipboardMonitoringIfNeeded()
        } else {
            stopClipboardMonitoring()
        }
    }

    private func stopClipboardMonitoring() {
        clipboardMonitorTimer?.invalidate()
        clipboardMonitorTimer = nil
    }

    private func pollClipboardIfNeeded() {
        let pasteboard = NSPasteboard.general
        let changeCount = pasteboard.changeCount
        guard changeCount != lastObservedClipboardChangeCount else { return }
        lastObservedClipboardChangeCount = changeCount
        syncCurrentClipboardIfPossible(force: false)
    }

    /// How password managers mark a copy, so clipboard histories leave it out.
    private static let concealedClipboardType = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")
    private static let sensitiveClipboardTypes: Set<NSPasteboard.PasteboardType> = [
        concealedClipboardType,
        .init("org.nspasteboard.TransientType"),
        .init("com.agilebits.onepassword")
    ]

    private func syncCurrentClipboardIfPossible(force: Bool) {
        guard isClipboardSyncEnabled else { return }
        guard let activePairing else { return }
        let pasteboard = NSPasteboard.general
        // Passwords stay on this Mac: whoever copied one clears it here, but nothing would on the phone.
        let change = pasteboard.changeCount
        guard Self.sensitiveClipboardTypes.isDisjoint(with: pasteboard.types ?? []) else { return }
        guard let clipboardText = pasteboard.string(forType: .string) else { return }
        guard pasteboard.changeCount == change, !clipboardText.isEmpty else { return }
        if !force, clipboardText == lastSyncedClipboardText {
            return
        }
        lastSyncedClipboardText = clipboardText
        sendEncrypted(
            [
                "type": PhoneBridgeProtocol.setClipboard,
                "text": clipboardText
            ],
            pairing: activePairing
        )
    }

    private func handleSetClipboardMessage(_ json: [String: Any], pairing: ActivePairing) {
        guard let requestID = json["requestId"] as? String,
              let text = json["text"] as? String,
              !text.isEmpty else {
            sendEncrypted(
                [
                    "type": PhoneBridgeProtocol.error,
                    "message": "Toolkit received an invalid clipboard payload."
                ],
                pairing: pairing
            )
            return
        }

        guard json["sensitive"] as? Bool != true else {
            sendEncrypted([
                "type": PhoneBridgeProtocol.setClipboardResult,
                "requestId": requestID,
                "success": false,
                "message": "Sensitive clipboard content blocked."
            ], pairing: pairing)
            return
        }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        let didWrite = pasteboard.setString(text, forType: .string)
        lastSyncedClipboardText = text
        lastObservedClipboardChangeCount = pasteboard.changeCount
        sendEncrypted(
            [
                "type": PhoneBridgeProtocol.setClipboardResult,
                "requestId": requestID,
                "success": didWrite,
                "message": didWrite ? "Updated Mac clipboard." : "Toolkit could not update the Mac clipboard."
            ],
            pairing: pairing
        )
    }

    private func handleSetClipboardResult(_ json: [String: Any]) {
        guard let success = json["success"] as? Bool else { return }
        if !success {
            logger.error("Android clipboard update failed: \(String(describing: json["message"]))")
        }
    }

    private func sendFrame(json: [String: Any], connection: NWConnection) throws {
        let data = try JSONSerialization.data(withJSONObject: json)
        sendFrame(data: data, connection: connection)
    }

    private func sendFrame(data: Data, connection: NWConnection) {
        var length = UInt32(data.count).bigEndian
        let header = Data(bytes: &length, count: MemoryLayout<UInt32>.size)
        connection.send(content: header + data, completion: .contentProcessed { _ in })
    }

    private func receiveFrame(
        connection: NWConnection,
        limit: UInt32 = 2 * 1024 * 1024,
        completion: @escaping (Result<Data, Error>) -> Void
    ) {
        connection.receive(minimumIncompleteLength: 4, maximumLength: 4) { header, _, _, error in
            if let error {
                completion(.failure(error))
                return
            }
            guard let header, header.count == 4 else {
                completion(.failure(PhoneBridgeControllerError.connectionClosed))
                return
            }
            let size = header.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self).bigEndian }
            guard size > 0, size <= limit else {
                completion(.failure(PhoneBridgeControllerError.invalidFrameSize))
                return
            }
            connection.receive(minimumIncompleteLength: Int(size), maximumLength: Int(size)) { body, _, _, error in
                if let error {
                    completion(.failure(error))
                    return
                }
                guard let body, body.count == Int(size) else {
                    completion(.failure(PhoneBridgeControllerError.connectionClosed))
                    return
                }
                completion(.success(body))
            }
        }
    }

    private static func jsonObject(from data: Data) throws -> [String: Any] {
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw PhoneBridgeControllerError.invalidJSON
        }
        return object
    }

    private func handleListFilesResult(_ json: [String: Any]) {
        guard adbDevice == nil else {
            // Files are coming from ADB now; drop late bridge responses.
            finishActiveFileRequest()
            return
        }
        guard let responseCategory = activeFileRequestCategory,
              (category(from: json) ?? responseCategory) == responseCategory else { return }
        // Late replies to an earlier request (or its retries) carry an older listing; drop them.
        if let responseID = json["requestId"] as? String, responseID != activeFileRequestID { return }
        let files = (json["files"] as? [[String: Any]] ?? []).compactMap { item -> PhoneFileItem? in
            guard
                let id = item["id"] as? String,
                let filename = item["filename"] as? String,
                let documentURI = item["documentUri"] as? String,
                let sizeNumber = item["size"] as? NSNumber,
                let modifiedNumber = item["modifiedDate"] as? NSNumber,
                let mimeType = item["mimeType"] as? String
            else {
                return nil
            }
            let thumbnailData = decodeThumbnailData(from: item["thumbnail"])
            return PhoneFileItem(
                id: id,
                filename: filename,
                documentURI: documentURI,
                size: sizeNumber.int64Value,
                modifiedDate: Date(timeIntervalSince1970: modifiedNumber.doubleValue / 1000),
                mimeType: mimeType,
                isDirectory: item["isDirectory"] as? Bool ?? false,
                thumbnailData: thumbnailData
            )
        }
        let sortedFiles = limitedFiles(files, for: responseCategory)
        cachedFileItemsByCategory[responseCategory] = sortedFiles
        logger.debug("Rendered file items count=\(files.count) category=\(responseCategory.rawValue, privacy: .public)")
        let discardedStaleList = responseCategory == .photosVideos && latestMediaCopyState == .awaitingStaleList
        if responseCategory == .photosVideos && latestMediaCopyState == .awaitingList {
            downloadLatestMedia(from: sortedFiles)
        }
        finishActiveFileRequest()
        if discardedStaleList { latestMediaCopyState = .awaitingList }
        refreshVisibleFileItems()
        processQueuedFileRequestsIfPossible()
    }

    private func downloadLatestMedia(from files: [PhoneFileItem]) {
        guard let file = files.first(where: {
            !$0.isDirectory && ($0.mimeType.hasPrefix("image/") || $0.mimeType.hasPrefix("video/"))
        }) else {
            failLatestMediaCopy("No photos or videos were found on the phone.")
            return
        }

        latestMediaCopyState = .downloading
        let pairingID = activePairing?.id
        let requestID = requestLocalFileURL(for: file) { [weak self] result in
            guard let self, self.activePairing?.id == pairingID else { return }
            self.latestMediaDownloadTimeout?.cancel()
            self.latestMediaDownloadTimeout = nil
            switch result {
            case .success(let url):
                self.latestMediaCopyState = nil
                self.copyMediaToClipboard(url, isImage: file.mimeType.hasPrefix("image/"))
            case .failure(let error):
                self.failLatestMediaCopy(error.localizedDescription)
            }
        }
        if let requestID {
            latestMediaDownloadTimeout = Task { [weak self] in
                try? await Task.sleep(for: .seconds(300))
                guard !Task.isCancelled else { return }
                self?.finishFileTransfer(
                    requestID: requestID,
                    result: .failure(PhoneBridgeControllerError.remoteFileTransferFailed("The media download timed out."))
                )
            }
        }
    }

    private func copyMediaToClipboard(_ url: URL, isImage: Bool) {
        let item = NSPasteboardItem()
        item.setString(url.absoluteString, forType: .fileURL)
        if isImage, let tiff = NSImage(contentsOf: url)?.tiffRepresentation {
            item.setData(tiff, forType: .tiff)
        }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        if !pasteboard.writeObjects([item]) {
            failLatestMediaCopy("Unable to write the media to the clipboard.")
        }
    }

    private func failLatestMediaCopy(_ message: String) {
        latestMediaCopyState = nil
        logger.error("Copy phone's latest media failed: \(message, privacy: .public)")
        NSSound.beep()
    }

    private func decodeThumbnailData(from value: Any?) -> Data? {
        guard let value else { return nil }

        if let data = value as? Data {
            return data
        }

        if let string = value as? String {
            return decodeThumbnailData(from: string)
        }

        if let dictionary = value as? [String: Any] {
            if let string = dictionary["base64"] as? String {
                return decodeThumbnailData(from: string)
            }
            if let string = dictionary["data"] as? String {
                return decodeThumbnailData(from: string)
            }
        }

        return nil
    }

    private func decodeThumbnailData(from string: String) -> Data? {
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let payload: String
        if let commaIndex = trimmed.firstIndex(of: ","), trimmed[..<commaIndex].contains("base64") {
            payload = String(trimmed[trimmed.index(after: commaIndex)...])
        } else {
            payload = trimmed
        }

        if let data = Data(base64Encoded: payload, options: [.ignoreUnknownCharacters]) {
            return data
        }

        let normalized = payload
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let padding = (4 - (normalized.count % 4)) % 4
        let padded = normalized + String(repeating: "=", count: padding)
        return Data(base64Encoded: padded, options: [.ignoreUnknownCharacters])
    }

    private func refreshDiscoveredDevices() {
        discoveredDevices = allDiscoveredDevices.filter { device in
            guard let connectedServiceName else { return true }
            return device.name != connectedServiceName
        }
    }

    private func finishActiveFileRequest() {
        if activeFileRequestCategory == .photosVideos && latestMediaCopyState == .awaitingList {
            failLatestMediaCopy("Unable to load photos and videos from the phone.")
        }
        fileRequestRetryTask?.cancel()
        fileRequestRetryTask = nil
        activeFileRequestCategory = nil
        isLoadingFiles = false
    }

    private func processQueuedFileRequestsIfPossible() {
        guard canRequestFiles else { return }
        guard adbDevice == nil else { return }
        guard activeFileRequestCategory == nil else { return }
        guard !queuedFileCategories.isEmpty else {
            refreshVisibleFileItems()
            return
        }
        activeFileRequestCategory = queuedFileCategories.removeFirst()
        sendActiveFileRequest()
    }

    private func sendActiveFileRequest() {
        guard let activePairing, let category = activeFileRequestCategory else { return }
        let requestID = UUID().uuidString
        activeFileRequestID = requestID
        let request: [String: Any] = [
            "type": PhoneBridgeProtocol.listFiles,
            "requestId": requestID,
            "category": category.rawValue,
            "pageSize": Self.maxFilesPerCategory,
            "pageToken": 0
        ]
        isLoadingFiles = true
        if category == selectedCategory {
            fileBrowserMessage = "Loading \(category.title.lowercased()) from \(activePairing.deviceName)..."
        }
        logger.debug("Requesting files category=\(category.rawValue, privacy: .public) from deviceId=\(activePairing.deviceId, privacy: .public)")
        sendEncrypted(request, pairing: activePairing)
        fileRequestRetryTask = Task { [weak self] in
            for attempt in 1...2 {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled, let self,
                      self.activePairing?.id == activePairing.id else { return }
                guard self.canRequestFiles else { break }
                self.logger.debug("Retrying files.list attempt=\(attempt) category=\(category.rawValue, privacy: .public) deviceId=\(activePairing.deviceId, privacy: .public)")
                self.sendEncrypted(request, pairing: activePairing)
            }
            try? await Task.sleep(for: .seconds(8))
            guard !Task.isCancelled, let self, self.activePairing?.id == activePairing.id else { return }
            self.logger.error("Timed out loading files for category=\(category.rawValue, privacy: .public)")
            self.finishActiveFileRequest()
            self.processQueuedFileRequestsIfPossible()
            if self.fileItems.isEmpty && self.requestedCategories(for: self.selectedCategory).contains(category) {
                self.fileBrowserMessage = "The phone didn’t respond. Try refreshing the library."
            }
        }
    }

    private var canRequestFiles: Bool {
        if adbDevice != nil { return true }
        switch connectionState {
        case .connected:
            return activePairing != nil
        default:
            return false
        }
    }

    private func refreshVisibleFileItems() {
        let visibleFiles: [PhoneFileItem]
        switch selectedCategory {
        case .documents:
            visibleFiles = mergedFiles(
                cachedFileItemsByCategory[.documents] ?? [],
                cachedFileItemsByCategory[.music] ?? []
            )
        default:
            visibleFiles = cachedFileItemsByCategory[selectedCategory] ?? []
        }
        if fileItems != visibleFiles {
            fileItems = visibleFiles
        }
        if visibleFiles.isEmpty {
            if canRequestFiles && activeFileRequestCategory == nil {
                if hasCachedFileItems(for: selectedCategory) {
                    fileBrowserMessage = "No files found in \(selectedCategory.title)."
                } else {
                    fileBrowserMessage = "Tap refresh to load \(selectedCategory.title.lowercased())."
                }
            } else if !canRequestFiles {
                fileBrowserMessage = "Pair and connect to an Android phone to browse files."
            }
        } else {
            fileBrowserMessage = ""
        }
    }

    private func limitedFiles(_ files: [PhoneFileItem], for category: PhoneFileCategory) -> [PhoneFileItem] {
        files.filter { file in
            switch category {
            case .documents:
                return isDocumentFile(file)
            default:
                return true
            }
        }
        .sorted { $0.modifiedDate > $1.modifiedDate }
        .prefix(Self.maxFilesPerCategory)
        .map { $0 }
    }

    private func handleReadFileResult(_ json: [String: Any]) {
        guard let requestID = json["requestId"] as? String,
              var transfer = activeFileTransfers[requestID] else { return }
        guard let chunkIndex = json["chunkIndex"] as? Int,
              let totalChunks = json["totalChunks"] as? Int,
              let dataString = json["data"] as? String,
              let chunkData = Data(base64Encoded: dataString, options: [.ignoreUnknownCharacters]) else {
            finishFileTransfer(
                requestID: requestID,
                result: .failure(PhoneBridgeControllerError.invalidFileTransferResponse)
            )
            return
        }
        guard chunkIndex == transfer.nextChunkIndex, totalChunks > 0 else {
            finishFileTransfer(
                requestID: requestID,
                result: .failure(PhoneBridgeControllerError.invalidFileTransferResponse)
            )
            return
        }

        transfer.buffer.append(chunkData)
        transfer.nextChunkIndex += 1
        activeFileTransfers[requestID] = transfer

        if transfer.nextChunkIndex == totalChunks {
            do {
                let url = try writeTransferredFileToDisk(file: transfer.file, data: transfer.buffer)
                finishFileTransfer(requestID: requestID, result: .success(url))
            } catch {
                finishFileTransfer(requestID: requestID, result: .failure(error))
            }
        }
    }

    private func handleIncomingListFilesRequest(_ json: [String: Any], pairing: ActivePairing) {
        guard let rawCategory = json["category"] as? String,
              let category = MacSharedFileCategory(rawValue: rawCategory) else {
            sendEncrypted(
                [
                    "type": PhoneBridgeProtocol.error,
                    "message": "Toolkit received an unsupported Mac file category."
                ],
                pairing: pairing
            )
            return
        }

        let pageSize = (json["pageSize"] as? NSNumber)?.intValue ?? Self.maxFilesPerCategory
        let pageToken = (json["pageToken"] as? NSNumber)?.intValue ?? 0
        let requestedFolderURL = (json["documentUri"] as? String).flatMap(URL.init(string:))
        let files = sharedFiles(
            for: category,
            folderURL: requestedFolderURL,
            pageSize: pageSize,
            pageToken: pageToken
        )
        let payloadFiles = files.map { file -> [String: Any] in
            var payload: [String: Any] = [
                "id": file.id,
                "filename": file.filename,
                "documentUri": file.documentURI,
                "size": file.size,
                "modifiedDate": Int64(file.modifiedDate.timeIntervalSince1970 * 1000),
                "mimeType": file.mimeType,
                "isDirectory": file.isDirectory
            ]
            if let thumbnailData = file.thumbnailData {
                payload["thumbnail"] = thumbnailData.base64EncodedString()
            }
            return payload
        }
        sendEncrypted(
            [
                "type": PhoneBridgeProtocol.listFilesResult,
                "category": category.rawValue,
                "files": payloadFiles,
                "nextPageToken": pageToken + payloadFiles.count
            ],
            pairing: pairing
        )
    }

    private func handleIncomingReadFileRequest(_ json: [String: Any], pairing: ActivePairing) {
        guard let requestID = json["requestId"] as? String, !requestID.isEmpty,
              let documentURI = json["documentUri"] as? String, !documentURI.isEmpty else {
            sendEncrypted(
                [
                    "type": PhoneBridgeProtocol.error,
                    "message": "Missing Mac file request details."
                ],
                pairing: pairing
            )
            return
        }

        guard let fileURL = URL(string: documentURI),
              fileURL.isFileURL,
              isAllowedSharedFileURL(fileURL) else {
            sendEncrypted(
                [
                    "type": PhoneBridgeProtocol.error,
                    "requestId": requestID,
                    "message": "Toolkit can only share files from Desktop or Downloads."
                ],
                pairing: pairing
            )
            return
        }

        do {
            let data = try Data(contentsOf: fileURL)
            let chunks = stride(from: 0, to: max(data.count, 1), by: Self.maxShareChunkSizeBytes).map { offset -> Data in
                if data.isEmpty {
                    return Data()
                }
                let end = min(offset + Self.maxShareChunkSizeBytes, data.count)
                return data.subdata(in: offset..<end)
            }
            let chunkPayloads = chunks.isEmpty ? [Data()] : chunks
            for (index, chunk) in chunkPayloads.enumerated() {
                sendEncrypted(
                    [
                        "type": PhoneBridgeProtocol.readFileResult,
                        "requestId": requestID,
                        "chunkIndex": index,
                        "totalChunks": chunkPayloads.count,
                        "data": chunk.base64EncodedString()
                    ],
                    pairing: pairing
                )
            }
        } catch {
            sendEncrypted(
                [
                    "type": PhoneBridgeProtocol.error,
                    "requestId": requestID,
                    "message": error.localizedDescription
                ],
                pairing: pairing
            )
        }
    }

    private func processQueuedOutgoingShareFilesIfPossible() {
        guard let activePairing else { return }
        guard !queuedOutgoingShareFiles.isEmpty else { return }
        let queuedFiles = queuedOutgoingShareFiles
        queuedOutgoingShareFiles.removeAll()
        transferStatusMessage = queuedFiles.count == 1
            ? "Sending \(queuedFiles[0].filename) to \(activePairing.deviceName)..."
            : "Sending \(queuedFiles.count) files to \(activePairing.deviceName)..."

        Task.detached(priority: .userInitiated) { [weak self] in
            for file in queuedFiles {
                do {
                    try await self?.streamOutgoingShareFile(file)
                } catch {
                    await MainActor.run {
                        self?.transferStatusMessage = error.localizedDescription
                    }
                }
            }
        }
    }

    private func streamOutgoingShareFile(_ file: OutgoingShareFile) async throws {
        guard let pairing = await MainActor.run(body: { activePairing }) else {
            throw PhoneBridgeControllerError.noActiveConnection
        }
        try await MainActor.run {
            activeOutgoingShareRequestIDs.insert(file.requestID)
        }

        let handle = try FileHandle(forReadingFrom: file.sourceURL)
        defer { try? handle.close() }

        var chunkIndex = 0
        while true {
            let chunk = try handle.read(upToCount: Self.maxShareChunkSizeBytes) ?? Data()
            let isLastChunk = chunk.isEmpty || chunk.count < Self.maxShareChunkSizeBytes
            let payload: [String: Any] = [
                "type": PhoneBridgeProtocol.shareFileChunk,
                "requestId": file.requestID,
                "filename": file.filename,
                "mimeType": file.mimeType,
                "chunkIndex": chunkIndex,
                "isLastChunk": isLastChunk,
                "data": chunk.base64EncodedString()
            ]
            await MainActor.run {
                sendEncrypted(payload, pairing: pairing)
            }
            if isLastChunk {
                break
            }
            chunkIndex += 1
        }
    }

    private func handleIncomingShareChunk(_ json: [String: Any], pairing: ActivePairing) {
        guard let requestID = json["requestId"] as? String,
              let filename = json["filename"] as? String,
              let mimeType = json["mimeType"] as? String,
              let chunkIndex = json["chunkIndex"] as? Int,
              let isLastChunk = json["isLastChunk"] as? Bool,
              let dataString = json["data"] as? String,
              let chunkData = Data(base64Encoded: dataString, options: [.ignoreUnknownCharacters]) else {
            sendShareFailure(
                requestID: json["requestId"] as? String,
                message: "Toolkit received an invalid shared file payload.",
                pairing: pairing
            )
            return
        }

        do {
            let sanitizedFilename = sanitizedFilename(filename)
            if activeIncomingShareTransfers[requestID] == nil {
                activeIncomingShareTransfers[requestID] = try IncomingShareTransfer(
                    requestID: requestID,
                    filename: sanitizedFilename,
                    mimeType: mimeType
                )
            }
            guard var transfer = activeIncomingShareTransfers[requestID] else {
                throw PhoneBridgeControllerError.invalidShareTransferResponse
            }
            guard transfer.nextChunkIndex == chunkIndex else {
                throw PhoneBridgeControllerError.invalidShareTransferResponse
            }
            try transfer.write(chunkData)
            transfer.nextChunkIndex += 1
            activeIncomingShareTransfers[requestID] = transfer

            if isLastChunk {
                let savedURL = try finalizeIncomingShareTransfer(requestID: requestID, transfer: transfer)
                sendEncrypted(
                    [
                        "type": PhoneBridgeProtocol.shareFileResult,
                        "requestId": requestID,
                        "success": true,
                        "savedFilename": savedURL.lastPathComponent
                    ],
                    pairing: pairing
                )
                transferStatusMessage = "Saved \(savedURL.lastPathComponent) to Downloads and copied it to the clipboard."
            }
        } catch {
            cleanupIncomingShareTransfer(requestID: requestID)
            sendShareFailure(
                requestID: requestID,
                message: error.localizedDescription,
                pairing: pairing
            )
        }
    }

    private func finalizeIncomingShareTransfer(requestID: String, transfer: IncomingShareTransfer) throws -> URL {
        var transfer = transfer
        try transfer.close()
        let downloadsURL = try downloadsDirectoryURL()
        let destinationURL = uniqueDestinationURL(
            in: downloadsURL,
            preferredName: transfer.filename
        )
        try FileManager.default.createDirectory(at: downloadsURL, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: transfer.temporaryFileURL, to: destinationURL)
        copyFileURLToClipboard(destinationURL)
        openDownloadsFolderInFinder(downloadsURL)
        cleanupIncomingShareTransfer(requestID: requestID)
        return destinationURL
    }

    private func handleOutgoingShareResult(_ json: [String: Any]) {
        guard let requestID = json["requestId"] as? String,
              activeOutgoingShareRequestIDs.contains(requestID) else {
            return
        }
        activeOutgoingShareRequestIDs.remove(requestID)
        let savedFilename = (json["savedFilename"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        if json["success"] as? Bool == true {
            if let savedFilename, !savedFilename.isEmpty {
                transferStatusMessage = "Saved \(savedFilename) to Android Downloads."
            } else {
                transferStatusMessage = "Saved the shared file to Android Downloads."
            }
        } else {
            transferStatusMessage = (json["message"] as? String) ?? "Android could not save the shared file."
        }
    }

    private func handleShareTransferErrorIfNeeded(_ json: [String: Any]) -> Bool {
        guard let requestID = json["requestId"] as? String else { return false }
        if activeOutgoingShareRequestIDs.contains(requestID) {
            activeOutgoingShareRequestIDs.remove(requestID)
            transferStatusMessage = (json["message"] as? String) ?? "Android could not save the shared file."
            return true
        }
        if activeIncomingShareTransfers[requestID] != nil {
            cleanupIncomingShareTransfer(requestID: requestID)
            transferStatusMessage = (json["message"] as? String) ?? "Toolkit could not finish receiving the shared file."
            return true
        }
        return false
    }

    private func sendShareFailure(requestID: String?, message: String, pairing: ActivePairing) {
        var payload: [String: Any] = [
            "type": PhoneBridgeProtocol.error,
            "message": message
        ]
        if let requestID {
            payload["requestId"] = requestID
        }
        sendEncrypted(payload, pairing: pairing)
    }

    private func requestedCategories(for selectedCategory: PhoneFileCategory) -> [PhoneFileCategory] {
        switch selectedCategory {
        case .documents:
            return [.documents, .music]
        default:
            return [selectedCategory]
        }
    }

    private func orderedRefreshCategories() -> [PhoneFileCategory] {
        var orderedCategories = requestedCategories(for: selectedCategory)
        for category in PhoneFileCategory.allCases.flatMap(requestedCategories(for:)) {
            if !orderedCategories.contains(category) {
                orderedCategories.append(category)
            }
        }
        return orderedCategories
    }

    private func hasCachedFileItems(for category: PhoneFileCategory) -> Bool {
        switch category {
        case .documents:
            return cachedFileItemsByCategory[.documents] != nil || cachedFileItemsByCategory[.music] != nil
        default:
            return cachedFileItemsByCategory[category] != nil
        }
    }

    private func mergedFiles(_ first: [PhoneFileItem], _ second: [PhoneFileItem]) -> [PhoneFileItem] {
        let merged = Dictionary(
            uniqueKeysWithValues: (first + second).map { ($0.id, $0) }
        )
        return merged.values
            .sorted { $0.modifiedDate > $1.modifiedDate }
            .prefix(Self.maxFilesPerCategory)
            .map { $0 }
    }

    private func handleFileTransferErrorIfNeeded(_ json: [String: Any]) -> Bool {
        guard let requestID = json["requestId"] as? String,
              activeFileTransfers[requestID] != nil else {
            return false
        }
        let message = (json["message"] as? String) ?? "Unable to open file from Android."
        finishFileTransfer(
            requestID: requestID,
            result: .failure(PhoneBridgeControllerError.remoteFileTransferFailed(message))
        )
        return true
    }

    private func finishFileTransfer(requestID: String, result: Result<URL, Error>) {
        guard let transfer = activeFileTransfers.removeValue(forKey: requestID) else { return }
        transfer.completion(result)
    }

    private func writeTransferredFileToDisk(file: PhoneFileItem, data: Data) throws -> URL {
        let fileURL = try makePreviewFileURL(for: file)
        try data.write(to: fileURL, options: .atomic)
        return fileURL
    }

    private func makePreviewFileURL(for file: PhoneFileItem) throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ToolkitPhonePreview", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appendingPathComponent(sanitizedFilename(file.filename))
    }

    private func prepareOutgoingShareFiles(from urls: [URL]) throws -> [OutgoingShareFile] {
        try urls.map { url in
            let resourceValues = try url.resourceValues(forKeys: [.isRegularFileKey, .nameKey, .contentTypeKey])
            guard resourceValues.isRegularFile == true else {
                throw PhoneBridgeControllerError.unsupportedShareSource(url.lastPathComponent)
            }
            let filename = resourceValues.name ?? url.lastPathComponent
            let mimeType = resourceValues.contentType?.preferredMIMEType ?? "application/octet-stream"
            return OutgoingShareFile(
                requestID: UUID().uuidString,
                sourceURL: url,
                filename: filename,
                mimeType: mimeType
            )
        }
    }

    private func failAllShareTransfers(_ error: Error) {
        if !queuedOutgoingShareFiles.isEmpty || !activeOutgoingShareRequestIDs.isEmpty || !activeIncomingShareTransfers.isEmpty {
            transferStatusMessage = error.localizedDescription
        }
        queuedOutgoingShareFiles = []
        activeOutgoingShareRequestIDs = []
        cleanupIncomingShareTransfers()
    }

    private func cleanupIncomingShareTransfers() {
        activeIncomingShareTransfers.keys.forEach(cleanupIncomingShareTransfer)
    }

    private func cleanupIncomingShareTransfer(requestID: String) {
        guard let transfer = activeIncomingShareTransfers.removeValue(forKey: requestID) else { return }
        try? transfer.close()
        try? FileManager.default.removeItem(at: transfer.temporaryFileURL)
    }

    private func downloadsDirectoryURL() throws -> URL {
        guard let downloadsDirectory = FileManager.default.urls(
            for: .downloadsDirectory,
            in: .userDomainMask
        ).first else {
            throw CocoaError(.fileNoSuchFile)
        }
        return downloadsDirectory
    }

    private func openDownloadsFolderInFinder(_ downloadsURL: URL) {
        NSWorkspace.shared.open(downloadsURL)
    }

    private func uniqueDestinationURL(in directory: URL, preferredName: String) -> URL {
        let candidateURL = directory.appendingPathComponent(preferredName)
        guard FileManager.default.fileExists(atPath: candidateURL.path) else {
            return candidateURL
        }

        let baseName = candidateURL.deletingPathExtension().lastPathComponent
        let fileExtension = candidateURL.pathExtension
        var copyIndex = 2

        while true {
            let suffix = " \(copyIndex)"
            let filename = fileExtension.isEmpty
                ? baseName + suffix
                : baseName + suffix + "." + fileExtension
            let deduplicatedURL = directory.appendingPathComponent(filename)
            if !FileManager.default.fileExists(atPath: deduplicatedURL.path) {
                return deduplicatedURL
            }
            copyIndex += 1
        }
    }

    private func copyFileURLToClipboard(_ fileURL: URL) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.writeObjects([fileURL as NSURL])
    }

    private func sanitizedFilename(_ filename: String) -> String {
        let trimmed = filename.trimmingCharacters(in: .whitespacesAndNewlines)
        let fallback = trimmed.isEmpty ? "Shared File" : trimmed
        let disallowed = CharacterSet(charactersIn: "/:")
        let components = fallback.components(separatedBy: disallowed).filter { !$0.isEmpty }
        return components.isEmpty ? "Shared File" : components.joined(separator: "-")
    }

    private func normalizedExtension(for file: PhoneFileItem) -> String {
        URL(fileURLWithPath: file.filename).pathExtension.lowercased()
    }

    private func sharedFiles(
        for category: MacSharedFileCategory,
        folderURL: URL?,
        pageSize: Int,
        pageToken: Int
    ) -> [PhoneFileItem] {
        let rootDirectoryURL = FileManager.default.urls(for: category.directory, in: .userDomainMask).first?.standardizedFileURL
        guard let rootDirectoryURL else { return [] }
        let targetDirectoryURL = folderURL?.standardizedFileURL ?? rootDirectoryURL
        guard isAllowedSharedFolderURL(targetDirectoryURL, rootDirectory: rootDirectoryURL) else { return [] }
        let fileURLs = (try? FileManager.default.contentsOfDirectory(
            at: targetDirectoryURL,
            includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey, .isDirectoryKey, .typeIdentifierKey],
            options: [.skipsHiddenFiles]
        )) ?? []
        let offset = max(0, pageToken)
        let limit = max(1, min(pageSize, 100))
        return fileURLs
            .filter { isAllowedSharedItemURL($0, rootDirectory: rootDirectoryURL) }
            .compactMap { sharedFileItem(for: $0) }
            .sorted { lhs, rhs in
                if lhs.isDirectory != rhs.isDirectory {
                    return lhs.isDirectory && !rhs.isDirectory
                }
                return lhs.modifiedDate > rhs.modifiedDate
            }
            .dropFirst(offset)
            .prefix(limit)
            .map { $0 }
    }

    private func sharedFileItem(for url: URL) -> PhoneFileItem? {
        guard let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey, .isDirectoryKey, .typeIdentifierKey]) else {
            return nil
        }
        let isDirectory = values.isDirectory == true
        guard isDirectory || values.isRegularFile == true else { return nil }
        let type = values.typeIdentifier.flatMap(UTType.init) ?? UTType(filenameExtension: url.pathExtension)
        let mimeType = isDirectory ? "inode/directory" : (type?.preferredMIMEType ?? "application/octet-stream")
        return PhoneFileItem(
            id: url.path,
            filename: url.lastPathComponent,
            documentURI: url.absoluteString,
            size: Int64(isDirectory ? 0 : (values.fileSize ?? 0)),
            modifiedDate: values.contentModificationDate ?? .distantPast,
            mimeType: mimeType,
            isDirectory: isDirectory,
            thumbnailData: isDirectory ? nil : sharedFileThumbnailData(for: url, mimeType: mimeType)
        )
    }

    private static let sharedThumbnailMaxPixel = 300
    private static let sharedThumbnailJPEGQuality: CGFloat = 0.76

    private func sharedFileThumbnailData(for url: URL, mimeType: String) -> Data? {
        if mimeType.hasPrefix("image/") {
            return imageThumbnailData(for: url)
        }
        if mimeType.hasPrefix("video/") {
            return videoThumbnailData(for: url)
        }
        return nil
    }

    private func imageThumbnailData(for url: URL) -> Data? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: Self.sharedThumbnailMaxPixel,
            kCGImageSourceCreateThumbnailWithTransform: true
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return jpegThumbnailData(from: cgImage)
    }

    private func videoThumbnailData(for url: URL) -> Data? {
        let asset = AVURLAsset(url: url)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: Self.sharedThumbnailMaxPixel, height: Self.sharedThumbnailMaxPixel)
        guard let cgImage = try? generator.copyCGImage(at: .zero, actualTime: nil) else { return nil }
        return jpegThumbnailData(from: cgImage)
    }

    private func jpegThumbnailData(from cgImage: CGImage) -> Data? {
        let bitmapRep = NSBitmapImageRep(cgImage: cgImage)
        return bitmapRep.representation(using: .jpeg, properties: [.compressionFactor: Self.sharedThumbnailJPEGQuality])
    }

    private func isAllowedSharedFileURL(_ url: URL) -> Bool {
        let standardizedURL = url.standardizedFileURL
        guard let values = try? standardizedURL.resourceValues(forKeys: [.isRegularFileKey]),
              values.isRegularFile == true else {
            return false
        }
        let allowedDirectories = MacSharedFileCategory.allCases.compactMap {
            FileManager.default.urls(for: $0.directory, in: .userDomainMask).first?.standardizedFileURL
        }
        return allowedDirectories.contains { rootDirectory in
            standardizedURL.path == rootDirectory.path || standardizedURL.path.hasPrefix(rootDirectory.appendingPathComponent("").path)
        }
    }

    private func isAllowedSharedFolderURL(_ url: URL, rootDirectory: URL) -> Bool {
        let standardizedURL = url.standardizedFileURL
        guard let values = try? standardizedURL.resourceValues(forKeys: [.isDirectoryKey]),
              values.isDirectory == true else {
            return false
        }
        return standardizedURL.path == rootDirectory.path || standardizedURL.path.hasPrefix(rootDirectory.appendingPathComponent("").path)
    }

    private func isAllowedSharedItemURL(_ url: URL, rootDirectory: URL) -> Bool {
        let standardizedURL = url.standardizedFileURL
        return standardizedURL.path.hasPrefix(rootDirectory.appendingPathComponent("").path) || standardizedURL.path == rootDirectory.path
    }

    private func isDocumentFile(_ file: PhoneFileItem) -> Bool {
        if file.mimeType.hasPrefix("image/") || file.mimeType.hasPrefix("video/") || file.mimeType.hasPrefix("audio/") {
            return false
        }
        return !Self.nonDocumentFileExtensions.contains(normalizedExtension(for: file))
    }

    private func category(from json: [String: Any]) -> PhoneFileCategory? {
        guard let rawValue = json["category"] as? String else { return nil }
        return PhoneFileCategory(rawValue: rawValue)
    }

    private func attemptAutoReconnectIfPossible() {
        guard activePairing == nil else { return }
        guard !isManuallyDisconnected else { return }
        guard connectingConnection == nil else { return }
        guard pendingPairing == nil else { return }
        guard connectedServiceName == nil else { return }

        let trustedDeviceIds = Set(trustedDevices.map(\.id))
        let trustedNames = Set(trustedDevices.map(\.name))
        guard !trustedDeviceIds.isEmpty || !trustedNames.isEmpty else { return }

        guard let trustedDevice = allDiscoveredDevices.first(where: {
            !reconnectingServiceNames.contains($0.name) &&
            manuallyDisconnectedServiceName != $0.name &&
            (
                ($0.advertisedDeviceId.map { trustedDeviceIds.contains($0) } ?? false) ||
                trustedNames.contains($0.name)
            )
        }) else { return }

        logger.debug("Attempting auto-reconnect for service=\(trustedDevice.name, privacy: .public)")
        reconnectingServiceNames.insert(trustedDevice.name)
        pair(with: trustedDevice)
    }

    private func shouldAutoApproveTrustedDevice(
        deviceId: String,
        remotePublicKeyBase64: String
    ) -> Bool {
        trustedDevices.contains {
            $0.id == deviceId && $0.publicKeyBase64 == remotePublicKeyBase64
        }
    }

    // MARK: - ADB

    private static let adbPollInterval: Duration = .seconds(3)

    private func startADBMonitoring() {
        guard adbMonitorTask == nil else { return }
        adbMonitorTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.checkADBDevices()
                try? await Task.sleep(for: Self.adbPollInterval)
            }
        }
    }

    private func restartADBMonitoring() {
        guard adbMonitorTask != nil else { return }
        adbMonitorTask?.cancel()
        adbMonitorTask = nil
        startADBMonitoring()
    }

    private func stopADBMonitoring() {
        adbMonitorTask?.cancel()
        adbMonitorTask = nil
        adbDeviceDetailsBySerial = [:]
        disconnectedADBDeviceName = nil
        setADBDevice(nil)
    }

    private func checkADBDevices() async {
        guard PhoneADBClient.isAvailable else {
            disconnectedADBDeviceName = nil
            setADBDevice(nil)
            return
        }
        let serials = await Task.detached { PhoneADBClient.connectedSerials() ?? [] }.value
        guard !Task.isCancelled else { return }
        adbDeviceDetailsBySerial = adbDeviceDetailsBySerial.filter { serials.contains($0.key) }
        for serial in serials where adbDeviceDetailsBySerial[serial] == nil {
            if let details = await Task.detached(operation: { PhoneADBClient.deviceDetails(serial: serial) }).value {
                adbDeviceDetailsBySerial[serial] = details
            }
        }
        guard !Task.isCancelled else { return }
        let devices = serials.compactMap { adbDeviceDetailsBySerial[$0] }.filter { !$0.isTV }
        let match = matchingADBDevice(in: devices)
        let disconnectedName = isManuallyDisconnected ? match?.name : nil
        if disconnectedADBDeviceName != disconnectedName {
            disconnectedADBDeviceName = disconnectedName
        }
        setADBDevice(isManuallyDisconnected ? nil : match)
    }

    /// Only uses ADB for the phone Toolkit is paired with: the connected bridge device
    /// (same IP, or same device name), or a trusted device when the bridge isn't connected.
    private func matchingADBDevice(in devices: [PhoneADBDevice]) -> PhoneADBDevice? {
        guard !devices.isEmpty else { return nil }
        if case .connected = connectionState, let activePairing {
            if let remoteIP = remoteIPAddress(of: activePairing.connection),
               let match = devices.first(where: { $0.ipAddresses.contains(remoteIP) }) {
                return match
            }
            return devices.first { $0.name == activePairing.deviceName }
        }
        if case .pairing = connectionState { return nil }
        let trustedNames = Set(trustedDevices.map(\.name))
        return devices.first { trustedNames.contains($0.name) }
    }

    private func remoteIPAddress(of connection: NWConnection) -> String? {
        guard case let .hostPort(host, _)? = connection.currentPath?.remoteEndpoint else { return nil }
        switch host {
        case .ipv4(let address):
            return PhoneADBClient.normalizedIPAddress("\(address)")
        case .ipv6(let address):
            return PhoneADBClient.normalizedIPAddress("\(address)")
        case .name(let name, _):
            return PhoneADBClient.normalizedIPAddress(name)
        @unknown default:
            return nil
        }
    }

    private func setADBDevice(_ device: PhoneADBDevice?) {
        guard device?.serial != adbDevice?.serial else {
            // Same device; reload if its file list was cleared (e.g. after a bridge disconnect).
            if device != nil, cachedFileItemsByCategory.isEmpty, adbListTask == nil {
                refreshFiles()
            }
            return
        }
        logger.debug("ADB file source changed serial=\(device?.serial ?? "none", privacy: .public)")
        adbDevice = device
        adbDeviceName = device?.name
        adbListTask?.cancel()
        adbListTask = nil
        adbThumbnailTask?.cancel()
        adbThumbnailTask = nil
        finishActiveFileRequest()
        queuedFileCategories = []
        cachedFileItemsByCategory = [:]
        fileItems = []
        if canRequestFiles {
            refreshFiles()
        } else {
            refreshVisibleFileItems()
        }
    }

    private func refreshFilesViaADB(_ device: PhoneADBDevice) {
        adbListTask?.cancel()
        adbThumbnailTask?.cancel()
        adbThumbnailTask = nil
        isLoadingFiles = true
        fileBrowserMessage = "Loading \(selectedCategory.title.lowercased()) from \(device.name) over ADB..."
        let categories = orderedRefreshCategories()
        let limit = Self.maxFilesPerCategory
        adbListTask = Task { [weak self] in
            for category in categories {
                // Downloads also holds media that the documents tab filters out, so read extra rows.
                let fetchLimit = category == .documents ? limit * 4 : limit
                let result = await Task.detached {
                    Result { try PhoneADBClient.listFiles(serial: device.serial, category: category, limit: fetchLimit) }
                }.value
                guard !Task.isCancelled, let self, self.adbDevice?.serial == device.serial else { return }
                switch result {
                case .success(let files):
                    let previousThumbnails = Dictionary(
                        self.cachedFileItemsByCategory.values.joined().compactMap { item in
                            item.thumbnailData.map { (item.id, $0) }
                        },
                        uniquingKeysWith: { first, _ in first }
                    )
                    self.cachedFileItemsByCategory[category] = self.limitedFiles(files, for: category).map {
                        $0.withThumbnailData(self.adbThumbnailCache[self.adbThumbnailKey(for: $0, device: device)] ?? previousThumbnails[$0.id])
                    }
                case .failure(let error):
                    self.logger.error("ADB listing failed category=\(category.rawValue, privacy: .public): \(error.localizedDescription, privacy: .public)")
                    self.cachedFileItemsByCategory[category] = self.cachedFileItemsByCategory[category] ?? []
                    if self.requestedCategories(for: self.selectedCategory).contains(category) {
                        self.transferStatusMessage = error.localizedDescription
                    }
                }
                self.refreshVisibleFileItems()
                self.loadADBThumbnails(device)
            }
            guard let self, !Task.isCancelled else { return }
            self.adbListTask = nil
            self.isLoadingFiles = false
            self.refreshVisibleFileItems()
        }
    }

    /// Loads missing thumbnails, visible files first. A running load also picks up categories listed later.
    private func loadADBThumbnails(_ device: PhoneADBDevice) {
        guard adbThumbnailTask == nil else { return }
        adbThumbnailTask = Task { [weak self] in
            var attemptedIDs: Set<String> = []
            var uncachedFiles: [PhoneFileItem] = []
            while !Task.isCancelled {
                guard let self, self.adbDevice?.serial == device.serial else { return }
                let batch = self.nextADBThumbnailBatch(excluding: attemptedIDs)
                let thumbnails: [String: Data]
                let files: [PhoneFileItem]
                if !batch.isEmpty {
                    files = batch
                    attemptedIDs.formUnion(batch.map(\.id))
                    thumbnails = await Task.detached {
                        PhoneADBClient.cachedThumbnails(serial: device.serial, files: batch)
                    }.value
                    uncachedFiles += batch.filter { thumbnails[$0.id] == nil }
                } else if !uncachedFiles.isEmpty {
                    files = Array(uncachedFiles.prefix(Self.adbGeneratedThumbnailBatchSize))
                    uncachedFiles.removeFirst(files.count)
                    thumbnails = await self.generateADBThumbnails(for: files, device: device)
                } else {
                    self.adbThumbnailTask = nil
                    return
                }
                guard !Task.isCancelled, self.adbDevice?.serial == device.serial else { return }
                self.applyADBThumbnails(thumbnails, to: files, device: device)
            }
        }
    }

    private func nextADBThumbnailBatch(excluding attemptedIDs: Set<String>) -> [PhoneFileItem] {
        var seen = attemptedIDs
        let pending = (fileItems + cachedFileItemsByCategory.values.joined()).lazy.filter { item in
            item.thumbnailData == nil &&
            (item.mimeType.hasPrefix("image/") || item.mimeType.hasPrefix("video/"))
        }
        var batch: [PhoneFileItem] = []
        for item in pending where seen.insert(item.id).inserted {
            batch.append(item)
            if batch.count == Self.adbThumbnailBatchSize { break }
        }
        return batch
    }

    private func generateADBThumbnails(for files: [PhoneFileItem], device: PhoneADBDevice) async -> [String: Data] {
        let tasks = files.map { file in
            (file.id, Task.detached { PhoneADBClient.generatedThumbnail(serial: device.serial, file: file) })
        }
        var thumbnails: [String: Data] = [:]
        for (id, task) in tasks {
            thumbnails[id] = await task.value
        }
        return thumbnails
    }

    private func applyADBThumbnails(_ thumbnails: [String: Data], to files: [PhoneFileItem], device: PhoneADBDevice) {
        guard !thumbnails.isEmpty else { return }
        if adbThumbnailCache.count + thumbnails.count > Self.maxCachedADBThumbnails {
            adbThumbnailCache.removeAll()
        }
        for file in files {
            if let data = thumbnails[file.id] {
                adbThumbnailCache[adbThumbnailKey(for: file, device: device)] = data
            }
        }
        for (category, items) in cachedFileItemsByCategory {
            cachedFileItemsByCategory[category] = items.map { item in
                thumbnails[item.id].map { item.withThumbnailData($0) } ?? item
            }
        }
        refreshVisibleFileItems()
    }

    private func adbThumbnailKey(for file: PhoneFileItem, device: PhoneADBDevice) -> String {
        "\(device.name)|\(file.id)|\(file.modifiedDate.timeIntervalSince1970)"
    }

    private func requestLocalFileURLViaADB(
        for file: PhoneFileItem,
        remotePath: String,
        device: PhoneADBDevice,
        completion: @escaping (Result<URL, Error>) -> Void
    ) -> String? {
        let destination: URL
        do {
            destination = try makePreviewFileURL(for: file)
        } catch {
            completion(.failure(error))
            return nil
        }
        let requestID = UUID().uuidString
        activeFileTransfers[requestID] = ActiveFileTransfer(file: file, completion: completion)
        Task { [weak self] in
            let result = await Task.detached {
                Result { () -> URL in
                    try PhoneADBClient.pull(serial: device.serial, remotePath: remotePath, to: destination)
                    return destination
                }
            }.value
            self?.finishFileTransfer(requestID: requestID, result: result)
        }
        return requestID
    }

    private func copyLatestMediaViaADB(_ device: PhoneADBDevice) {
        latestMediaCopyState = .awaitingList
        Task { [weak self] in
            let result = await Task.detached {
                Result { try PhoneADBClient.listFiles(serial: device.serial, category: .photosVideos, limit: 5) }
            }.value
            guard let self, self.latestMediaCopyState == .awaitingList else { return }
            switch result {
            case .success(let files):
                self.downloadLatestMedia(from: files.sorted { $0.modifiedDate > $1.modifiedDate })
            case .failure(let error):
                self.failLatestMediaCopy(error.localizedDescription)
            }
        }
    }
}

private struct ActiveScreenCapture {
    let completion: (Result<Data, Error>) -> Void
    var buffer = Data()
    var nextChunkIndex = 0
}

private struct ActiveFileTransfer {
    let file: PhoneFileItem
    let completion: (Result<URL, Error>) -> Void
    var buffer = Data()
    var nextChunkIndex = 0
}

private struct ActivePairing {
    let id: String
    let connection: NWConnection
    let sessionKey: SymmetricKey
    let session: BridgeSession
    let deviceId: String
    let deviceName: String
    let remotePublicKeyBase64: String
    let serviceName: String
}

private struct OutgoingShareFile {
    let requestID: String
    let sourceURL: URL
    let filename: String
    let mimeType: String
}

private struct IncomingShareTransfer {
    let requestID: String
    let filename: String
    let mimeType: String
    let temporaryFileURL: URL
    private let handle: FileHandle
    var nextChunkIndex = 0

    init(requestID: String, filename: String, mimeType: String) throws {
        self.requestID = requestID
        self.filename = filename
        self.mimeType = mimeType
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ToolkitIncomingShares", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let temporaryFileURL = directory.appendingPathComponent(UUID().uuidString)
        FileManager.default.createFile(atPath: temporaryFileURL.path, contents: nil)
        self.temporaryFileURL = temporaryFileURL
        self.handle = try FileHandle(forWritingTo: temporaryFileURL)
    }

    func write(_ data: Data) throws {
        try handle.seekToEnd()
        try handle.write(contentsOf: data)
    }

    func close() throws {
        try handle.close()
    }
}

enum PhoneBridgeControllerError: LocalizedError {
    case invalidPairingResponse
    case invalidFrameSize
    case invalidJSON
    case connectionClosed
    case noActiveConnection
    case invalidFileTransferResponse
    case invalidShareTransferResponse
    case remoteFileTransferFailed(String)
    case unsupportedShareSource(String)
    case noScreenCaptureConnection
    case screenCaptureTimedOut

    var errorDescription: String? {
        switch self {
        case .invalidPairingResponse:
            return "Toolkit received an invalid pairing response."
        case .invalidFrameSize:
            return "Toolkit received an invalid bridge frame."
        case .invalidJSON:
            return "Toolkit received malformed bridge data."
        case .connectionClosed:
            return "The phone bridge connection closed."
        case .noActiveConnection:
            return "Connect Toolkit to your Android phone before sharing files."
        case .invalidFileTransferResponse:
            return "Toolkit received an invalid file transfer response."
        case .invalidShareTransferResponse:
            return "Toolkit received an invalid shared file transfer."
        case .remoteFileTransferFailed(let message):
            return message
        case .unsupportedShareSource(let name):
            return "\(name) is not a regular file."
        case .noScreenCaptureConnection:
            return "Connect the phone over ADB or the Toolkit companion app to take a screenshot."
        case .screenCaptureTimedOut:
            return "The phone didn't return a screenshot in time."
        }
    }
}
