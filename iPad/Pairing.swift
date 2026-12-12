import Foundation
import Security

enum PairingStore {
    private static let peersAccount = "ShenglinPairedPeersV3"
    private static let pendingAccount = "ShenglinPendingPeerV3"
    struct Pending: Codable { let key: Data; let expiresAt: Date; let name: String? }

    private static func query(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrAccount as String: account]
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
        // Background BLE can use the key while locked after the first unlock; it never leaves this iPad.
        entry[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        entry[kSecValueData as String] = data
        let status = SecItemAdd(entry as CFDictionary, nil)
        if status == errSecDuplicateItem {
            let updated = SecItemUpdate(query(account) as CFDictionary,
                                        [kSecValueData as String: data] as CFDictionary)
            guard updated == errSecSuccess else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(updated)) }
        } else if status != errSecSuccess {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }
    }

    private static func delete(_ account: String) throws {
        let status = SecItemDelete(query(account) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }
    }

    static func all() throws -> [PairedPeer] {
        guard let data = try read(peersAccount) else { return [] }
        let peers = try JSONDecoder().decode([PairedPeer].self, from: data)
        guard peers.allSatisfy({ $0.key.count == 32 && !$0.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }),
              Set(peers.map(\.key)).count == peers.count
        else { throw PairingError.invalidMessage }
        return peers
    }

    static func removePeer(_ key: Data) throws -> [PairedPeer] {
        // Discard a promoted key before removing the saved peer that identifies it as promoted.
        if try pending()?.key == key { try clearPending() }
        _ = try pendingWiFi()
        let peers = try all().filter { $0.key != key }
        try save(JSONEncoder().encode(peers), account: peersAccount)
        return peers
    }

    static func setMicrophoneShared(_ key: Data, shared: Bool) throws -> [PairedPeer] {
        var peers = try all()
        guard let index = peers.firstIndex(where: { $0.key == key }) else { throw PairingError.invalidMessage }
        peers[index].microphoneShared = shared
        try save(JSONEncoder().encode(peers), account: peersAccount)
        return peers
    }

    static func changeCoordination(_ key: Data, direct: Bool? = nil, ducking: Bool? = nil) throws -> [PairedPeer] {
        var peers = try all()
        guard let i = peers.firstIndex(where: { $0.key == key && $0.platform == .mac }) else {
            throw PairingError.invalidMessage
        }
        if let direct {
            let used = Set(peers.compactMap(\.directControlPort))
            if direct && peers[i].directControlPort == nil {
                guard let port = (42000...DirectAudioAddress.firstControlPort).reversed().first(where: { !used.contains($0) })
                else { throw PairingError.invalidMessage }
                peers[i].directControlPort = port
            } else if !direct { peers[i].directControlPort = nil }
        }
        if let ducking { peers[i].remoteDucking = ducking }
        try save(JSONEncoder().encode(peers), account: peersAccount)
        return peers
    }

    static func setDirectAudio(_ key: Data, enabled: Bool) throws -> [PairedPeer] {
        var peers = try all()
        guard let index = peers.firstIndex(where: { $0.key == key && $0.platform == .mac }) else { throw PairingError.invalidMessage }
        if enabled {
            let used = Set(peers.compactMap(\.directAudioPort))
            guard let port = peers[index].directAudioPort ?? stride(from: DirectAudioAddress.firstPort, through: 49150, by: 2)
                .first(where: { !used.contains($0) }) else { throw audioFailure(L("No audio ports available")) }
            peers[index].directAudioPort = port
        } else { peers[index].directAudioPort = nil }
        try save(JSONEncoder().encode(peers), account: peersAccount)
        return peers
    }

    static func setSpeakerShared(_ key: Data, shared: Bool) throws -> [PairedPeer] {
        var peers = try all()
        guard let index = peers.firstIndex(where: { $0.key == key && $0.platform == .mac }) else { throw PairingError.invalidMessage }
        peers[index].speakerShared = shared
        try save(JSONEncoder().encode(peers), account: peersAccount)
        return peers
    }

    static func updateName(_ key: Data, name: String) throws {
        var peers = try all()
        guard let index = peers.firstIndex(where: { $0.key == key }) else { throw PairingError.invalidMessage }
        peers[index].name = PeerName.display(name, fallback: "Mac")
        try save(JSONEncoder().encode(peers), account: peersAccount)
    }

    static func pending() throws -> Pending? {
        guard let data = try read(pendingAccount) else { return nil }
        let record = try JSONDecoder().decode(Pending.self, from: data)
        guard record.key.count == 32 else { throw PairingError.invalidMessage }
        if record.expiresAt <= Date() {
            try delete(pendingAccount)
            return nil
        }
        return record
    }

    static func stage(_ key: Data, name: String) throws -> Pending {
        guard key.count == 32 else { throw PairingError.invalidMessage }
        let record = Pending(key: key, expiresAt: Date().addingTimeInterval(300),
                             name: PeerName.display(name, fallback: "Mac"))
        try save(JSONEncoder().encode(record), account: pendingAccount)
        return record
    }

    static func promotePending() throws -> [PairedPeer] {
        guard let pending = try pending() else { throw PairingError.expired }
        var peers = try all()
        if !peers.contains(where: { $0.key == pending.key }) {
            peers.append(try PairedPeer(key: pending.key,
                                        name: PeerName.display(pending.name, fallback: "Mac"),
                                        platform: .mac, localRole: .responder))
        }
        try save(JSONEncoder().encode(peers), account: peersAccount)
        try? delete(pendingAccount)
        return peers
    }

    private static let wifiPendingAccount = "ShenglinPendingWiFiPeersV4"
    private struct PendingWiFi: Codable { var peer: PairedPeer; let expiresAt: Date }

    static func pendingWiFi() throws -> [PairedPeer] {
        guard let data = try read(wifiPendingAccount) else { return [] }
        let records = try JSONDecoder().decode([PendingWiFi].self, from: data)
        let saved = Set(try all().map(\.key))
        let active = records.filter { $0.expiresAt > Date() && !saved.contains($0.peer.key) }
        guard active.allSatisfy({ $0.peer.key.count == 32 && $0.peer.transport == .wifiDirect }) else {
            throw PairingError.invalidMessage
        }
        if active.count != records.count { try save(JSONEncoder().encode(active), account: wifiPendingAccount) }
        return active.map(\.peer)
    }

    static func stageWiFi(_ peer: PairedPeer) throws {
        guard peer.key.count == 32, peer.transport == .wifiDirect else { throw PairingError.invalidMessage }
        let data = try read(wifiPendingAccount)
        var records = try data.map { try JSONDecoder().decode([PendingWiFi].self, from: $0) } ?? []
        records.removeAll { $0.peer.key == peer.key || $0.expiresAt <= Date() }
        records.append(PendingWiFi(peer: peer, expiresAt: Date().addingTimeInterval(300)))
        try save(JSONEncoder().encode(records), account: wifiPendingAccount)
    }

    static func promoteWiFi(_ key: Data) throws -> [PairedPeer] {
        guard let peer = try pendingWiFi().first(where: { $0.key == key }) else { throw PairingError.expired }
        var peers = try all()
        peers.append(peer)
        try save(JSONEncoder().encode(peers), account: peersAccount)
        _ = try? pendingWiFi()
        return peers
    }

    static func clearPending() throws { try delete(pendingAccount) }
}
