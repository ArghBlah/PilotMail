import SwiftUI
import AppKit
import QuickLook
import UniformTypeIdentifiers
import Combine

// MARK: - Attachment Hub (8.2+)
//
// A grid view of all attachments across your mail, with search, filters, and quick actions.
// Accessible from the toolbar (paperclip icon) or ⌘⇧A.

@MainActor
final class AttachmentHub: ObservableObject {
    static let shared = AttachmentHub()

    @Published private(set) var attachments: [AttachmentItem] = []
    @Published var isLoading = false
    @Published var searchText = ""
    @Published var filterType: AttachmentFilter = .all
    @Published var sortOrder: SortOrder = .dateDescending

    enum AttachmentFilter: String, CaseIterable, Identifiable {
        case all = "All"
        case images = "Images"
        case documents = "Documents"
        case archives = "Archives"
        case other = "Other"

        var id: String { rawValue }

        var icon: String {
            switch self {
            case .all: return "tray.full"
            case .images: return "photo.on.rectangle"
            case .documents: return "doc.text"
            case .archives: return "archivebox"
            case .other: return "doc"
            }
        }
    }

    enum SortOrder: String, CaseIterable, Identifiable {
        case dateDescending = "Newest First"
        case dateAscending = "Oldest First"
        case sizeDescending = "Largest First"
        case sizeAscending = "Smallest First"
        case nameAscending = "Name (A–Z)"
        case nameDescending = "Name (Z–A)"

        var id: String { rawValue }
    }

    struct AttachmentItem: Identifiable, Hashable {
        let id: String
        let filename: String
        let mimeType: String
        let size: Int
        let messageID: String
        let attachmentID: String?
        let account: String
        let conversationID: String
        let date: Date
        let isInline: Bool
        var contentID: String? = nil

        var type: UTType {
            UTType(filenameExtension: (filename as NSString).pathExtension)
                ?? UTType(mimeType: mimeType) ?? .data
        }

        private static let documentTypes: [UTType] = [
            .pdf, .plainText, .rtf,
            UTType("com.microsoft.word.doc"),
            UTType("org.openxmlformats.wordprocessingml.document"),
            UTType("com.apple.iwork.pages.pages")
        ].compactMap { $0 }

        private static let archiveTypes: [UTType] = [
            .archive, .zip,
            UTType(mimeType: "application/x-rar"),
            UTType(mimeType: "application/vnd.rar"),
            UTType(mimeType: "application/x-7z-compressed"),
            UTType(filenameExtension: "rar"),
            UTType(filenameExtension: "7z")
        ].compactMap { $0 }

        var category: AttachmentFilter {
            if type.conforms(to: .image) { return .images }
            if Self.documentTypes.contains(where: { type.conforms(to: $0) }) { return .documents }
            if Self.archiveTypes.contains(where: { type.conforms(to: $0) }) { return .archives }
            return .other
        }

        var thumbnail: NSImage? {
            if isInline {
                // Will be loaded on demand from InlineImageStore
                return nil
            }
            return nil
        }
    }

    private init() {}

    /// Loads all attachments from MessageCache off the main thread.
    func loadAll(model: AppModel) async {
        isLoading = true
        defer { isLoading = false }

        let items: [AttachmentItem] = await Task.detached(priority: .utility) {
            var collected: [AttachmentItem] = []
            let cacheDir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("PilotMail/MessageCache", isDirectory: true)
            let files = (try? FileManager.default.contentsOfDirectory(at: cacheDir, includingPropertiesForKeys: nil)) ?? []

            for file in files where file.pathExtension == "json" {
                guard let data = try? Data(contentsOf: file),
                      let messages = try? JSONDecoder().decode([MailMessage].self, from: data) else { continue }

                for msg in messages {
                    let account = msg.account
                    let conversationID = "\(msg.account)|\(msg.threadID)"

                    for att in msg.attachments {
                        let id = "\(account)|\(msg.id)|\(att.attachmentID)"
                        collected.append(AttachmentItem(
                            id: id,
                            filename: att.filename.isEmpty ? "Attachment" : att.filename,
                            mimeType: att.mimeType,
                            size: att.size,
                            messageID: msg.id,
                            attachmentID: att.attachmentID,
                            account: account,
                            conversationID: conversationID,
                            date: msg.date,
                            isInline: false
                        ))
                    }

                    for (contentID, inlineInfo) in msg.inline {
                        let id = "\(account)|\(msg.id)|inline|\(contentID)"
                        let size = msg.inlineData[contentID]?.count ?? 0
                        collected.append(AttachmentItem(
                            id: id,
                            filename: "Inline: \(contentID)",
                            mimeType: inlineInfo.mimeType,
                            size: size,
                            messageID: msg.id,
                            attachmentID: inlineInfo.attachmentID,
                            account: account,
                            conversationID: conversationID,
                            date: msg.date,
                            isInline: true,
                            contentID: contentID
                        ))
                    }
                }
            }
            return collected
        }.value

        attachments = items
    }

