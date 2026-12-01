import Foundation
#if os(macOS)
import CoreImage
import Vision
#endif

public struct LocalVisionAnalyzer: PhotoAnalyzer {
    public let includeDuplicates: Bool
    public let includeSubjectPalette: Bool

    public init(includeDuplicates: Bool = false, includeSubjectPalette: Bool = false) {
        self.includeDuplicates = includeDuplicates
        self.includeSubjectPalette = includeSubjectPalette
    }

    public var cacheVersion: String {
        "vision-classification-4/\(ProcessInfo.processInfo.operatingSystemVersionString)/duplicates=\(includeDuplicates)/subject=\(includeSubjectPalette)"
    }

    public func analyze(_ file: URL) throws -> ImageAnalysis {
        #if os(macOS)
        return try autoreleasepool {
            let handler = VNImageRequestHandler(url: file, options: [:])
            let classification = VNClassifyImageRequest()
            let aesthetic = VNCalculateImageAestheticsScoresRequest()
            let features = VNGenerateImageFeaturePrintRequest()
            var requests: [VNRequest] = [classification, aesthetic]
            if includeDuplicates { requests.append(features) }
            try handler.perform(requests)

            var seen = Set<String>()
            let observations = classification.results ?? []
            let labels = observations.filter { $0.confidence >= 0.15 }
                .map { $0.identifier.replacingOccurrences(of: "_", with: " ") }
                .filter { seen.insert($0.lowercased()).inserted }
            let classifications = observations.filter { $0.confidence >= 0.05 }.map {
                ImageClassification(name: $0.identifier.replacingOccurrences(of: "_", with: " "), confidence: $0.confidence)
            }
            let subjects = Array(labels.prefix(5))
            let category = Self.category(for: subjects)
            let observation = includeDuplicates ? features.results?.first : nil
            let vector = observation.flatMap(Self.featureVector)
            let visual = ImageAppearance.read(file)
            let aestheticResult = aesthetic.results?.first
            return ImageAnalysis(
                subjects: subjects, category: category,
                description: subjects.isEmpty ? "" : "Photo showing " + subjects.prefix(3).joined(separator: ", ") + ".",
                aestheticScore: aestheticResult?.overallScore, featurePrint: vector,
                topics: Self.topics(for: Array(labels.prefix(12))), moods: visual?.moodSuggestions,
                styles: visual?.styleSuggestions, isUtility: aestheticResult?.isUtility, appearance: visual,
                classifications: classifications,
                subjectPalette: includeSubjectPalette ? Self.subjectPalette(handler) : nil
            )
        }
        #else
        throw WorkflowError.message("Apple Vision analysis is available on macOS 15 or later.")
        #endif
    }

    #if os(macOS)
    private static let maskContext = CIContext()

    private static func subjectPalette(_ handler: VNImageRequestHandler) -> SubjectPalette? {
        let request = VNGenerateForegroundInstanceMaskRequest()
        guard (try? handler.perform([request])) != nil,
              let mask = request.results?.first, !mask.allInstances.isEmpty,
              let buffer = try? mask.generateMaskedImage(ofInstances: mask.allInstances, from: handler, croppedToInstancesExtent: false)
        else { return nil }
        let image = CIImage(cvPixelBuffer: buffer)
        let longest = max(image.extent.width, image.extent.height)
        guard longest.isFinite, longest > 0 else { return nil }
        let scale = min(1, 192 / longest)
        let preview = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        guard let raster = maskContext.createCGImage(preview, from: preview.extent),
              let pixels = ImageAppearance.rgba(raster),
              let appearance = ImageAppearance.measure(premultipliedRGBA: pixels) else { return nil }
        let foreground = stride(from: 3, to: pixels.count, by: 4).reduce(0) { $0 + (pixels[$1] >= 128 ? 1 : 0) }
        return SubjectPalette(colors: appearance.palette, coverage: Double(foreground) / Double(pixels.count / 4))
    }

    static func featureVector(_ feature: VNFeaturePrintObservation) -> [Float]? {
        switch feature.elementType {
        case .float:
            return feature.data.withUnsafeBytes { raw in
                stride(from: 0, to: raw.count, by: MemoryLayout<Float>.size)
                    .map { raw.loadUnaligned(fromByteOffset: $0, as: Float.self) }
            }
        case .double:
            return feature.data.withUnsafeBytes { raw in
                stride(from: 0, to: raw.count, by: MemoryLayout<Double>.size)
                    .map { Float(raw.loadUnaligned(fromByteOffset: $0, as: Double.self)) }
            }
        default: return nil
        }
    }
    #endif

