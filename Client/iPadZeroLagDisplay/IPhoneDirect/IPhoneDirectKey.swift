import Foundation
import Security

struct IPhoneKeychain {
    typealias Attributes = [String: Any]
    let read: (Attributes) -> (OSStatus, Data?)
    let add: (Attributes) -> OSStatus
    let update: (Attributes, Attributes) -> OSStatus
    let delete: (Attributes) -> OSStatus

    static let system = Self(
        read: {
            var value: CFTypeRef?
            let status = SecItemCopyMatching($0 as CFDictionary, &value)
            return (status, value as? Data)
        },
        add: { SecItemAdd($0 as CFDictionary, nil) },
        update: { SecItemUpdate($0 as CFDictionary, $1 as CFDictionary) },
        delete: { SecItemDelete($0 as CFDictionary) }
    )
}

struct IPhoneKeyStore {
    enum Failure: Error, Equatable {
        case invalid, olderTool, unavailable

        var message: String {
            switch self {
            case .invalid: return "This pairing can’t be used. Pair your iPhone again, or choose another pairing file."
            case .olderTool: return "This pairing was made by an older tool. Pair your iPhone again."
            case .unavailable: return "The saved pairing couldn’t be read. Unlock this iPad and try again."
            }
        }
    }

    static func reminder(removed: Bool) -> String {
        let result = removed ? "The pairing was saved." : "The pairing was saved. Delete the original file."
        return result + " You must delete any copies in Received files, Files or iCloud."
    }

    private static let limit = 16 * 1024
    private let client: IPhoneKeychain
    private var query: IPhoneKeychain.Attributes {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "com.iPadZeroLagDisplay.client.iphone-direct",
         kSecAttrAccount as String: "pairing",
         kSecAttrSynchronizable as String: false]
    }

    private let checkKey: (Data) -> Bool
    private let deleteOriginal: (URL) throws -> Void

    init(client: IPhoneKeychain = .system,
         checkKey: @escaping (Data) -> Bool = IPhoneKeyStore.nativeCheck,
         deleteOriginal: @escaping (URL) throws -> Void = { try FileManager.default.removeItem(at: $0) }) {
        self.client = client
        self.checkKey = checkKey
        self.deleteOriginal = deleteOriginal
    }

    static func nativeCheck(_ data: Data) -> Bool {
        data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            ipd_check_key(bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count) == 0
        }
    }

    func valid(_ data: Data) -> Bool {
        (try? validate(data)) != nil
    }

    private func validate(_ data: Data) throws {
        guard data.count <= Self.limit else { throw Failure.invalid }
        if checkKey(data) { return }
        // Only inspect a rejected record to explain the older, unpinned format.
        if let object = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
           let fields = object as? [String: Any],
           fields["identifier"] != nil, fields["private_key"] != nil, fields["public_key"] != nil,
           fields["peer_identifier"] == nil || fields["peer_public_key"] == nil {
            throw Failure.olderTool
        }
        throw Failure.invalid
    }

    func load() throws -> Data? {
        var request = query
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        let (status, data) = client.read(request)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data else { throw Failure.unavailable }
        try validate(data)
        return data
    }

    func savePaired(_ data: Data) throws {
        guard data.count <= Self.limit,
              let value = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
              let fields = value as? [String: Any],
              (fields["alt_irk"] as? Data)?.count == 16,
              (fields["host_alt_irk"] as? Data)?.count == 16 else { throw Failure.invalid }
        try save(data)
    }

    func save(_ data: Data) throws {
        try validate(data)
        let values: IPhoneKeychain.Attributes = [
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
            kSecValueData as String: data
        ]
        let status = client.add(query.merging(values) { _, value in value })
        if status == errSecDuplicateItem {
            guard client.update(query, values) == errSecSuccess else { throw Failure.unavailable }
        } else if status != errSecSuccess {
            throw Failure.unavailable
        }
    }

    func remove() throws {
        let status = client.delete(query)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw Failure.unavailable }
    }

    private func readFile(_ url: URL) throws -> Data {
        let info = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard info.isRegularFile == true, info.isSymbolicLink != true,
              (info.fileSize ?? 0) <= Self.limit else { throw Failure.invalid }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        return try handle.read(upToCount: Self.limit + 1) ?? Data()
    }

    // A read-only provider can still supply a valid key. Only delete the
    // original if the provider allows it and its bytes have not changed.
    func importFile(_ url: URL) throws -> Bool {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let coordinator = NSFileCoordinator(filePresenter: nil)
        var error: NSError?
        var source: Data?
        coordinator.coordinate(readingItemAt: url, options: [], error: &error) { file in
            source = try? self.readFile(file)
        }
        guard error == nil, let source else { throw Failure.invalid }
        try save(source)

        var removed = false
        coordinator.coordinate(writingItemAt: url, options: .forDeleting, error: &error) { file in
            guard let current = try? self.readFile(file), current == source, self.valid(current) else { return }
            do {
                try self.deleteOriginal(file)
                removed = true
            } catch { return }
        }
        return removed
    }
}

struct IPhoneKeyStatus {
    private var revision: UInt64 = 0
    private(set) var stored = false
    private(set) var present = false
    private(set) var changing = false

    mutating func beginRead() -> UInt64 {
        revision &+= 1
        return revision
    }

    mutating func applyRead(_ ticket: UInt64, present: Bool) -> Bool {
        guard revision == ticket, !changing else { return false }
        stored = present
        self.present = present
        return true
    }

    mutating func applyRead(_ ticket: UInt64, failure: IPhoneKeyStore.Failure?) -> Bool {
        guard revision == ticket, !changing else { return false }
        stored = failure != nil // An unreadable key may still be there, so ask before replacing it.
        present = false
        return true
    }

    mutating func beginChange() {
        revision &+= 1
        changing = true
    }

    mutating func changed(present: Bool) {
        stored = present
        self.present = present
        changing = false
    }
}