    private func sort(_ a: AttachmentItem, _ b: AttachmentItem) -> Bool {
        switch sortOrder {
        case .dateDescending: return a.date > b.date
        case .dateAscending: return a.date < b.date
        case .sizeDescending: return a.size > b.size
        case .sizeAscending: return a.size < b.size
        case .nameAscending: return a.filename.localizedCompare(b.filename) == .orderedAscending
        case .nameDescending: return a.filename.localizedCompare(b.filename) == .orderedDescending
        }
    }

    var filteredAttachments: [AttachmentItem] {
        var result = attachments

        // Filter by type
        if filterType != .all {
            result = result.filter { $0.category == filterType }
        }

        // Filter by search text
        if !searchText.isEmpty {
            let query = searchText.lowercased()
            result = result.filter {
                $0.filename.lowercased().contains(query) ||
                $0.account.lowercased().contains(query) ||
                $0.conversationID.lowercased().contains(query)
            }
        }

        return result.sorted { sort($0, $1) }
    }

    /// A filesystem-safe filename with a sensible extension (especially for inline images like "Inline: cid").
    func suggestedFilename(for item: AttachmentItem) -> String {
        var base = item.filename
            .replacingOccurrences(of: "Inline: ", with: "")
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if base.isEmpty { base = "Attachment" }
        if (base as NSString).pathExtension.isEmpty, let ext = item.type.preferredFilenameExtension, !ext.isEmpty {
            base += "." + ext
        }
        return base
    }

    /// Opens the conversation containing this attachment in the main Mail window.
    func openConversation(for item: AttachmentItem, model: AppModel) {
        model.openConversation(key: item.conversationID, title: item.filename)
        NSApp.activate(ignoringOtherApps: true)
        // Bring the main Pilot Mail window in front of the Attachment Hub window.
        if let mainWin = NSApp.windows.first(where: { win in
            win.isVisible && win.canBecomeKey && !win.title.hasPrefix("Attachments") && win != NSApp.keyWindow
        }) ?? NSApp.windows.first(where: { $0.canBecomeKey && !$0.title.hasPrefix("Attachments") }) {
            mainWin.makeKeyAndOrderFront(nil)
        }
    }

    /// Downloads the attachment's raw data (checking cached inline data first, then the account's mail service).
    func fetchData(for item: AttachmentItem, model: AppModel) async -> Data? {
        if item.isInline, let cid = item.contentID {
            let cachedMsgs = model.messageCache[item.conversationID] ?? MessageCache.load(item.conversationID)
            if let msg = cachedMsgs?.first(where: { $0.id == item.messageID }), let data = msg.inlineData[cid], !data.isEmpty {
                return data
            }
        }
        guard let attID = item.attachmentID, !attID.isEmpty else { return nil }
        let info = AttachmentInfo(messageID: item.messageID, attachmentID: attID, filename: item.filename,
                                  mimeType: item.mimeType, size: item.size)
        return await model.downloadAttachment(info, account: item.account)
    }

    /// Saves an attachment to a chosen location.
    func save(_ item: AttachmentItem, to url: URL, model: AppModel) async -> Bool {
        guard let data = await fetchData(for: item, model: model) else { return false }
        do {
            try data.write(to: url, options: .atomic)
            return true
        } catch {
            model.errorMessage = "Couldn't save \(item.filename): \(error.localizedDescription)"
            return false
        }
    }

