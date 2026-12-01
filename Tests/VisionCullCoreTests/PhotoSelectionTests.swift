import Foundation
import XCTest
@testable import VisionCullCore

final class PhotoSelectionTests: XCTestCase {
    func testRankingFiltersBeforeDeduplicationAndAppliesStableLimit() throws {
        let folder = try temporaryFolder()
        let flower = try photo("flower", in: folder, score: 0.9, tags: ["flower"], vector: [1, 0])
        let landscape = try photo("landscape", in: folder, score: 0.7, tags: ["beach"], vector: [1, 0])
        let duplicate = try photo("duplicate", in: folder, score: 0.5, tags: ["beach"], vector: [1, 0])
        let utility = try photo("utility", in: folder, score: 1, tags: ["beach"], vector: [0, 1], utility: true)
        let later = try photo("z-later", in: folder, score: -0.2, tags: ["beach"], vector: [0, -1])
        let earlier = try photo("a-earlier", in: folder, score: -0.2, tags: ["beach"], vector: [-1, 0])
        let unscored = try photo("unscored", in: folder, score: nil, tags: ["beach"], vector: [1, 0])
        var options = PhotoSelectionOptions()
        options.limit = 2
        options.minimumScore = -0.3
        options.tags = ["BEACH"]
        options.excludeUtility = true
        options.duplicateSimilarity = 0.92

        let input = [flower, duplicate, utility, later, landscape, earlier, unscored]
        let selection = try PhotoSelection.rank(input, options: options)
        XCTAssertEqual(selection.photos.map(\.id), ["landscape", "a-earlier"])
        XCTAssertEqual(selection.duplicateGroups, [["landscape", "duplicate"]])

        options.minimumScore = 0
        XCTAssertEqual(try PhotoSelection.rank(input, options: options).photos.map(\.id), ["landscape"])
        options.limit = 0
        XCTAssertThrowsError(try PhotoSelection.rank(input, options: options))
    }

    func testRankedCopiesPreserveBytesAndRejectConflictsAndStaleFiles() throws {
        let folder = try temporaryFolder()
        let left = try photo("day1/photo", in: folder, score: 0.7)
        let right = try photo("day2/photo", in: folder, score: 0.8)
        let selection = try PhotoSelection.rank([left, right], options: PhotoSelectionOptions())
        let output = folder.appendingPathComponent("picks")

        XCTAssertThrowsError(try selection.copyOriginals(to: output, rankPrefix: false))
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
        let copies = try selection.copyOriginals(to: output, rankPrefix: true)
        XCTAssertEqual(copies.map(\.lastPathComponent), ["01_photo.png", "02_photo.png"])
        XCTAssertEqual(try Data(contentsOf: copies[0]), try Data(contentsOf: right.file))
        XCTAssertThrowsError(try selection.copyOriginals(to: output, rankPrefix: true))

        try Data("changed file".utf8).write(to: left.file)
        let fresh = folder.appendingPathComponent("fresh")
        XCTAssertThrowsError(try selection.copyOriginals(to: fresh, rankPrefix: true))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fresh.path))
    }

    func testSelectionReportAndStandaloneContactSheet() throws {
        let folder = try temporaryFolder()
        var entry = try photo("photo", in: folder, score: 0.5)
        entry.metadata.description = "<script>alert('photo')</script> & caption"
        let review = Review(photos: [entry], issues: [], analyzed: 1, reused: 0)
        let selection = try PhotoSelection.rank(review.photos, options: PhotoSelectionOptions())
        let report = folder.appendingPathComponent("picks.json")
        try selection.writeReport(for: review, to: report)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: report)) as? [String: Any])
        XCTAssertEqual(json["selectedIDs"] as? [String], ["photo"])
        XCTAssertNotNil(json["review"])
        XCTAssertThrowsError(try selection.writeReport(for: review, to: report))

        #if os(macOS)
        let sheet = folder.appendingPathComponent("picks.html")
        try selection.writeContactSheet(to: sheet)
        let html = try String(contentsOf: sheet, encoding: .utf8)
        XCTAssertTrue(html.contains("data:image/jpeg;base64,"))
        XCTAssertTrue(html.contains("&lt;script&gt;alert('photo')&lt;/script&gt; &amp; caption"))
        XCTAssertFalse(html.contains("<script>alert('photo')"))
        #endif
    }

    func testApplyingGeneratedCaptionsRevokesOnlyChangedApprovals() throws {
        let folder = try temporaryFolder()
        var first = try photo("one", in: folder, score: 0.5)
        var second = try photo("two", in: folder, score: 0.5)
        first.approved = true
        second.approved = true
        second.metadata.description = "Existing caption"
        let review = Review(photos: [first, second], issues: [], analyzed: 2, reused: 0)
        let batch = CaptionBatch(captions: ["one": "New caption", "two": "Existing caption"], issues: [])
        let updated = batch.applying(to: review)
        XCTAssertEqual(updated.photos.map(\.metadata.description), ["New caption", "Existing caption"])
        XCTAssertEqual(updated.photos.map(\.approved), [false, true])
    }

    private func temporaryFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: folder) }
        return folder
    }

    private func photo(
        _ name: String, in folder: URL, score: Float?, tags: [String] = [], vector: [Float]? = nil, utility: Bool = false
    ) throws -> PhotoEntry {
        let fixture = try XCTUnwrap(Bundle.module.url(forResource: "sample", withExtension: "png", subdirectory: "Fixtures"))
        let file = folder.appendingPathComponent(name + ".png")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: fixture, to: file)
        return PhotoEntry(
            id: name, file: file, relativePath: name + ".png", revision: try FileRevision.read(file), existing: PhotoMetadata(),
            analysis: ImageAnalysis(subjects: tags, aestheticScore: score, featurePrint: vector, isUtility: utility)
        )
    }
}
