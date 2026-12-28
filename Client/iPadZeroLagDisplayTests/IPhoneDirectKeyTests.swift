import CryptoKit
import Foundation
import Security
import XCTest
@testable import iPadCasting

final class IPhoneDirectKeyTests: XCTestCase {
    private func plist(publicSize: Int = 32, privateSize: Int = 32, identifier: String? = "test",
                       changes: [String: Any] = [:], missing: [String] = []) throws -> Data {
        let key = Curve25519.Signing.PrivateKey()
        var values: [String: Any] = [
            "public_key": publicSize == 32 ? key.publicKey.rawRepresentation : Data(count: publicSize),
            "private_key": privateSize == 32 ? key.rawRepresentation : Data(count: privateSize),
            "peer_identifier": "synthetic peer", "peer_public_key": Curve25519.Signing.PrivateKey().publicKey.rawRepresentation
        ]
        values.merge(changes) { _, new in new }
        for field in missing { values.removeValue(forKey: field) }
        values["identifier"] = identifier
        return try PropertyListSerialization.data(fromPropertyList: values, format: .binary, options: 0)
    }

    func testPairedRecordUpdatesOnlyAfterValidationWithExistingProtection() throws {
        var existing = try plist()
        let old = existing
        let store = IPhoneKeyStore(client: IPhoneKeychain(
            read: { _ in (errSecSuccess, existing) },
            add: { _ in errSecDuplicateItem },
            update: { query, values in
                XCTAssertEqual(query[kSecAttrSynchronizable as String] as? Bool, false)
                XCTAssertEqual(values[kSecAttrAccessible as String] as? String,
                               kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String)
                existing = values[kSecValueData as String] as! Data
                return errSecSuccess
            }, delete: { _ in XCTFail(); return errSecParam }
        ))
        for fields in [["host_alt_irk": Data(count: 16)], ["alt_irk": Data(count: 16)],
                       ["alt_irk": Data(count: 16), "host_alt_irk": Data(count: 15)]] {
            XCTAssertThrowsError(try store.savePaired(plist(changes: fields)))
            XCTAssertTrue(existing == old)
        }
        let candidate = try plist(changes: ["alt_irk": Data(count: 16), "host_alt_irk": Data(count: 16)])
        try store.savePaired(candidate)
        XCTAssertTrue(try store.load() == candidate)
    }

    func testValidationRejectsMissingMalformedAndOversizedKeys() throws {
        XCTAssertTrue(IPhoneKeyStore().valid(try plist()))
        let invalid = try [
            plist(publicSize: 31), plist(privateSize: 33), plist(identifier: "  "),
            plist(identifier: nil), plist(identifier: String(repeating: "x", count: 16384)), Data()
        ]
        for data in invalid {
            XCTAssertFalse(IPhoneKeyStore().valid(data))
        }
    }

