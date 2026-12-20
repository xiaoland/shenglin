import Foundation
import Security

public enum PairingStore {
    // Account names and access policies are part of each platform's existing Keychain format.
    #if os(macOS)
    private static let service = "local.shenglin.mac"
    public static let peersChanged = Notification.Name("local.shenglin.mac.peers-changed")
    private static let peersAccount = "pairedPeersV3"
    private static let pendingAccount = "pendingPeerV3"
    private static let wifiAccount = "pendingMacPeersV3"
    private static let blePlatform = PeerPlatform.ipad
    private static let bleRole = PeerRole.initiator
    #else
    private static let peersAccount = "ShenglinPairedPeersV3"
    private static let pendingAccount = "ShenglinPendingPeerV3"
    private static let wifiAccount = "ShenglinPendingWiFiPeersV4"
    private static let blePlatform = PeerPlatform.mac
    private static let bleRole = PeerRole.responder
    #endif

    struct Pending: Codable {
        let key: Data
        let expiresAt: Date
        let name: String?
        let peripheralID: UUID?
    }
    private struct PendingWiFi: Codable { var peer: PairedPeer; let expiresAt: Date }

    private static func load<T: Decodable>(_ type: T.Type, _ account: String) throws -> T? {
        try read(account).map { try JSONDecoder().decode(type, from: $0) }
    }

    private static func store(_ value: some Encodable, _ account: String) throws {
        try save(JSONEncoder().encode(value), account: account)
    }

    public static func peers() throws -> [PairedPeer] {
        var peers = try load([PairedPeer].self, peersAccount) ?? []
        guard peers.allSatisfy({ $0.key.count == 32 && !PeerName.display($0.name, fallback: "").isEmpty }),
              Set(peers.map(\.key)).count == peers.count else { throw PairingError.invalidMessage }
        #if !os(macOS)
        try PairedPeer.assignDevicePorts(&peers)
        #endif
        return peers
    }

    private static func add(_ peer: PairedPeer) throws -> [PairedPeer] {
        var saved = try peers()
        guard !saved.contains(where: { $0.key == peer.key }) else { return saved }
        saved.append(peer)
        #if !os(macOS)
        try PairedPeer.assignDevicePorts(&saved)
        #endif
        try store(saved, peersAccount)
        return saved
    }

    @discardableResult static func removePeer(_ key: Data) throws -> [PairedPeer] {
        // Erase staged copies before removing the saved record that masks them.
        if try storedPending()?.key == key { try clearPending() }
        let records = try load([PendingWiFi].self, wifiAccount) ?? []
        let others = records.filter { $0.peer.key != key }
        if others.count != records.count { try store(others, wifiAccount) }
        let saved = try peers().filter { $0.key != key }
        try store(saved, peersAccount)
        return saved
    }

    static func pendingWiFi() throws -> [PairedPeer] {
        guard let records = try load([PendingWiFi].self, wifiAccount), !records.isEmpty else { return [] }
        let saved = Set(try peers().map(\.key))
        let active = records.filter { $0.expiresAt > Date() && !saved.contains($0.peer.key) }
        guard active.allSatisfy({ validWiFi($0.peer) }) else { throw PairingError.invalidMessage }
        if active.count != records.count { try? store(active, wifiAccount) }
        return active.map(\.peer)
    }

    private static func validWiFi(_ peer: PairedPeer) -> Bool {
        guard peer.key.count == 32 else { return false }
        #if os(macOS)
        // Older Mac-to-Mac relationships predate the explicit transport field.
        if peer.platform == .mac { return true }
        #endif
        return peer.transport == .wifiDirect
    }

    static func stageWiFi(_ peer: PairedPeer) throws {
        guard validWiFi(peer) else { throw PairingError.invalidMessage }
        var records = try load([PendingWiFi].self, wifiAccount) ?? []
        records.removeAll { $0.peer.key == peer.key || $0.expiresAt <= Date() }
        records.append(PendingWiFi(peer: peer, expiresAt: Date().addingTimeInterval(300)))
        try store(records, wifiAccount)
    }

    @discardableResult static func promoteWiFi(_ key: Data) throws -> [PairedPeer] {
        var records = try load([PendingWiFi].self, wifiAccount) ?? []
        guard let record = records.first(where: { $0.peer.key == key && $0.expiresAt > Date() }) else { throw PairingError.expired }
        guard validWiFi(record.peer) else { throw PairingError.invalidMessage }
        let saved = try add(record.peer)
        records.removeAll { $0.peer.key == key }
        try? store(records, wifiAccount)
        return saved
    }

    private static func storedPending() throws -> Pending? {
        guard let record = try load(Pending.self, pendingAccount) else { return nil }
        guard record.key.count == 32 else { throw PairingError.invalidMessage }
        return record
    }