    /// Downloads an attachment to a temporary file for Quick Look or Copy.
    func quickLook(_ item: AttachmentItem, model: AppModel) async -> URL? {
        guard let data = await fetchData(for: item, model: model) else { return nil }
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("PilotAttachmentHub/\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let safe = suggestedFilename(for: item)
        let url = dir.appendingPathComponent(safe)
        do {
            try data.write(to: url, options: .atomic)
            return url
        } catch {
            return nil
        }
    }

    /// Copies the attachment to the clipboard (both as a file URL and as an NSImage when applicable).
    func copyToClipboard(_ item: AttachmentItem, model: AppModel) async -> Bool {
        guard let data = await fetchData(for: item, model: model) else { return false }
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("PilotAttachmentHub/\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent(suggestedFilename(for: item))
        guard (try? data.write(to: url, options: .atomic)) != nil else { return false }
        let pb = NSPasteboard.general
        pb.clearContents()
        var objects: [NSPasteboardWriting] = [url as NSURL]
        if item.type.conforms(to: .image), let img = NSImage(data: data) {
            objects.append(img)
        }
        return pb.writeObjects(objects)
    }
}

// MARK: - Attachment Hub View

struct AttachmentHubView: View {
    @StateObject private var hub = AttachmentHub.shared
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var selectedItems: Set<String> = []
    @State private var showingQuickLook = false
    @State private var quickLookURL: URL?
    @State private var showingSavePanel = false
    @State private var itemToSave: AttachmentHub.AttachmentItem?

    var body: some View {
        NavigationSplitView {
            // Sidebar with filters and search
            VStack(spacing: 0) {
                // Search bar
                HStack {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("Search attachments…", text: $hub.searchText)
                        .textFieldStyle(.plain)
                    if !hub.searchText.isEmpty {
                        Button { hub.searchText = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
                            .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 12).padding(.vertical, 8)
                .pilotFloating(in: Capsule())
                .padding([.horizontal, .top])

                // Filter chips
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(AttachmentHub.AttachmentFilter.allCases) { filter in
                            FilterChip(
                                filter: filter,
                                isSelected: hub.filterType == filter,
                                count: filter == .all ? hub.attachments.count : hub.attachments.filter { $0.category == filter }.count
                            ) { hub.filterType = filter }
                        }
                    }
                    .padding(.horizontal)
                }
                .padding(.vertical, 8)

                // Sort picker
                HStack {
                    Text("Sort:")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Picker("", selection: $hub.sortOrder) {
                        ForEach(AttachmentHub.SortOrder.allCases) { order in
                            Text(order.rawValue).tag(order)
                        }
                    }
                    .pickerStyle(.menu)
                    .controlSize(.small)
                    .frame(width: 160)
                    Spacer()
                }
                .padding(.horizontal)

                Divider()

                // Attachment list
                List(hub.filteredAttachments, selection: $selectedItems) { item in
                    AttachmentRow(item: item)
                        .tag(item.id)
                        .contextMenu {
                            Button("Quick Look") { Task { await quickLook(item) } }
                            Button("Save As…") { saveAs(item) }
                            Button("Show in Conversation") { hub.openConversation(for: item, model: model) }
                            Divider()
                            Button("Copy to Clipboard") { Task { await copyToClipboard(item) } }
                        }
                }
                .listStyle(.plain)
            }
            .frame(minWidth: 350, idealWidth: 400)
            .navigationTitle("Attachments (\(hub.filteredAttachments.count))")
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
                }
                ToolbarItem(placement: .primaryAction) {
                    if !selectedItems.isEmpty {
                        Menu {
                            Button("Save Selected…") { saveSelected() }
                            Button("Quick Look Selected") { quickLookSelected() }
                            Divider()
                            Button("Copy Selected") { Task { await copySelected() } }
                        } label: {
                            Label("Actions (\(selectedItems.count))", systemImage: "ellipsis.circle")
                        }
                    }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button { Task { await hub.loadAll(model: model) } } label: {
                        if hub.isLoading { ProgressView().controlSize(.small) } else { Image(systemName: "arrow.clockwise") }
                    }
                    .disabled(hub.isLoading)
                    .help("Reload attachments")
                }
            }
        } detail: {
            // Detail view - shows selected attachment preview
            if let selectedId = selectedItems.first,
               let item = hub.filteredAttachments.first(where: { $0.id == selectedId }) {
                AttachmentDetailView(item: item)
            } else {
                PilotEmpty(
                    title: "Select an Attachment",
                    symbol: "paperclip",
                    message: "Choose an attachment from the list to preview, save, copy, or jump back to its conversation.",
                    tint: .accentColor
                )
            }
        }
        .frame(minWidth: 800, minHeight: 600)
        .task {
            await hub.loadAll(model: model)
        }
        .quickLookPreview($quickLookURL)
    }

    private func quickLook(_ item: AttachmentHub.AttachmentItem) async {
        quickLookURL = await hub.quickLook(item, model: model)
    }

    private func quickLookSelected() {
        guard let firstID = selectedItems.first,
              let item = hub.filteredAttachments.first(where: { $0.id == firstID }) else { return }
        Task { await quickLook(item) }
    }

