#if os(macOS)
import SwiftUI
import VisionCullCore

@MainActor
struct ApprovalPanel: View {
    @Environment(\.dismiss) private var dismiss
    let review: Review
    let photos: [PhotoEntry]
    let aliases: [TagAlias]
    let connection: ImmichConnection?
    let approve: (Set<String>, [String: PhotoMetadata]) async throws -> [PhotoEntry]

    @State private var checked: Set<String>
    @State private var selectedID: String?
    @State private var prepared: (request: Request, preview: ApprovalPreview)?
    @State private var refresh = 0
    @State private var saving = false
    @State private var approved = [PhotoEntry]()
    @State private var showImmich = false
    @State private var issue = ""

    init(
        review: Review, photos: [PhotoEntry], aliases: [TagAlias], connection: ImmichConnection?,
        approve: @escaping (Set<String>, [String: PhotoMetadata]) async throws -> [PhotoEntry]
    ) {
        self.review = review
        self.photos = photos
        self.aliases = aliases
        self.connection = connection
        self.approve = approve
        _checked = State(initialValue: Set(photos.map(\.id)))
        _selectedID = State(initialValue: photos.first?.id)
    }

    private struct Request: Equatable, Sendable {
        let ids: Set<String>
        let refresh: Int
    }

    private var request: Request { Request(ids: checked, refresh: refresh) }
    private var preview: ApprovalPreview? { prepared?.request == request ? prepared?.preview : nil }
    private var canApprove: Bool { preview?.problems.isEmpty == true && !checked.isEmpty && !saving }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Review Marked Photos").font(.title2.bold())
            Text("Check the proposed metadata before approving it for export or Immich.")
                .foregroundStyle(.secondary)
            HStack(alignment: .top, spacing: 16) {
                VStack(spacing: 8) {
                    List(photos, selection: $selectedID) { photo in
                        ReviewQueueRow(photo: photo, subtitle: rowStatus(photo), hasProblem: preview?.problems[photo.id] != nil,
                                       checked: selection(for: photo.id), canCheck: approved.isEmpty && !saving)
                            .tag(photo.id)
                    }
                    HStack {
                        Button("Select All") { checked = Set(photos.map(\.id)) }
                        Button("Clear Selection") { checked.removeAll() }
                        Spacer()
                    }.disabled(!approved.isEmpty || saving)
                }.frame(minWidth: 225, idealWidth: 285, maxWidth: 300)
                Divider()
                if let photo = photos.first(where: { $0.id == selectedID }) {
                    ScrollView { detail(photo) }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ContentUnavailableView("Select a photo", systemImage: "photo")
                }
            }.frame(maxHeight: .infinity)
            if !issue.isEmpty { Text(issue).foregroundStyle(.red).textSelection(.enabled) }
            Divider()
            HStack {
                if !approved.isEmpty {
                    Label("\(approved.count) approved", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                } else if saving || (!checked.isEmpty && preview == nil && issue.isEmpty) {
                    ProgressView(saving ? "Approving photos…" : "Checking tags…").controlSize(.small)
                } else {
                    Text("\(checked.count) selected").foregroundStyle(.secondary)
                    if let count = preview?.problems.count, count > 0 {
                        Text("\(count) need attention").foregroundStyle(.orange)
                    }
                }
                Spacer()
                Button(approved.isEmpty ? "Cancel" : "Done") { dismiss() }.disabled(saving).keyboardShortcut(.cancelAction)
                if approved.isEmpty {
                    if !issue.isEmpty { Button("Refresh Preview") { refresh += 1 }.disabled(saving) }
                    Button("Approve \(checked.count) Photos", action: confirm)
                        .buttonStyle(.borderedProminent).disabled(!canApprove)
                } else {
                    Button("Preview in Immich…") { showImmich = true }.buttonStyle(.borderedProminent)
                }
            }.font(.callout)
        }
        .padding(20).frame(minWidth: 810, idealWidth: 1010, minHeight: 585, idealHeight: 690)
        .interactiveDismissDisabled(saving)
        .task(id: request) { await prepare(request) }
        .sheet(isPresented: $showImmich) {
            ImmichBatchPanel(photos: approved, aliases: aliases, connection: connection)
        }
    }

    private func rowStatus(_ photo: PhotoEntry) -> String {
        if approved.contains(where: { $0.id == photo.id }) { return "Approved" }
        if preview?.problems[photo.id] != nil { return "Needs attention" }
        if !checked.contains(photo.id) { return "Not selected" }
        if photo.approved { return "Already approved" }
        guard let metadata = preview?.metadata[photo.id] else { return "Pending" }
        let count = metadata.changes(from: photo.existing).count
        return count == 0 ? "No metadata changes" : "\(count) changed fields"
    }

    private func selection(for id: String) -> Binding<Bool> {
        Binding(get: { checked.contains(id) }, set: { enabled in
            if enabled { checked.insert(id) } else { checked.remove(id) }
        })
    }

    private func detail(_ photo: PhotoEntry) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            ReviewPhotoHeader(photo: photo)
            if let problem = preview?.problems[photo.id] {
                Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.orange).textSelection(.enabled)
                Text("Deselect this photo to continue, or close the review and edit its metadata.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            let metadata = preview?.metadata[photo.id] ?? photo.metadata
            let changes = metadata.changes(from: photo.existing)
            if changes.isEmpty {
                Text("The metadata matches the source.").foregroundStyle(.secondary)
            } else {
                MetadataChangesView(changes: changes)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func prepare(_ request: Request) async {
        guard !Task.isCancelled else { return }
        issue = ""
        guard !request.ids.isEmpty else { return }
        let review = review
        let work = Task.detached(priority: .userInitiated) {
            try TagVocabulary().previewApproval(review, ids: request.ids)
        }
        do {
            let result = try await withTaskCancellationHandler {
                try await work.value
            } onCancel: { work.cancel() }
            guard !Task.isCancelled else { return }
            prepared = (request, result)
        } catch {
            if !Task.isCancelled { issue = error.localizedDescription }
        }
    }

    private func confirm() {
        guard canApprove, let preview else { return }
        let ids = checked
        saving = true
        issue = ""
        Task {
            defer { saving = false }
            do { approved = try await approve(ids, preview.metadata) }
            catch {
                prepared = nil
                issue = error.localizedDescription
            }
        }
    }
}

struct ReviewQueueRow: View {
    let photo: PhotoEntry
    let subtitle: String
    var hasProblem = false
    @Binding var checked: Bool
    var canCheck = true

    var body: some View {
        HStack(spacing: 8) {
            Toggle("Select \(photo.displayName)", isOn: $checked)
                .labelsHidden().toggleStyle(.checkbox).disabled(!canCheck)
            Thumbnail(url: photo.file, pixels: 110)
                .frame(width: 44, height: 36)
                .background(.quaternary, in: RoundedRectangle(cornerRadius: 4))
            VStack(alignment: .leading, spacing: 2) {
                Text(photo.displayName).fontWeight(.medium).lineLimit(1)
                Text(subtitle).font(.caption).foregroundStyle(hasProblem ? Color.orange : Color.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
        }.padding(.vertical, 3)
    }
}

struct ReviewPhotoHeader: View {
    let photo: PhotoEntry

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(photo.displayName).font(.headline).textSelection(.enabled)
            if let score = photo.analysis.aestheticScore, score.isFinite {
                Text("Vision score \(score, format: .number.precision(.fractionLength(2))) · Local analysis")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Thumbnail(url: photo.file, pixels: 1400)
                .frame(maxWidth: .infinity).frame(height: 230)
                .background(.black.opacity(0.85), in: RoundedRectangle(cornerRadius: 8))
        }
    }
}

struct MetadataChangesView: View {
    let changes: [MetadataChange]

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            ForEach(changes) { change in
                VStack(alignment: .leading, spacing: 3) {
                    Text(change.field).font(.callout.weight(.semibold))
                    if let before = change.before, !before.isEmpty, before != change.after {
                        Text("Current: \(before)").foregroundStyle(.secondary)
                    }
                    Text(change.after ?? "Cleared")
                        .fixedSize(horizontal: false, vertical: true)
                }.textSelection(.enabled)
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}
#endif
