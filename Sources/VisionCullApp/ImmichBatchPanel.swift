#if os(macOS)
import SwiftUI
import VisionCullCore

@MainActor
struct ImmichBatchPanel: View {
    @Environment(\.dismiss) private var dismiss
    let photos: [PhotoEntry]
    let aliases: [TagAlias]
    @State private var server = ""
    @State private var key = ""
    @State private var album = ""
    @State private var selectedID: String?
    @State private var overrides = [String: String]()
    @State private var upload = Set<String>()
    @State private var checked = Set<String>()
    @State private var rows = [ImmichBatchPreview]()
    @State private var receipts = [ImmichBatchResult]()
    @State private var client: ImmichClient?
    @State private var busy = false
    @State private var confirm = false
    @State private var issue = ""

    init(photos: [PhotoEntry], aliases: [TagAlias], connection: ImmichConnection? = nil) {
        self.photos = photos
        self.aliases = aliases
        _server = State(initialValue: connection?.server ?? photos.first?.immichSource?.endpoint.absoluteString ?? "")
        _key = State(initialValue: connection?.apiKey ?? "")
        _selectedID = State(initialValue: photos.first?.id)
    }

    var body: some View {
        let previews = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0) })
        let results = Dictionary(uniqueKeysWithValues: receipts.map { ($0.id, $0) })
        VStack(alignment: .leading, spacing: 14) {
            Text("Review Changes for Immich").font(.title2.bold())
            connectionFields
            HStack(alignment: .top, spacing: 16) {
                VStack(spacing: 8) {
                    List(photos, selection: $selectedID) { photo in
                        let row = previews[photo.id]
                        let receipt = results[photo.id]
                        ReviewQueueRow(photo: photo, subtitle: status(row, receipt: receipt),
                                       hasProblem: row?.problem != nil || receipt?.problem != nil,
                                       checked: selection(for: photo.id), canCheck: !busy && canSend(row) && receipt == nil)
                            .tag(photo.id)
                    }
                    HStack {
                        Button("Select Ready") { checked = Set(rows.filter { canSend($0) }.map(\.id)) }
                        Button("Clear Selection") { checked.removeAll() }
                        Spacer()
                    }.disabled(busy || rows.isEmpty)
                }.frame(minWidth: 225, idealWidth: 285, maxWidth: 300)
                Divider()
                if let photo = photos.first(where: { $0.id == selectedID }) {
                    ScrollView { detail(photo, row: previews[photo.id], receipt: results[photo.id]) }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ContentUnavailableView("Select a photo", systemImage: "photo")
                }
            }.frame(maxHeight: .infinity)
            if !issue.isEmpty { Text(issue).foregroundStyle(.red).textSelection(.enabled) }
            Divider()
            HStack {
                if busy {
                    ProgressView(client == nil ? "Checking Immich…" : "Sending changes…").controlSize(.small)
                } else {
                    Text("\(checked.count) selected to send").foregroundStyle(.secondary)
                    let problems = rows.filter { $0.problem != nil }.count + receipts.filter { $0.problem != nil }.count
                    if problems > 0 { Text("\(problems) need attention").foregroundStyle(.orange) }
                }
                Spacer()
                Button("Preview Changes", action: prepare).disabled(busy || key.isEmpty || server.isEmpty)
                Button("Send Selected…") { confirm = true }.disabled(busy || checked.isEmpty)
                    .buttonStyle(.borderedProminent)
                Button("Done") { dismiss() }.disabled(busy)
            }
        }
        .padding(20).frame(minWidth: 830, idealWidth: 1020, minHeight: 600, idealHeight: 690)
        .onChange(of: server) { _, _ in changeConnection() }
        .onChange(of: key) { _, _ in changeConnection() }
        .onChange(of: album) { _, _ in invalidate() }
        .interactiveDismissDisabled(busy)
        .confirmationDialog("Send \(checked.count) selected items to Immich?", isPresented: $confirm, titleVisibility: .visible) {
            Button("Send Selected", action: send)
        }
    }

    private var connectionFields: some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text("Server").font(.caption)
                TextField("Immich HTTPS URL", text: $server)
            }
            VStack(alignment: .leading, spacing: 3) {
                Text("API key").font(.caption)
                SecureField("Immich API key", text: $key)
            }
            if !upload.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Album for uploads").font(.caption)
                    TextField("Immich album UUID", text: $album)
                }
            }
        }.disabled(busy)
    }

    private func canSend(_ row: ImmichBatchPreview?) -> Bool { row?.isReady == true && row?.hasChanges == true }

    private func selection(for id: String) -> Binding<Bool> {
        Binding(get: { checked.contains(id) }, set: { enabled in
            if enabled { checked.insert(id) } else { checked.remove(id) }
        })
    }

    private func status(_ row: ImmichBatchPreview?, receipt: ImmichBatchResult?) -> String {
        if row?.problem != nil || receipt?.problem != nil { return "Needs attention" }
        if receipt != nil { return "Sent" }
        guard let row else { return "Awaiting preview" }
        if !row.hasChanges { return "No changes to send" }
        return row.assetID == nil && row.albumID != nil ? "Upload original" : "Update existing photo"
    }

    private func detail(_ photo: PhotoEntry, row: ImmichBatchPreview?, receipt: ImmichBatchResult?) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            ReviewPhotoHeader(photo: photo)
            if let problem = receipt?.problem ?? row?.problem {
                Text(problem).foregroundStyle(.red).textSelection(.enabled)
            } else if receipt != nil {
                Label("Sent to Immich", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
            } else if let row, row.hasChanges {
                Text(status(row, receipt: nil)).font(.headline)
                MetadataChangesView(changes: row.fieldChanges)
                tagSection("Create tags", paths: row.newTags)
                tagSection("Attach existing tags", paths: row.existingTagsToAttach)
            } else if row != nil {
                Text("This photo is already up to date.").foregroundStyle(.secondary)
            } else if !busy {
                Text("Choose Preview Changes to check this photo on Immich.").foregroundStyle(.secondary)
            }
            DisclosureGroup("Immich target details") {
                VStack(alignment: .leading, spacing: 8) {
                    if let id = row?.assetID ?? receipt?.assetID ?? photo.immichSource?.assetID {
                        LabeledContent("Asset ID", value: id.uuidString.lowercased()).textSelection(.enabled)
                    }
                    if let id = row?.albumID {
                        LabeledContent("Album ID", value: id.uuidString.lowercased()).textSelection(.enabled)
                    }
                    if photo.immichSource == nil && (receipt == nil || receipt?.problem != nil) { targetOptions(photo) }
                }.font(.callout).padding(.vertical, 6)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func targetOptions(_ photo: PhotoEntry) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Toggle("Upload new original", isOn: Binding(
                get: { upload.contains(photo.id) }, set: { enabled in
                    if enabled { upload.insert(photo.id) } else { upload.remove(photo.id) }
                    invalidate()
                }
            )).toggleStyle(.checkbox)
            if !upload.contains(photo.id) {
                TextField("Existing asset UUID (optional)", text: Binding(
                    get: { overrides[photo.id] ?? "" }, set: { value in
                        overrides[photo.id] = value
                        invalidate()
                    }
                ))
                Text("Leave blank to match by file checksum.").foregroundStyle(.secondary)
            }
        }.disabled(busy)
    }

    @ViewBuilder private func tagSection(_ title: LocalizedStringKey, paths: [String]) -> some View {
        if !paths.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.callout.weight(.semibold))
                Text(paths.map(displayTag).joined(separator: ", "))
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                    .help(paths.joined(separator: "\n"))
            }
        }
    }

    private func displayTag(_ path: String) -> String {
        let parts = path.split(separator: "/")
        let displayed = parts.count >= 3 && parts.first == "VisionCull" ? parts.dropFirst() : parts[...]
        return displayed.joined(separator: " › ")
    }

    private func changeConnection() {
        invalidate()
        receipts = []
    }

    private func invalidate() {
        rows = []
        checked = []
        client = nil
    }

    private func prepare() {
        do {
            guard let url = URL(string: server.trimmingCharacters(in: .whitespaces)) else { throw WorkflowError.message("Enter an Immich URL.") }
            let client = try ImmichClient(server: url, apiKey: key, aliases: aliases)
            let albumID = UUID(uuidString: album.trimmingCharacters(in: .whitespaces))
            if !upload.isEmpty && albumID == nil { throw WorkflowError.message("Enter the album UUID for selected uploads.") }
            let requests = try photos.filter { photo in !receipts.contains { $0.id == photo.id && $0.problem == nil } }.map { photo -> ImmichBatchRequest in
                if upload.contains(photo.id), let albumID { return ImmichBatchRequest(photo: photo, intent: .upload(album: albumID)) }
                if let text = overrides[photo.id]?.trimmingCharacters(in: .whitespaces), !text.isEmpty {
                    guard let id = UUID(uuidString: text) else { throw WorkflowError.message("\(photo.displayName): Invalid asset UUID.") }
                    return ImmichBatchRequest(photo: photo, intent: .update(id))
                }
                return ImmichBatchRequest(photo: photo)
            }
            invalidate()
            receipts.removeAll { $0.problem != nil }
            issue = ""
            busy = true
            Task {
                defer { busy = false }
                do {
                    rows = try await client.previewBatch(requests)
                    checked = Set(rows.filter { canSend($0) }.map(\.id))
                    self.client = client
                } catch { issue = error.localizedDescription }
            }
        } catch { issue = error.localizedDescription }
    }

    private func send() {
        guard let client else { return }
        let confirmed = rows.filter { checked.contains($0.id) && canSend($0) }
        busy = true
        issue = ""
        Task {
            defer { busy = false }
            do {
                receipts += try await client.applyBatch(confirmed)
                checked.subtract(confirmed.map(\.id))
                let processed = Set(confirmed.map(\.id))
                rows.removeAll { processed.contains($0.id) }
            } catch {
                issue = error.localizedDescription
                invalidate()
            }
        }
    }
}
#endif