    private func saveAs(_ item: AttachmentHub.AttachmentItem) {
        let panel = NSSavePanel()
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = hub.suggestedFilename(for: item)
        if panel.runModal() == .OK, let url = panel.url {
            Task { _ = await hub.save(item, to: url, model: model) }
        }
    }

    private func saveSelected() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.prompt = "Save Here"
        guard panel.runModal() == .OK, let dir = panel.url else { return }
        let items = hub.filteredAttachments.filter { selectedItems.contains($0.id) }
        Task {
            for item in items {
                let dest = dir.appendingPathComponent(hub.suggestedFilename(for: item))
                _ = await hub.save(item, to: dest, model: model)
            }
        }
    }

    private func copyToClipboard(_ item: AttachmentHub.AttachmentItem) async {
        _ = await hub.copyToClipboard(item, model: model)
    }

    private func copySelected() async {
        let items = hub.filteredAttachments.filter { selectedItems.contains($0.id) }
        var urls: [NSURL] = []
        for item in items {
            if let url = await hub.quickLook(item, model: model) { urls.append(url as NSURL) }
        }
        guard !urls.isEmpty else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.writeObjects(urls)
    }
}

/// Row in the attachment list.
struct AttachmentRow: View {
    let item: AttachmentHub.AttachmentItem

    var body: some View {
        HStack(spacing: 10) {
            // Icon/thumbnail
            ZStack {
                RoundedRectangle(cornerRadius: 6)
                    .fill(item.category.color.opacity(0.15))
                    .frame(width: 40, height: 40)

                if item.type.conforms(to: .image) {
                    Image(systemName: "photo")
                        .font(.title2)
                        .foregroundStyle(item.category.color)
                } else if item.type.conforms(to: .pdf) {
                    Image(systemName: "doc.fill")
                        .font(.title2)
                        .foregroundStyle(.red)
                } else if item.type.conforms(to: .archive) || item.type.conforms(to: .zip) {
                    Image(systemName: "archivebox.fill")
                        .font(.title2)
                        .foregroundStyle(.orange)
                } else {
                    Image(systemName: "doc.fill")
                        .font(.title2)
                        .foregroundStyle(.secondary)
                }

                if item.isInline {
                    Image(systemName: "text.bubble.fill")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .offset(x: 14, y: -14)
                }
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(item.filename)
                    .lineLimit(1)
                    .font(.body)
                HStack(spacing: 12) {
                    Text(ByteCountFormatter.string(fromByteCount: Int64(item.size), countStyle: .file))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(item.date, style: .date)
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                    Text(item.account)
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
            }

            Spacer()

            // Category badge
            Text(item.category.rawValue)
                .font(.caption2)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(item.category.color.opacity(0.15), in: Capsule())
                .foregroundStyle(item.category.color)
        }
        .padding(.vertical, 4)
    }
}

/// Detail view for a selected attachment.
struct AttachmentDetailView: View {
    let item: AttachmentHub.AttachmentItem
    @Environment(AppModel.self) private var model
    @State private var previewURL: URL?
    @State private var busyAction: String? = nil
    @State private var statusText: String? = nil
    @State private var statusIsError = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                // Header with icon and info
                HStack(spacing: 16) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 12)
                            .fill(item.category.color.opacity(0.15))
                            .frame(width: 80, height: 80)

                        if item.type.conforms(to: .image) {
                            Image(systemName: "photo")
                                .font(.system(size: 40))
                                .foregroundStyle(item.category.color)
                        } else if item.type.conforms(to: .pdf) {
                            Image(systemName: "doc.fill")
                                .font(.system(size: 40))
                                .foregroundStyle(.red)
                        } else {
                            Image(systemName: "doc.fill")
                                .font(.system(size: 40))
                                .foregroundStyle(.secondary)
                        }
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        Text(item.filename)
                            .font(.title2)
                            .lineLimit(2)

                        HStack(spacing: 16) {
                            Label(ByteCountFormatter.string(fromByteCount: Int64(item.size), countStyle: .file), systemImage: "doc")
                            Label(item.date.formatted(date: .abbreviated, time: .shortened), systemImage: "calendar")
                            Label(item.account, systemImage: "at")
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }

