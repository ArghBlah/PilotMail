import SwiftUI
import SwiftData

enum SidebarItem: Hashable {
    case mail, todos, calendar, project(String), tag(String)
}

struct ContentView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.modelContext) private var context
    @Environment(\.openWindow) private var openWindow
    @State private var sidebar: SidebarItem? = .mail
    @State private var showSearchHelp = false

    var body: some View {
        @Bindable var model = model
        NavigationSplitView {
            Sidebar(selection: $sidebar)
                .navigationSplitViewColumnWidth(min: 200, ideal: 230)
        } detail: {
            switch sidebar ?? .mail {
            case .mail: MailView()
            case .todos: TodoDashboard(projectID: nil, tagID: nil)
            case .calendar: CascadeView()
            case .project(let id): TodoDashboard(projectID: id, tagID: nil)
            case .tag(let id): TodoDashboard(projectID: nil, tagID: id)
            }
        }
        .toolbar {
            if sidebar == .mail {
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
                Button { openWindow(value: ComposeDraft.new(from: model.includedAccounts.first?.email ?? model.accounts.first?.email ?? "")) } label: {
                    Label("New Message", systemImage: "square.and.pencil")
                }
                .keyboardShortcut("n", modifiers: [.command])
                Button { Task { await model.refresh() } } label: {
                    if model.isLoading { ProgressView().controlSize(.small) } else { Label("Refresh", systemImage: "arrow.clockwise") }
                }
                .keyboardShortcut("r", modifiers: [.command])
                if sidebar == .mail {
                    Button { showSearchHelp.toggle() } label: { Label("Search help", systemImage: "questionmark.circle") }
                        .popover(isPresented: $showSearchHelp) { SearchHelp() }
                }
            }
        }
        .searchable(text: $model.searchText, placement: .toolbar, prompt: sidebar == .mail ? "Search all mail (AND, OR, NOT)" : "Search")
        .onSubmit(of: .search) {
            if sidebar != .mail { sidebar = .mail }
            Task { await model.runSearch() }
        }
        .onChange(of: model.searchText) { if model.searchText.isEmpty { model.clearSearch() } }
        .onChange(of: model.focusConversation) { if model.focusConversation != nil { sidebar = .mail } }
        .safeAreaInset(edge: .bottom) {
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
        .onAppear { model.start(context: context) }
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

    var body: some View {
        @Bindable var model = model
        List(selection: $selection) {
            Section {
                Label("Mail", systemImage: "tray.2").tag(SidebarItem.mail)
                    .badge(model.count(.inbox))
                Label("To-dos", systemImage: "checklist").tag(SidebarItem.todos)
                    .badge(model.todos.filter { !$0.done }.count)
                Label("Calendar", systemImage: "calendar.day.timeline.left").tag(SidebarItem.calendar)
            }

            Section("Projects") {
                ForEach(model.projects.filter { !$0.archived }) { p in
                    Label { Text(p.name) } icon: { Image(systemName: "folder.fill").foregroundStyle(Color(hex: p.colorHex)) }
                        .badge(model.todos.filter { !$0.done && $0.projectID == p.id }.count)
                        .tag(SidebarItem.project(p.id))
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
                        Label { Text(t.name) } icon: { Image(systemName: "tag.fill").foregroundStyle(Color(hex: t.colorHex)) }
                            .tag(SidebarItem.tag(t.id))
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
            }
        }
        .listStyle(.sidebar)
    }
}
