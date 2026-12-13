import Foundation
import SwiftUI

/// The download-range choices.
enum DownloadRange: Int, CaseIterable, Identifiable {
    case none = -1, d30 = 30, d60 = 60, d90 = 90, d120 = 120, all = 0
    var id: Int { rawValue }
    var label: String {
        switch self {
        case .none: return "Just what I open"
        case .d30: return "Last 30 days"
        case .d60: return "Last 60 days"
        case .d90: return "Last 90 days"
        case .d120: return "Last 120 days"
        case .all: return "All mail"
        }
    }
    var days: Int? { self == .none ? nil : rawValue }
    init(days: Int?) { self = days.flatMap { DownloadRange(rawValue: $0) } ?? .none }
}

/// Downloads a range of mail onto this Mac so it opens instantly.
/// Conversations already saved are skipped, so running it again only fetches what's missing.
@MainActor
@Observable
final class MailDownloader {
    static let shared = MailDownloader()

    struct Progress {
        var found = 0
        var saved = 0
        var skipped = 0
        var failed = 0          // (8.6) conversations that couldn't be downloaded
        var finished = false
        var cancelled = false
        var error: String?
        var listing = true
    }

    var progress: [String: Progress] = [:]       // per account
    private var tasks: [String: Task<Void, Never>] = [:]
    private var runIDs: [String: UUID] = [:]     // (8.6) which run is the current one, per account

    func isRunning(_ email: String) -> Bool { tasks[email] != nil }

    func start(_ email: String, range: DownloadRange, model: AppModel) {
        guard let days = range.days, let svc = model.mail(email), tasks[email] == nil else { return }
        UserDefaults.standard.set(true, forKey: "hasMailDownloads")
        progress[email] = Progress()
        let since = days > 0 ? Calendar.current.date(byAdding: .day, value: -days, to: Date()) : nil
        let id = UUID()
        runIDs[email] = id
        tasks[email] = Task { [weak self] in
            await self?.run(email: email, since: since, service: svc)
            // (8.6) Only the current run clears its handle: a stopped run finishing late leaves a newer one alone.
            if self?.runIDs[email] == id {
                self?.tasks[email] = nil
                self?.runIDs[email] = nil
            }
        }
    }

    func cancel(_ email: String) {
        tasks[email]?.cancel()
        tasks[email] = nil
        runIDs[email] = nil
        progress[email]?.cancelled = true
    }

    /// (8.6) Stops and forgets an account's download (the account was removed).
    func forget(_ email: String) {
        cancel(email)
        progress[email] = nil
    }

    private func run(email: String, since: Date?, service: MailService) async {
        let span = PilotPerf.begin("Download mail"); defer { PilotPerf.end(span) }
        // 1. Find every conversation in the range.
        var ids: [String] = []
        do {
            if let imap = service as? IMAPService {
                ids = try await imap.allThreadIDs(since: since)
                progress[email]?.found = ids.count
            } else if let gmail = service as? GmailAPI {
                var query = ""
                if let since {
                    let f = DateFormatter(); f.dateFormat = "yyyy/MM/dd"
                    query = "after:\(f.string(from: since))"
                }
                var token: String?
                repeat {
                    if Task.isCancelled { return }
                    let page = try await gmail.threadIDs(query: query, pageToken: token)
                    ids += page.ids
                    token = page.next
                    progress[email]?.found = ids.count
                } while token != nil
            }
        } catch {
            progress[email]?.error = error.localizedDescription
            return
        }
        progress[email]?.listing = false

        // 2. Save the ones we don't have yet (up to 3 concurrent fetches for faster offline caching while staying gentle).
        let pending = ids.filter { id in
            let key = "\(email)|\(id)"
            if MessageCache.exists(key) {
                progress[email]?.skipped += 1
                return false
            }
            return true
        }
        let maxConcurrent = 3
        await withTaskGroup(of: (id: String, msgs: [MailMessage]?).self) { group in
            var index = 0
            func enqueueNext() {
                guard index < pending.count, !Task.isCancelled else { return }
                let id = pending[index]
                index += 1
                group.addTask {
                    let msgs = try? await service.messages(threadID: id)
                    return (id, msgs)
                }
            }
            for _ in 0..<min(maxConcurrent, pending.count) { enqueueNext() }
            for await result in group {
                if Task.isCancelled { group.cancelAll(); return }
                if let msgs = result.msgs {
                    MessageCache.save("\(email)|\(result.id)", msgs)
                    progress[email]?.saved += 1
                } else {
                    progress[email]?.failed += 1
                    try? await Task.sleep(for: .seconds(1), tolerance: .seconds(0.3))
                }
                try? await Task.sleep(for: .milliseconds(60), tolerance: .milliseconds(25))
                enqueueNext()
            }
        }
        progress[email]?.finished = true
    }
}

