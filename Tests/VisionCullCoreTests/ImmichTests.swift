import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import VisionCullCore

final class ImmichTests: XCTestCase {
    func testAlbumErrorIncludesServerDetailsWithoutEchoingTheKey() async throws {
        let album = UUID()
        let client = try client(status: 400) { request in
            XCTAssertEqual(request.url?.path, "/api/albums/\(album.uuidString.lowercased())")
            return ["message": ["Not found or no album.read access", "Rejected test-key\n"]]
        }
        do {
            _ = try await client.scanAlbum(album)
            XCTFail("An album error should fail the scan")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("HTTP 400. Not found or no album.read access · Rejected [redacted]"))
            XCTAssertFalse(error.localizedDescription.contains("test-key"))
        }
    }

    func testMismatchedAssetIDDoesNotWriteToServer() async throws {
        let asset = UUID()
        let photo = try makePhoto()
        let client = try client { request in
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertEqual(request.url?.path, "/api/assets/\(asset.uuidString.lowercased())")
            return ["id": asset.uuidString, "checksum": "different", "type": "IMAGE", "isTrashed": false]
        }
        do {
            try await client.update(photo, assetID: asset)
            XCTFail("Mismatched checksum should fail")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("does not match"))
        }
    }

    func testKnownExistingImageIsNeverUploadedAsNew() async throws {
        let asset = UUID()
        let album = UUID()
        let photo = try makePhoto()
        let client = try client { request in
            if request.httpMethod == "GET", request.url?.path == "/api/albums/\(album.uuidString.lowercased())" {
                return ["id": album.uuidString]
            }
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(request.url?.path, "/api/assets/bulk-upload-check")
            let body = try Self.requestBody(request)
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: [[String: String]]])
            let item = try XCTUnwrap(json["assets"]?.first)
            XCTAssertEqual(item["checksum"], "test-checksum")
            return ["results": [["id": item["id"] ?? "", "action": "reject", "assetId": asset.uuidString]]]
        }
        do {
            _ = try await client.upload(photo, album: album)
            XCTFail("Existing image should require an explicit update")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains(asset.uuidString))
        }
    }

    func testVerifiedIDReceivesOnlyApprovedNonemptyFields() async throws {
        let asset = UUID()
        var photo = try makePhoto()
        photo.metadata.description = "Confirmed caption"
        photo.metadata.latitude = 0
        photo.metadata.longitude = 0
        let client = try client { request in
            XCTAssertEqual(request.url?.path, "/api/assets/\(asset.uuidString.lowercased())")
            if request.httpMethod == "PUT" {
                let data = try Self.requestBody(request)
                let values = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
                XCTAssertEqual(values["description"] as? String, "Confirmed caption")
                XCTAssertEqual(values["latitude"] as? Double, 0)
                XCTAssertEqual(values["longitude"] as? Double, 0)
                XCTAssertNil(values["dateTimeOriginal"])
            } else {
                XCTAssertEqual(request.httpMethod, "GET")
            }
            return ["id": asset.uuidString, "checksum": "test-checksum", "type": "IMAGE", "isTrashed": false]
        }
        try await client.update(photo, assetID: asset)
    }

    func testConfirmedSearchTagsAndStarsReachTheVerifiedAsset() async throws {
        let asset = UUID()
        let topicID = UUID()
        let moodID = UUID()
        let styleID = UUID()
        let otherMoodID = UUID()
        let relatedParent = UUID()
        let existing = ["id": moodID.uuidString, "value": "Stimmungen/Ruhig"]
        let otherMood = ["id": otherMoodID.uuidString, "value": "VisionCull/Moods/Calm"]
        let topic = ["id": topicID.uuidString, "value": "Themen/Reise"]
        let stylePath = "Styles/Warm tones"
        let style = ["id": styleID.uuidString, "value": stylePath]
        var photo = try makePhoto()
        photo.metadata = PhotoMetadata(topics: ["Travel"], moods: ["Calm"], styles: ["Warm tones"], rating: 4)
        let associated = AttachmentRecord()
        let client = try client { request in
            switch (request.httpMethod, request.url?.path) {
            case ("GET", "/api/tags"):
                return [existing, otherMood, topic]
            case ("PUT", "/api/assets/\(asset.uuidString.lowercased())"):
                let values = try XCTUnwrap(JSONSerialization.jsonObject(with: Self.requestBody(request)) as? [String: Int])
                XCTAssertEqual(values, ["rating": 4])
            case ("PUT", "/api/tags"):
                let values = try XCTUnwrap(JSONSerialization.jsonObject(with: Self.requestBody(request)) as? [String: [String]])
                XCTAssertEqual(values["tags"], [stylePath])
                return [style, ["id": relatedParent.uuidString, "value": "Styles"]]
            case ("PUT", "/api/tags/assets"):
                let values = try XCTUnwrap(JSONSerialization.jsonObject(with: Self.requestBody(request)) as? [String: [String]])
                XCTAssertEqual(values["assetIds"], [asset.uuidString.lowercased()])
                XCTAssertEqual(Set(values["tagIds"] ?? []), Set([topicID, styleID].map { $0.uuidString.lowercased() }))
                associated.set()
                return ["count": 2]
            case ("GET", "/api/assets/\(asset.uuidString.lowercased())"):
                break
            default:
                XCTFail("Unexpected request: \(request)")
            }
            return [
                "id": asset.uuidString, "checksum": "test-checksum", "type": "IMAGE", "isTrashed": false,
                "tags": associated.value ? [existing, topic, style] : [existing],
            ]
        }
        try await client.update(photo, assetID: asset)
        XCTAssertTrue(associated.value)
    }

    func testPreviewReusesLegacyTagsAndCreatesShortPathsForNewTags() async throws {
        let asset = UUID()
        let legacy = ["id": UUID().uuidString, "value": "VisionCull/Topics/Travel"]
        var photo = try makePhoto()
        photo.metadata = PhotoMetadata(topics: ["Travel"], moods: ["Calm"], styles: ["Cool tones"])
        let client = try client { request in
            XCTAssertEqual(request.httpMethod, "GET")
            if request.url?.path == "/api/tags" { return [legacy] }
            return ["id": asset.uuidString, "checksum": "test-checksum", "type": "IMAGE", "isTrashed": false]
        }

        let rows = try await client.previewBatch([ImmichBatchRequest(photo: photo, intent: .update(asset))])
        let row = try XCTUnwrap(rows.first)
        XCTAssertTrue(row.isReady)
        XCTAssertTrue(row.hasChanges)
        XCTAssertEqual(row.existingTagsToAttach, ["VisionCull/Topics/Travel"])
        XCTAssertEqual(row.newTags, ["Moods/Calm", "Styles/Cool tones"])
        XCTAssertTrue(row.fieldChanges.isEmpty)
    }

    func testAmbiguousCatalogStopsBeforeUpdatingTheAsset() async throws {
        let asset = UUID()
        var photo = try makePhoto()
        photo.metadata = PhotoMetadata(description: "Draft caption", styles: ["Sunlite"])
        let client = try client { request in
            XCTAssertEqual(request.httpMethod, "GET")
            if request.url?.path == "/api/tags" {
                return [
                    ["id": UUID().uuidString, "value": "VisionCull/Styles/Sunlit"],
                    ["id": UUID().uuidString, "value": "Bildstile/Sunlites"],
                ]
            }
            return ["id": asset.uuidString, "checksum": "test-checksum", "type": "IMAGE", "isTrashed": false]
        }
        do {
            try await client.update(photo, assetID: asset)
            XCTFail("An ambiguous tag should require review")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("Sunlit, Sunlites"))
        }
    }

    func testExplicitNewUploadIsAttachedToTheRequestedAlbum() async throws {
        let asset = UUID()
        let album = UUID()
        let photo = try makePhoto()
        let albumAttached = AttachmentRecord()
        let client = try client { request in
            switch (request.httpMethod, request.url?.path) {
            case ("GET", "/api/albums/\(album.uuidString.lowercased())"):
                return ["id": album.uuidString]
            case ("POST", "/api/assets/bulk-upload-check"):
                let body = try Self.requestBody(request)
                let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: [[String: String]]])
                let id = try XCTUnwrap(json["assets"]?.first?["id"])
                return ["results": [["id": id, "action": "accept"]]]
            case ("POST", "/api/assets"):
                XCTAssertEqual(request.value(forHTTPHeaderField: "x-immich-checksum"), "test-checksum")
                XCTAssertTrue(request.value(forHTTPHeaderField: "Content-Type")?.hasPrefix("multipart/form-data") == true)
                return ["id": asset.uuidString, "status": "created"]
            case ("GET", "/api/assets/\(asset.uuidString.lowercased())"):
                return ["id": asset.uuidString, "checksum": "test-checksum", "type": "IMAGE", "isTrashed": false]
            case ("PUT", "/api/albums/\(album.uuidString.lowercased())/assets"):
                let body = try Self.requestBody(request)
                let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: [String]])
                XCTAssertEqual(json["ids"], [asset.uuidString.lowercased()])
                albumAttached.set()
                return [["id": asset.uuidString, "success": true]]
            default:
                XCTFail("Unexpected request: \(request)")
                return [String: String]()
            }
        }
        let uploaded = try await client.upload(photo, album: album)
        XCTAssertEqual(uploaded, asset)
        XCTAssertTrue(albumAttached.value)
    }

    func testPendingPhotoIsRejectedBeforeRequest() async throws {
        var photo = try makePhoto()
        photo.approved = false
        let client = try client { _ in
            XCTFail("Unapproved photos must not contact Immich")
            return [String: String]()
        }
        do {
            try await client.update(photo, assetID: UUID())
            XCTFail("Update was accepted before approval")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("Approve"))
        }
    }

    func testBatchPreviewDoesNotWriteAndRejectsAChangedAsset() async throws {
        let id = UUID()
        var photo = try makePhoto()
        photo.metadata.description = "Confirmed caption"
        let remoteChanged = AttachmentRecord()
        let client = try client { request in
            if request.url?.path == "/api/search/metadata" {
                XCTAssertEqual(request.httpMethod, "POST")
                let body = try XCTUnwrap(JSONSerialization.jsonObject(with: Self.requestBody(request)) as? [String: Any])
                XCTAssertEqual(body["checksum"] as? String, "test-checksum")
                return ["assets": ["items": [["id": id.uuidString, "checksum": "test-checksum", "type": "IMAGE", "isTrashed": false]]]]
            }
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertEqual(request.url?.path, "/api/assets/\(id.uuidString.lowercased())")
            return [
                "id": id.uuidString, "checksum": "test-checksum", "type": "IMAGE", "isTrashed": false,
                "exifInfo": ["description": remoteChanged.value ? "Concurrent edit" : "Original caption"],
            ]
        }
        let rows = try await client.previewBatch([ImmichBatchRequest(photo: photo)])
        let row = try XCTUnwrap(rows.first)
        XCTAssertTrue(row.isReady)
        XCTAssertEqual(row.assetID, id)
        XCTAssertEqual(row.metadataChanges, ["Description: Original caption → Confirmed caption"])
        remoteChanged.set()
        let results = try await client.applyBatch(rows)
        XCTAssertTrue(results.first?.problem?.contains("changed") == true)
    }

    func testBatchUpdatesOnlySelectedRowsAndRejectsDuplicateDestinations() async throws {
        let id = UUID()
        var first = try makePhoto()
        first.metadata.rating = 4
        let second = try makePhoto()
        let wrote = AttachmentRecord()
        let client = try client { request in
            if request.url?.path == "/api/search/metadata" {
                let items: [[String: Any]] = []
                return ["assets": ["items": items]]
            }
            if request.httpMethod == "PUT" {
                XCTAssertEqual(request.url?.path, "/api/assets/\(id.uuidString.lowercased())")
                wrote.set()
            } else { XCTAssertEqual(request.httpMethod, "GET") }
            return ["id": id.uuidString, "checksum": "test-checksum", "type": "IMAGE", "isTrashed": false]
        }
        let conflicts = try await client.previewBatch([
            ImmichBatchRequest(photo: first, intent: .update(id)),
            ImmichBatchRequest(photo: second, intent: .update(id)),
        ])
        XCTAssertTrue(conflicts.allSatisfy { !$0.isReady })
        let preview = try await client.previewBatch([
            ImmichBatchRequest(photo: first, intent: .update(id)), ImmichBatchRequest(photo: second),
        ])
        XCTAssertEqual(preview.filter(\.isReady).map(\.id), [first.id])
        XCTAssertFalse(wrote.value)
        let result = try await client.applyBatch(preview.filter(\.isReady))
        XCTAssertEqual(result.first?.assetID, id)
        XCTAssertNil(result.first?.problem)
        XCTAssertTrue(wrote.value)
    }

    func testBatchRequiresSelectionWhenChecksumHasMultipleMatches() async throws {
        let first = UUID(), second = UUID()
        let photo = try makePhoto()
        let client = try client { request in
            XCTAssertEqual(request.url?.path, "/api/search/metadata")
            XCTAssertEqual(request.httpMethod, "POST")
            let items: [[String: Any]] = [first, second].map { id in
                ["id": id.uuidString, "checksum": "test-checksum", "type": "IMAGE", "isTrashed": false]
            }
            return ["assets": ["items": items]]
        }
        let row = try await client.previewBatch([ImmichBatchRequest(photo: photo)]).first
        XCTAssertEqual(row?.isReady, false)
        XCTAssertTrue(row?.problem?.contains(first.uuidString) == true)
        XCTAssertTrue(row?.problem?.contains(second.uuidString) == true)
    }

    private static func requestBody(_ request: URLRequest) throws -> Data {
        try XCTUnwrap(request.httpBody)
    }

    private func client(status: Int = 200, handler: @escaping @Sendable (URLRequest) throws -> Any) throws -> ImmichClient {
        let load: @Sendable (URLRequest) throws -> (Data, URLResponse) = { request in
            let body = try JSONSerialization.data(withJSONObject: handler(request))
            let response = try XCTUnwrap(HTTPURLResponse(
                url: XCTUnwrap(request.url), statusCode: status, httpVersion: "1.1",
                headerFields: ["Content-Type": "application/json"]
            ))
            return (body, response)
        }
        return try ImmichClient(
            server: XCTUnwrap(URL(string: "https://example.invalid")), apiKey: "test-key",
            load: { try load($0) }, sendFile: { request, file in
                XCTAssertGreaterThan(try Data(contentsOf: file).count, 3)
                return try load(request)
            },
            fingerprint: { _ in "test-checksum" }
        )
    }

    private func makePhoto() throws -> PhotoEntry {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".png")
        try Data([0, 1, 2]).write(to: file)
        addTeardownBlock { try FileManager.default.removeItem(at: file) }
        var result = PhotoEntry(
            id: file.path, file: file, relativePath: file.lastPathComponent,
            revision: try FileRevision.read(file), existing: PhotoMetadata(), analysis: ImageAnalysis()
        )
        result.approved = true
        return result
    }
}

private final class AttachmentRecord: @unchecked Sendable {
    private let lock = NSLock()
    private var attached = false

    var value: Bool { lock.withLock { attached } }
    func set() { lock.withLock { attached = true } }
}