    static func topics(for labels: [String]) -> [String] {
        let rules = [
            ("Celebrations", ["celebration", "party", "wedding", "birthday", "festival", "fireworks"]),
            ("Music & performance", ["concert", "music", "musical", "stage", "dance", "theater"]),
            ("People & portraits", ["person", "people", "portrait", "human", "child", "selfie"]),
            ("Food & drink", ["food", "meal", "dish", "coffee", "dessert", "restaurant", "fruit", "cuisine"]),
            ("Animals", ["animal", "pet", "dog", "cat", "bird", "wildlife", "horse"]),
            ("Flowers & gardens", ["flower", "flowers", "garden", "gardening", "bouquet", "floristry", "blossom"]),
            ("Nature & outdoors", ["forest", "outdoor", "outdoors", "landscape", "mountain", "beach", "ocean", "lake", "hiking"]),
            ("Cities & architecture", ["city", "building", "architecture", "street", "urban", "skyscraper", "town"]),
            ("Sports & movement", ["sport", "sports", "athletics", "football", "cycling", "running", "skiing", "swimming"]),
            ("Night & twilight", ["night", "sunset", "sunrise", "dusk", "twilight", "dawn"])
        ]
        let words = labelWords(labels)
        return Array(rules.filter { words.contains(where: $0.1.contains) }.prefix(4).map(\.0))
    }

    private static func labelWords(_ labels: [String]) -> Set<String> {
        Set(labels.flatMap { $0.lowercased().split(whereSeparator: { !$0.isLetter }).map(String.init) })
    }

    private static func category(for subjects: [String]) -> String {
        let rules = [
            ("People", ["person", "portrait", "human", "people"]),
            ("Plants", ["flower", "plant", "foliage", "bouquet", "tree"]),
            ("Animals", ["animal", "bird", "dog", "cat", "wildlife"]),
            ("Food", ["food", "dish", "meal", "fruit", "dessert"]),
            ("Architecture", ["building", "architecture", "interior", "city"]),
            ("Nature", ["outdoor", "mountain", "forest", "landscape", "beach", "water"]),
        ]
        let words = labelWords(subjects)
        return rules.first { words.contains(where: $0.1.contains) }?.0 ?? (subjects.first ?? "")
    }
}

extension Review {
    /// Connected components of cosine-similar Vision observations, highest-scoring image first.
    public func duplicateGroups(minimumSimilarity: Double = 0.92) -> [[String]] {
        Self.duplicateGroups(photos, minimumSimilarity: minimumSimilarity) { $0.analysis.featurePrint }
    }

    static func duplicateGroups(
        _ photos: [PhotoEntry], minimumSimilarity: Double, vectorFor: (PhotoEntry) throws -> [Float]?
    ) rethrows -> [[String]] {
        let samples: [(PhotoEntry, [Float])] = try photos.compactMap { photo in
            guard let vector = try vectorFor(photo), !vector.isEmpty else { return nil }
            let norm = sqrt(vector.reduce(Float.zero) { $0 + $1 * $1 })
            guard norm.isFinite, norm > 0 else { return nil }
            return (photo, vector.map { $0 / norm })
        }
        var parents = Array(samples.indices)
        func root(_ index: Int) -> Int {
            var i = index
            while parents[i] != i {
                parents[i] = parents[parents[i]]
                i = parents[i]
            }
            return i
        }
        for i in samples.indices {
            for j in samples.indices.dropFirst(i + 1) {
                let lhs = samples[i].1
                let rhs = samples[j].1
                guard lhs.count == rhs.count else { continue }
                let similarity = zip(lhs, rhs).reduce(Float.zero) { $0 + $1.0 * $1.1 }
                if Double(similarity) >= minimumSimilarity {
                    let left = root(i)
                    let right = root(j)
                    parents[right] = left
                }
            }
        }
        let groups = Dictionary(grouping: samples.indices, by: root)
        return groups.keys.sorted().compactMap { key in
            guard let indices = groups[key], indices.count > 1 else { return nil }
            return indices.map { samples[$0].0 }.sorted {
                let lhs = $0.analysis.aestheticScore ?? -.infinity
                let rhs = $1.analysis.aestheticScore ?? -.infinity
                return lhs == rhs ? $0.id < $1.id : lhs > rhs
            }.map(\.id)
        }
    }
}
