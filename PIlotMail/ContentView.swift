import SwiftUI
import SwiftData

enum SidebarItem: Hashable {
    case mail, todos, calendar, archive, routines, project(String), tag(String), folder(String)

    /// Which of the three main areas this belongs to (for the switcher at the top of the window).
    var area: AppMode {
        switch self {
        case .mail, .folder: return .mail
        case .calendar: return .calendar
        case .routines: return .routines
        default: return .todos
        }
    }
}

struct ContentView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.modelContext) private var context
    @Environment(\.openWindow) private var openWindow
    @State private var sidebar: SidebarItem? = .mail
    @State private var showSearchHelp = false
    @State private var focus = PilotFocus.shared
    @State private var rhythm = DayRhythm.shared
    @State private var routines = RoutineStore.shared
    @State private var columns: NavigationSplitViewVisibility = .all
    @State private var sidebarAutoHidden = false   // we folded it for space (not you)
    @State private var windowWidth: CGFloat = 1200
    @State private var storeProblem: String?       // saved data couldn't be opened (see PilotStore)
    @State private var searchOpen = false          // the search box is active
    @State private var tipsHidden = false          // you closed the tips (or searched) this time
    @AppStorage("showSearchTips") private var showSearchTips = true
    @AppStorage(PilotLook.key) private var classic = false
    @State private var commandBar = false

    /// The search tips card shows while the search box is active, until you press Return or Hide.
    private var showTipsCard: Bool {
        showSearchTips && !tipsHidden && !focus.isOpen && (searchOpen || !model.searchText.isEmpty) && model.searchResults == nil
    }

    private var current: SidebarItem { sidebar ?? .mail }

    var body: some View {
        @Bindable var model = model
        NavigationSplitView(columnVisibility: $columns) {
            Sidebar(selection: $sidebar)
                .disabled(focus.isOpen)   // so keys like Space can't act on hidden mail while you focus
                .navigationSplitViewColumnWidth(min: 200, ideal: 240, max: 360)
        } detail: {
            detail
                .id(current)   // build each area fresh, so switching back always works
                .disabled(focus.isOpen)
        }
        // Narrow window: fold the sidebar away rather than squish everything; bring it back when there's room.
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { w in
            windowWidth = w
            let needed: CGFloat = current.area == .mail ? 240 + MailView.listMin + MailView.threadMin + 20 : 240 + 520
            if w < needed, columns != .detailOnly {
                columns = .detailOnly
                sidebarAutoHidden = true
            } else if w >= needed + 60, sidebarAutoHidden {
                columns = .all
                sidebarAutoHidden = false
            }
        }
        .onChange(of: columns) { if columns == .all { sidebarAutoHidden = false } }
        .toolbar {
            ToolbarItem(placement: .navigation) {
                // Always-visible switcher between the main areas (Modern: the highlight slides, like the mail tabs).
                AreaSwitcher(area: Binding(
                    get: { current.area },
                    set: { area in
                        switch area {
                        case .mail: sidebar = .mail
                        case .todos: sidebar = .todos
                        case .calendar: sidebar = .calendar
                        case .routines: sidebar = .routines
                        }
                    }))
                .help("Switch between Mail (⌘1), To-dos (⌘2), Calendar (⌘3) and Routines (⌘4)")
            }
            if current == .mail {
                ToolbarItem(placement: .principal) {
                    MailTabBar(available: tabRoom)
                        .disabled(model.searchResults != nil)
                }
            }
            ToolbarItemGroup(placement: .primaryAction) {
                TimerPill()
                Button { PilotFocus.shared.isOpen ? PilotFocus.shared.close() : PilotFocus.shared.open(current == .mail ? .email : .todo) } label: {
                    Label("Focus", systemImage: "scope")
                }
                .keyboardShortcut("f", modifiers: [.command, .shift])
                .help("Focus mode (⇧⌘F): just one thing at a time")
                OutboxButton()
                Button { Task { await model.checkMail() } } label: {
                    if (model.isCheckingMail || model.isLoading) && classic {
                        ProgressView().controlSize(.small)
                    } else {
                        // Modern: the tray itself breathes while mail is being checked.
                        Label("Check Mail", systemImage: "tray.and.arrow.down")
                            .pilotBusy(model.isCheckingMail || model.isLoading)
                    }
                }
                .labelStyle(SwitchableLabelStyle(titled: checkMailTitled))
                .keyboardShortcut("r", modifiers: [.command])
                .help(lastCheckedText + " · ⌘R checks mail, ⇧⌘R refreshes everything")
                Button { model.clearCompleted() } label: { Label("Clear Completed", systemImage: "checkmark.circle.badge.xmark") }
                    .disabled(model.completedToClear == 0)
                    .keyboardShortcut("k", modifiers: [.command, .option])
                    .help("Clear Completed (⌥⌘K): moves crossed-out items to the Completed tab in To-dos, where you can restore them")
                Button { Task { await model.refresh() } } label: { Label("Refresh everything", systemImage: "arrow.clockwise") }
                    .keyboardShortcut("r", modifiers: [.command, .shift])
                Button { openWindow(value: ComposeDraft.new(from: model.includedAccounts.first?.email ?? model.accounts.first?.email ?? "")) } label: {
                    Label("New Message", systemImage: "square.and.pencil")
                }
                .keyboardShortcut("n", modifiers: [.command])
                if current.area == .mail {
                    Button { showSearchHelp.toggle() } label: { Label("Search help", systemImage: "questionmark.circle") }
                        .popover(isPresented: $showSearchHelp) { SearchHelp() }
                }
            }
        }
        .searchable(text: $model.searchText, isPresented: $searchOpen, placement: .toolbar, prompt: "Search mail")   // (AND, OR, NOT and the rest are on the tips card)
        .onSubmit(of: .search) {
            sidebar = .mail
            tipsHidden = true                    // out of the way so you can see the results
            Task { await model.runSearch() }
        }
        .onChange(of: searchOpen) { if searchOpen { tipsHidden = false } }
        .onChange(of: model.searchText) { old, new in
            if new.isEmpty { model.clearSearch() }
            if old.isEmpty && !new.isEmpty && model.searchResults == nil { tipsHidden = false }
        }
        .overlay(alignment: .topTrailing) {
            if showTipsCard {
                SearchTipsCard { tipsHidden = true }
                    .padding(.top, 6).padding(.trailing, 10)
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .animation(.easeOut(duration: 0.15), value: showTipsCard)
        // ⌘K: the command bar, floating near the top of the window over a soft dimmed backdrop.
        .overlay {
            if commandBar {
                ZStack(alignment: .top) {
                    Color.black.opacity(0.12)
                        .ignoresSafeArea()
                        .onTapGesture { withPilotAnimation { commandBar = false } }
                    CommandBar(isPresented: $commandBar, sidebar: $sidebar)
                        .padding(.top, 70)
                        .transition(.opacity.combined(with: .scale(scale: 0.97, anchor: .top)))
                }
                .transition(.opacity)
            }
        }
        .onChange(of: model.focusConversation) { if model.focusConversation != nil { sidebar = .mail } }
        .onChange(of: routines.showPage) { if routines.showPage { sidebar = .routines; routines.showPage = false } }
        .onChange(of: sidebar) {
            if case .folder = current {} else { model.closeFolder() }
        }
        .background {
            // Keyboard shortcuts for the switcher.
            Group {
                Button("") { sidebar = .mail }.keyboardShortcut("1", modifiers: .command)
                Button("") { sidebar = .todos }.keyboardShortcut("2", modifiers: .command)
                Button("") { sidebar = .calendar }.keyboardShortcut("3", modifiers: .command)
                Button("") { sidebar = .routines }.keyboardShortcut("4", modifiers: .command)
                Button("") { searchOpen = true }.keyboardShortcut("f", modifiers: .command)   // ⌘F: search
                Button("") { withPilotAnimation { commandBar.toggle() } }.keyboardShortcut("k", modifiers: .command)   // ⌘K: command bar
                    .onChange(of: commandBar) { model.commandBarOpen = commandBar }
            }
            .opacity(0)
            .allowsHitTesting(false)
        }
        .safeAreaInset(edge: .bottom) {
            VStack(spacing: 0) {
            OutboxBar()
            if let err = model.errorMessage {
                HStack {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    Text(err).font(.caption).lineLimit(3).textSelection(.enabled)
                    Spacer()
                    Button("Dismiss") { model.errorMessage = nil }
                }
                .padding(8)
                .background(.bar)
            }
            }
        }
        .onAppear { model.start(context: context); DayRhythm.shared.start(); storeProblem = PilotStore.problem }
        .alert("Your saved to-dos couldn't be opened", isPresented: Binding(get: { storeProblem != nil }, set: { if !$0 { storeProblem = nil } })) {
            Button("OK") { storeProblem = nil }
        } message: { Text(storeProblem ?? "") }
        .sheet(item: Binding(get: { rhythm.active }, set: { rhythm.active = $0 })) { kind in
            CheckInSheet(kind: kind).environment(model)
        }
        .overlay {
            if focus.isOpen {
                FocusView()
                    .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: focus.isOpen)
        .sheet(isPresented: Binding(get: { focus.askResumeFor != nil && focus.finishedStretch == nil },
                                    set: { if !$0 { focus.askResumeFor = nil } })) {
            if let t = model.todo(id: focus.askResumeFor) { ResumeNoteSheet(todo: t) }
        }
        .sheet(item: Binding(get: { focus.finishedStretch }, set: { focus.finishedStretch = $0 })) { r in
            StretchDoneSheet(record: r)
        }
        .sheet(isPresented: Binding(get: { model.askDownloadFor != nil }, set: { if !$0 { model.askDownloadFor = nil } })) {
            if let email = model.askDownloadFor { DownloadChoiceSheet(email: email) }
        }
    }

    @ViewBuilder private var detail: some View {
        switch current {
        case .mail: MailView()
        case .todos: TodoDashboard(projectID: nil, tagID: nil)
        case .calendar: CascadeView()
        case .routines: RoutinesView()
        case .archive: TodoDashboard(projectID: nil, tagID: nil)
        case .project(let id): TodoDashboard(projectID: id, tagID: nil)
        case .tag(let id): TodoDashboard(projectID: nil, tagID: id)
        case .folder(let id):
            if let f = (MailFolder.unified + model.folders.values.flatMap({ $0 })).first(where: { $0.id == id }) {
                MailView().task(id: id) { await model.openFolder(f) }
            } else {
                ContentUnavailableView("Folder not found", systemImage: "folder.badge.questionmark")
            }
        }
    }


    /// Check Mail shows its name only when the window is wide enough to spare it.
    private var checkMailTitled: Bool { windowWidth >= 1500 }

    /// How much of the toolbar is left for the mail tabs: the window minus everything else up there
    /// (window buttons, area switcher, the buttons on the right and the search box). Rough but on the
    /// safe side, so the tabs shrink before they can run into the buttons.
    private var tabRoom: CGFloat {
        var used: CGFloat = 400                            // window buttons, sidebar button, title, area switcher
        used += 7 * 40                                     // Focus, Check Mail, Clear, Refresh, New, ?, to-do panel
        if checkMailTitled { used += 90 }                  // "Check Mail" written out
        if focus.isActive || focus.phase.isBreak { used += 100 }   // the running timer
        if !Outgoing.shared.outbox.isEmpty { used += 120 } // "Outbox (n)"
        used += 250                                        // search box
        used += 40                                         // breathing room
        return max(0, windowWidth - used)
    }
    private var lastCheckedText: String {
        guard let d = model.lastChecked else { return "Not checked yet" }
        return "Last checked \(d.formatted(date: .omitted, time: .shortened))"
    }
}

/// What search understands. Shown from the ? button, and as a card under the search box while you search.
/// With `insert`, the filters are buttons that add themselves to the search box.
struct SearchHelp: View {
    var insert: ((String) -> Void)? = nil
    private let filters = ["from:", "to:", "subject:", "has:attachment", "is:unread", "label:", "after:2026/01/31", "before:", "larger:5M"]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Search all your mail").font(.headline)
            Group {
                Text("**AND**  both words (also just a space)")
                Text("**OR**  either word")
                Text("**NOT**  leave out (or put **-** in front)")
                Text("**( )**  group things")
                Text("**\"exact phrase\"**")
            }
            Divider()
            Text(insert == nil ? "Gmail filters work too:" : "Gmail filters work too (click one to add it):").font(.subheadline.bold())
            if let insert {
                WrapLayout(spacing: 5) {
                    ForEach(filters, id: \.self) { f in
                        Button(f) { insert(f) }
                            .buttonStyle(.plain)
                            .font(.caption.monospaced())
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(.quaternary, in: RoundedRectangle(cornerRadius: 4))
                            .focusable(false)       // clicking one keeps you typing in the search box
                    }
                }
            } else {
                Text(filters.joined(separator: "  ")).font(.caption.monospaced())
            }
            Divider()
            Text("Example").font(.subheadline.bold())
            Text("(invoice OR receipt) AND from:acme NOT newsletter").font(.caption.monospaced())
            Text("Press Return to search. Clear the box to go back.").font(.caption).foregroundStyle(.secondary)
        }
        .padding()
        .frame(width: 380, alignment: .leading)
    }
}