    static func pending(excluding saved: [PairedPeer] = []) throws -> Pending? {
        guard let record = try storedPending() else { return nil }
        guard record.expiresAt > Date() else { try clearPending(); return nil }
        return saved.contains(where: { $0.key == record.key }) ? nil : record
    }

    static func stage(_ key: Data, name: String, peripheralID: UUID? = nil) throws -> Pending {
        guard key.count == 32 else { throw PairingError.invalidMessage }
        let record = Pending(key: key, expiresAt: Date().addingTimeInterval(300),
                             name: PeerName.display(name, fallback: blePlatform.displayName), peripheralID: peripheralID)
        try store(record, pendingAccount)
        return record
    }

    @discardableResult static func promotePending(_ key: Data, name: String? = nil, peripheralID: UUID? = nil) throws -> [PairedPeer] {
        guard let record = try pending(), record.key == key else { throw PairingError.expired }
        let peer = try PairedPeer(key: key, name: name ?? record.name ?? blePlatform.displayName, platform: blePlatform,
                                  localRole: bleRole, peripheralID: peripheralID ?? record.peripheralID)
        let saved = try add(peer)
        try? clearPending()
        return saved
    }

    static func clearPending() throws { try delete(pendingAccount) }

    static func updateName(_ key: Data, name: String) throws {
        var saved = try peers()
        if let index = saved.firstIndex(where: { $0.key == key }) {
            saved[index].name = PeerName.display(name, fallback: saved[index].platform.displayName)
            try store(saved, peersAccount)
            return
        }
        var records = try load([PendingWiFi].self, wifiAccount) ?? []
        guard let index = records.firstIndex(where: { $0.peer.key == key }) else { throw PairingError.invalidMessage }
        records[index].peer.name = PeerName.display(name, fallback: "Mac")
        try store(records, wifiAccount)
    }

    static func updatePadPeripheralID(_ key: Data, peripheralID: UUID) throws {
        var saved = try peers()
        guard let index = saved.firstIndex(where: { $0.key == key }) else { return }
        saved[index].peripheralID = peripheralID
        try store(saved, peersAccount)
    }

    static func rememberRoute(_ route: DeviceRoute, for key: Data) throws {
        var records = try peers()
        guard let i = records.firstIndex(where: { $0.key == key && $0.platform == .ipad }),
              records[i].discoveredRoute != route else { return }
        records[i].discoveredRoute = route
        try store(records, peersAccount)
    }

    static func setAudioAddress(_ address: DirectAudioAddress?, for key: Data) throws {
        var records = try peers()
        guard let index = records.firstIndex(where: { $0.key == key && $0.platform != .mac }) else {
            throw PairingError.invalidMessage
        }
        records[index].audioAddress = address
        try store(records, peersAccount)
    }

    static func setRemoteDucking(_ enabled: Bool, for key: Data) throws {
        var records = try peers()
        guard let index = records.firstIndex(where: { $0.key == key && $0.platform == .ipad }) else {
            throw PairingError.invalidMessage
        }
        records[index].remoteDucking = enabled
        try store(records, peersAccount)
    }

    static func setRemoteDucking(_ key: Data, enabled: Bool) throws -> [PairedPeer] {
        var peers = try peers()
        guard let i = peers.firstIndex(where: { $0.key == key && $0.platform == .mac }) else { throw PairingError.invalidMessage }
        peers[i].remoteDucking = enabled
        try store(peers, peersAccount)
        return peers
    }

    static func setShared(_ kind: PeerAudioKind, key: Data, shared: Bool) throws -> [PairedPeer] {
        var saved = try peers()
        guard let index = saved.firstIndex(where: { $0.key == key }) else { throw PairingError.invalidMessage }
        switch kind {
        case .microphone: saved[index].microphoneShared = shared
        case .speaker:
            guard saved[index].platform == .mac else { throw PairingError.invalidMessage }
            saved[index].speakerShared = shared
        }
        try store(saved, peersAccount)
        return saved
    }

    private static func query(_ account: String) -> [String: Any] {
        var query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrAccount as String: account]
        #if os(macOS)
        query[kSecAttrService as String] = service
        #endif
        return query
    }

    private static func read(_ account: String) throws -> Data? {
        var request = query(account)
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }
        return data
    }

    private static func save(_ data: Data, account: String) throws {
        var entry = query(account)
        #if os(iOS)
        entry[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        #endif
        entry[kSecValueData as String] = data
        var status = SecItemAdd(entry as CFDictionary, nil)
        if status == errSecDuplicateItem {
            status = SecItemUpdate(query(account) as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        }
        guard status == errSecSuccess else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
        #if os(macOS)
        if account == peersAccount {
            DistributedNotificationCenter.default().postNotificationName(peersChanged, object: nil,
                                                                          userInfo: nil, deliverImmediately: true)
        }
        #endif
    }

    private static func delete(_ account: String) throws {
        let status = SecItemDelete(query(account) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }
    }
}
