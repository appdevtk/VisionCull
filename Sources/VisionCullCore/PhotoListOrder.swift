import Foundation

public enum PhotoListOrder: CaseIterable, Hashable, Sendable {
    case imported, topPicks, visionScore, stars, captureDate, fileName

    public var allowsDirection: Bool { self != .imported && self != .topPicks }
    public var defaultAscending: Bool { self == .fileName }

    public func sorted(_ photos: [PhotoEntry], ascending: Bool, pickRanks: [String: Int] = [:]) -> [PhotoEntry] {
        switch self {
        case .imported:
            return photos
        case .topPicks:
            let ranked = photos.filter { pickRanks[$0.id] != nil }
            let others = photos.filter { pickRanks[$0.id] == nil }
            return Self.sort(ranked, ascending: true) { pickRanks[$0.id] }
                + Self.visionScore.sorted(others, ascending: false)
        case .visionScore:
            return Self.sort(photos, ascending: ascending) { photo in
                guard let score = photo.analysis.aestheticScore, score.isFinite else { return nil as Float? }
                return score
            }
        case .stars:
            return Self.sort(photos, ascending: ascending) { $0.metadata.rating }
        case .captureDate:
            return Self.sort(photos, ascending: ascending) { Self.captureDate($0.metadata.capturedAt) }
        case .fileName:
            return photos.sorted { first, second in
                let order = first.displayName.localizedStandardCompare(second.displayName)
                if order == .orderedSame { return Self.byPath(first, second) }
                return ascending ? order == .orderedAscending : order == .orderedDescending
            }
        }
    }

    private static func sort<Key: Comparable>(
        _ photos: [PhotoEntry], ascending: Bool, key: (PhotoEntry) -> Key?
    ) -> [PhotoEntry] {
        photos.map { (photo: $0, key: key($0)) }.sorted { first, second in
            switch (first.key, second.key) {
            case let (left?, right?) where left != right:
                return ascending ? left < right : left > right
            case (_?, nil): return true
            case (nil, _?): return false
            default: return byPath(first.photo, second.photo)
            }
        }.map(\.photo)
    }

    private static func byPath(_ first: PhotoEntry, _ second: PhotoEntry) -> Bool {
        if first.relativePath != second.relativePath { return first.relativePath < second.relativePath }
        return first.id < second.id
    }

    private static func captureDate(_ value: String) -> Date? {
        guard !value.isEmpty else { return nil }
        if value.count == 10 { return PhotoMetadata.zonedDate(value + "T00:00:00Z") }
        let time = value.dropFirst(10)
        if time.contains(where: { $0 == "Z" || $0 == "+" || $0 == "-" }) {
            return PhotoMetadata.zonedDate(value)
        }
        // A capture without a timezone sorts by its recorded wall-clock value.
        return PhotoMetadata.zonedDate(value + "Z")
    }
}
