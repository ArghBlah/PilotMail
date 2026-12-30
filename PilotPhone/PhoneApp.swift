import SwiftUI
import SwiftData

// MARK: - The iPhone app (iPhone 1.0 – 4.1)

@main
struct PilotPhoneApp: App {
    @UIApplicationDelegateAdaptor(PhoneAppDelegate.self) private var appDelegate
    @State private var model = PhoneModel()
    @Environment(\.scenePhase) private var phase

    var body: some Scene {
        WindowGroup {
            PhoneRoot()
                .environment(model)
                .modelContainer(PhoneStore.container)      // (3.0) your to-dos, tags and projects
                .onAppear {
                    PhoneSync.shared.start()               // (3.0) does nothing until you turn sync on
                    PhoneOutgoing.shared.start(model: model)
                    PhoneSnooze.shared.start(model: model)
                }
        }
        .onChange(of: phase) { _, now in
            switch now {
            case .active:
                Task { await model.refresh() }
                Task { await PhoneExpiry.scheduleReminders() }
                PhoneSync.shared.cameBack()               // (3.0)
                PhoneOutgoing.shared.wake()
            case .background:
                model.flushPending()          // a waiting archive or delete goes through before iOS pauses the app
                model.flushSend()             // (2.0) and a message waiting its Undo Send seconds
                PhoneSync.shared.leaving()    // (3.0) and your to-do changes
            default:
                break
            }
        }
    }
}

/// The welcome screen until there's an account, then four tabs: Inbox, Today, Calendar (4.2), To-dos.
struct PhoneRoot: View {
    @Environment(PhoneModel.self) private var model
    @AppStorage("phoneTab") private var tab = "inbox"
    @State private var notifTodo: TodoItem?
    @State private var deepLinkThread: MailThread?
    @State private var missingTodoAlert = false
    @State private var showRenewSettings = false

