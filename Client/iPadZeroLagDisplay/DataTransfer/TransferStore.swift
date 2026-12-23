import Darwin
import Foundation
import CryptoKit

/// Serial worker-owned single-file stage in app-private storage.
final class TransferStore {
    enum VerificationFailure: Error { case length, digest }
    private let directory: URL
    private let metadata: TransferFile
    private let temporary: URL
    private var handle: FileHandle?
    private var hasher = SHA256()
    private(set) var written: UInt64 = 0
    private var nextChunk: UInt64 = 0
    private var terminal = false
    init(directory: URL, metadata: TransferFile, id: UUID,
         nameValidator: (String) -> Bool = TransferProtocol.validName) throws {
        guard nameValidator(metadata.name), metadata.length <= TransferProtocol.maxFileBytes else { throw TransferProtocol.Failure.invalid }
        self.directory = directory; self.metadata = metadata
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let values = try directory.resourceValues(forKeys: [.isSymbolicLinkKey,.volumeAvailableCapacityForImportantUsageKey])
        guard values.isSymbolicLink != true else { throw TransferProtocol.Failure.invalid }
        if let capacity = values.volumeAvailableCapacityForImportantUsage, capacity < 0 || UInt64(capacity) < metadata.length + 64 * 1024 * 1024 { throw CocoaError(.fileWriteOutOfSpace) }
        // The sandbox temp directory is on the app data volume and outside the received library.
        temporary = FileManager.default.temporaryDirectory
            .appendingPathComponent(".scdt-\(id.uuidString)-\(UUID().uuidString).part")
        guard FileManager.default.createFile(atPath: temporary.path, contents: nil) else { throw CocoaError(.fileWriteUnknown) }
        do {
            handle = try FileHandle(forWritingTo: temporary)
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            throw error
        }
    }
    func append(chunk: UInt64, offset: UInt64, bytes: Data) throws {
        guard !terminal, let handle, chunk == nextChunk, offset == written, !bytes.isEmpty,
              bytes.count <= TransferProtocol.maxChunkBytes, UInt64(bytes.count) <= metadata.length - written else { throw TransferProtocol.Failure.invalid }
        do { try handle.write(contentsOf: bytes); hasher.update(data: bytes); written += UInt64(bytes.count); nextChunk += 1 }
        catch { retire(); throw error }
    }
    private func collisionName(stem: String, ext: String, suffix: Int) -> String {
        let marker = " (\(suffix))"
        let budget = TransferProtocol.maxNameBytes - marker.utf8.count
        var base = stem
        var tail = ext.isEmpty ? "" : "." + ext
        while !base.isEmpty && base.utf8.count + tail.utf8.count > budget { base.removeLast() }
        if base.isEmpty {
            // An unusually long extension or a single large character can exhaust the stem.
            base = "file"
            while base.utf8.count + tail.utf8.count > budget { tail.removeLast() }
            if tail == "." { tail = "" }
        }
        return base + marker + tail
    }

    func publish(length: UInt64, digest: Data,
                 publishLink: (() -> Int32) throws -> Int32 = { $0() }) throws -> URL {
        guard !terminal, let handle else { throw TransferProtocol.Failure.invalid }
        do {
            guard length == metadata.length, written == length else { throw VerificationFailure.length }
            guard digest.count == 32, Data(hasher.finalize()) == digest else { throw VerificationFailure.digest }
            try handle.synchronize(); try handle.close(); self.handle = nil
            let original = URL(fileURLWithPath: metadata.name), ext = original.pathExtension, stem = original.deletingPathExtension().lastPathComponent
            for suffix in 0..<10000 {
                let name = suffix == 0 ? metadata.name : collisionName(stem: stem, ext: ext, suffix: suffix)
                let final = directory.appendingPathComponent(name)
                // link() publishes atomically on the same app-owned volume and fails if the name exists.
                let result = try publishLink {
                    temporary.path.withCString { source in final.path.withCString { target in link(source,target) } }
                }
                if result == 0 { try FileManager.default.removeItem(at: temporary); terminal = true; return final }
                if errno != EEXIST { throw CocoaError(.fileWriteUnknown) }
            }
            throw CocoaError(.fileWriteFileExists)
        } catch { retire(); throw error }
    }
    func retire() {
        terminal = true; try? handle?.close(); handle = nil
        try? FileManager.default.removeItem(at: temporary)
    }
    deinit { retire() }
}
