import SwiftUI

// MARK: - Folders and search (iPhone 4.0)
//
// Mailboxes (the folder button at the top left of the Inbox): every account's folders and Gmail labels,
// including Sent, Archive / All Mail, Spam and Trash. Open one to see its newest conversations.
// Move to…: in a conversation, More (⋯) → Move to…, to file it in a folder (it leaves the Inbox, like the Mac).
// Move to Inbox: for anything that's not in the Inbox (also rescues it from Spam or the Trash).
// Search: the search box above the Inbox. Your Inbox matches show straight away; press Search for all your mail.
// Every move waits 5 seconds with Undo, the same as archiving.

/// Places you can go from the Inbox.
enum PhoneRoute: Hashable {
    case mailboxes
    case folder(MailFolder)

    @MainActor @ViewBuilder var view: some View {
        switch self {
        case .mailboxes: PhoneMailboxes()
        case .folder(let f): PhoneFolderView(folder: f)
        }
    }
}

// MARK: Mailboxes

struct PhoneMailboxes: View {
    @Environment(PhoneModel.self) private var model

    var body: some View {
        List {
            ForEach(model.accounts) { a in
                Section {
                    if let list = model.folders[a.email] {
                        ForEach(list) { f in
                            NavigationLink(value: PhoneRoute.folder(f)) {
                                Label(f.name, systemImage: f.icon)
                                    .padding(.leading, CGFloat(f.depth) * 16)
                            }
                        }
                    } else if let p = model.folderProblems[a.email] {
                        Text(p).font(.footnote).foregroundStyle(.orange)
                    } else {
                        ProgressView()
                    }
                } header: {
                    HStack(spacing: 6) {
                        Circle().fill(model.color(a.email)).frame(width: 8, height: 8)
                        Text(a.email).textCase(nil)
                    }
                }
            }
        }
        .navigationTitle("Mailboxes")
        .refreshable { await model.loadFolders(force: true) }
        .task { await model.loadFolders() }
    }
}

// MARK: One folder

struct PhoneFolderView: View {
    @Environment(PhoneModel.self) private var model
    let folder: MailFolder
    @State private var threads: [MailThread] = []
    @State private var loading = false
    @State private var problem: String?
    @State private var limit = 50
    @State private var mightHaveMore = false

    var body: some View {
        List {
            if let problem {
                Text(problem).font(.footnote).foregroundStyle(.orange)
            }
            ForEach(threads.filter { !model.isAway($0) }) { t in
                NavigationLink(value: t) { PhoneThreadRow(thread: t) }
                    .modifier(PhoneMailSwipes(thread: t, inInbox: folder.labelID == "INBOX"))
            }
            if mightHaveMore {
                Button {
                    limit += 50
                    Task { await load() }
                } label: {
                    HStack { Text("Show More"); if loading { Spacer(); ProgressView() } }
                }
                .disabled(loading)
            }
        }
        .listStyle(.plain)
        .overlay {
            if threads.isEmpty && !loading && problem == nil {
                ContentUnavailableView("Nothing here", systemImage: folder.icon)
            } else if threads.isEmpty && loading {
                ProgressView()
            }
        }
        .navigationTitle(folder.name)
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await load() }
        .task { if threads.isEmpty { await load() } }
        .onChange(of: model.pending?.id) { _, now in
            // A move back to here was undone or went through: show the folder as it is now.
            if now == nil { Task { await load() } }
        }
    }

    private func load() async {
        loading = true
        do {
            let list = try await model.threads(in: folder, max: limit)
            threads = list.sorted { $0.date > $1.date }
            mightHaveMore = list.count >= limit
            problem = nil
        } catch {
            problem = "Couldn't open \(folder.name). \(error.localizedDescription)"
        }
        loading = false
    }
}

/// Swipes for a conversation outside the Inbox list: Archive and Delete, and Move to Inbox if it isn't there.
struct PhoneMailSwipes: ViewModifier {
    @Environment(PhoneModel.self) private var model
    let thread: MailThread
    var inInbox: Bool? = nil           // nil = work it out from the conversation