/// The search reference that appears under the search box while you search. It's part of the window
/// (not a separate popup), so it never takes the cursor away from what you're typing.
struct SearchTipsCard: View {
    @Environment(AppModel.self) private var model
    @AppStorage("showSearchTips") private var showTips = true
    var close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SearchHelp { filter in
                let t = model.searchText
                model.searchText = t.isEmpty || t.hasSuffix(" ") ? t + filter : t + " " + filter
            }
            Divider()
            HStack {
                Toggle("Show these tips when I search", isOn: $showTips)
                    .toggleStyle(.checkbox).font(.caption).focusable(false)
                Spacer()
                Button("Hide", action: close).controlSize(.small).focusable(false)
            }
            .padding(.horizontal).padding(.vertical, 8)
        }
        .frame(width: 380)
        .pilotFloating(in: RoundedRectangle(cornerRadius: 14))
    }
}

// MARK: - Sidebar

struct Sidebar: View {
    @Environment(AppModel.self) private var model
    @Binding var selection: SidebarItem?
    @State private var newProject = ""
    @AppStorage("expandedFolderAccounts") private var expandedRaw = ""
    @State private var showAddIMAP = false

    /// Rows are plain buttons (not list selection), so they always respond, whatever view is showing.
    var body: some View {
        @Bindable var model = model
        List {
            Section("Projects") {
                ForEach(model.projects.filter { !$0.archived }) { p in
                    row(.project(p.id)) {
                        Label { Text(p.name) } icon: { Image(systemName: "folder.fill").foregroundStyle(Color(hex: p.colorHex)) }
                            .badge(model.liveTodos.filter { !$0.done && $0.projectID == p.id }.count)
                    }
                    .contextMenu { Button("Delete project", role: .destructive) { model.deleteProject(p) } }
                }
                TextField("New project…", text: $newProject)
                    .textFieldStyle(.plain)
                    .onSubmit {
                        let n = newProject.trimmingCharacters(in: .whitespaces)
                        if !n.isEmpty { model.createProject(n, colorHex: pilotPalette[model.projects.count % pilotPalette.count]) }
                        newProject = ""
                    }
            }

            if !model.tags.isEmpty {
                Section("Tags") {
                    ForEach(model.tags) { t in
                        row(.tag(t.id)) {
                            Label { Text(t.name) } icon: { Image(systemName: "tag.fill").foregroundStyle(Color(hex: t.colorHex)) }
                        }
                    }
                }
            }

            // Folders: Inbox / Sent / Deleted Items for every account at once, then one row per account.
            Section("Folders") {
                let inboxOn = selection == .mail && model.mailFilter == .inbox && model.searchResults == nil
                Button {
                    model.clearSearch()
                    model.mailFilter = .inbox
                    selection = .mail
                } label: {
                    Label("Inbox", systemImage: "tray.2")
                        .badge(unreadInbox)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.vertical, 2).padding(.horizontal, 6)
                .background(inboxOn ? Color.accentColor.opacity(0.22) : .clear, in: RoundedRectangle(cornerRadius: 6))
                .listRowInsets(EdgeInsets(top: 0, leading: 4, bottom: 0, trailing: 4))
                .help("Your unified inbox, across every account in the unified view")
                ForEach(MailFolder.unified) { f in
                    row(.folder(f.id)) { Label(f.name, systemImage: f.icon) }
                        .help("\(f.name) from every account in the unified view")
                }
                Divider().padding(.vertical, 2)
                ForEach(model.accounts) { a in
                    let open = expanded(a.email)
                    Button {
                        open.wrappedValue.toggle()
                        if open.wrappedValue && (model.folders[a.email]?.count ?? 0) <= model.defaultFolders(a.email).count {
                            Task { await model.loadFolders(a.email) }
                        }
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "chevron.right")
                                .font(.caption.bold())
                                .rotationEffect(.degrees(open.wrappedValue ? 90 : 0))
                                .foregroundStyle(.secondary)
                                .frame(width: 12)
                            Circle().fill(Color(hex: a.colorHex)).frame(width: 8, height: 8)
                            Text(a.email).lineLimit(1).truncationMode(.middle)
                            Spacer(minLength: 0)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    if open.wrappedValue {
                        ForEach(model.folders[a.email] ?? model.defaultFolders(a.email)) { f in
                            row(.folder(f.id)) {
                                Label(f.name, systemImage: f.icon)
                                    .padding(.leading, 18 + CGFloat(f.depth) * 12)
                                    .help(f.path)
                            }
                        }
                        if let err = model.folderErrors[a.email] {
                            HStack {
                                Text("Labels didn't load: \(err)").font(.caption2).foregroundStyle(.orange).lineLimit(2)
                                Button("Retry") { Task { await model.loadFolders(a.email) } }.controlSize(.mini)
                            }
                            .padding(.leading, 18)
                        }
                    }
                }
            }

            Section("Accounts in unified view") {
                ForEach($model.accounts) { $a in
                    Toggle(isOn: $a.includeInUnified) {
                        HStack(spacing: 6) {
                            Circle().fill(Color(hex: a.colorHex)).frame(width: 8, height: 8)
                            Text(a.email).lineLimit(1).truncationMode(.middle)
                        }
                    }
                    .toggleStyle(.checkbox)
                }
                Button { Task { await model.addAccount() } } label: {
                    Label("Add Google account…", systemImage: "person.crop.circle.badge.plus")
                }
                .buttonStyle(.borderless)
                Button { showAddIMAP = true } label: {
                    Label("Add iCloud account…", systemImage: "icloud")
                }
                .buttonStyle(.borderless)
            }
        }
        .listStyle(.sidebar)
        .sheet(isPresented: $showAddIMAP) { AddIMAPAccountSheet() }
    }

