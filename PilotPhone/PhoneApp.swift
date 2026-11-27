import SwiftUI

// MARK: - The iPhone app (iPhone 1.0, 2.0)

@main
struct PilotPhoneApp: App {
    @State private var model = PhoneModel()
    @Environment(\.scenePhase) private var phase

    var body: some Scene {
        WindowGroup {
            PhoneRoot()
                .environment(model)
        }
        .onChange(of: phase) { _, now in
            switch now {
            case .active:
                Task { await model.refresh() }
                Task { await PhoneExpiry.scheduleReminders() }
            case .background:
                model.flushPending()          // a waiting archive or delete goes through before iOS pauses the app
                model.flushSend()             // (2.0) and a message waiting its Undo Send seconds
            default:
                break
            }
        }
    }
}

/// The welcome screen until there's an account, then the Inbox.
struct PhoneRoot: View {
    @Environment(PhoneModel.self) private var model

    var body: some View {
        if model.accounts.isEmpty { PhoneWelcome() } else { PhoneInbox() }
    }
}

// MARK: - Welcome

struct PhoneWelcome: View {
    @Environment(PhoneModel.self) private var model
    @State private var addingICloud = false
    @State private var working = false
    @State private var error: String?

    var body: some View {
        VStack(spacing: 18) {
            Spacer()
            Image(systemName: "paperplane.circle.fill")
                .font(.system(size: 72))
                .foregroundStyle(Color.accentColor)
            Text("Pilot Mail").font(.largeTitle.bold())
            Text("Your calm inbox, in your pocket. Add an account to start. Your Mac's accounts aren't shared with your iPhone, so each one is added here once.")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
            Spacer()
            Button {
                working = true
                Task { error = await model.addGoogle(); working = false }
            } label: {
                Text("Add Gmail or Google Workspace").frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(working)
            Button { addingICloud = true } label: {
                Text("Add iCloud Mail").frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .controlSize(.large)
            .disabled(working)
            if let error {
                Text(error).font(.footnote).foregroundStyle(.red).multilineTextAlignment(.center)
            }
        }
        .padding(24)
        .sheet(isPresented: $addingICloud) { PhoneAddICloud() }
    }
}

// MARK: - Inbox

struct PhoneInbox: View {
    @Environment(PhoneModel.self) private var model
    @State private var showSettings = false

    var body: some View {
        @Bindable var model = model
        NavigationStack {
            List {
                if PhoneExpiry.isSoon {
                    Section { PhoneRenewBanner() }
                }
                if let p = model.problem {
                    Section {
                        HStack(alignment: .top) {
                            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                            Text(p).font(.footnote)
                            Spacer(minLength: 4)
                            Button { model.problem = nil } label: { Image(systemName: "xmark") }
                                .buttonStyle(.borderless)
                                .accessibilityLabel("Dismiss")
                        }
                    }
                }
                if !model.accountProblems.isEmpty {
                    Section {
                        Button { showSettings = true } label: {
                            Label(model.accountProblems.count == 1 ? "1 account couldn't be checked" : "\(model.accountProblems.count) accounts couldn't be checked",
                                  systemImage: "exclamationmark.circle")
                                .font(.footnote)
                        }
                    }
                }
                if !model.drafts.isEmpty {
                    // (2.0) Drafts, and messages that didn't send.
                    Section("Drafts") {
                        ForEach(model.drafts) { d in
                            Button { model.compose(d) } label: { PhoneDraftRow(draft: d) }
                                .buttonStyle(.plain)
                                .swipeActions(edge: .trailing) {
                                    Button(role: .destructive) { model.deleteDraft(d) } label: { Label("Delete", systemImage: "trash") }
                                }
                        }
                    }
                }
                Section {
                    ForEach(model.inbox) { t in
                        NavigationLink(value: t) { PhoneThreadRow(thread: t) }
                            .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                                Button { model.archive(t) } label: { Label("Archive", systemImage: "archivebox") }
                                    .tint(.green)
                                Button(role: .destructive) { model.trash(t) } label: { Label("Delete", systemImage: "trash") }
                            }
                            .swipeActions(edge: .leading, allowsFullSwipe: true) {
                                Button { model.setUnread(t, !t.unread) } label: {
                                    Label(t.unread ? "Read" : "Unread", systemImage: t.unread ? "envelope.open" : "envelope.badge")
                                }
                                .tint(.blue)
                            }
                    }
                } header: {
                    if !model.drafts.isEmpty { Text("Inbox") }
                } footer: {
                    if let d = model.lastChecked {
                        Text("Checked at \(d.formatted(date: .omitted, time: .shortened)). Pull down to check again.")
                            .frame(maxWidth: .infinity)
                    }
                }
            }
            .listStyle(.plain)
            .overlay {
                if model.inbox.isEmpty && model.drafts.isEmpty && !model.isLoading {
                    ContentUnavailableView("All caught up", systemImage: "checkmark.circle",
                                           description: Text("Nothing in your Inbox. Pull down to check again."))
                }
            }
            .refreshable { await model.refresh() }
            .navigationTitle("Inbox")
            .navigationDestination(for: MailThread.self) { PhoneThreadView(thread: $0) }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    if model.isLoading { ProgressView() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button { showSettings = true } label: { Image(systemName: "gearshape") }
                        .accessibilityLabel("Settings")
                }
                ToolbarItemGroup(placement: .bottomBar) {
                    Spacer()
                    Button { model.composeNew() } label: { Image(systemName: "square.and.pencil") }
                        .accessibilityLabel("New Message")
                }
            }
            .sheet(isPresented: $showSettings) { PhoneSettings() }
            .task {
                // While the Inbox is on screen, check every 2 minutes (iOS pauses this in the background).
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(120))
                    if Task.isCancelled { break }
                    await model.refresh()
                }
            }
        }
        // Undo bars sit over everything, so they show inside a conversation too.
        .safeAreaInset(edge: .bottom) {
            if let d = model.pendingSend {
                PhoneUndoBar(text: d.subject.isEmpty ? "Sending…" : "Sending “\(d.subject)”…") { model.undoSend() }
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            } else if let p = model.pending {
                PhoneUndoBar(text: p.kind == .archive ? "Archived" : "Deleted") { model.undo() }
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .sheet(item: $model.composing) { request in
            PhoneCompose(request: request, isSavedDraft: model.drafts.contains { $0.id == request.draft.id })
        }
    }
}

