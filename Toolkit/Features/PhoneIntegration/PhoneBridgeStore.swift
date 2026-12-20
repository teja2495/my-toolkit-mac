import Foundation

final class PhoneBridgeStore {
    private let trustedDevicesKey = "phoneIntegration.trustedDevices"
    private let deviceIdKey = "phoneIntegration.deviceId"
    private let identityKeyKey = "phoneIntegration.identityKey"
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func deviceId() -> String {
        if let existing = defaults.string(forKey: deviceIdKey) {
            return existing
        }
        let id = UUID().uuidString
        defaults.set(id, forKey: deviceIdKey)
        return id
    }

    func trustedDevices() -> [PhoneTrustedDevice] {
        guard let data = defaults.data(forKey: trustedDevicesKey),
              let decoded = try? JSONDecoder().decode([PhoneTrustedDevice].self, from: data) else {
            return []
        }
        return decoded.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    func saveTrustedDevice(_ device: PhoneTrustedDevice) {
        let devices = trustedDevices()
            .filter { $0.id != device.id }
            .plus(device)
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        if let data = try? JSONEncoder().encode(devices) {
            defaults.set(data, forKey: trustedDevicesKey)
        }
    }

    func removeTrustedDevice(id: String) {
        let devices = trustedDevices().filter { $0.id != id }
        if let data = try? JSONEncoder().encode(devices) {
            defaults.set(data, forKey: trustedDevicesKey)
        }
    }

    /// Throws when the Keychain can't be read, so a locked Keychain never replaces the pairing identity.
    func identityKeyData() throws -> Data? {
        #if DEBUG
        return defaults.data(forKey: identityKeyKey)
        #else
        if let data = try PhoneBridgeIdentityKeychain.data() {
            defaults.removeObject(forKey: identityKeyKey)
            return data
        }
        // Earlier versions kept the key in the preferences file. Moving it keeps paired phones paired.
        guard let data = defaults.data(forKey: identityKeyKey) else { return nil }
        try saveIdentityKeyData(data)
        return data
        #endif
    }

    func saveIdentityKeyData(_ data: Data) throws {
        #if DEBUG
        // Debug builds are signed ad hoc, so the Keychain would ask for the password after every build.
        defaults.set(data, forKey: identityKeyKey)
        #else
        try PhoneBridgeIdentityKeychain.save(data)
        defaults.removeObject(forKey: identityKeyKey)
        #endif
    }
}

private extension Array {
    func plus(_ element: Element) -> [Element] {
        self + [element]
    }
}