    private var unreadInbox: Int {
        let included = Set(model.includedAccounts.map(\.email))
        return model.inboxThreads.filter { $0.unread && included.contains($0.account) }.count
    }

    /// A sidebar row that highlights when it's the current view.
    private func row<Content: View>(_ item: SidebarItem, @ViewBuilder _ content: () -> Content) -> some View {
        Button { selection = item } label: {
            content()
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.vertical, 2)
        .padding(.horizontal, 6)
        .background(selection == item ? Color.accentColor.opacity(0.22) : .clear, in: RoundedRectangle(cornerRadius: 6))
        .listRowInsets(EdgeInsets(top: 0, leading: 4, bottom: 0, trailing: 4))
    }

    /// Remembers which accounts' folder lists are open (saved between launches).
    private func expanded(_ email: String) -> Binding<Bool> {
        Binding(
            get: { expandedRaw.split(separator: "\n").map(String.init).contains(email) },
            set: { open in
                var set = Set(expandedRaw.split(separator: "\n").map(String.init))
                if open { set.insert(email) } else { set.remove(email) }
                expandedRaw = set.sorted().joined(separator: "\n")
            })
    }
}

/// A label that shows its name, or just its icon (for toolbar buttons that switch with the window width).
struct SwitchableLabelStyle: LabelStyle {
    var titled: Bool
    func makeBody(configuration: Configuration) -> some View {
        if titled {
            HStack(spacing: 4) { configuration.icon; configuration.title }
        } else {
            configuration.icon
        }
    }
}
