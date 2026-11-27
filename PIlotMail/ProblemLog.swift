import SwiftUI
import AppKit

// MARK: - Problem log (8.1)
//
// Every problem Pilot Mail shows you (a send that failed, sync trouble, a sign-in that expired, a folder that
// wouldn't load…) is also written down here with the time, so it's still there after the message goes away.
// Settings → Problems lists them and has one Copy button, for pasting into a chat when asking for help.
// Kept on this Mac only: the newest 300, and nothing older than 60 days.

struct ProblemEntry: Codable, Identifiable, Hashable {
    var id = UUID().uuidString
    var at: Date
    var area: String
    var message: String
    /// The same problem again soon after: counted instead of listed twice.
    var repeats = 0
}

@MainActor
@Observable
final class ProblemLog {
    static let shared = ProblemLog()
    private(set) var entries: [ProblemEntry] = []
    /// Problems since you last opened Settings → Problems, for the little number on its page.
    private(set) var unseen = 0

    private static var url: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("PilotMail", isDirectory: true)
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base.appendingPathComponent("problems.json")
    }

    private init() {
        if let data = try? Data(contentsOf: Self.url),
           let list = try? JSONDecoder().decode([ProblemEntry].self, from: data) {
            let cutoff = Date().addingTimeInterval(-60 * 86400)
            entries = list.filter { $0.at > cutoff }
        }
        unseen = UserDefaults.standard.integer(forKey: "problemsUnseen")
    }

    /// Writes a problem down. Empty messages (a problem clearing) are ignored.
    func note(_ area: String, _ message: String?) {
        guard let message = message?.trimmingCharacters(in: .whitespacesAndNewlines), !message.isEmpty else { return }
        // The same thing within 10 minutes: count it rather than filling the list.
        if let i = entries.firstIndex(where: { $0.area == area && $0.message == message }),
           Date().timeIntervalSince(entries[i].at) < 600 {
            entries[i].repeats += 1
            entries[i].at = Date()
        } else {
            entries.insert(ProblemEntry(at: Date(), area: area, message: message), at: 0)
            if entries.count > 300 { entries.removeLast(entries.count - 300) }
            unseen += 1
            UserDefaults.standard.set(unseen, forKey: "problemsUnseen")
        }
        save()
    }

    func markSeen() {
        unseen = 0
        UserDefaults.standard.set(0, forKey: "problemsUnseen")
    }

    func clear() {
        entries = []
        markSeen()
        save()
    }

    private func save() {
        if let data = try? JSONEncoder().encode(entries) { try? data.write(to: Self.url, options: .atomic) }
    }

    /// Everything, as text for a chat or an email: the app and macOS versions first.
    func report(_ list: [ProblemEntry]? = nil) -> String {
        let info = Bundle.main.infoDictionary
        let version = "\(info?["CFBundleShortVersionString"] as? String ?? "?") (\(info?["CFBundleVersion"] as? String ?? "?"))"
        let os = ProcessInfo.processInfo.operatingSystemVersionString
        var lines = ["Pilot Mail problem log", "App \(version) · macOS \(os) · copied \(Date().formatted(date: .abbreviated, time: .shortened))", ""]
        for e in list ?? entries {
            let again = e.repeats > 0 ? " (×\(e.repeats + 1))" : ""
            lines.append("\(e.at.formatted(date: .abbreviated, time: .standard)) · \(e.area)\(again)")
            lines.append("  \(e.message)")
        }
        return lines.joined(separator: "\n")
    }
}

// MARK: - Settings → Problems

struct ProblemsSettings: View {
    @Bindable var log = ProblemLog.shared
    @State private var copied = false
    @State private var confirmClear = false
    @State private var lastDayOnly = false

    private var shown: [ProblemEntry] {
        lastDayOnly ? log.entries.filter { $0.at > Date().addingTimeInterval(-86400) } : log.entries
    }

    var body: some View {
        Form {
            Section {
                HStack {
                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(log.report(shown), forType: .string)
                        copied = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { copied = false }
                    } label: {
                        Label(copied ? "Copied" : "Copy for Help", systemImage: copied ? "checkmark" : "doc.on.doc")
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(shown.isEmpty)
                    Toggle("Last 24 hours only", isOn: $lastDayOnly)
                    Spacer()
                    Button("Clear…", role: .destructive) { confirmClear = true }
                        .disabled(log.entries.isEmpty)
                }
                Text("When something goes wrong, click Copy for Help and paste it into the chat with your question. It includes the app version, macOS version, times and the messages Pilot Mail showed. It can include email addresses and folder names, but never passwords or the contents of your emails.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section(shown.isEmpty ? "No problems" : "\(shown.count) problem\(shown.count == 1 ? "" : "s"), newest first") {
                if shown.isEmpty {
                    Label("Nothing has gone wrong\(lastDayOnly ? " in the last 24 hours" : "").", systemImage: "checkmark.circle")
                        .foregroundStyle(.secondary)
                }
                ForEach(shown) { e in
                    VStack(alignment: .leading, spacing: 3) {
                        HStack {
                            Text(e.area).font(.callout.weight(.semibold))
                            if e.repeats > 0 { Text("×\(e.repeats + 1)").font(.caption).foregroundStyle(.secondary) }
                            Spacer()
                            Text(e.at.formatted(date: .abbreviated, time: .shortened)).font(.caption).foregroundStyle(.secondary)
                        }
                        Text(e.message).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                    .padding(.vertical, 2)
                }
            }
        }
        .formStyle(.grouped)
        .onAppear { log.markSeen() }
        .confirmationDialog("Clear the problem log?", isPresented: $confirmClear) {
            Button("Clear", role: .destructive) { log.clear() }
        } message: {
            Text("This only empties the list. It doesn't change anything else.")
        }
    }
}
