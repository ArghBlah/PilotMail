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
                // Always-visible switcher between the three main areas.
                Picker("Area", selection: Binding(
                    get: { current.area },
                    set: { area in
                        switch area {
                        case .mail: sidebar = .mail
                        case .todos: sidebar = .todos
                        case .calendar: sidebar = .calendar
                        case .routines: sidebar = .routines
                        }
                    })) {
                    Label("Mail", systemImage: "tray.2").tag(AppMode.mail)
                    Label("To-dos", systemImage: "checklist").tag(AppMode.todos)
                    Label("Calendar", systemImage: "calendar").tag(AppMode.calendar)
                    Label("Routines", systemImage: "repeat.circle").tag(AppMode.routines)
                }
                .pickerStyle(.segmented)
                .labelStyle(.iconOnly)
                .help("Switch between Mail (⌘1), To-dos (⌘2), Calendar (⌘3) and Routines (⌘4)")
            }
            if current == .mail {
                ToolbarItem(placement: .principal) {
                    Picker("View", selection: $model.mailFilter) {
                        ForEach(MailFilter.allCases) { f in
                            let n = model.count(f)
                            Text(n > 0 && f != .inbox ? "\(f.rawValue) \(n)" : f.rawValue).tag(f)
                        }
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 400)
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
                    if model.isCheckingMail || model.isLoading {
                        ProgressView().controlSize(.small)
                    } else {
                        Label("Check Mail", systemImage: "tray.and.arrow.down")
                    }
                }
                .labelStyle(.titleAndIcon)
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
        .searchable(text: $model.searchText, placement: .toolbar, prompt: "Search all mail (AND, OR, NOT)")
        .onSubmit(of: .search) {
            sidebar = .mail
            Task { await model.runSearch() }
        }
        .onChange(of: model.searchText) { if model.searchText.isEmpty { model.clearSearch() } }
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
        .onAppear { model.start(context: context); DayRhythm.shared.start() }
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
            if let f = model.folders.values.flatMap({ $0 }).first(where: { $0.id == id }) {
                MailView().task(id: id) { await model.openFolder(f) }
            } else {
                ContentUnavailableView("Folder not found", systemImage: "folder.badge.questionmark")
            }
        }
    }

    private var lastCheckedText: String {
        guard let d = model.lastChecked else { return "Not checked yet" }
        return "Last checked \(d.formatted(date: .omitted, time: .shortened))"
    }
}

struct SearchHelp: View {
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
            Text("Gmail filters work too:").font(.subheadline.bold())
            Text("from:  to:  subject:  has:attachment  is:unread  label:  after:2026/01/31  before:  larger:5M")
                .font(.caption.monospaced())
            Divider()
            Text("Example").font(.subheadline.bold())
            Text("(invoice OR receipt) AND from:acme NOT newsletter").font(.caption.monospaced())
            Text("Press Return to search. Clear the box to go back.").font(.caption).foregroundStyle(.secondary)
        }
        .padding()
        .frame(width: 380)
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

            // Folders: one row per account. Click it to open or close that account's folders.
            Section("Folders") {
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
