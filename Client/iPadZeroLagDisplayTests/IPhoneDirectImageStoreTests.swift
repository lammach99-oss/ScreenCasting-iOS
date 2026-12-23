import Foundation
import XCTest
@testable import iPadCasting

final class IPhoneDirectImageStoreTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var source: URL { root.appendingPathComponent("Source") }
    private var saved: URL { root.appendingPathComponent("IPhoneDeveloperImage") }
    private let names = ["Image.dmg", "Image.dmg.trustcache", "BuildManifest.plist"]

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: root)
    }

    private func writeFiles(start: UInt8 = 1) throws {
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        for (index, name) in names.enumerated() {
            try Data([start + UInt8(index)]).write(to: source.appendingPathComponent(name))
        }
    }

    private static func accepts(_ files: IPhoneImage) -> Bool {
        files.image == Data([1]) && files.trustCache == Data([2]) && files.buildManifest == Data([3])
    }

    func testImportLeavesFolderAndOriginalsUntouched() async throws {
        let store = IPhoneImageStore(root: root, check: Self.accepts)
        try writeFiles()
        try await store.importFolder(source)
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: source.path)), Set(names))
        for (index, name) in names.enumerated() {
            XCTAssertEqual(try Data(contentsOf: source.appendingPathComponent(name)), Data([UInt8(index + 1)]))
        }
        let files = try await store.load()
        XCTAssertTrue(Self.accepts(files))
        XCTAssertEqual(try saved.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
    }

    func testCorruptCopyIsStoredButCannotPrepareAndCanBeRemoved() async throws {
        let store = IPhoneImageStore(root: root, check: Self.accepts)
        try writeFiles()
        try await store.importFolder(source)
        try Data([4]).write(to: saved.appendingPathComponent(names[1]))
        let status = await store.status()
        XCTAssertTrue(status.canRemove)
        XCTAssertEqual(status.action(needed: true), .add)
        do {
            _ = try await store.load()
            XCTFail("Changed trust cache accepted")
        } catch IPhoneImageStore.Failure.invalid {}
        try await store.remove()
        let stored = await store.isStored()
        XCTAssertFalse(stored)
    }

    private func assertRejected(_ store: IPhoneImageStore) async throws {
        do {
            try await store.importFolder(source)
            XCTFail("Invalid folder accepted")
        } catch IPhoneImageStore.Failure.invalid {}
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
    }

    func testEachMissingFileAndWrongCaseAreRejected() async throws {
        let store = IPhoneImageStore(root: root, check: { _ in true })
        for name in names {
            try writeFiles()
            try FileManager.default.removeItem(at: source.appendingPathComponent(name))
            try await assertRejected(store)
            try Data([1]).write(to: source.appendingPathComponent(name.lowercased()))
            try await assertRejected(store)
            try FileManager.default.removeItem(at: source.appendingPathComponent(name.lowercased()))
        }
    }

    func testRejectsSymlinkDirectoryAndOversizeBeforeCheckingPins() async throws {
        let store = IPhoneImageStore(root: root, check: { _ in
            XCTFail("Unexpected validation")
            return true
        })
        try writeFiles()
        let file = source.appendingPathComponent(names[1])
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: source.appendingPathComponent(names[0]))
        try await assertRejected(store)
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        try await assertRejected(store)
        try FileManager.default.removeItem(at: file)
        try Data(repeating: 2, count: 2049).write(to: file)
        try await assertRejected(store)
    }

    func testWrongFileKeepsOldCopyAndOriginalsAndReplacementIgnoresExtras() async throws {
        let store = IPhoneImageStore(root: root, check: { files in
            Self.accepts(files) || (files.image == Data([4]) && files.trustCache == Data([5])
                && files.buildManifest == Data([6]))
        })
        try writeFiles()
        try await store.importFolder(source)
        try writeFiles()
        try Data([9]).write(to: source.appendingPathComponent(names[0]))
        try await assertRejected(store)
        let old = try await store.load()
        XCTAssertTrue(Self.accepts(old))
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: source.path)), Set(names))

        try writeFiles(start: 4)
        let extra = source.appendingPathComponent("Keep.txt")
        try Data([7]).write(to: extra)
        try await store.importFolder(source)
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: source.path)), Set(names + ["Keep.txt"]))
        XCTAssertEqual(try Data(contentsOf: extra), Data([7]))
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: saved.path)), Set(names))
        let replacement = try await store.load()
        XCTAssertEqual(replacement.image, Data([4]))
        XCTAssertEqual(replacement.trustCache, Data([5]))
        XCTAssertEqual(replacement.buildManifest, Data([6]))
    }

    func testFailedStagingLeavesOriginalsUntouched() async throws {
        try writeFiles()
        let blocked = root.appendingPathComponent("NotADirectory")
        try Data([1]).write(to: blocked)
        let store = IPhoneImageStore(root: blocked, check: Self.accepts)
        do {
            try await store.importFolder(source)
            XCTFail("Saved to a regular file")
        } catch IPhoneImageStore.Failure.unavailable {}
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: source.path)), Set(names))
    }
}