/// Shown right after adding an account.
struct DownloadChoiceSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let email: String
    @State private var range: DownloadRange = .d30

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("How much mail should Pilot Mail keep on this Mac?").font(.title3.bold())
            Text(email).foregroundStyle(.secondary)
            Picker("", selection: $range) {
                ForEach(DownloadRange.allCases) { Text($0.label).tag($0) }
            }
            .pickerStyle(.radioGroup)
            .labelsHidden()
            Text("Saved mail opens instantly. Downloading runs in the background, and you can change this later in Settings → Accounts. “All mail” can take a while and use several GB for a large mailbox.")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Not now") { dismiss() }
                Button("Start") {
                    if let i = model.accounts.firstIndex(where: { $0.email == email }) {
                        model.accounts[i].downloadDays = range.days
                    }
                    MailDownloader.shared.start(email, range: range, model: model)
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .disabled(range == .none)
            }
        }
        .padding(24)
        .frame(width: 440)
    }
}

/// The per-account download controls in Settings → Accounts.
struct AccountDownloadRow: View {
    @Environment(AppModel.self) private var model
    let email: String
    let downloader = MailDownloader.shared

    var body: some View {
        let current = DownloadRange(days: model.account(email)?.downloadDays)
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Picker("Keep on this Mac", selection: Binding(
                    get: { current },
                    set: { new in
                        if let i = model.accounts.firstIndex(where: { $0.email == email }) { model.accounts[i].downloadDays = new.days }
                    })) {
                    ForEach(DownloadRange.allCases) { Text($0.label).tag($0) }
                }
                .frame(maxWidth: 300)
                if downloader.isRunning(email) {
                    Button("Stop") { downloader.cancel(email) }
                } else {
                    Button("Download now") { downloader.start(email, range: current, model: model) }
                        .disabled(current == .none)
                        .help("Fetches everything in this range that isn't saved yet. Already-saved mail is skipped.")
                }
            }
            if let p = downloader.progress[email] {
                if let e = p.error {
                    Text("Couldn't finish: \(e)").font(.caption).foregroundStyle(.orange)
                } else if p.listing && !p.cancelled {
                    Text("Finding conversations… \(p.found)").font(.caption).foregroundStyle(.secondary)
                } else {
                    let done = p.saved + p.skipped + p.failed
                    ProgressView(value: Double(done), total: Double(max(p.found, 1)))
                    Text(p.finished ? "Done: \(p.saved) downloaded, \(p.skipped) were already saved."
                         : p.cancelled ? "Stopped at \(done) of \(p.found)."
                         : "\(done) of \(p.found) (\(p.skipped) already saved)")
                        .font(.caption).foregroundStyle(.secondary)
                    // (8.6) Says so when some couldn't be saved, instead of a plain "Done".
                    if p.failed > 0 {
                        Text(p.finished ? "\(p.failed) couldn't be downloaded. Click Download now to try those again."
                             : "\(p.failed) couldn't be downloaded so far.")
                            .font(.caption).foregroundStyle(.orange)
                    }
                }
            }
        }
    }
}
