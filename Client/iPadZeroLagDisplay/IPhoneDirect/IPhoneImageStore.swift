import Darwin
import Foundation

struct IPhoneImage: Sendable {
    let image: Data
    let trustCache: Data
    let buildManifest: Data

    // Neither native call retains the pointers beyond this scope.
    func withImage<Result>(_ body: (UnsafePointer<IPDImage>) -> Result) -> Result {
        image.withUnsafeBytes { (dmg: UnsafeRawBufferPointer) in
            trustCache.withUnsafeBytes { (cache: UnsafeRawBufferPointer) in
                buildManifest.withUnsafeBytes { (manifest: UnsafeRawBufferPointer) in
                    var files = IPDImage()
                    files.image = dmg.bindMemory(to: UInt8.self).baseAddress
                    files.image_length = dmg.count
                    files.trust_cache = cache.bindMemory(to: UInt8.self).baseAddress
                    files.trust_cache_length = cache.count
                    files.build_manifest = manifest.bindMemory(to: UInt8.self).baseAddress
                    files.build_manifest_length = manifest.count
                    return body(&files)
                }
            }
        }
    }
}

// Serialize imports, removals and reads, including those from a reopened setup sheet.
actor IPhoneImageStore {
    static let shared = IPhoneImageStore(
        bundled: Bundle.main.resourceURL?.appendingPathComponent("IPhoneDeveloperImage", isDirectory: true)
    )
    enum Failure: Error { case invalid, unavailable }

    private enum Part: String, CaseIterable {
        case image = "Image.dmg"
        case cache = "Image.dmg.trustcache"
        case manifest = "BuildManifest.plist"

        var limit: Int {
            switch self {
            case .image: return 64 * 1024 * 1024
            case .cache: return 64 * 1024
            case .manifest: return 4 * 1024 * 1024
            }
        }

        func bytes(in files: IPhoneImage) -> Data {
            switch self {
            case .image: return files.image
            case .cache: return files.trustCache
            case .manifest: return files.buildManifest
            }
        }
    }

    private let root: URL?
    private let bundled: URL?
    private let check: (IPhoneImage) -> Bool
    private let manager = FileManager.default
    private var directory: URL {
        (root ?? URL.applicationSupportDirectory).appendingPathComponent("IPhoneDeveloperImage", isDirectory: true)
    }

    init(root: URL? = nil, bundled: URL? = nil, check: @escaping (IPhoneImage) -> Bool = { files in
        files.withImage { ipd_check_image($0) == 0 }
    }) {
        self.root = root
        self.bundled = bundled
        self.check = check
    }

    func isStored() -> Bool {
        manager.fileExists(atPath: directory.path)
    }

    private func validated(_ folder: URL?) -> IPhoneImage? {
        guard let folder, let files = try? Self.read(folder, mapped: true), check(files) else { return nil }
        return files
    }

    func status() -> IPhoneImageStatus {
        let hasBuiltIn = validated(bundled) != nil
        guard isStored() else { return hasBuiltIn ? .builtIn : .missing }
        if validated(directory) != nil { return hasBuiltIn ? .savedWithBuiltIn : .saved }
        if hasBuiltIn { return .fallback }
        return .invalid
    }

    func load() throws -> IPhoneImage {
        try Task.checkCancellation()
        if let files = validated(directory) { return files }
        try Task.checkCancellation()
        guard let files = validated(bundled) else { throw Failure.invalid }
        return files
    }

    func remove() throws {
        if isStored() { try manager.removeItem(at: directory) }
    }

    private static func read(_ folder: URL, mapped: Bool) throws -> IPhoneImage {
        let info = try folder.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard info.isDirectory == true, info.isSymbolicLink == false else { throw Failure.invalid }
        // A case-insensitive volume can resolve a name even when its spelling is wrong.
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        func bytes(_ part: Part) throws -> Data {
            guard names.contains(part.rawValue) else { throw Failure.invalid }
            let file = folder.appendingPathComponent(part.rawValue, isDirectory: false)
            return try Self.readFile(file, part, mapped: mapped)
        }
        return try IPhoneImage(image: bytes(.image), trustCache: bytes(.cache), buildManifest: bytes(.manifest))
    }

    private static func readFile(_ file: URL, _ part: Part, mapped: Bool) throws -> Data {
        let info = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard info.isRegularFile == true, info.isSymbolicLink == false,
              let size = info.fileSize, size > 0, size <= part.limit else { throw Failure.invalid }
        if mapped { return try Data(contentsOf: file, options: .mappedIfSafe) }
        // Never keep a mapping into a provider's mutable file after coordination ends.
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        guard let data = try handle.read(upToCount: part.limit + 1), data.count == size else {
            throw Failure.invalid
        }
        return data
    }

    func importFolder(_ folder: URL) throws {
        let scoped = folder.startAccessingSecurityScopedResource()
        defer { if scoped { folder.stopAccessingSecurityScopedResource() } }
        guard folder.resolvingSymlinksInPath().path != directory.resolvingSymlinksInPath().path else {
            throw Failure.invalid
        }
        let coordinator = NSFileCoordinator(filePresenter: nil)
        var error: NSError?
        var source: IPhoneImage?
        coordinator.coordinate(readingItemAt: folder, options: [], error: &error) { url in
            source = try? Self.read(url, mapped: false)
        }
        guard error == nil, let source, check(source) else { throw Failure.invalid }
        do { try save(source) } catch { throw Failure.unavailable }
    }

    private func save(_ files: IPhoneImage) throws {
        let destination = directory
        var staging = destination.deletingLastPathComponent().appendingPathComponent(UUID().uuidString, isDirectory: true)
        let protection = FileProtectionType.completeUntilFirstUserAuthentication
        try manager.createDirectory(at: staging, withIntermediateDirectories: true,
                                    attributes: [.protectionKey: protection])
        defer { try? manager.removeItem(at: staging) }
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try staging.setResourceValues(values)
        for part in Part.allCases {
            let file = staging.appendingPathComponent(part.rawValue)
            try part.bytes(in: files).write(to: file, options: .completeFileProtectionUntilFirstUserAuthentication)
        }
        if manager.fileExists(atPath: destination.path) {
            // Same-volume exchange leaves the old directory at staging for cleanup.
            guard renamex_np(staging.path, destination.path, UInt32(RENAME_SWAP)) == 0 else {
                throw Failure.unavailable
            }
        } else {
            try manager.moveItem(at: staging, to: destination)
        }
    }
}