    func body(content: Content) -> some View {
        let here = inInbox ?? thread.labelIDs.contains("INBOX")
        let inTrash = thread.labelIDs.contains("TRASH")
        content
            .swipeActions(edge: .trailing, allowsFullSwipe: !inTrash) {
                if !inTrash {
                    Button(role: .destructive) { model.trash(thread) } label: { Label("Delete", systemImage: "trash") }
                }
                if here {
                    Button { model.archive(thread) } label: { Label("Archive", systemImage: "archivebox") }
                        .tint(.green)
                }
            }
            .swipeActions(edge: .leading, allowsFullSwipe: true) {
                if !here {
                    Button { model.moveToInbox(thread) } label: { Label("Inbox", systemImage: "tray.and.arrow.down") }
                        .tint(.blue)
                }
            }
    }
}

// MARK: Move to…

struct PhoneMoveSheet: View {
    @Environment(PhoneModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let thread: MailThread
    /// Called after a choice, so the conversation can close.
    let moved: () -> Void

    var body: some View {
        NavigationStack {
            List {
                if !thread.labelIDs.contains("INBOX") {
                    Button {
                        model.moveToInbox(thread)
                        dismiss(); moved()
                    } label: { Label("Inbox", systemImage: "tray") }
                }
                if let list = model.folders[thread.account] {
                    let choices = list.filter { f in
                        f.labelID != nil && !["INBOX", "SENT", "DRAFT", "STARRED", "TRASH"].contains(f.labelID!)
                    }
                    if choices.isEmpty {
                        Text("No folders yet. Make them in Gmail or iCloud Mail, or on your Mac.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    ForEach(choices) { f in
                        Button {
                            model.file(thread, into: f)
                            dismiss(); moved()
                        } label: {
                            Label(f.name, systemImage: f.icon)
                                .padding(.leading, CGFloat(f.depth) * 16)
                        }
                    }
                } else if let p = model.folderProblems[thread.account] {
                    Text(p).font(.footnote).foregroundStyle(.orange)
                } else {
                    ProgressView()
                }
            }
            .navigationTitle("Move to…")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            }
            .task { await model.loadFolders() }
        }
        .presentationDetents([.medium, .large])
    }
}

// MARK: Search results

struct PhoneSearchSections: View {
    @Environment(PhoneModel.self) private var model
    let query: String
    /// nil until you press Search for this query.
    let results: [MailThread]?
    let searching: Bool
    let problems: [String]
    let search: () -> Void

    var body: some View {
        let expr = SearchExpr.parse(query)
        let local = model.inbox.filter { t in
            let text = "\(t.from) \(t.fromAddress) \(t.subject) \(t.snippet)"
            return expr?.matches(text) ?? text.localizedCaseInsensitiveContains(query)
        }
        if !local.isEmpty {
            Section("In your Inbox") {
                ForEach(local) { t in
                    NavigationLink(value: t) { PhoneThreadRow(thread: t) }
                        .modifier(PhoneMailSwipes(thread: t, inInbox: true))
                }
            }
        }
        Section {
            if let results {
                let shown = results.filter { r in !model.isAway(r) && !local.contains { $0.id == r.id } }
                if shown.isEmpty && !searching {
                    Text(results.isEmpty ? "Nothing found." : "Nothing more than what's in your Inbox.")
                        .foregroundStyle(.secondary)
                }
                ForEach(shown) { t in
                    NavigationLink(value: t) { PhoneThreadRow(thread: t) }
                        .modifier(PhoneMailSwipes(thread: t))
                }
                ForEach(problems, id: \.self) { p in
                    Text("Couldn't search \(p)").font(.footnote).foregroundStyle(.orange)
                }
            } else {
                Button(action: search) {
                    HStack {
                        Label("Search all mail for “\(query)”", systemImage: "magnifyingglass")
                        if searching { Spacer(); ProgressView() }
                    }
                }
                .disabled(searching)
            }
        } header: {
            Text("All mail")
        } footer: {
            Text("Try from:anna, to:me, has:attachment, is:unread, before:2026/1/1, \"exact words\", or -word to leave one out.")
        }
    }
}