                    Spacer()
                }

                Divider()

                // Actions
                HStack(spacing: 8) {
                    Button { Task { await quickLook() } } label: {
                        Label("Quick Look", systemImage: "eye")
                    }
                    .pilotGlassButtons(prominent: true, classic: .borderedProminent)
                    .controlSize(.regular)
                    .keyboardShortcut(" ", modifiers: [])
                    .disabled(busyAction != nil)

                    PilotQuietActionButton(title: "Save As…", icon: "square.and.arrow.down", tint: .accentColor) {
                        saveAs()
                    }
                    PilotQuietActionButton(title: "Copy", icon: "doc.on.doc", tint: .accentColor) {
                        Task { await copyToClipboard() }
                    }
                    PilotQuietActionButton(title: "Open Conversation", icon: "envelope", tint: .accentColor) {
                        openConversation()
                    }

                    if let busyAction {
                        ProgressView().controlSize(.small)
                        Text(busyAction).font(.caption).foregroundStyle(.secondary)
                    } else if let statusText {
                        Label(statusText, systemImage: statusIsError ? "exclamationmark.triangle" : "checkmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(statusIsError ? Color.red : Color.green)
                    }

                    Spacer()
                }

                // Metadata
                VStack(alignment: .leading, spacing: 8) {
                    Text("Details")
                        .font(.headline)

                    DetailRow(label: "MIME Type", value: item.mimeType)
                    DetailRow(label: "Account", value: item.account)
                    DetailRow(label: "Date", value: item.date.formatted(date: .complete, time: .shortened))
                    DetailRow(label: "Type", value: item.category.rawValue)
                    DetailRow(label: "Inline Image", value: item.isInline ? "Yes" : "No")
                    if let contentID = item.contentID {
                        DetailRow(label: "Content ID", value: contentID)
                    }
                }
                .padding(14)
                .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.primary.opacity(0.06)))

                Spacer()
            }
            .padding(24)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .themedBackground()
        .quickLookPreview($previewURL)
        .onChange(of: item.id) { statusText = nil; statusIsError = false }
    }

    private func showStatus(_ text: String, error: Bool = false) {
        statusText = text
        statusIsError = error
        if !error {
            Task {
                try? await Task.sleep(for: .seconds(3))
                if statusText == text { statusText = nil }
            }
        }
    }

    private func quickLook() async {
        busyAction = "Loading…"
        defer { busyAction = nil }
        if let url = await AttachmentHub.shared.quickLook(item, model: model) {
            previewURL = url
        } else {
            showStatus("Couldn't download attachment", error: true)
        }
    }

    private func saveAs() {
        let panel = NSSavePanel()
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = AttachmentHub.shared.suggestedFilename(for: item)
        let finish: (URL) -> Void = { url in
            Task {
                busyAction = "Saving…"
                defer { busyAction = nil }
                let ok = await AttachmentHub.shared.save(item, to: url, model: model)
                showStatus(ok ? "Saved to \(url.lastPathComponent)" : "Couldn't download attachment", error: !ok)
            }
        }
        if let win = NSApp.keyWindow {
            panel.beginSheetModal(for: win) { response in
                if response == .OK, let url = panel.url { finish(url) }
            }
        } else if panel.runModal() == .OK, let url = panel.url {
            finish(url)
        }
    }

    private func copyToClipboard() async {
        busyAction = "Copying…"
        defer { busyAction = nil }
        let ok = await AttachmentHub.shared.copyToClipboard(item, model: model)
        showStatus(ok ? "Copied" : "Couldn't copy attachment", error: !ok)
    }

    private func openConversation() {
        AttachmentHub.shared.openConversation(for: item, model: model)
    }
}

private struct DetailRow: View {
    let label: String
    let value: String

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(width: 120, alignment: .leading)
            Text(value)
                .font(.caption)
                .foregroundStyle(.primary)
                .textSelection(.enabled)
            Spacer()
        }
    }
}

/// Filter chip for the sidebar.
private struct FilterChip: View {
    let filter: AttachmentHub.AttachmentFilter
    let isSelected: Bool
    let count: Int
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: filter.icon)
                Text(filter.rawValue)
                if count > 0 {
                    Text("\(count)")
                        .font(.caption2)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(isSelected ? Color.white.opacity(0.3) : Color.secondary.opacity(0.2), in: Capsule())
                }
            }
            .font(.caption.weight(.medium))
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(isSelected ? filter.color : Color.primary.opacity(0.06), in: Capsule())
            .foregroundStyle(isSelected ? .white : .primary)
        }
        .buttonStyle(.plain)
    }
}

extension AttachmentHub.AttachmentFilter {
    var color: Color {
        switch self {
        case .all: return .accentColor
        case .images: return .green
        case .documents: return .blue
        case .archives: return .orange
        case .other: return .gray
        }
    }
}