    func testInvalidAndLegacyImportsKeepOriginalAndReadOnlyProviderRetainsCopy() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".plist")
        defer { try? FileManager.default.removeItem(at: file) }
        var saves = 0
        var deletions = 0
        let store = IPhoneKeyStore(client: IPhoneKeychain(
            read: { _ in (errSecItemNotFound, nil) },
            add: { _ in saves += 1; return errSecSuccess },
            update: { _, _ in errSecParam }, delete: { _ in errSecParam }
        ), deleteOriginal: { _ in
            deletions += 1
            throw CocoaError(.fileWriteNoPermission)
        })
        let invalidFields: [[String: Any]] = [
            ["public_key": Curve25519.Signing.PrivateKey().publicKey.rawRepresentation],
            ["alt_irk": Data(count: 15)], ["alt_irk": "invalid"],
            ["peer_identifier": "  "], ["peer_public_key": Data(count: 31)]
        ]
        for changes in invalidFields {
            try plist(changes: changes).write(to: file)
            XCTAssertThrowsError(try store.importFile(file)) {
                XCTAssertEqual($0 as? IPhoneKeyStore.Failure, .invalid)
            }
            XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        }
        for field in ["peer_public_key", "peer_identifier"] {
            try plist(missing: [field]).write(to: file)
            XCTAssertThrowsError(try store.importFile(file)) {
                XCTAssertEqual($0 as? IPhoneKeyStore.Failure, .olderTool)
            }
        }
        XCTAssertEqual(saves, 0)
        XCTAssertEqual(deletions, 0)
        try plist(changes: ["alt_irk": Data(count: 16)]).write(to: file)
        XCTAssertFalse(try store.importFile(file))
        XCTAssertEqual(saves, 1)
        XCTAssertEqual(deletions, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        for removed in [true, false] {
            let reminder = IPhoneKeyStore.reminder(removed: removed)
            for location in ["Received files", "Files", "iCloud"] {
                XCTAssertTrue(reminder.contains(location))
            }
        }
    }

    func testNativeRejectionsPreserveKeychainAndOriginal() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".plist")
        defer { try? FileManager.default.removeItem(at: file) }
        var data = Data()
        var checks = 0
        let store = IPhoneKeyStore(client: IPhoneKeychain(
            read: { _ in (errSecSuccess, data) },
            add: { _ in XCTFail("Unexpected save"); return errSecParam },
            update: { _, _ in XCTFail("Unexpected replacement"); return errSecParam },
            delete: { _ in errSecParam }
        ), checkKey: { bytes in
            checks += 1
            XCTAssertTrue(bytes == data)
            return IPhoneKeyStore.nativeCheck(bytes)
        }, deleteOriginal: { _ in XCTFail("Unexpected deletion") })
        let cases: [[String: Any]] = [
            ["peer_public_key": Data(count: 32)], ["peer_public_key": Data(repeating: 2, count: 32)],
            ["peer_identifier": " peer"], ["peer_identifier": "pe\ner"],
            ["peer_identifier": String(repeating: "p", count: 256)],
            ["peer_identifier": String(repeating: "é", count: 33)]
        ]
        for changes in cases {
            data = try plist(changes: changes)
            try data.write(to: file)
            XCTAssertThrowsError(try store.importFile(file))
            XCTAssertThrowsError(try store.load())
            XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        }
        data = try plist(identifier: String(repeating: "é", count: 33))
        XCTAssertThrowsError(try store.save(data))
        XCTAssertEqual(checks, cases.count * 2 + 1)
        data = try plist(changes: ["padding": Data(count: 16384)])
        XCTAssertTrue(IPhoneKeyStore.nativeCheck(data))
        XCTAssertThrowsError(try store.save(data))
        XCTAssertThrowsError(try store.load())
        XCTAssertEqual(checks, cases.count * 2 + 1)
    }

    func testOriginalRecheckedImmediatelyBeforeDeletion() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".plist")
        defer { try? FileManager.default.removeItem(at: file) }
        try plist().write(to: file)
        var checks = 0
        let store = IPhoneKeyStore(client: IPhoneKeychain(
            read: { _ in (errSecItemNotFound, nil) }, add: { _ in errSecSuccess },
            update: { _, _ in errSecParam }, delete: { _ in errSecParam }
        ), checkKey: { _ in checks += 1; return checks == 1 },
           deleteOriginal: { _ in XCTFail("Second check rejected the file") })
        XCTAssertFalse(try store.importFile(file))
        XCTAssertEqual(checks, 2)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
    }

    func testUnusableStoredKeyCanBeRemovedWithoutAllowingConnection() throws {
        for bytes in [Data(), try plist(missing: ["peer_identifier"])] {
            let store = IPhoneKeyStore(client: IPhoneKeychain(
                read: { _ in (errSecSuccess, bytes) }, add: { _ in errSecParam },
                update: { _, _ in errSecParam }, delete: { _ in errSecParam }
            ))
            var state = IPhoneKeyStatus()
            let ticket = state.beginRead()
            XCTAssertThrowsError(try store.load()) { error in
                XCTAssertTrue(state.applyRead(ticket, failure: error as? IPhoneKeyStore.Failure))
            }
            XCTAssertTrue(state.stored)
            XCTAssertFalse(state.present)
            let next = state.beginRead()
            XCTAssertTrue(state.applyRead(next, present: false))
            XCTAssertFalse(state.stored)
            XCTAssertFalse(state.applyRead(ticket, failure: .invalid))
            XCTAssertFalse(state.stored)
        }
    }

    func testOldReadCannotOverwriteImportOrRemoval() {
        var state = IPhoneKeyStatus()
        let first = state.beginRead()
        state.beginChange()
        state.changed(present: true)
        XCTAssertFalse(state.applyRead(first, present: false))
        XCTAssertTrue(state.present)
        let second = state.beginRead()
        state.beginChange()
        state.changed(present: false)
        XCTAssertFalse(state.applyRead(second, present: true))
        XCTAssertFalse(state.present)
    }

    func testDeviceOnlySaveReplaceReadAndRemove() throws {
        var item: Data?
        var saves = 0
        let store = IPhoneKeyStore(client: IPhoneKeychain(
            read: { query in
                XCTAssertEqual(query[kSecAttrSynchronizable as String] as? Bool, false)
                return (item == nil ? errSecItemNotFound : errSecSuccess, item)
            },
            add: { attributes in
                XCTAssertEqual(attributes[kSecAttrAccessible as String] as? String,
                               kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String)
                XCTAssertEqual(attributes[kSecAttrSynchronizable as String] as? Bool, false)
                if item != nil { return errSecDuplicateItem }
                item = attributes[kSecValueData as String] as? Data
                saves += 1
                return errSecSuccess
            },
            update: { _, attributes in
                item = attributes[kSecValueData as String] as? Data
                saves += 1
                return errSecSuccess
            },
            delete: { _ in item = nil; return errSecSuccess }
        ))
        XCTAssertThrowsError(try store.save(Data()))
        XCTAssertEqual(saves, 0)
        try store.save(plist())
        let replacement = try plist(identifier: "replacement")
        try store.save(replacement)
        XCTAssertEqual(saves, 2)
        XCTAssertTrue(try store.load() == replacement)
        try store.remove()
        XCTAssertNil(try store.load())
    }

    func testOriginalSurvivesSaveFailureAndIsRemovedOnSuccess() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".plist")
        try plist().write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        var status = errSecInteractionNotAllowed
        let store = IPhoneKeyStore(client: IPhoneKeychain(
            read: { _ in (errSecItemNotFound, nil) }, add: { _ in status },
            update: { _, _ in errSecParam }, delete: { _ in errSecParam }
        ))
        XCTAssertThrowsError(try store.importFile(file))
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        status = errSecSuccess
        XCTAssertTrue(try store.importFile(file))
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }
}