    var body: some View {
        if model.accounts.isEmpty {
            PhoneWelcome()
        } else {
            TabView(selection: $tab) {
                PhoneInbox()
                    .tabItem { Label("Inbox", systemImage: "tray") }
                    .tag("inbox")
                PhoneTodayView()
                    .tabItem { Label("Today", systemImage: "sun.max") }
                    .tag("today")
                PhoneCalendarView()                                   // (4.2)
                    .tabItem { Label("Calendar", systemImage: "calendar") }
                    .tag("calendar")
                PhoneTodoListView()
                    .tabItem { Label("To-dos", systemImage: "checklist") }
                    .tag("todos")
            }
            // (4.3) A file shared to Pilot Mail, or a pilotmail:// deep link from PilotMap (10.5).
            .onOpenURL { url in
                if url.scheme?.lowercased() == "pilotmail",
                   let comps = URLComponents(url: url, resolvingAgainstBaseURL: false) {
                    let items = comps.queryItems ?? []
                    switch comps.host?.lowercased() {
                    case "open-email":
                        tab = "inbox"
                        let key = items.first(where: { $0.name == "key" })?.value ?? ""
                        let subject = items.first(where: { $0.name == "subject" })?.value ?? ""
                        let all = model.inbox + model.setAsideThreads + model.sentThreads
                        if let match = all.first(where: {
                            (!key.isEmpty && ($0.id == key || $0.threadID == key)) ||
                            (!subject.isEmpty && $0.subject.localizedCaseInsensitiveContains(subject))
                        }) {
                            deepLinkThread = match
                        }
                    case "open-todo":
                        tab = "todos"
                        if let rawID = items.first(where: { $0.name == "id" })?.value,
                           let item = PhoneTodos.shared.live.first(where: { $0.id == rawID }) {
                            notifTodo = item
                        }
                    case "open-calendar":
                        tab = "calendar"
                    default:
                        break
                    }
                    return
                }
                tab = "inbox"
                model.composeWithFile(url)
            }
            .overlay(alignment: .bottom) {
                if model.pending == nil {
                    PhoneUndoToast()
                        .padding(.bottom, 56)
                        .animation(.snappy, value: UndoHistory.shared.toast?.id)
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .pilotShakeToUndo)) { _ in
                if model.pending != nil {
                    model.undo()
                } else if !UndoHistory.shared.entries.isEmpty {
                    Task { await UndoHistory.shared.undo() }
                }
            }
            .onChange(of: PhoneNotificationRouter.shared.pending) { _, target in
                guard let target else { return }
                PhoneNotificationRouter.shared.pending = nil
                switch target {
                case .todo(let id):
                    tab = "todos"
                    if let item = PhoneTodos.shared.live.first(where: { $0.id == id }) {
                        notifTodo = item
                    } else {
                        missingTodoAlert = true
                    }
                case .renew:
                    showRenewSettings = true
                }
            }
            .sheet(item: $notifTodo) { item in
                PhoneTodoEditor(edit: .edit(item))
            }
            .sheet(item: $deepLinkThread) { thread in
                NavigationStack {
                    PhoneThreadView(thread: thread)
                        .toolbar {
                            ToolbarItem(placement: .cancellationAction) {
                                Button("Close") { deepLinkThread = nil }
                            }
                        }
                }
            }
            .sheet(isPresented: $showRenewSettings) {
                PhoneSettings()
            }
            .alert("That to-do was deleted.", isPresented: $missingTodoAlert) {
                if !UndoHistory.shared.entries.isEmpty {
                    Button("Undo") { Task { await UndoHistory.shared.undo() } }
                }
                Button("OK", role: .cancel) {}
            }
            .background {
                // External keyboard shortcuts (iPad / hardware keyboard parity with Mac).
                Group {
                    Button("") { tab = "inbox" }.keyboardShortcut("1", modifiers: .command)
                    Button("") { tab = "today" }.keyboardShortcut("2", modifiers: .command)
                    Button("") { tab = "calendar" }.keyboardShortcut("3", modifiers: .command)
                    Button("") { tab = "todos" }.keyboardShortcut("4", modifiers: .command)
                    Button("") {
                        if model.pending != nil { model.undo() }
                        else if !UndoHistory.shared.entries.isEmpty { Task { await UndoHistory.shared.undo() } }
                    }.keyboardShortcut("z", modifiers: .command)
                }
                .opacity(0)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
        }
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
    // (4.0) Search
    @State private var query = ""
    @State private var results: [MailThread] = []
    @State private var searchedFor = ""
    @State private var searching = false
    @State private var searchProblems: [String] = []
    // (4.1) Inbox · Screener · Newsletters · Receipts
    @AppStorage("phoneMailTab") private var tab: PhoneMailTab = .inbox

    var body: some View {
        @Bindable var model = model
        NavigationStack {
            List {
                if query.trimmingCharacters(in: .whitespaces).isEmpty {
                    inboxSections
                } else {
                    PhoneSearchSections(query: query, results: searchedFor == query ? results : nil,
                                        searching: searching, problems: searchProblems) { runSearch() }
                }
            }
            .listStyle(.plain)
            .searchable(text: $query, prompt: "Search all mail")
            .onSubmit(of: .search) { runSearch() }
            .overlay {
                if query.isEmpty && tab == .inbox && model.calmInbox.isEmpty && model.drafts.isEmpty && !model.isLoading {
                    ContentUnavailableView("All caught up", systemImage: "checkmark.circle",
                                           description: Text("Nothing in your Inbox. Pull down to check again."))
                }
            }
            .refreshable { await model.refresh() }
            .navigationTitle(query.isEmpty ? tab.title : "Search")
            .navigationDestination(for: MailThread.self) { PhoneThreadView(thread: $0) }
            .navigationDestination(for: PhoneRoute.self) { $0.view }          // (4.0) Mailboxes and folders
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    HStack {
                        NavigationLink(value: PhoneRoute.mailboxes) { Image(systemName: "folder") }
                            .accessibilityLabel("Mailboxes")
                        if model.isLoading { ProgressView() }
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    PhoneOutboxButton()
                }
                ToolbarItem(placement: .topBarTrailing) {
                    PhoneSnoozeButton()
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button { showSettings = true } label: { Image(systemName: "gearshape") }
                        .accessibilityLabel("Settings")
                }
            }
            .contentMargins(.bottom, 80, for: .scrollContent)      // (4.6) room so the button never covers the last item
            .overlay(alignment: .bottomTrailing) {      // (4.6)
                PhoneNewButton(title: "New Message", systemImage: "square.and.pencil") { model.composeNew() }
                    .keyboardShortcut("n", modifiers: .command)
            }
            .sheet(isPresented: $showSettings) { PhoneSettings() }
            .task(id: model.lastChecked) {
                // (4.1) Check your Gmail Sent mail for people the Screener is holding, a few at a time.
                let calm = PhoneCalm.shared
                guard calm.screenerOn else { return }
                let sentTo = model.sentToAddresses
                await calm.checkSent(model.inbox.filter { calm.isWaiting($0, sentTo: sentTo) }, model: model)
            }
            .task {
                // While the Inbox is on screen, poll every 2 minutes normally, or every 5 minutes in Low Power Mode / low battery.
                while !Task.isCancelled {
                    let interval = PhonePowerState.pollIntervalSeconds
                    try? await Task.sleep(for: .seconds(interval), tolerance: .seconds(15))
                    if Task.isCancelled { break }
                    await model.refresh()
                }
            }
        }
        // Undo / status bars sit over everything, so they show inside a conversation too.
        .safeAreaInset(edge: .bottom) {
            if PhoneOutgoing.shared.justQueued != nil {
                PhoneOutboxBar()
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            } else if PhoneSnooze.shared.justSnoozed != nil {
                PhoneSnoozeBar()
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            } else if let d = model.pendingSend {
                PhoneUndoBar(text: d.subject.isEmpty ? "Sending…" : "Sending “\(d.subject)”…") { model.undoSend() }
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            } else if let p = model.pending {
                PhoneUndoBar(text: p.kind.done) { model.undo() }
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .sheet(item: $model.composing) { request in
            PhoneCompose(request: request, isSavedDraft: model.drafts.contains { $0.id == request.draft.id })
        }
    }

    /// The Inbox itself: renew reminder, problems, the tabs (4.1), drafts, then your conversations.
    @ViewBuilder private var inboxSections: some View {
        let calm = PhoneCalm.shared
        let sentTo = model.sentToAddresses
        let shown = model.calmInbox
        let screened = calm.screenerOn ? calm.screener(model.inbox, sentTo: sentTo) : []
        let current = (tab == .screener && !calm.screenerOn) ? PhoneMailTab.inbox : tab
        if PhoneExpiryBannerState.shared.shouldShow {
            Section { PhoneRenewBanner() }
        }
        if !PhoneQuietTimesStatus.shared.awayAccounts.isEmpty {
            Section { PhoneAwayBanner { showSettings = true } }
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
        // (4.1+) Inbox · Set Aside · Waiting On · Screener · Newsletters · Receipts
        Section {
            PhoneTabChips(
                tab: $tab,
                counts: [
                    .notes: model.noteThreads.count,
                    .setAside: model.setAsideThreads.count,
                    .waiting: calm.waiting.count,
                    .screener: screened.count
                ],
                showScreener: calm.screenerOn
            )
            .listRowInsets(EdgeInsets())
            .listRowSeparator(.hidden)
        }
        switch current {
        case .inbox:
            let held = calm.heldCount(model.inbox)
            if held > 0 {
                Section { PhoneDeliveryBanner(count: held) { withAnimation { calm.deliverNow() }; model.updateBadge() } }
            }
            if calm.screenerOn && !screened.isEmpty {
                Section {
                    Button { withAnimation { tab = .screener } } label: {
                        Label(screened.count == 1 ? "1 new sender is waiting for a yes or no" : "\(screened.count) new senders are waiting for a yes or no",
                              systemImage: PhoneMailTab.screener.icon)
                            .font(.subheadline)
                            .foregroundStyle(.orange)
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
                ForEach(shown) { t in inboxRow(t) }
            } header: {
                if !model.drafts.isEmpty { Text("Inbox") }
            } footer: {
                if let d = model.lastChecked {
                    Text("Checked at \(d.formatted(date: .omitted, time: .shortened)). Pull down to check again.")
                        .frame(maxWidth: .infinity)
                }
            }
        case .notes:
            let notes = model.noteThreads
            if notes.isEmpty && PhoneNotes.shared.log.isEmpty {
                Section {
                    Text("Emails you send yourself (from eriksr@gmail.com or erik@sebellin-ross.com) appear here. Start one with “to do” or “calendar” to create a to-do or event automatically.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            } else {
                if !notes.isEmpty {
                    Section("Notes") {
                        ForEach(notes) { t in inboxRow(t) }
                    }
                }
                if !PhoneNotes.shared.log.isEmpty {
                    Section("Recently turned into…") {
                        ForEach(PhoneNotes.shared.log.prefix(10)) { entry in
                            HStack(spacing: 10) {
                                Image(systemName: entry.kind == "calendar" ? "calendar" : "checkmark.circle.fill")
                                    .foregroundStyle(entry.kind == "calendar" ? .orange : .green)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(entry.subject).font(.subheadline)
                                    Text(entry.summary).font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                Text(entry.date, style: .relative).font(.caption2).foregroundStyle(.tertiary)
                            }
                        }
                    }
                }
            }
        case .setAside:
            if model.setAsideThreads.isEmpty {
                Section {
                    Text("Nothing set aside. Use Set Aside in a conversation's menu or long-press a row to tuck things here without a date.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            } else {
                Section {
                    ForEach(model.setAsideThreads) { t in
                        NavigationLink(value: t) { PhoneThreadRow(thread: t) }
                            .modifier(PhoneMailSwipes(thread: t, inInbox: false))
                            .contextMenu { PhoneCalmMenu(thread: t) }
                    }
                }
            }
        case .waiting:
            let groups = calm.waitingGroups(pool: model.inbox + model.setAsideThreads + model.sentThreads)
            if groups.isEmpty {
                Section {
                    Text("Not waiting on any replies. Tap the hourglass in Compose or choose “Wait for Reply” on a conversation to track it here.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            ForEach(groups, id: \.title) { g in
                Section(g.title) {
                    ForEach(g.items, id: \.thread.id) { item in
                        NavigationLink(value: item.thread) {
                            VStack(alignment: .leading, spacing: 4) {
                                PhoneThreadRow(thread: item.thread)
                                HStack(spacing: 6) {
                                    if let r = item.info.repliedAt {
                                        Label("Replied \(r.formatted(.relative(presentation: .named)))", systemImage: "checkmark.bubble.fill")
                                            .font(.caption2).foregroundStyle(.green)
                                    } else {
                                        Label("Waiting \(item.info.daysWaiting == 0 ? "today" : "\(item.info.daysWaiting)d")", systemImage: "hourglass")
                                            .font(.caption2).foregroundStyle(item.info.isOverdue ? .orange : .secondary)
                                    }
                                }
                                .padding(.leading, 19)
                            }
                        }
                        .swipeActions(edge: .trailing) {
                            Button("Stop Waiting", role: .destructive) { calm.stopWaiting(item.thread.id) }
                        }
                    }
                }
            }
        case .screener:
            if screened.isEmpty {
                Section {
                    Text("No new senders waiting. When someone writes to you for the first time, they wait here until you let them in or keep them out.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            ForEach(screened) { g in
                Section {
                    ForEach(g.threads) { t in inboxRow(t) }
                } header: {
                    PhoneScreenerHeader(group: g)
                }
            }
        case .newsletters:
            let groups = calm.newsletters(model.inbox)
            if groups.isEmpty {
                Section {
                    Text("No newsletters. Mail with an unsubscribe link collects here, grouped by sender.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            ForEach(groups) { g in
                Section(g.title) {
                    ForEach(g.threads) { t in inboxRow(t) }
                }
            }
        case .receipts:
            let groups = calm.receipts(model.inbox)
            if groups.isEmpty {
                Section {
                    Text("No receipts. Order confirmations, receipts, deliveries and bookings collect here, by month.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            ForEach(groups) { g in
                Section(g.title) {
                    ForEach(g.threads) { t in inboxRow(t) }
                }
            }
        }
    }

    /// One conversation, with its swipes and (4.1) long-press choices.
    private func inboxRow(_ t: MailThread) -> some View {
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
            .contextMenu { PhoneCalmMenu(thread: t) }
    }

    /// (4.0) Searches every account's mail on the server.
    private func runSearch() {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return }
        searching = true
        Task {
            let r = await model.searchAll(q)
            if query.trimmingCharacters(in: .whitespaces) == q {
                results = r.found
                searchProblems = r.problems
                searchedFor = query
            }
            searching = false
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
        HStack(alignment: .top, spacing: 9) {
            Circle()
                .fill(thread.unread ? Color.accentColor : Color.clear)
                .frame(width: 8, height: 8)
                .padding(.top, 6)
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(thread.from.isEmpty ? thread.fromAddress : thread.from)
                        .font(.body.weight(thread.unread ? .semibold : .regular))
                        .lineLimit(1)
                    if thread.messageCount > 1 {
                        Text("\(thread.messageCount)")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6).padding(.vertical, 1)
                            .background(Color.secondary.opacity(0.14), in: Capsule())
                    }
                    Spacer(minLength: 4)
                    if model.accounts.count > 1 {
                        Circle().fill(model.color(thread.account)).frame(width: 6, height: 6)
                    }
                    Text(Self.when(thread.date)).font(.caption).foregroundStyle(.secondary)
                }
                Text(thread.subject)
                    .font(.subheadline.weight(thread.unread ? .medium : .regular))
                    .lineLimit(1)
                if !thread.snippet.isEmpty {
                    Text(thread.snippet).font(.footnote).foregroundStyle(.secondary).lineLimit(2)
                }
                PhoneSpamChip(thread: thread)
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

/// Compact, dismissible renewal notice when the 7-day free-team install is nearly up.
struct PhoneRenewBanner: View {
    @State private var showHow = false

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "clock.badge.exclamationmark")
                .foregroundStyle(PhoneExpiry.isFinalHours ? .red : .orange)
            Text(PhoneExpiry.soonTitle)
                .font(.subheadline.weight(.medium))
                .lineLimit(1)
                .minimumScaleFactor(0.85)
            Spacer(minLength: 4)
            Button("How") { showHow = true }
                .font(.caption.weight(.medium))
                .buttonStyle(.borderless)
            Button {
                withAnimation { PhoneExpiryBannerState.shared.dismiss() }
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("Dismiss renewal notice")
        }
        .alert("Renewing Pilot Mail", isPresented: $showHow) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Plug your iPhone into your Mac, open the project in Xcode, choose your iPhone and press Run. Your accounts and settings stay.")
        }
    }
}

/// (4.6) The round "new" button in the bottom-right corner, just above the tabs: in reach of your thumb.
/// (A bottom toolbar can't be used: iOS hides it on screens that have a tab bar, so 4.4's buttons never showed.)
struct PhoneNewButton: View {
    let title: String
    var systemImage = "plus"
    var disabled = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.title2.weight(.semibold))
                .foregroundStyle(.white)
                .frame(width: 54, height: 54)
                .background(Circle().fill(disabled ? AnyShapeStyle(Color.gray) : AnyShapeStyle(Color.accentColor.gradient)))
                .shadow(color: .black.opacity(0.2), radius: 8, y: 4)
        }
        .disabled(disabled)
        .padding(.trailing, 20)
        .padding(.bottom, 16)
        .accessibilityLabel(title)
    }
}
