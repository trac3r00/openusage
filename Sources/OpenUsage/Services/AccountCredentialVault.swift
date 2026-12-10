import os
import Foundation
@preconcurrency import Security

protocol CredentialVault: Sendable {
    func load(_ id: UUID) throws -> AccountCredential?
    func save(_ credential: AccountCredential, for id: UUID) throws
    func update(_ credential: AccountCredential, for id: UUID) throws
    func delete(_ id: UUID) throws
}

/// Sign-ins held in memory, behaving like the Keychain's: a new sign-in proves itself here without seeing
/// the one it would replace, and sample data and tests touch no Keychain item.
struct InMemoryCredentialVault: CredentialVault {
    private let credentials = OSAllocatedUnfairLock(initialState: [UUID: AccountCredential]())

    func load(_ id: UUID) throws -> AccountCredential? { credentials.withLock { $0[id] } }
    func save(_ credential: AccountCredential, for id: UUID) throws { credentials.withLock { $0[id] = credential } }
    func delete(_ id: UUID) throws { credentials.withLock { $0[id] = nil } }

    func update(_ credential: AccountCredential, for id: UUID) throws {
        try credentials.withLock {
            guard $0[id] != nil else { throw CredentialVaultError.missingCredential }
            $0[id] = credential
        }
    }
}

enum CredentialVaultError: UserFacingError {
    case missingCredential

    var message: LocalizedStringResource {
        "This account's sign-in is missing from the Keychain. Sign in again from the account's page."
    }
}

struct KeychainCredentialVault: CredentialVault {
    static let service = "com.robinebers.openusage.accounts"
    private let items = KeychainItems(service: service)

    func load(_ id: UUID) throws -> AccountCredential? {
        try items.load(id).map { try JSONDecoder().decode(AccountCredential.self, from: $0) }
    }

    func save(_ credential: AccountCredential, for id: UUID) throws {
        try items.save(JSONEncoder().encode(credential), for: id)
    }

    func update(_ credential: AccountCredential, for id: UUID) throws {
        try items.update(JSONEncoder().encode(credential), for: id)
    }

    func delete(_ id: UUID) throws {
        try items.delete(id)
    }
}

/// The generic-password items of one Keychain service, one per id.
///
/// The macOS login keychain records `ACLAuthorizationPartitionID` as `cdhash:<hash>` whenever the
/// binary lacks an Apple Team ID (such as a local self-signed dev identity), which prompts on every
/// rebuild. Storing credentials in a dedicated unlocked keychain in Application Support evaluates only
/// the item's code-signature ACL (the stable designated requirement) and never prompts across rebuilds.
/// Legacy items in the login keychain are read as a fallback and migrated into the dedicated keychain.
struct KeychainItems: Sendable {
    let service: String

    func load(_ id: UUID) throws -> Data? {
        if let kc = Self.dedicatedKeychain, let data = try load(id, from: kc) {
            return data
        }
        var query = baseQuery(for: id)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = item as? Data else {
            throw KeychainVaultError.status(status)
        }
        if let kc = Self.dedicatedKeychain {
            try? save(data, for: id, in: kc)
        }
        return data
    }

