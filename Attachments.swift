import SwiftUI
import AppKit
import QuickLook
import UniformTypeIdentifiers
import CryptoKit

// MARK: - Attachments (7.0)
//
// - Forward keeps an email's attachments (they're downloaded and added to the new email).
// - Drop files anywhere on the writing window, or paste them (⌘V): files copied in Finder, screenshots,
//   pictures copied from a web page or Preview.
// - In an email, click an attachment to see it in Quick Look (PDFs, photos, documents, audio, video) without
//   saving it. Drag it out to the desktop or a Finder window to save it there. Right-click for Open, Save to
//   Downloads and Save As…
// Viewed attachments are kept in a temporary folder that macOS empties by itself.

enum AttachmentFiles {
    /// Where an attachment's temporary copy goes (whether or not it's been downloaded yet).
    static func path(_ a: AttachmentInfo, account: String) -> URL {
        let key = SHA256.hash(data: Data("\(account)|\(a.messageID)|\(a.attachmentID)".utf8))
            .prefix(8).map { String(format: "%02x", $0) }.joined()
        return FileManager.default.temporaryDirectory
            .appendingPathComponent("PilotAttachments/\(key)", isDirectory: true)
            .appendingPathComponent(safeName(a.filename))
    }

    /// The temporary copy of an attachment, downloaded the first time.
    @MainActor static func local(_ a: AttachmentInfo, account: String, model: AppModel) async -> URL? {
        let url = path(a, account: account)
        let dir = url.deletingLastPathComponent()
        if FileManager.default.fileExists(atPath: url.path) { return url }
        guard let data = await model.downloadAttachment(a, account: account) else { return nil }
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
            return url
        } catch {
            model.errorMessage = "Couldn't open \(a.filename): \(error.localizedDescription)"
            return nil
        }
    }

    /// No slashes or colons (they'd make folders), never empty.
    static func safeName(_ s: String) -> String {
        let cleaned = s.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? "attachment" : cleaned
    }

    /// A file name that isn't taken yet in a folder ("Report 2.pdf").
    static func freeURL(in dir: URL, name: String) -> URL {
        let base = (name as NSString).deletingPathExtension, ext = (name as NSString).pathExtension
        var url = dir.appendingPathComponent(name)
        var n = 2
        while FileManager.default.fileExists(atPath: url.path) {
            url = dir.appendingPathComponent(ext.isEmpty ? "\(base) \(n)" : "\(base) \(n).\(ext)")
            n += 1
        }
        return url
    }

    /// Files for the writing window: from a Finder drop or paste. Folders are skipped; files over 20 MB too.
    @MainActor static func outgoing(from urls: [URL], model: AppModel) -> [MIME.OutgoingAttachment] {
        var out: [MIME.OutgoingAttachment] = []
        for url in urls where url.isFileURL {
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), !isDir.boolValue else { continue }
            guard let data = try? Data(contentsOf: url) else { continue }
            if data.count > 20_000_000 {
                model.errorMessage = "\(url.lastPathComponent) is too big to attach (limit about 20 MB)."
                continue
            }
            out.append(.init(filename: url.lastPathComponent, data: data))
        }
        return out
    }

    /// A pasted or dropped picture, as a PNG ("Pasted picture 4.51 PM.png").
    static func picture(_ data: Data) -> MIME.OutgoingAttachment? {
        let png = NSBitmapImageRep(data: data)?.representation(using: .png, properties: [:]) ?? data
        guard !png.isEmpty else { return nil }
        let time = Date().formatted(date: .omitted, time: .shortened).replacingOccurrences(of: ":", with: ".")
        return .init(filename: "Pasted picture \(time).png", data: png)
    }
}

/// One attachment under an email: click for Quick Look, drag out to save, right-click for more.
struct AttachmentChip: View {
    @Environment(AppModel.self) private var model
    let attachment: AttachmentInfo
    let account: String
    @State private var previewURL: URL?
    @State private var localURL: URL?
    @State private var loading = false

