import SwiftUI

// MARK: - Command bar (⌘K)
//
// Type what you want: an action ("tom" for remind tomorrow, "focus", "waiting"), a conversation or a to-do,
// and press Return. Nothing to remember: everything is listed and filters as you type.

/// One row in the command bar.
struct CommandItem: Identifiable {
    enum Kind: Int { case typed = 0, action, conversation, todo }
    let id: String
    let kind: Kind
    let title: String
    var subtitle: String = ""
    /// Other words people might type for this (they match, but aren't shown).
    var keywords: String = ""
    let icon: String
    var tint: Color = .accentColor
    var shortcut: String = ""
    let run: @MainActor () -> Void
}

struct CommandBar: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings
    @Binding var isPresented: Bool
    @Binding var sidebar: SidebarItem?
    @AppStorage(PilotLook.key) private var classic = false
    @State private var query = ""
    @State private var highlighted = 0
    @FocusState private var typing: Bool

    private let rowHeight: CGFloat = 38

    var body: some View {
        let items = results()
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "command").font(.title3).foregroundStyle(.secondary)
                TextField("Type a command, a conversation or a to-do…", text: $query)
                    .textFieldStyle(.plain)
                    .font(.title3)
                    .focused($typing)
                    .onSubmit { run(items) }
                    .onKeyPress(.downArrow) { move(1, items.count); return .handled }
                    .onKeyPress(.upArrow) { move(-1, items.count); return .handled }
                    .onKeyPress(.escape) { close(); return .handled }
                Text("esc").font(.caption.monospaced()).foregroundStyle(.tertiary)
            }
            .padding(14)

            if query.isEmpty {
                Text("Try “tom” (snooze until tomorrow), “focus”, “waiting”, “calendar”, a sender's name, or anything to make it a to-do.")
                    .font(.caption).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 14).padding(.bottom, 10)
            }

            Divider()

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 1) {
                        ForEach(Array(items.enumerated()), id: \.element.id) { i, item in
                            if i == 0 || items[i - 1].kind != item.kind, let h = heading(item.kind) {
                                Text(h).font(.caption.bold()).foregroundStyle(.secondary)
                                    .padding(.horizontal, 12).padding(.top, i == 0 ? 4 : 10).padding(.bottom, 2)
                            }
                            row(item, on: i == highlighted)
                                .id(i)
                                .onTapGesture { highlighted = i; run(items) }
                                .onHover { if $0 { highlighted = i } }
                        }
                    }
                    .padding(6)
                }
                // A real height, so the list always shows (an empty-looking bar was the old bug).
                .frame(height: listHeight(items))
                .onChange(of: highlighted) { proxy.scrollTo(highlighted) }
            }

            Divider()
            HStack(spacing: 14) {
                Label("choose", systemImage: "arrow.up.arrow.down")
                Label("run", systemImage: "return")
                Spacer()
                Text("⌘K opens this from anywhere")
            }
            .font(.caption).foregroundStyle(.tertiary)
            .padding(.horizontal, 14).padding(.vertical, 8)
        }
        .frame(width: 600)
        .pilotFloating(in: RoundedRectangle(cornerRadius: 16))
        .defaultFocus($typing, true)
        .onAppear {
            highlighted = 0
            // The cursor goes into the box as soon as the bar is on screen (asking straight away is too early).
            typing = true
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(60))
                typing = true
            }
        }
        .onChange(of: query) { highlighted = 0 }
    }

    private func listHeight(_ items: [CommandItem]) -> CGFloat {
        var headings = 0
        for (i, item) in items.enumerated() where (i == 0 || items[i - 1].kind != item.kind) && heading(item.kind) != nil { headings += 1 }
        return min(CGFloat(items.count) * rowHeight + CGFloat(headings) * 24 + 16, 420)
    }

    // MARK: Rows

    private func row(_ item: CommandItem, on: Bool) -> some View {
        HStack(spacing: 10) {
            Image(systemName: item.icon)
                .foregroundStyle(on ? Color.white : item.tint)
                .frame(width: 26, height: 26)
                .background(RoundedRectangle(cornerRadius: 6).fill(on ? item.tint : item.tint.opacity(0.14)))
            VStack(alignment: .leading, spacing: 1) {
                Text(item.title).lineLimit(1)
                if !item.subtitle.isEmpty {
                    Text(item.subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Spacer()
            if !item.shortcut.isEmpty {
                Text(item.shortcut).font(.caption.monospaced()).foregroundStyle(.secondary)
            }
        }
        .frame(height: rowHeight - 4)
        .padding(.horizontal, 8)
        .background(RoundedRectangle(cornerRadius: 8).fill(on ? Color.accentColor.opacity(0.18) : .clear))
        .contentShape(Rectangle())
    }

    private func heading(_ k: CommandItem.Kind) -> String? {
        switch k {
        case .typed: return nil
        case .action: return query.isEmpty ? "Suggestions" : "Commands"
        case .conversation: return "Conversations"
        case .todo: return "To-dos"
        }
    }

    // MARK: Keys

    private func move(_ by: Int, _ count: Int) {
        guard count > 0 else { return }
        highlighted = (highlighted + by + count) % count
    }

    private func run(_ items: [CommandItem]) {
        guard items.indices.contains(highlighted) else { return }
        let item = items[highlighted]
        close()
        // After the bar has gone, so whatever the command opens gets a clean start.
        Task { @MainActor in item.run() }
    }

    private func close() {
        isPresented = false
        query = ""
    }

    // MARK: What's on offer

    /// Every word typed must appear (in any order) at the start of a word. Titles that start with it come first.
    private func score(_ item: CommandItem, _ words: [String]) -> Int? {
        score(item.title + " " + item.subtitle + " " + item.keywords, words, title: item.title)
    }

    private func score(_ text: String, _ words: [String], title: String) -> Int? {
        guard !words.isEmpty else { return 0 }
        let parts = text.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
        guard words.allSatisfy({ w in parts.contains { $0.hasPrefix(w) } }) else { return nil }
        return title.lowercased().hasPrefix(words[0]) ? 0 : 1
    }

    private func results() -> [CommandItem] {
        let q = query.trimmingCharacters(in: .whitespaces)
        let words = q.lowercased().split(separator: " ").map(String.init)
        let all = actions()

        // Nothing typed: a sampler, so you can see the range of things you can say.
        guard !words.isEmpty else { return suggestions(all) }

        var out: [(CommandItem, Int)] = all.compactMap { a in score(a, words).map { (a, $0) } }

        var seen = Set<String>()
        let pool = model.conversations(from: model.inboxThreads + model.reminderThreads + model.setAsideThreads)
        let convs = pool.compactMap { c -> (CommandItem, Int)? in
            guard seen.insert(c.id).inserted, let s = score(c.title + " " + c.from, words, title: c.title) else { return nil }
            return (CommandItem(id: "c|" + c.id, kind: .conversation, title: c.title.isEmpty ? "(no subject)" : c.title,
                                subtitle: "\(c.from) · \(c.date.formatted(date: .abbreviated, time: .omitted))",
                                icon: c.unread ? "envelope.badge" : "envelope", tint: .blue) { open(c) }, s)
        }
        out += convs.sorted { $0.1 < $1.1 }.prefix(6)

        let todos = model.liveTodos.filter { !$0.done }.compactMap { t -> (CommandItem, Int)? in
            guard let s = score(t.title, words, title: t.title) else { return nil }
            return (CommandItem(id: "t|" + t.id, kind: .todo, title: t.title,
                                subtitle: t.dueDate.map { "Due \($0.formatted(date: .abbreviated, time: .shortened))" } ?? t.conversationTitle,
                                icon: "circle", tint: .green) { open(t) }, s)
        }
        out += todos.sorted { $0.1 < $1.1 }.prefix(5)

        // Whatever you typed can always become a to-do or a search. These go first when no command
        // matched, otherwise straight after the commands.
        let goodMatch = out.contains { $0.0.kind == .action }   // e.g. "tom" → Remind me tomorrow comes first
        let typed = [
            CommandItem(id: "newtodo", kind: .typed, title: "New to-do: “\(q)”", icon: "plus.circle.fill", tint: .green) {
                model.addTodo(title: q)
            },
            CommandItem(id: "search", kind: .typed, title: "Search mail for “\(q)”", icon: "magnifyingglass", tint: .blue) {
                sidebar = .mail
                model.searchText = q
                Task { await model.runSearch() }
            }
        ]
        let sorted = out.sorted { ($0.0.kind.rawValue, $0.1) < ($1.0.kind.rawValue, $1.1) }.map(\.0)
        if goodMatch {
            let commands = sorted.filter { $0.kind == .action }
            return commands + typed.map { CommandItem(id: $0.id, kind: .action, title: $0.title, icon: $0.icon, tint: $0.tint, run: $0.run) }
                + sorted.filter { $0.kind != .action }
        }
        return typed + sorted
    }

    /// With nothing typed: what you can do with the open conversation, then one of each kind of command.
    private func suggestions(_ all: [CommandItem]) -> [CommandItem] {
        let wanted = ["complete", "remind|Tomorrow morning (9 AM)", "aside", "todo",
                      "newtodo.blank", "go.cal", "tab|Waiting On", "focus", "compose", "check", "go.todos", "look", "settings"]
        let byID = Dictionary(all.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var out = wanted.compactMap { byID[$0] }
        // If the time-of-day list doesn't have "tomorrow morning", show its first reminder time instead.
        if byID["remind|Tomorrow morning (9 AM)"] == nil, let r = all.first(where: { $0.id.hasPrefix("remind|") }), let i = out.firstIndex(where: { $0.id == "aside" }) {
            out.insert(r, at: i)
        }
        return out
    }

    private func actions() -> [CommandItem] {
        var list: [CommandItem] = []

        // On the conversation(s) you have open in Mail.
        let selected = sidebar?.area == .mail
            ? model.conversations(from: model.inboxThreads + model.reminderThreads + model.setAsideThreads + model.folderThreads + (model.searchResults ?? []))
                .filter { model.mailSelection.contains($0.id) }
            : []
        if !selected.isEmpty {
            let what = selected.count == 1 ? "“\(selected[0].title)”" : "\(selected.count) conversations"
            list.append(CommandItem(id: "complete", kind: .action, title: "Complete", subtitle: what, keywords: "done archive finish",
                                    icon: "checkmark.circle", tint: .green, shortcut: "E") {
                for c in selected { Task { await model.complete(c) } }
            })
            list.append(CommandItem(id: "aside", kind: .action, title: "Set Aside", subtitle: what, keywords: "later park hold",
                                    icon: "tray.full", tint: .orange, shortcut: "S") {
                for c in selected { Task { await model.setAside(c) } }
            })
            for qt in QuickTimes.all {
                list.append(CommandItem(id: "remind|" + qt.name, kind: .action, title: "Snooze until \(qt.name.lowercased())", subtitle: what,
                                        keywords: "snooze remind later bring back", icon: "moon.zzz", tint: .indigo) {
                    for c in selected { Task { await model.remind(c, at: qt.date) } }
                })
            }
            if selected.count == 1 {
                list.append(CommandItem(id: "todo", kind: .action, title: "Make a to-do from this email", subtitle: what, keywords: "task action",
                                        icon: "checklist", tint: .purple) {
                    model.pendingNewTodo = selected[0].id
                })
            }
            list.append(CommandItem(id: "unread", kind: .action, title: "Mark as read / unread", subtitle: what, keywords: "seen new",
                                    icon: "envelope.badge", tint: .blue, shortcut: "U") {
                let makeUnread = !selected.allSatisfy(\.unread)
                for c in selected { Task { await model.setUnread(c, makeUnread) } }
            })
            list.append(CommandItem(id: "inbox", kind: .action, title: "Move back to Inbox", subtitle: what, keywords: "return",
                                    icon: "tray.and.arrow.down", tint: .blue, shortcut: "I") {
                for c in selected { Task { await model.moveToInbox(c) } }
            })
        }

        list += [
            CommandItem(id: "newtodo.blank", kind: .action, title: "New to-do…", subtitle: "Or just type it here",
                        keywords: "add task create", icon: "plus.circle", tint: .green) {
                sidebar = .todos
                model.newTodoRequest = true
            },
            CommandItem(id: "go.mail", kind: .action, title: "Go to Mail", keywords: "inbox email", icon: "tray.2", shortcut: "⌘1") { sidebar = .mail },
            CommandItem(id: "go.todos", kind: .action, title: "Go to To-dos", keywords: "tasks list", icon: "checklist", shortcut: "⌘2") { sidebar = .todos },
            CommandItem(id: "go.cal", kind: .action, title: "Go to Calendar", keywords: "schedule events agenda day", icon: "calendar", shortcut: "⌘3") { sidebar = .calendar },
            CommandItem(id: "go.routines", kind: .action, title: "Go to Routines", keywords: "habits", icon: "repeat.circle", shortcut: "⌘4") { sidebar = .routines },
            CommandItem(id: "check", kind: .action, title: "Check mail", keywords: "refresh fetch new get", icon: "tray.and.arrow.down", shortcut: "⌘R") {
                Task { await model.checkMail() }
            },
            CommandItem(id: "compose", kind: .action, title: "New email", keywords: "write compose message send", icon: "square.and.pencil", shortcut: "⌘N") {
                openWindow(value: ComposeDraft.new(from: model.includedAccounts.first?.email ?? model.accounts.first?.email ?? ""))
            },
            CommandItem(id: "focus", kind: .action, title: "Start focusing", subtitle: "\(PilotFocus.shared.focusMinutes)-minute timer",
                        keywords: "timer pomodoro concentrate work", icon: "scope", tint: .purple) {
                PilotFocus.shared.startFocus()
            },
            CommandItem(id: "review", kind: .action, title: "Weekly review", keywords: "week review tidy plan reflect", icon: "checkmark.seal", tint: .green) {      // (8.1)
                WeeklyReview.shared.open()
            },
            CommandItem(id: "break", kind: .action, title: "Take a short break", keywords: "rest pause", icon: "cup.and.saucer", tint: .teal) {
                PilotFocus.shared.startBreak(long: false)
            },
        ]
        for f in MailFilter.reachable {                  // (7.5) the Screener only while it's on; (8.0) hidden tabs still here
            list.append(CommandItem(id: "tab|" + f.rawValue, kind: .action, title: "Show \(f.displayTitle)", subtitle: "Mail",
                                    keywords: f.rawValue + " " + f.helpText, icon: f.icon, tint: .blue) {
                sidebar = .mail
                model.closeFolder()
                model.searchResults = nil
                withPilotAnimation { model.mailFilter = f }
            })
        }
        // Drafts (4.6): type part of the subject, or "draft".
        for d in DraftStore.shared.drafts.prefix(10) {
            list.append(CommandItem(id: "draft|" + d.id.uuidString, kind: .action, title: "Continue draft: \(d.title)", subtitle: d.detail,
                                    keywords: "draft unsent writing " + d.draft.to, icon: "pencil.and.list.clipboard", tint: .indigo) {
                DraftStore.shared.reopen(d, openWindow: openWindow)
            })
        }
        // Saved searches (4.5): type part of the name, or "saved".
        for s in SavedSearches.shared.all {
            list.append(CommandItem(id: "saved|" + s.id.uuidString, kind: .action, title: s.name, subtitle: "Saved search",
                                    keywords: "saved search " + s.query, icon: "bookmark.fill", tint: .blue) {
                sidebar = .mail
                Task { await model.runSaved(s) }
            })
        }
        list += [
            CommandItem(id: "clear", kind: .action, title: "Clear completed to-dos", keywords: "tidy clean done", icon: "checkmark.circle.badge.xmark", tint: .secondary) {
                model.clearCompleted()
            },
            CommandItem(id: "look", kind: .action, title: classic ? "Switch to the Modern look" : "Switch to the Original look",
                        keywords: "appearance design theme style", icon: "paintpalette", tint: .pink) { classic.toggle() },
            CommandItem(id: "settings", kind: .action, title: "Open Settings", keywords: "preferences options", icon: "gearshape", tint: .secondary, shortcut: "⌘,") {
                openSettings()
            },
        ]
        return list
    }

    // MARK: Opening things

    private func open(_ c: Conversation) {
        sidebar = .mail
        model.closeFolder()
        model.searchResults = nil
        let ids = Set(c.threads.map(\.id))
        if model.inboxThreads.contains(where: { ids.contains($0.id) }) { model.mailFilter = .inbox }
        else if model.reminderThreads.contains(where: { ids.contains($0.id) }) { model.mailFilter = .upcoming }
        else if model.setAsideThreads.contains(where: { ids.contains($0.id) }) { model.mailFilter = .setAside }
        model.focusConversation = c.id
    }

    private func open(_ t: TodoItem) {
        if t.conversationKey != nil { sidebar = .mail; model.open(t) } else { sidebar = .todos }
    }
}