/// A draft at the top of the Inbox.
struct PhoneDraftRow: View {
    let draft: PhoneDraft

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: draft.failed == nil ? "doc.text" : "exclamationmark.triangle.fill")
                .foregroundStyle(draft.failed == nil ? Color.secondary : Color.orange)
                .frame(width: 14)
                .padding(.top, 3)
            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    Text(draft.subject.isEmpty ? "(no subject)" : draft.subject).lineLimit(1)
                    Spacer(minLength: 4)
                    Text(PhoneThreadRow.when(draft.savedAt)).font(.caption).foregroundStyle(.secondary)
                }
                Text(draft.failed == nil ? (draft.to.isEmpty ? "No one yet" : "To \(draft.to)") : "Didn't send. Tap to try again.")
                    .font(.subheadline)
                    .foregroundStyle(draft.failed == nil ? Color.secondary : Color.orange)
                    .lineLimit(1)
            }
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

/// One conversation in the list.
struct PhoneThreadRow: View {
    @Environment(PhoneModel.self) private var model
    let thread: MailThread

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Circle()
                .fill(thread.unread ? Color.accentColor : Color.clear)
                .frame(width: 9, height: 9)
                .padding(.top, 6)
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(thread.from.isEmpty ? thread.fromAddress : thread.from)
                        .font(.body.weight(thread.unread ? .semibold : .regular))
                        .lineLimit(1)
                    if thread.messageCount > 1 {
                        Text("\(thread.messageCount)").font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 4)
                    if model.accounts.count > 1 {
                        Circle().fill(model.color(thread.account)).frame(width: 7, height: 7)
                    }
                    Text(Self.when(thread.date)).font(.caption).foregroundStyle(.secondary)
                }
                Text(thread.subject)
                    .font(.subheadline.weight(thread.unread ? .medium : .regular))
                    .lineLimit(1)
                if !thread.snippet.isEmpty {
                    Text(thread.snippet).font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
                }
            }
        }
        .padding(.vertical, 3)
        .accessibilityElement(children: .combine)
        .accessibilityValue(thread.unread ? "Unread" : "")
    }

    /// "3:42 PM", "Yesterday", "Mon", "12 Nov".
    static func when(_ d: Date) -> String {
        let cal = Calendar.current
        if cal.isDateInToday(d) { return d.formatted(date: .omitted, time: .shortened) }
        if cal.isDateInYesterday(d) { return "Yesterday" }
        if let days = cal.dateComponents([.day], from: d, to: Date()).day, days < 7 {
            return d.formatted(.dateTime.weekday(.abbreviated))
        }
        return d.formatted(.dateTime.day().month(.abbreviated))
    }
}

/// "Archived · Undo", for 5 seconds after archiving or deleting.
struct PhoneUndoBar: View {
    let text: String
    let undo: () -> Void

    var body: some View {
        HStack {
            Text(text)
            Spacer()
            Button("Undo", action: undo).bold()
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        .background(.regularMaterial, in: Capsule())
        .padding(.horizontal)
        .padding(.bottom, 8)
    }
}

/// At the top of the Inbox when the 7 days are nearly up.
struct PhoneRenewBanner: View {
    var body: some View {
        Label {
            VStack(alignment: .leading, spacing: 2) {
                Text(PhoneExpiry.soonTitle).font(.subheadline.weight(.semibold))
                Text("Plug your iPhone into your Mac, open the project in Xcode, choose your iPhone and press Run. About a minute.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        } icon: {
            Image(systemName: "clock.badge.exclamationmark").foregroundStyle(.orange)
        }
    }
}