    func save(_ data: Data, for id: UUID) throws {
        if let kc = Self.dedicatedKeychain {
            try save(data, for: id, in: kc)
            return
        }
        let query = baseQuery(for: id)
        let attributes = [kSecValueData as String: data]
        let status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            var insert = query
            insert[kSecValueData as String] = data
            let addStatus = SecItemAdd(insert as CFDictionary, nil)
            guard addStatus == errSecSuccess else { throw KeychainVaultError.status(addStatus) }
        } else if status != errSecSuccess {
            throw KeychainVaultError.status(status)
        }
    }

    func update(_ data: Data, for id: UUID) throws {
        if let kc = Self.dedicatedKeychain {
            try update(data, for: id, in: kc)
            return
        }
        let attributes = [kSecValueData as String: data]
        let status = SecItemUpdate(baseQuery(for: id) as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound { throw CredentialVaultError.missingCredential }
        guard status == errSecSuccess else { throw KeychainVaultError.status(status) }
    }

    func delete(_ id: UUID) throws {
        if let kc = Self.dedicatedKeychain {
            try delete(id, from: kc)
        }
        let status = SecItemDelete(baseQuery(for: id) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound || status == errSecInvalidKeychain else {
            throw KeychainVaultError.status(status)
        }
    }

    private func load(_ id: UUID, from keychain: SecKeychain) throws -> Data? {
        var query = dedicatedQuery(for: id, in: keychain)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = item as? Data else {
            throw KeychainVaultError.status(status)
        }
        return data
    }

    private func save(_ data: Data, for id: UUID, in keychain: SecKeychain) throws {
        let query = dedicatedQuery(for: id, in: keychain)
        let attributes = [kSecValueData as String: data]
        let status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            let addStatus = addGenericPassword(data, for: id, in: keychain)
            guard addStatus == errSecSuccess else { throw KeychainVaultError.status(addStatus) }
        } else if status != errSecSuccess {
            throw KeychainVaultError.status(status)
        }
    }

    private func update(_ data: Data, for id: UUID, in keychain: SecKeychain) throws {
        let query = dedicatedQuery(for: id, in: keychain)
        let attributes = [kSecValueData as String: data]
        let status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            guard let existing = try loadFromLoginKeychain(id) else {
                throw CredentialVaultError.missingCredential
            }
            _ = existing
            let addStatus = addGenericPassword(data, for: id, in: keychain)
            guard addStatus == errSecSuccess else { throw KeychainVaultError.status(addStatus) }
            return
        }
        guard status == errSecSuccess else { throw KeychainVaultError.status(status) }
    }

    private func delete(_ id: UUID, from keychain: SecKeychain) throws {
        var query = dedicatedQuery(for: id, in: keychain)
        query[kSecReturnRef as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var ref: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &ref)
        if status == errSecItemNotFound { return }
        guard status == errSecSuccess, let ref else {
            throw KeychainVaultError.status(status)
        }
        // swiftlint:disable:next force_cast
        let deleteStatus = Self.deleteKeychainItem(ref as! SecKeychainItem)
        guard deleteStatus == errSecSuccess || deleteStatus == errSecItemNotFound else {
            throw KeychainVaultError.status(deleteStatus)
        }
    }

    private func loadFromLoginKeychain(_ id: UUID) throws -> Data? {
        var query = baseQuery(for: id)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = item as? Data else {
            throw KeychainVaultError.status(status)
        }
        return data
    }

    private func addGenericPassword(_ data: Data, for id: UUID, in keychain: SecKeychain) -> OSStatus {
        let account = id.uuidString
        let bytes = Array(data)
        return bytes.withUnsafeBytes { rawBuffer in
            guard let baseAddress = rawBuffer.baseAddress else { return errSecParam }
            return service.withCString { servicePtr in
                account.withCString { accountPtr in
                    Self.addKeychainPassword(
                        keychain: keychain,
                        serviceLength: UInt32(service.utf8.count),
                        service: servicePtr,
                        accountLength: UInt32(account.utf8.count),
                        account: accountPtr,
                        passwordLength: UInt32(rawBuffer.count),
                        passwordData: baseAddress
                    )
                }
            }
        }
    }

    private func dedicatedQuery(for id: UUID, in keychain: SecKeychain) -> [String: Any] {
        var query = baseQuery(for: id)
        query[kSecUseKeychain as String] = keychain
        query[kSecMatchSearchList as String] = [keychain]
        return query
    }

    private func baseQuery(for id: UUID) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: id.uuidString
        ]
    }

    private static let keychainLock = OSAllocatedUnfairLock<SecKeychain?>(initialState: nil)

    private static var dedicatedKeychain: SecKeychain? {
        keychainLock.withLock { cached in
            if let cached {
                unlockKeychain(cached)
                return cached
            }
            guard let url = dedicatedKeychainURL else { return nil }
            let path = url.path
            try? FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            var kc: SecKeychain?
            if FileManager.default.fileExists(atPath: path) {
                if openKeychain(path, &kc) != errSecSuccess { kc = nil }
            } else if createKeychain(path, &kc) == errSecSuccess, let created = kc {
                configureKeychain(created)
            }
            if let kc {
                unlockKeychain(kc)
                cached = kc
            }
            return kc
        }
    }

    private static var dedicatedKeychainURL: URL? {
        let bundleID = Bundle.main.bundleIdentifier ?? "com.robinebers.openusage.dev"
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("OpenUsage", isDirectory: true)
            .appendingPathComponent("\(bundleID).keychain-db", isDirectory: false)
    }

    @available(macOS, deprecated: 10.10)
    private static func openKeychain(_ path: String, _ keychain: inout SecKeychain?) -> OSStatus {
        SecKeychainOpen(path, &keychain)
    }

    @available(macOS, deprecated: 10.10)
    private static func createKeychain(_ path: String, _ keychain: inout SecKeychain?) -> OSStatus {
        SecKeychainCreate(path, 0, "", false, nil, &keychain)
    }

    @available(macOS, deprecated: 10.10)
    private static func configureKeychain(_ keychain: SecKeychain) {
        var settings = SecKeychainSettings(
            version: UInt32(SEC_KEYCHAIN_SETTINGS_VERS1),
            lockOnSleep: false,
            useLockInterval: false,
            lockInterval: UInt32(INT32_MAX)
        )
        _ = SecKeychainSetSettings(keychain, &settings)
    }

    @available(macOS, deprecated: 10.10)
    private static func unlockKeychain(_ keychain: SecKeychain) {
        _ = SecKeychainUnlock(keychain, 0, "", true)
    }

    @available(macOS, deprecated: 10.10)
    private static func deleteKeychainItem(_ item: SecKeychainItem) -> OSStatus {
        SecKeychainItemDelete(item)
    }

    private static func addKeychainPassword(
        keychain: SecKeychain,
        serviceLength: UInt32,
        service: UnsafePointer<CChar>,
        accountLength: UInt32,
        account: UnsafePointer<CChar>,
        passwordLength: UInt32,
        passwordData: UnsafeRawPointer
    ) -> OSStatus {
        SecKeychainAddGenericPassword(
            keychain,
            serviceLength,
            service,
            accountLength,
            account,
            passwordLength,
            passwordData,
            nil
        )
    }
}

enum KeychainVaultError: UserFacingError {
    case status(OSStatus)

    var message: LocalizedStringResource {
        switch self {
        case .status(let status):
            let reason = SecCopyErrorMessageString(status, nil) as String? ?? "error \(status)"
            return "OpenUsage couldn't use its Keychain item for this account (\(reason))."
        }
    }
}
