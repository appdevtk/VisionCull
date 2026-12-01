import Foundation
#if os(macOS)
import ImageIO
import UniformTypeIdentifiers
#endif

public struct PhotoSelectionOptions: Sendable {
    public var limit = 40
    public var minimumScore: Float?
    public var tags: [String] = []
    public var excludeUtility = false
    public var duplicateSimilarity: Double?

    public init() {}
}

public struct PhotoSelection: Sendable {
    public let photos: [PhotoEntry]
    public let duplicateGroups: [[String]]

    public var ranks: [String: Int] {
        Dictionary(uniqueKeysWithValues: photos.enumerated().map { ($0.element.id, $0.offset + 1) })
    }

    public static func rank(
        _ photos: [PhotoEntry], options: PhotoSelectionOptions, aliases: [TagAlias] = [],
        cacheRoot: URL = PhotoScanner.defaultCache
    ) throws -> Self {
        guard options.limit > 0 else { throw WorkflowError.message("Enter a positive number of picks.") }
        if let score = options.minimumScore, !(-1...1).contains(score) {
            throw WorkflowError.message("The minimum Vision score must be between −1 and +1.")
        }
        if let similarity = options.duplicateSimilarity, !(0...1).contains(similarity) {
            throw WorkflowError.message("Duplicate similarity must be between 0 and 1.")
        }

        let rules = TagRules(custom: aliases)
        let tags = Set(options.tags.map(TagRules.key).filter { !$0.isEmpty })
        let groupedTags = TagGroup.allCases.map { group in
            (group, Set(options.tags.map { rules.identity($0, in: group) }))
        }
        let ranked = photos.compactMap { photo -> (PhotoEntry, Float)? in
            guard let score = photo.analysis.aestheticScore, score.isFinite,
                  score >= (options.minimumScore ?? -.infinity),
                  !options.excludeUtility || photo.analysis.isUtility != true else { return nil }
            if tags.isEmpty { return (photo, score) }
            let labels = (photo.analysis.classifications?.map(\.name) ?? photo.analysis.subjects) + [photo.metadata.category]
            let matches = !tags.isDisjoint(with: labels.map(TagRules.key)) || groupedTags.contains { group, names in
                photo.metadata[keyPath: group.field].contains { names.contains(rules.identity($0, in: group)) }
            }
            return matches ? (photo, score) : nil
        }.sorted { first, second in
            if first.1 != second.1 { return first.1 > second.1 }
            if first.0.relativePath != second.0.relativePath { return first.0.relativePath < second.0.relativePath }
            return first.0.id < second.0.id
        }.map(\.0)

        var groups = [[String]]()
        if let similarity = options.duplicateSimilarity, ranked.count > 1 {
            groups = try Self.cluster(ranked, similarity: similarity, cacheRoot: cacheRoot)
        }
        let groupByID = Dictionary(uniqueKeysWithValues: groups.enumerated().flatMap { index, group in
            group.map { ($0, index) }
        })
        var used = Set<Int>()
        var result = [PhotoEntry]()
        for photo in ranked {
            if let group = groupByID[photo.id], !used.insert(group).inserted { continue }
            result.append(photo)
            if result.count == options.limit { break }
        }
        return Self(photos: result, duplicateGroups: groups)
    }

    private static func cluster(_ photos: [PhotoEntry], similarity: Double, cacheRoot: URL) throws -> [[String]] {
        let missing = photos.filter { $0.analysis.featurePrint?.isEmpty != false }
        guard let first = missing.first else {
            return Review.duplicateGroups(photos, minimumSimilarity: similarity) { $0.analysis.featurePrint }
        }
        #if os(macOS)
        let folder = cacheRoot.appendingPathComponent("image-search", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let search = ContentSearch(root: cacheRoot)
        try first.checkReviewedFile()
        let reference = try search.vector(for: first, storedIn: folder)
        return try Review.duplicateGroups(photos, minimumSimilarity: similarity) { photo in
            try Task.checkCancellation()
            if photo.id == first.id { return reference.map(Float.init) }
            try photo.checkReviewedFile()
            return try search.vector(for: photo, storedIn: folder, dimension: reference.count).map(Float.init)
        }
        #else
        throw WorkflowError.message("Generating missing feature prints for \(first.displayName) requires Apple Vision on macOS.")
        #endif
    }

    public func writeReport(for review: Review, to url: URL) throws {
        guard url.pathExtension.lowercased() == "json" else {
            throw WorkflowError.message("Choose a .json file for the selection report.")
        }
        let report = Report(review: review, selectedIDs: photos.map(\.id), duplicateGroups: duplicateGroups)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try encoder.encode(report).write(to: url, options: .withoutOverwriting)
    }

    @discardableResult
    public func copyOriginals(to folder: URL, rankPrefix: Bool) throws -> [URL] {
        let manager = FileManager.default
        var filenames = Set<String>()
        let files = try photos.enumerated().map { index, photo in
            guard photo.immichSource == nil else {
                throw WorkflowError.message("\(photo.displayName) is an Immich preview. Its original is available in Immich.")
            }
            try photo.checkReviewedFile()
            let name = photo.file.lastPathComponent
            let filename = rankPrefix ? String(format: "%02d_", index + 1) + name : name
            let url = folder.appendingPathComponent(filename, isDirectory: false)
            guard filenames.insert(filename.precomposedStringWithCanonicalMapping.lowercased()).inserted,
                  !manager.fileExists(atPath: url.path),
                  (try? manager.destinationOfSymbolicLink(atPath: url.path)) == nil else {
                throw WorkflowError.message("The export name \(filename) is already in use. Choose a fresh folder or add rank prefixes.")
            }
            return (photo, url)
        }
        guard !files.isEmpty else { return [] }
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        let staging = folder.appendingPathComponent(".visioncull-\(UUID().uuidString)", isDirectory: true)
        try manager.createDirectory(at: staging, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: staging) }
        for (photo, url) in files {
            try Task.checkCancellation()
            try manager.copyItem(at: photo.file, to: staging.appendingPathComponent(url.lastPathComponent))
            try photo.checkReviewedFile()
        }
        for (_, url) in files {
            try manager.moveItem(at: staging.appendingPathComponent(url.lastPathComponent), to: url)
        }
        return files.map(\.1)
    }

    private struct Report: Encodable {
        let review: Review
        let selectedIDs: [String]
        let duplicateGroups: [[String]]
    }
}

extension PhotoEntry {
    func checkReviewedFile() throws {
        guard try FileRevision.read(file) == revision else {
            throw WorkflowError.message("Image changed after review: \(relativePath). Rescan it first.")
        }
    }

    #if os(macOS)
    func jpegPreview(pixels: Int) throws -> Data {
        try checkReviewedFile()
        let encoded = try autoreleasepool {
            let output = NSMutableData()
            guard let image = ImageAppearance.thumbnail(file, pixels: pixels),
                  let encoder = CGImageDestinationCreateWithData(output, UTType.jpeg.identifier as CFString, 1, nil) else {
                throw WorkflowError.message("Could not make a preview for \(displayName).")
            }
            CGImageDestinationAddImage(encoder, image, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
            guard CGImageDestinationFinalize(encoder) else {
                throw WorkflowError.message("Could not encode a preview for \(displayName).")
            }
            return output as Data
        }
        try checkReviewedFile()
        return encoded
    }
    #endif
}
