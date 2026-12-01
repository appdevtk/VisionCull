import Foundation
#if os(macOS)
import Darwin
#else
import Glibc
#endif

public protocol PhotoAnalyzer: Sendable {
    var cacheVersion: String { get }
    func analyze(_ file: URL) throws -> ImageAnalysis
}

public struct ScanProgress: Equatable, Sendable {
    public enum Phase: Equatable, Sendable {
        case findingPhotos, listingAlbum, preparingImmichPreviews, preparingApplePhotos
        case analyzingPhotos, preparingReview, groupingSimilarPhotos
    }

    public let phase: Phase
    public let completed: Int
    public let total: Int?

    public init(_ phase: Phase, completed: Int = 0, total: Int? = nil) {
        self.phase = phase
        self.completed = completed
        self.total = total
    }
}

public typealias ScanProgressHandler = @Sendable (ScanProgress) -> Void

public struct PhotoInput: Sendable {
    public let id: String
    public let file: URL
    public let relativePath: String
    public let libraryMetadata: PhotoMetadata?
    let immichSource: ImmichPhotoSource?

    public init(id: String, file: URL, relativePath: String, libraryMetadata: PhotoMetadata? = nil) {
        self.init(id: id, file: file, relativePath: relativePath, libraryMetadata: libraryMetadata, immichSource: nil)
    }

    init(id: String, file: URL, relativePath: String, libraryMetadata: PhotoMetadata?, immichSource: ImmichPhotoSource?) {
        self.id = id
        self.file = file
        self.relativePath = relativePath
        self.libraryMetadata = libraryMetadata
        self.immichSource = immichSource
    }
}

public struct PhotoScanner: Sendable {
    public static let imageExtensions: Set<String> = [
        "jpg", "jpeg", "png", "heic", "heif", "tif", "tiff", "webp", "avif",
        "dng", "arw", "cr2", "cr3", "nef", "raf", "orf", "rw2", "pef"
    ]