    var body: some View {
        Button { Task { await preview() } } label: {
            HStack(spacing: 5) {
                if loading { ProgressView().controlSize(.mini) }
                else { Image(nsImage: NSWorkspace.shared.icon(for: type)).resizable().frame(width: 16, height: 16) }
                Text(attachment.filename).lineLimit(1)
                Text(ByteCountFormatter.string(fromByteCount: Int64(attachment.size), countStyle: .file))
                    .foregroundStyle(.secondary)
            }
        }
        .controlSize(.small)
        .pilotTip("Click to preview. Drag it to the desktop or a folder to save it there. Right-click for more.")
        .quickLookPreview($previewURL)
        .onDrag { dragItem() }
        .contextMenu {
            Button("Quick Look") { Task { await preview() } }
            Button("Open") { Task { if let u = await file() { NSWorkspace.shared.open(u) } } }
            Divider()
            Button("Save to Downloads") { Task { await saveToDownloads() } }
            Button("Save As…") { Task { await saveAs() } }
        }
        .task(id: attachment.id) { localURL = existing() }
    }

    private var type: UTType {
        UTType(filenameExtension: (attachment.filename as NSString).pathExtension)
            ?? UTType(mimeType: attachment.mimeType) ?? .data
    }

    private func existing() -> URL? {
        let u = AttachmentFiles.path(attachment, account: account)
        return FileManager.default.fileExists(atPath: u.path) ? u : nil
    }

    private func file() async -> URL? {
        if let localURL, FileManager.default.fileExists(atPath: localURL.path) { return localURL }
        loading = true
        defer { loading = false }
        let u = await AttachmentFiles.local(attachment, account: account, model: model)
        localURL = u
        return u
    }

    private func preview() async {
        if let u = await file() { previewURL = u }
    }

    /// Already downloaded: the file itself. Otherwise Finder waits while it downloads.
    private func dragItem() -> NSItemProvider {
        if let localURL, let p = NSItemProvider(contentsOf: localURL) {
            p.suggestedName = attachment.filename
            return p
        }
        let p = NSItemProvider()
        p.suggestedName = attachment.filename
        let a = attachment, acct = account, m = model
        p.registerFileRepresentation(forTypeIdentifier: type.identifier, fileOptions: [], visibility: .all) { done in
            Task { @MainActor in
                if let u = await AttachmentFiles.local(a, account: acct, model: m) { done(u, false, nil) }
                else { done(nil, false, CocoaError(.fileReadUnknown)) }
            }
            return nil
        }
        return p
    }

    private func saveToDownloads() async {
        guard let u = await file(),
              let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first else { return }
        let target = AttachmentFiles.freeURL(in: downloads, name: AttachmentFiles.safeName(attachment.filename))
        do {
            try FileManager.default.copyItem(at: u, to: target)
            NSWorkspace.shared.activateFileViewerSelecting([target])
        } catch {
            // Without the Downloads permission the sandbox says no: ask where instead.
            await saveAs()
        }
    }

    private func saveAs() async {
        guard let u = await file() else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = attachment.filename
        guard panel.runModal() == .OK, let target = panel.url else { return }
        do {
            if FileManager.default.fileExists(atPath: target.path) { try FileManager.default.removeItem(at: target) }
            try FileManager.default.copyItem(at: u, to: target)
        } catch { model.errorMessage = "Couldn't save: \(error.localizedDescription)" }
    }
}

/// "Drop to attach" over the writing window while files are dragged over it.
struct DropToAttachOverlay: View {
    var body: some View {
        RoundedRectangle(cornerRadius: 10)
            .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 2, dash: [6, 4]))
            .background(Color.accentColor.opacity(0.06), in: RoundedRectangle(cornerRadius: 10))
            .overlay(Label("Drop to attach", systemImage: "paperclip").font(.headline).foregroundStyle(Color.accentColor))
            .padding(6)
            .allowsHitTesting(false)
    }
}
