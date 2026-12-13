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
    @ObservedObject private var shortcuts = KeyboardShortcutStore.shared
    @State private var columns: NavigationSplitViewVisibility = .all
    @State private var sidebarAutoHidden = false   // we folded it for space (not you)
    @State private var windowWidth: CGFloat = 1200
    @State private var storeProblem: String?       // saved data couldn't be opened (see PilotStore)
    @State private var searchOpen = false          // the search box is active
    @State private var tipsHidden = false          // you closed the tips (or searched) this time
    @AppStorage("showSearchTips") private var showSearchTips = true
    @AppStorage(PilotLook.key) private var classic = false
    @State private var commandBar = false
    @State private var toolbarOverlap: CGFloat = 0

    /// The search tips card shows while the search box is active, until you press Return or Hide.
    private var showTipsCard: Bool {
        showSearchTips && !tipsHidden && !focus.isOpen && (searchOpen || !model.searchText.isEmpty) && model.searchResults == nil
    }

    private var current: SidebarItem { sidebar ?? .mail }

    var body: some View {
        @Bindable var model = model
        NavigationSplitView(columnVisibility: $columns) {
            Sidebar(selection: $sidebar, toolbarOverlap: toolbarOverlap)
                .disabled(focus.isOpen)   // so keys like Space can't act on hidden mail while you focus
                .navigationSplitViewColumnWidth(min: 200, ideal: 240, max: 360)
        } detail: {
            detail
                .id(current)   // build each area fresh, so switching back always works
                .disabled(focus.isOpen)
        }
        // Single toolbar overlap measurement for the whole window (both columns).
        // The split view's background sees the actual window, so its contentLayoutRect
        // correctly reflects the toolbar height.
        .background(ToolbarOverlapReader { overlap in
            if toolbarOverlap != overlap { toolbarOverlap = overlap }
        })
        // Narrow window: fold the sidebar away rather than squish everything; bring it back when there's room.
        // (4.4.1) The width is only passed on in 40-point steps, and after the current layout pass has
        // finished. Passing every pixel rebuilt the toolbar continuously while you dragged, and folding the
        // sidebar in the middle of a layout pass could make the window lay itself out again and again.
        .onGeometryChange(for: CGFloat.self) { ($0.size.width / 40).rounded(.down) * 40 } action: { w in
            DispatchQueue.main.async { applyWidth(w) }
        }
        .onChange(of: columns) { if columns == .all { sidebarAutoHidden = false } }
        // A customizable toolbar (4.4): right-click it → Customize Toolbar… to add, remove or reorder buttons.
        // When the window is too narrow, macOS tucks the buttons that don't fit into a » menu at the end.
        // Keyboard shortcuts live in the hidden buttons below, so they work even for buttons you remove.
        .toolbar(id: "pilotMain") {
            // (4.8.4) Every item stays in the toolbar all the time: items that came and went upset macOS's
            // saved toolbar layout ("autosavesConfiguration … after initial items were loaded").
            ToolbarItem(id: "mailView", placement: .principal) {
                if current.area == .mail {
                    MailViewPill()
                } else {
                    Color.clear.frame(width: 1, height: 1)
                }
            }
            .customizationBehavior(.disabled)
            // Only shows while something's happening, so it can't be removed by accident.
            ToolbarItem(id: "timer") { TimerPill() }
                .customizationBehavior(.disabled)
            ToolbarItem(id: "outbox") { OutboxButton() }
                .customizationBehavior(.disabled)
            ToolbarItem(id: "focus") {
                if Features.shared.isShown(.focus) {      // (8.0) can be hidden in Settings → Features
                    Button { toggleFocus() } label: { Label("Focus", systemImage: "scope") }
                        .help("Focus mode (⇧⌘F): just one thing at a time")
                } else {
                    Color.clear.frame(width: 1, height: 1)
                }
            }
            ToolbarItem(id: "checkMail") {
                Button {
                    let refreshAll = NSEvent.modifierFlags.contains(.option)
                    Task { refreshAll ? await model.refresh() : await model.checkMail() }
                } label: {
                    if (model.isCheckingMail || model.isLoading) && classic {
                        ProgressView().controlSize(.small)
                    } else {
                        // Modern: the icon breathes while mail is being checked.
                        Label("Check Mail", systemImage: "arrow.clockwise")
                            .pilotBusy(model.isCheckingMail || model.isLoading)
                    }
                }
                .help(lastCheckedText + " · Click or ⌘R to check mail · Option-click or ⇧⌘R to refresh everything")
            }
            ToolbarItem(id: "attachments") {
                Button { openAttachmentHub() } label: { Label("Attachments", systemImage: "paperclip") }
                    .help("Attachment Hub (⌘⇧A): browse all attachments")
            }
            ToolbarItem(id: "newMessage") {
                Button { newMessage() } label: { Label("New Message", systemImage: "square.and.pencil") }
                    .help("New message (⌘N)")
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
            if old.isEmpty && !new.isEmpty && model.searchResults == nil && !model.quietSearchText { tipsHidden = false }
        }
        .overlay(alignment: .topTrailing) {
            if showTipsCard {
                SearchTipsCard(close: { tipsHidden = true }, runSaved: { s in
                    sidebar = .mail
                    tipsHidden = true
                    Task { await model.runSaved(s) }
                })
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
        .onChange(of: model.showMailRequest) { sidebar = .mail }          // (7.7)
        .onChange(of: MailKeys.shared.searchRequest) { searchOpen = true }    // (7.9) the / key
        // (8.0) Notice what you use, for Settings → Features. A hidden tab you were on goes back to the Inbox.
        .onChange(of: model.mailFilter, initial: true) { _, f in
            if let feature = PilotFeature.forTab(f) { Features.shared.used(feature) }
        }
        .onChange(of: current.area) { _, a in if a == .routines { Features.shared.used(.routines) } }
        .onChange(of: Features.shared.hidden) {
            if !MailFilter.visible.contains(model.mailFilter) { model.mailFilter = .inbox }
            if current.area == .routines && !Features.shared.isShown(.routines) { sidebar = .mail }
        }
        .sheet(isPresented: Bindable(MailKeys.shared).showSheet) { MailKeysSheet() }   // (7.9) ? and ⌘/
        .sheet(isPresented: Bindable(WeeklyReview.shared).isOpen) { WeeklyReviewView().environment(model) }   // (8.1)
        .onChange(of: routines.showPage) { if routines.showPage { sidebar = .routines; routines.showPage = false } }
        .onChange(of: sidebar) {
            if case .folder = current {} else { model.closeFolder() }
        }
        .background {
            // Live-updating customizable keyboard shortcuts (Settings → Keyboard → Customize ⌘+Key Shortcuts)
            Group {
                Button("") { sidebar = .mail }
                    .customKeyboardShortcut("go.mail", store: shortcuts)
                Button("") { sidebar = .todos }
                    .customKeyboardShortcut("go.todos", store: shortcuts)
                Button("") { sidebar = .calendar }
                    .customKeyboardShortcut("go.calendar", store: shortcuts)
                Button("") { sidebar = .routines }
                    .customKeyboardShortcut("go.routines", store: shortcuts)
                Button("") { searchOpen = true }
                    .customKeyboardShortcut("search", store: shortcuts)
                Button("") { withPilotAnimation { commandBar.toggle() } }
                    .customKeyboardShortcut("commandBar", store: shortcuts)
                    .onChange(of: commandBar) { model.commandBarOpen = commandBar }
                // The toolbar buttons' shortcuts (here so they keep working if you remove a button).
                Button("") { toggleFocus() }
                    .customKeyboardShortcut("focus", store: shortcuts)
                Button("") { Task { await model.checkMail() } }
                    .customKeyboardShortcut("checkMail", store: shortcuts)
                Button("") { Task { await model.refresh() } }
                    .customKeyboardShortcut("refresh", store: shortcuts)
                Button("") { model.clearCompleted() }
                    .customKeyboardShortcut("clearCompleted", store: shortcuts)
                    .disabled(model.completedToClear == 0)
                Button("") { newItem() }
                    .customKeyboardShortcut("compose", store: shortcuts)
                Button("") { MailKeys.shared.showSheet = true }
                    .customKeyboardShortcut("shortcutsHelp", store: shortcuts)
                Button("") { openAttachmentHub() }
                    .customKeyboardShortcut("attachments", store: shortcuts)
            }
            .opacity(0)
            .allowsHitTesting(false)
        }
        .safeAreaInset(edge: .bottom) {
            VStack(spacing: 0) {
            OutboxBar()
            SnoozeBar()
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
        .overlay(alignment: .bottom) {
            UndoToastBar()
                .animation(.snappy, value: UndoHistory.shared.toast?.id)
        }
        .onAppear { UndoCenter.setup(); model.start(context: context); DayRhythm.shared.start(); storeProblem = PilotStore.problem }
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
        // "Block time on your calendar" (4.8.1): shown here, by the window, instead of by a to-do row.
        .sheet(item: Binding(get: { model.blockRequest }, set: { model.blockRequest = $0 })) { r in
            BlockTimeSheet(todo: r.todo, day: r.day, model: model).environment(model)
        }
    }

    @ViewBuilder private var detail: some View {
        switch current {
        case .mail: MailView()
        case .todos: TodoDashboard(projectID: nil, tagID: nil, toolbarOverlap: toolbarOverlap)
        case .calendar: CascadeView()
        case .routines: RoutinesView()
        case .archive: TodoDashboard(projectID: nil, tagID: nil, toolbarOverlap: toolbarOverlap)
        case .project(let id): TodoDashboard(projectID: id, tagID: nil, toolbarOverlap: toolbarOverlap)
        case .tag(let id): TodoDashboard(projectID: nil, tagID: id, toolbarOverlap: toolbarOverlap)
        case .folder(let id):
            if let f = (MailFolder.unified + model.folders.values.flatMap({ $0 })).first(where: { $0.id == id }) {
                MailView().task(id: id) { await model.openFolder(f) }
            } else {
                ContentUnavailableView("Folder not found", systemImage: "folder.badge.questionmark")
            }
        }
    }


    private func applyWidth(_ w: CGFloat) {
        if windowWidth != w { windowWidth = w }
        let needed: CGFloat = current.area == .mail ? 240 + MailView.listMin + MailView.threadMin + 20 : 240 + 520
        if w < needed, columns != .detailOnly {
            columns = .detailOnly
            sidebarAutoHidden = true
        } else if w >= needed + 80, sidebarAutoHidden {
            columns = .all
            sidebarAutoHidden = false
        }
    }

    private func toggleFocus() {
        Features.shared.used(.focus)                      // (8.0)
        PilotFocus.shared.isOpen ? PilotFocus.shared.close() : PilotFocus.shared.open(current == .mail ? .email : .todo)
    }

    /// (7.7) ⌘N: a new to-do on the To-dos pages, a new event on the Calendar, otherwise a new email.
    private func newItem() {
        switch current.area {
        case .todos: model.newTodoRequest = true
        case .calendar: model.newEventRequest = true
        default: newMessage()
        }
    }

    private func newMessage() {
        openWindow(value: ComposeDraft.new(from: model.includedAccounts.first?.email ?? model.accounts.first?.email ?? ""))
    }

    private func openAttachmentHub() {
        openWindow(id: "attachmentHub")
    }

    /// How much of the toolbar is left for the mail tabs: the window minus everything else up there
    /// (window buttons, area switcher, the buttons on the right and the search box). Rough but on the
    /// safe side, so the tabs shrink before they can run into the buttons.
    private var tabRoom: CGFloat {
        var used: CGFloat = 400                            // window buttons, sidebar button, title, area switcher
        used += 7 * 40                                     // Focus, Check Mail, Clear, Refresh, New, ?, to-do panel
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
    var runSaved: (SavedSearch) -> Void
    private var saved = SavedSearches.shared

    init(close: @escaping () -> Void, runSaved: @escaping (SavedSearch) -> Void) {
        self.close = close
        self.runSaved = runSaved
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Your saved searches first (4.5.1): one click runs one.
            if !saved.all.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Saved searches").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    ScrollView {
                        VStack(alignment: .leading, spacing: 2) {
                            ForEach(saved.all) { s in
                                SavedSearchTipRow(search: s) { runSaved(s) }
                            }
                        }
                    }
                    .frame(maxHeight: 150)
                    .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal).padding(.top, 10).padding(.bottom, 8)
                Divider()
            }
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
    let toolbarOverlap: CGFloat
    @State private var newProject = ""
    @State private var newTag = ""                 // (7.9)
    @AppStorage("expandedFolderAccounts") private var expandedRaw = ""
    @State private var showAddIMAP = false

    /// Rows are plain buttons (not list selection), so they always respond, whatever view is showing.
    var body: some View {
        @Bindable var model = model
        let ix = model.listIndex()
        let snoozeCount = SnoozeManager.shared.snoozed.count
        List {
            // Triage smart views at the top of the sidebar.
            Section("Triage") {
                ForEach(MailFilter.triageViews) { f in
                    let count = f == .inbox ? unreadInbox : (model.count(f, index: ix) + (f == .upcoming ? snoozeCount : 0))
                    smartViewRow(f, count: count)
                }
            }

            // Calm Mail smart views cleanly separated below Triage.
            if !MailFilter.calmViews.isEmpty {
                Section("Calm Mail") {
                    ForEach(MailFilter.calmViews) { f in
                        smartViewRow(f, count: model.count(f, index: ix))
                    }
                }
            }

            // Plan: top-level access to To-dos, Calendar, and Routines (also reachable via ⌘2–⌘4).
            Section("Plan") {
                let openTodos = model.liveTodos.filter { !$0.done }.count
                row(.todos) {
                    HStack(spacing: 6) {
                        Label("To-dos", systemImage: "checklist")
                        Spacer(minLength: 4)
                        if openTodos > 0 {
                            Text(openTodos > 99 ? "99+" : "\(openTodos)")
                                .font(.caption.monospacedDigit().weight(.medium))
                                .foregroundStyle(selection == .todos ? Color.accentColor : Color.secondary)
                                .pilotRollingNumber(openTodos)
                        }
                    }
                }
                .help("To-dos (⌘2)")
                row(.calendar) { Label("Calendar", systemImage: "calendar") }
                    .help("Calendar (⌘3)")
                if Features.shared.isShown(.routines) {
                    row(.routines) { Label("Routines", systemImage: "repeat.circle") }
                        .help("Routines (⌘4)")
                }
            }

            // Folders: Sent / Deleted Items for every account at once, then one row per account.
            Section("Folders") {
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

            // (7.9) Always here, with a box to make a new tag on the spot, like Projects.
            Section("Tags") {
                ForEach(model.tags) { t in
                    row(.tag(t.id)) {
                        Label { Text(t.name) } icon: { Image(systemName: "tag.fill").foregroundStyle(Color(hex: t.colorHex)) }
                    }
                }
                TextField("New tag…", text: $newTag)
                    .textFieldStyle(.plain)
                    .onSubmit {
                        let n = newTag.trimmingCharacters(in: .whitespaces)
                        if !n.isEmpty { model.createTag(n, colorHex: pilotPalette[(model.tags.count + 3) % pilotPalette.count]) }
                        newTag = ""
                    }
            }

            // Drafts (4.6): messages you started and haven't sent. Only shows when there are some.
            if !DraftStore.shared.drafts.isEmpty {
                Section("Drafts (\(DraftStore.shared.drafts.count))") {
                    DraftRows()
                }
            }

            // Saved searches (4.5): only once you've saved one.
            if !SavedSearches.shared.all.isEmpty {
                Section("Saved Searches") {
                    SavedSearchRows(selection: $selection)
                }
            }

            // (8.0) Which accounts show in the unified Inbox is in Settings → Accounts now. Adding an account
            // only shows here while there are none yet.
            if model.accounts.isEmpty {
                Section("Accounts") {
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
        }
        .listStyle(.sidebar)
        // Sidebar List naturally respects the window's safe area (includes title bar).
        // Only the detail's custom header needs the toolbar-only adjustment.
        // (5.5) Checking mail: each account, what its server said, then the downloads. Goes away when all is well.
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 0) { AwayReminder(); MailCheckPanel() }        // (7.3) automatic reply reminder
        }
        .onAppear { BackgroundMode.shared.cameBack() }
        .sheet(isPresented: $showAddIMAP) { AddIMAPAccountSheet() }
    }

    private var unreadInbox: Int {
        let included = Set(model.includedAccounts.map(\.email))
        return model.inboxThreads.filter { $0.unread && included.contains($0.account) }.count
    }

    private func smartViewRow(_ f: MailFilter, count: Int) -> some View {
        let on = selection == .mail && model.mailFilter == f && model.searchResults == nil
        return Button {
            model.clearSearch()
            model.closeFolder()
            withPilotAnimation { model.mailFilter = f }
            selection = .mail
        } label: {
            HStack(spacing: 6) {
                Label(f.displayTitle, systemImage: f.icon)
                    .lineLimit(1)
                Spacer(minLength: 4)
                if count > 0 {
                    Text(count > 99 ? "99+" : "\(count)")
                        .font(.caption.monospacedDigit().weight(.medium))
                        .foregroundStyle(on ? Color.accentColor : Color.secondary)
                        .pilotRollingNumber(count)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.vertical, 2).padding(.horizontal, 6)
        .background(on ? Color.accentColor.opacity(0.18) : .clear, in: RoundedRectangle(cornerRadius: 6))
        .listRowInsets(EdgeInsets(top: 0, leading: 4, bottom: 0, trailing: 4))
        .help(f.helpText)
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
