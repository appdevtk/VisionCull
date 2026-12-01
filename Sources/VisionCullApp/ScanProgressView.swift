#if os(macOS)
import SwiftUI
import VisionCullCore

struct ScanProgressView: View {
    let progress: ScanProgress

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(title).lineLimit(1)
                Spacer()
                if let total = progress.total {
                    Text("\(progress.completed) / \(total)").monospacedDigit()
                } else if progress.completed > 0 {
                    Text("\(progress.completed) found").monospacedDigit()
                }
            }
            if let total = progress.total {
                ProgressView(value: Double(progress.completed), total: Double(max(1, total)))
                    .accessibilityLabel(title)
            } else {
                ProgressView().accessibilityLabel(title)
            }
        }
        .font(.callout)
        .foregroundStyle(.secondary)
        .progressViewStyle(.linear)
    }

    private var title: LocalizedStringKey {
        switch progress.phase {
        case .findingPhotos: "Finding photos…"
        case .listingAlbum: "Reading album contents…"
        case .preparingImmichPreviews: "Preparing Immich previews…"
        case .preparingApplePhotos: "Preparing Apple Photos originals…"
        case .analyzingPhotos: "Analyzing photos on this Mac…"
        case .preparingReview: "Preparing the review…"
        case .groupingSimilarPhotos: "Grouping similar photos…"
        }
    }
}
#endif