    public static var defaultCache: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("VisionCull", isDirectory: true)
    }

    public let cacheRoot: URL
    public let analyzer: any PhotoAnalyzer

    public init(cacheRoot: URL = PhotoScanner.defaultCache, analyzer: any PhotoAnalyzer = LocalVisionAnalyzer()) {
        self.cacheRoot = cacheRoot
        self.analyzer = analyzer
    }

    public func scan(folder: URL, onProgress: ScanProgressHandler? = nil) throws -> Review {
        onProgress?(ScanProgress(.findingPhotos))
        let rootPath = try Self.canonicalPath(folder)
        let root = URL(fileURLWithPath: rootPath, isDirectory: true)
        let prefix = rootPath == "/" ? "/" : rootPath + "/"
        guard try root.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else {
            throw WorkflowError.message("Choose a readable photo folder.")
        }
        let keys: [URLResourceKey] = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey]
        var issues = [ScanIssue]()
        guard let files = FileManager.default.enumerator(
            at: root, includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles, .skipsPackageDescendants],
            errorHandler: { url, error in
                issues.append(ScanIssue(path: url.path, message: error.localizedDescription))
                return true
            }
        ) else { throw WorkflowError.message("Unable to enumerate \(root.path).") }

        let excluded = try? Self.canonicalPath(cacheRoot)
        var inputs = [PhotoInput]()
        for case let file as URL in files {
            try Task.checkCancellation()
            do {
                let values = try file.resourceValues(forKeys: Set(keys))
                // The enumerator does not descend into symlinks. skipDescendants is for real directories.
                if values.isSymbolicLink == true { continue }
                if values.isDirectory == true, file.lastPathComponent == cacheRoot.lastPathComponent,
                   let excluded, try Self.canonicalPath(file) == excluded {
                    files.skipDescendants()
                    continue
                }
                if values.isRegularFile == true, Self.imageExtensions.contains(file.pathExtension.lowercased()) {
                    let path = try Self.canonicalPath(file)
                    guard path.hasPrefix(prefix) else {
                        throw WorkflowError.message("Image is outside the scanned folder.")
                    }
                    let relative = String(path.dropFirst(prefix.count))
                    inputs.append(PhotoInput(id: path, file: URL(fileURLWithPath: path), relativePath: relative))
                    if inputs.count.isMultiple(of: 32) {
                        onProgress?(ScanProgress(.findingPhotos, completed: inputs.count))
                    }
                }
            } catch {
                issues.append(ScanIssue(path: file.path, message: error.localizedDescription))
            }
        }
        var review = try inspect(inputs.sorted { $0.relativePath < $1.relativePath }, onProgress: onProgress)
        review.issues.insert(contentsOf: issues, at: 0)
        return review
    }

    public func inspect(_ inputs: [PhotoInput], onProgress: ScanProgressHandler? = nil) throws -> Review {
        let total = inputs.count
        onProgress?(ScanProgress(.analyzingPhotos, total: total))
        let cache = cacheRoot.appendingPathComponent("analysis", isDirectory: true)
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        var entries = [PhotoEntry]()
        var issues = [ScanIssue]()
        var analyzed = 0
        var reused = 0

        for (index, input) in inputs.enumerated() {
            try Task.checkCancellation()
            do {
                let revision = try FileRevision.read(input.file)
                let version = analyzer.cacheVersion
                let file = cache.appendingPathComponent(Self.cacheKey(input.id + "\n" + version) + ".json")
                let previous = try? JSONDecoder().decode(CacheRecord.self, from: Data(contentsOf: file))
                let existing = try EmbeddedMetadata.read(input)
                let analysis: ImageAnalysis
                if let previous, previous.id == input.id, previous.revision == revision,
                   previous.version == version {
                    guard try FileRevision.read(input.file) == revision else {
                        throw WorkflowError.message("Image changed during metadata inspection. Rescan it.")
                    }
                    analysis = previous.analysis
                    reused += 1
                } else {
                    analysis = try analyzer.analyze(input.file)
                    guard try FileRevision.read(input.file) == revision else {
                        throw WorkflowError.message("Image changed during analysis. Rescan it.")
                    }
                    let record = CacheRecord(id: input.id, revision: revision, version: version, analysis: analysis)
                    try JSONEncoder().encode(record).write(to: file, options: .atomic)
                    analyzed += 1
                }
                entries.append(PhotoEntry(
                    id: input.id, file: input.file, relativePath: input.relativePath, revision: revision,
                    existing: existing, analysis: analysis,
                    fromApplePhotos: input.libraryMetadata != nil && input.immichSource == nil,
                    immichSource: input.immichSource
                ))
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                issues.append(ScanIssue(path: input.relativePath, message: error.localizedDescription))
            }
            onProgress?(ScanProgress(.analyzingPhotos, completed: index + 1, total: total))
        }
        try Task.checkCancellation()
        onProgress?(ScanProgress(.preparingReview))
        let proposed = try TagVocabulary(root: cacheRoot).propose(for: entries)
        return Review(photos: proposed, issues: issues, analyzed: analyzed, reused: reused)
    }

    private static func canonicalPath(_ url: URL) throws -> String {
        guard let buffer = url.withUnsafeFileSystemRepresentation({ path in path.flatMap { realpath($0, nil) } }) else {
            throw WorkflowError.message("Cannot resolve the local path: \(url.path)")
        }
        defer { free(buffer) }
        return FileManager.default.string(withFileSystemRepresentation: buffer, length: strlen(buffer))
    }

    private struct CacheRecord: Codable {
        let id: String
        let revision: FileRevision
        let version: String
        let analysis: ImageAnalysis
    }

    // The full ID is checked in the record. A hash collision can only cause a cache miss.
    static func cacheKey(_ id: String) -> String {
        let hash = id.utf8.reduce(UInt64(0xcbf29ce484222325)) { ($0 ^ UInt64($1)) &* 0x100000001b3 }
        return String(hash, radix: 16)
    }
}
