import SwiftUI

/// Which picker sheet is open for the action bar shortcuts.
enum ActionSheet: Identifiable {
    case remind, project, folder, tags, snooze
    var id: Int { hashValue }
}

struct MailView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow       // (7.9) ⇧R, ⇧A, ⇧F and C
    @State private var selection: Set<String> = []
    @State private var sheet: ActionSheet?
    @State private var showTodosPopover = false
    @AppStorage("showThreadTodos") private var showTodos = true
    // Column widths only change when you drag a divider, and are remembered between launches.
    @AppStorage("mailListWidth") private var listWidth: Double = 380
    @AppStorage("todoPanelWidth") private var todoWidth: Double = 320

    // The narrowest each column can be and still read well. Below that, a whole column folds away.
    static let listMin: Double = 280
    static let threadMin: Double = 380
    static let todoMin: Double = 220
    private let dividers: Double = 7

    var body: some View {
        let sections = model.mailSections()
        let all = sections.flatMap(\.items)
        let selected = all.filter { selection.contains($0.id) }

        GeometryReader { geo in
            let w = Double(geo.size.width)
            // 1. The to-do panel goes first when space runs out.
            let todoFits = w >= Self.listMin + Self.threadMin + max(Self.todoMin, todoWidth) + dividers * 2
            let todoOn = showTodos && todoFits
            // 2. Then the list gives up width, down to its minimum.
            let room = w - Self.threadMin - (todoOn ? todoWidth + dividers : 0) - dividers
            let listW = max(Self.listMin, min(listWidth, room)).rounded()
            // 3. If even that doesn't fit, show the list or the conversation, one at a time.
            let single = w < Self.listMin + Self.threadMin + dividers

            HStack(spacing: 0) {
                if single {
                    if selected.count == 1, let c = selected.first {
                        VStack(spacing: 0) {
                            HStack {
                                Button { selection = [] } label: { Label("Back to list", systemImage: "chevron.left") }
                                    .buttonStyle(.borderless)
                                Spacer()
                                Text("Widen the window to see the list and the conversation side by side")
                                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            }
                            .padding(.horizontal, 10).padding(.vertical, 6)
                            Divider()
                            ThreadView(conversation: c, sheet: $sheet).id(c.id)
                        }
                    } else {
                        MailList(sections: sections, selection: $selection, sheet: $sheet)
                    }
                } else {
                    MailList(sections: sections, selection: $selection, sheet: $sheet)
                        .frame(width: listW)

                    ColumnDivider(width: $listWidth, range: Self.listMin...640, growsRight: true)

                    Group {
                        if selected.count == 1, let c = selected.first {
                            ThreadView(conversation: c, sheet: $sheet)
                                .id(c.id)
                        } else if selected.count > 1 {
                            MultiSelection(conversations: selected) { selection = [] }
                        } else {
                            if model.accounts.isEmpty {
                                PilotEmpty(title: "Add your first account", symbol: "envelope.open", message: "Pilot Mail works with Google and iCloud mail. Your mail stays in your account; to-dos and notes stay on this Mac.",
                                           tint: .blue, accent: "plus", actionTitle: "Add a Google account…") { Task { await model.addAccount() } }
                            } else {
                                PilotEmpty(title: "Pick a conversation", symbol: "envelope.open", message: "Tip: ⌘-click several to merge them into one, or press ⌘K and type a name.",
                                           tint: .blue, accent: "hand.point.up.left")
                            }
                        }
                    }
                    .frame(minWidth: Self.threadMin, maxWidth: .infinity, maxHeight: .infinity)

                    if todoOn {
                        ColumnDivider(width: $todoWidth, range: Self.todoMin...420, growsRight: false)
                        todoPanel(selected)
                            .frame(width: todoWidth)
                            .frame(maxHeight: .infinity, alignment: .top)
                    }
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .clipped()
            .toolbar {
                ToolbarItem {
                    if showTodos && !todoFits {
                        // Folded away for space: still one click away.
                        Button { showTodosPopover.toggle() } label: { Label("Thread to-dos", systemImage: "checklist") }
                            .help("The to-do panel is folded away because the window is narrow. Click to see it.")
                            .popover(isPresented: $showTodosPopover, arrowEdge: .bottom) {
                                todoPanel(selected).frame(width: 320, height: 460)
                            }
                    } else {
                        Button { showTodos.toggle() } label: { Label("Thread to-dos", systemImage: "sidebar.right") }
                            .help("Show or hide this conversation's to-dos")
                    }
                }
            }
        }
        .sheet(item: $sheet) { kind in
            ActionPickerSheet(kind: kind, conversations: selected, onSnooze: { conv, date in
                SnoozeManager.shared.snooze(conv, until: date)
            })
        }
        .onAppear(perform: takeFocus)
        .onChange(of: model.focusConversation) { takeFocus() }
        .onChange(of: selection, initial: true) { model.mailSelection = selection }
        // (7.9) Keys pressed while you're reading an email: the email has the keyboard then, not the list.
        .background(HostWindowReader { MailKeys.shared.mailWindow = $0 })
        .onAppear { MailKeys.shared.mailOnScreen = true; MailKeys.shared.install() }
        .onDisappear { MailKeys.shared.mailOnScreen = false }
        .onChange(of: MailKeys.shared.pressed) { _, press in
            guard let press else { return }
            MailKeyActions(model: model, all: model.mailSections().flatMap(\.items), selection: $selection,
                           sheet: $sheet, openWindow: openWindow).perform(press.key)
        }
    }

    @ViewBuilder private func todoPanel(_ selected: [Conversation]) -> some View {
        if selected.count == 1, let c = selected.first {
            ThreadTodos(conversation: c).id(c.id)
        } else {
            PilotEmpty(title: "To-dos", symbol: "checklist", message: "Open a conversation to see and add its to-dos.", tint: .purple)
        }
    }

    private func takeFocus() {
        if let f = model.focusConversation {
            selection = [f]
            model.focusConversation = nil
        }
    }
}

// MARK: - The conversation list

struct MailList: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow       // (7.9)
    @AppStorage(PilotLook.key) private var classic = false
    @State private var snooze = SnoozeManager.shared
    let sections: [ConversationSection]
    @Binding var selection: Set<String>
    @Binding var sheet: ActionSheet?

    private var isSnoozedView: Bool {
        model.mailFilter == .upcoming && model.currentFolder == nil && model.searchResults == nil
    }

    private var hasActiveFilters: Bool {
        model.unreadOnly || model.withTodosOnly || model.projectFilter != nil || model.tagFilter != nil
    }

    var body: some View {
        @Bindable var model = model
        // (8.4) Worked out once for the whole list, not once per row.
        let ix = model.listIndex()
        let allItems = sections.flatMap(\.items)
        let snoozedItems = isSnoozedView ? snooze.snoozed : []
        let viewTitle = model.searchResults != nil ? "Search" : (model.currentFolder?.name ?? model.mailFilter.displayTitle)
        let totalCount = allItems.count + snoozedItems.count

        VStack(spacing: 0) {
            // Quiet list header: view title + count on left, compact filter & actions on right.
            HStack(spacing: 8) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(viewTitle)
                        .font(.headline)
                        .lineLimit(1)
                    if totalCount > 0 {
                        Text("\(totalCount)")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .pilotRollingNumber(totalCount)
                    }
                }
                Spacer(minLength: 4)
                if model.isSearching || model.isLoadingFolder || model.isCheckingMail {
                    ProgressView().controlSize(.small)
                }
                Menu {
                    Picker("Sort", selection: $model.mailSort) {
                        ForEach(MailSort.allCases) { Text($0.rawValue).tag($0) }
                    }
                    Divider()
                    Toggle("Unread only", isOn: $model.unreadOnly)
                    Toggle("With open to-dos only", isOn: $model.withTodosOnly)
                    Picker("Project", selection: $model.projectFilter) {
                        Text("Any project").tag(String?.none)
                        ForEach(model.projects) { Text($0.name).tag(Optional($0.id)) }
                    }
                    Picker("Tag", selection: $model.tagFilter) {
                        Text("Any tag").tag(String?.none)
                        ForEach(model.tags) { Text($0.name).tag(Optional($0.id)) }
                    }
                } label: {
                    if hasActiveFilters {
                        Label(filterSummary, systemImage: "line.3.horizontal.decrease.circle.fill")
                            .font(.caption)
                            .foregroundStyle(Color.accentColor)
                    } else {
                        Image(systemName: "line.3.horizontal.decrease.circle")
                            .foregroundStyle(.secondary)
                    }
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("Sort and filter: \(filterSummary)")
                // (7.2) Select all, mark all as read.
                Menu {
                    Button("Select All") { selection = Set(sections.flatMap(\.items).map(\.id)) }
                    Button(selection.count > 1 ? "Mark \(selection.count) as Read" : "Mark All as Read") { markAllRead() }
                        .disabled(!sections.flatMap(\.items).contains(where: \.unread))
                    if !selection.isEmpty { Button("Deselect All") { selection = [] } }
                } label: { Image(systemName: "ellipsis.circle").foregroundStyle(.secondary) }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .help("Select all, or mark everything here as read")
            }
            .padding(.horizontal, 12).padding(.vertical, 7)
            // While search results are showing: what you searched for, and Save / Clear on their own row,
            // so they always have room (4.5.1).
            if model.searchResults != nil {
                HStack(spacing: 8) {
                    Label(model.searchText, systemImage: "magnifyingglass")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .help(model.searchText)
                    Spacer(minLength: 4)
                    SaveSearchButton()
                    Button("Clear search") { model.clearSearch() }.controlSize(.small)
                }
                .padding(.horizontal, 10).padding(.bottom, 6)
            }
            Divider()
            if model.mailFilter == .inbox && model.currentFolder == nil && model.searchResults == nil {
                DeliveryBanner()
                ScreenerBanner()                      // (7.5) new senders waiting
            }

            if sections.allSatisfy({ $0.items.isEmpty }) && snoozedItems.isEmpty {
                if model.isLoadingFolder {
                    ProgressView("Loading folder…").frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if !classic && model.lastChecked == nil && model.isLoading && !model.accounts.isEmpty {
                    LoadingRows()          // the very first load, with nothing saved yet
                } else if !classic && model.mailFilter == .inbox && model.currentFolder == nil && model.searchResults == nil {
                    InboxZeroView()
                } else {
                    emptyTab
                }
            } else {
                ScrollViewReader { proxy in
                List(selection: $selection) {
                    if !snoozedItems.isEmpty {
                        Section("Snoozed (quiet return)") {
                            ForEach(snoozedItems) { item in
                                HStack(alignment: .top, spacing: 8) {
                                    Image(systemName: "moon.zzz")
                                        .foregroundStyle(.indigo)
                                        .padding(.top, 2)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(item.from).fontWeight(.medium).lineLimit(1)
                                        Text(item.subject.isEmpty ? "(no subject)" : item.subject)
                                            .font(.callout).lineLimit(1)
                                        Text("Returns \(item.unsnoozeAt.formatted(date: .abbreviated, time: .shortened))")
                                            .font(.caption).foregroundStyle(.secondary)
                                    }
                                    Spacer(minLength: 4)
                                    Button("Unsnooze") { snooze.unsnoozeNow(item.id) }
                                        .controlSize(.small)
                                }
                                .padding(.vertical, 3)
                                .selectionDisabled()
                            }
                        }
                    }
                    ForEach(sections) { s in
                        Section {
                            ForEach(s.items) { c in
                                ConversationRow(conversation: c, todos: ix.openTodos(c.id)).tag(c.id)      // (8.4)
                                    .rowHoverActions(c, selection: $selection, sheet: $sheet)
                                    .conversationSwipes(c, selection: $selection, sheet: $sheet)
                                    .contextMenu { RowMenu(conversation: c, selection: $selection, sheet: $sheet, all: allItems) }
                            }
                        } header: {
                            if s.newsletterSender != nil { NewsletterHeader(section: s) }
                            else if s.screenerSender != nil { ScreenerHeader(section: s) }      // (7.5)
                            else if sections.count > 1 || s.title.caseInsensitiveCompare(viewTitle) != .orderedSame { Text(s.title) }
                        }
                    }
                    if model.canLoadMore { LoadMoreRow() }
                }
                .listStyle(.inset)
                .themedBackground()
                .onKeyPress(phases: .down) { press in handleKey(press) }
                // (7.9) J and K keep the conversation they move to in view.
                .onChange(of: MailKeys.shared.scrollTarget) { _, id in
                    guard let id else { return }
                    withAnimation(.easeOut(duration: 0.15)) { proxy.scrollTo(id) }
                    MailKeys.shared.scrollTarget = nil
                }
                }
            }
        }
    }

    /// (7.2) The selected conversations, or (with nothing selected) everything in this tab. Asks first when it's a lot.
    private func markAllRead() {
        let all = sections.flatMap(\.items)
        let targets = selection.count > 1 ? all.filter { selection.contains($0.id) } : all
        let count = targets.filter(\.unread).count
        guard count > 0 else { return }
        guard count > 20 else { Task { await model.markAllRead(targets) }; return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            let alert = NSAlert()
            alert.messageText = "Mark \(count) conversations as read?"
            alert.informativeText = "They stay where they are, just no longer unread. This changes them on the server too."
            alert.addButton(withTitle: "Mark as Read")
            alert.addButton(withTitle: "Cancel")
            if alert.runModal() == .alertFirstButtonReturn { Task { await model.markAllRead(targets) } }
        }
    }

    private var filterSummary: String {
        var parts = [model.mailSort.rawValue]
        if model.unreadOnly { parts.append("unread") }
        if model.withTodosOnly { parts.append("to-dos") }
        if let p = model.project(model.projectFilter) { parts.append(p.name) }
        if let t = model.tagFilter.flatMap({ model.tag($0) }) { parts.append("#\(t.name)") }
        return parts.joined(separator: " · ")
    }

    /// What an empty tab says, with a picture and (where it helps) one thing to do next.
    @ViewBuilder private var emptyTab: some View {
        if let f = model.currentFolder {
            PilotEmpty(title: "\(f.name) is empty", symbol: "folder", tint: .secondary,
                       actionTitle: "Back to the Inbox") { model.closeFolder() }
        } else if model.searchResults != nil, let problem = model.searchProblem {
            PilotEmpty(title: "Couldn't understand that search", symbol: "questionmark.circle",
                       message: "\(problem) Fix it and press Return to search again.", tint: .orange)
        } else if model.searchResults != nil {
            PilotEmpty(title: "Nothing found", symbol: "magnifyingglass", message: "Try fewer words, or OR between them. The search tips card shows everything search understands.", tint: .blue)
        } else {
            switch model.mailFilter {
            case .inbox:
                PilotEmpty(title: "Inbox zero", symbol: "checkmark.seal", message: "Nicely done.", tint: .green, accent: "sparkles")
            case .today:
                PilotEmpty(title: "Nothing needs you today", symbol: "sun.max", message: "No to-dos due and no reminders coming back today. A good day to get ahead (⌘2 for To-dos), or to rest.",
                           tint: .orange, accent: "leaf")
            case .notes:
                PilotEmpty(title: "No notes right now", symbol: "note.text", message: "Emails from eriksr@gmail.com or erik@sebellin-ross.com to yourself appear here. Start one with “to do” or “calendar” to turn it into a to-do or event automatically.",
                           tint: .yellow)
            case .setAside:
                PilotEmpty(title: "Nothing set aside", symbol: "tray.full", message: "Press S on an email you need to deal with properly. It goes here, out of the way, until you're ready.",
                           tint: .orange, accent: "hand.raised")
            case .upcoming:
                PilotEmpty(title: "Nothing snoozed", symbol: "moon.zzz", message: "Press R on an email (or a number key for that many days) to snooze it out of your Inbox until you're ready.",
                           tint: .indigo, accent: "clock")
            case .waiting:
                PilotEmpty(title: "Not waiting on anyone", symbol: "hourglass", message: "When you send a reply, tick “Track reply”, or right-click a conversation → Waiting for a Reply. Pilot Mail nudges you if it goes quiet.",
                           tint: .teal, accent: "person.2")
            case .receipts:
                PilotEmpty(title: "No receipts", symbol: "bag", message: "Order confirmations, receipts, deliveries and bookings collect here, out of your Inbox.",
                           tint: .green)
            case .screener:                           // (7.5)
                PilotEmpty(title: Screener.shared.isOn ? "No new senders waiting" : "The Screener is off", symbol: MailFilter.screener.icon,
                           message: Screener.shared.isOn ? "When someone writes to you for the first time, they wait here until you let them in or keep them out." : "Turn it on in Settings → Inbox → Calm Mail → First-time senders.",
                           tint: .orange)
            case .newsletters:
                PilotEmpty(title: "No newsletters in your inbox", symbol: "newspaper", message: "Newsletters are gathered here by sender, so you can read or unsubscribe in one place.",
                           tint: .brown)
            }
        }
    }

    /// Mail Pilot keys: Space complete · E archive · S set aside · R remind · 1–9 remind in N days · L list · F folder · T tags
    /// · U unread · ! spam · I inbox · Delete. (7.9) Plus ⇧R reply · ⇧A reply all · ⇧F forward · J/K next/previous · / search
    /// · C new email · N new to-do · M mute · Z undo · ? the list. The same keys work while you read (see Shortcuts.swift).
    private func handleKey(_ press: KeyPress) -> KeyPress.Result {
        // While the command bar is open, typing belongs to it: never let letters act on mail.
        guard !model.commandBarOpen else { return .ignored }
        guard press.modifiers.intersection([.command, .control, .option]).isEmpty else { return .ignored }
        let key: MailKey?
        switch press.key {
        case .space: key = .complete
        case .delete, .deleteForward: key = .delete
        default: key = MailKey.from(press.characters, shift: press.modifiers.contains(.shift))
        }
        guard let key else { return .ignored }
        // With single-key shortcuts off (Settings → Keyboard), only Space and Delete still work here.
        if !MailKeys.shared.isOn && key != .complete && key != .delete { return .ignored }
        let actions = MailKeyActions(model: model, all: sections.flatMap(\.items), selection: $selection,
                                     sheet: $sheet, openWindow: openWindow)
        return actions.perform(key) ? .handled : .ignored
    }
}

struct ConversationRow: View {
    @Environment(AppModel.self) private var model
    let conversation: Conversation
    /// (8.4) Its open to-dos, worked out once for the whole list. nil = look them up here.
    var todos: [TodoItem]? = nil
    @AppStorage(SenderPictures.showKey) private var showPictures = true

    var body: some View {
        let c = conversation
        let meta = model.metas[c.id]
        let todos = self.todos ?? model.openTodos(for: c.id)
        HStack(alignment: .top, spacing: 8) {
            // Subtle unread indicator on the leading edge (no heavy vertical color bar).
            Circle()
                .fill(c.unread ? Color.accentColor : .clear)
                .frame(width: 7, height: 7)
                .padding(.top, 6)
            if showPictures {                    // (7.2) their photo or initials
                SenderAvatar(name: c.latest.lastFromMe ? (c.participants.first ?? c.from) : c.from,
                             address: c.latest.fromAddress.isEmpty ? (c.latest.senderAddress ?? "") : c.latest.fromAddress).padding(.top, 2)
            }
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Text(c.participants.prefix(3).joined(separator: ", "))
                        .fontWeight(c.unread ? .semibold : .regular)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    if c.messageCount > 1 {
                        Text("\(c.messageCount)")
                            .font(.caption2.monospacedDigit())
                            .padding(.horizontal, 5)
                            .background(.quaternary, in: Capsule())
                            .fixedSize()
                            .layoutPriority(1)
                    }
                    Spacer(minLength: 4)
                    if model.accounts.count > 1 {
                        Circle()
                            .fill(model.accountColor(c.latest.account))
                            .frame(width: 6, height: 6)
                            .help(c.latest.account)
                            .fixedSize()
                    }
                    Text(shortDate(c.date))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .fixedSize()
                        .layoutPriority(1)
                }
                HStack(spacing: 4) {
                    if c.isMerged { Image(systemName: "arrow.triangle.merge").font(.caption).foregroundStyle(.purple).help("Merged conversation") }
                    Text(c.title).font(.callout).lineLimit(1).truncationMode(.tail)
                }
                Text(c.snippet).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                HStack(spacing: 4) {
                    FlowChips(meta: meta, todoCount: todos.count, overdue: todos.contains(where: \.isOverdue))
                    CalmChips(conversation: c)
                    SpamChip(conversation: c)
                }
                .clipped()
            }
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 4)
    }

    private func shortDate(_ d: Date) -> String {
        Calendar.current.isDateInToday(d) ? d.formatted(date: .omitted, time: .shortened) : d.formatted(.dateTime.month(.abbreviated).day())
    }
}

/// Small badges under a conversation: snooze, project, tags, to-dos.
struct FlowChips: View {
    @Environment(AppModel.self) private var model
    let meta: ConversationMeta?
    let todoCount: Int
    let overdue: Bool

    var body: some View {
        HStack(spacing: 4) {
            if let r = meta?.remindAt, r > Date() {
                Chip(text: r.formatted(date: .abbreviated, time: .shortened), color: .indigo, icon: "moon.zzz")
            }
            if let p = model.project(meta?.projectID) {
                Chip(text: p.name, color: Color(hex: p.colorHex), icon: "folder.fill")
            }
            ForEach((meta?.tagIDs ?? []).prefix(2), id: \.self) { id in
                if let t = model.tag(id) { Chip(text: t.name, color: Color(hex: t.colorHex), icon: "tag.fill") }
            }
            if (meta?.tagIDs.count ?? 0) > 2 {
                Chip(text: "+\((meta?.tagIDs.count ?? 0) - 2)", color: .secondary, icon: "tag")
            }
            if todoCount > 0 {
                Chip(text: "\(todoCount) to-do\(todoCount == 1 ? "" : "s")", color: overdue ? .red : .orange, icon: "checklist")
            }
        }
    }
}

/// The last row of the inbox or a folder when there's more to fetch: older conversations, 100 at a time.
struct LoadMoreRow: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        HStack {
            Spacer()
            if model.isLoadingMore {
                ProgressView().controlSize(.small)
                Text("Loading older conversations…").font(.callout).foregroundStyle(.secondary)
            } else {
                Button { Task { await model.loadMore() } } label: {
                    Label("Load 100 more", systemImage: "arrow.down.circle")
                }
                .pilotGlassButtons()
                .help("Shows older conversations, 100 at a time")
            }
            Spacer()
        }
        .padding(.vertical, 8)
        .selectionDisabled()
        .listRowSeparator(.hidden)
    }
}

struct Chip: View {
    let text: String
    let color: Color
    let icon: String
    var body: some View {
        Label(text, systemImage: icon)
            .font(.caption2)
            .lineLimit(1)
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(color.opacity(0.10), in: Capsule())
            .foregroundStyle(color)
            .pilotDimWhenInactive()
    }
}

struct RowMenu: View {
    @Environment(AppModel.self) private var model
    let conversation: Conversation
    @Binding var selection: Set<String>
    @Binding var sheet: ActionSheet?
    let all: [Conversation]

    var body: some View {
        let targets = selection.contains(conversation.id) ? all.filter { selection.contains($0.id) } : [conversation]
        Button("Complete") { Task { for c in targets { await model.complete(c) } } }
        Button("Archive") { Task { for c in targets { await model.archive(c) } } }
        Button("Set Aside") { Task { for c in targets { await model.setAside(c) } } }
        Menu("Snooze") {
            ForEach(QuickTimes.all, id: \.name) { qt in
                Button(qt.name) { Task { for c in targets { await model.remind(c, at: qt.date) } } }
            }
            Divider()
            Button("Pick a date and time…") { selection = Set(targets.map(\.id)); sheet = .snooze }
        }
        Button("Move to Inbox") { Task { for c in targets { await model.moveToInbox(c) } } }
        if targets.allSatisfy(\.unread) {
            Button("Mark as Read") { Task { for c in targets { await model.setUnread(c, false) } } }
        } else {
            Button("Mark as Unread") { Task { for c in targets { await model.setUnread(c, true) } } }
        }
        Divider()
        Button("Add to project…") { selection = Set(targets.map(\.id)); sheet = .project }
        Button("Send to PilotMap…") {
            let t = conversation.latest
            PilotMapBridge.shared.sendEmailToPilotMap(
                conversationKey: t.id,
                account: t.account,
                subject: t.subject,
                fromName: t.from,
                fromAddress: t.fromAddress,
                messageIDHeader: t.messageID
            )
        }
        Button("Tags…") { selection = Set(targets.map(\.id)); sheet = .tags }
        Button("Move to folder…") { selection = Set(targets.map(\.id)); sheet = .folder }
        Divider()
        // (7.7) Every email from whoever wrote this (a saved search, opened straight away).
        if !conversation.latest.fromAddress.isEmpty {
            ShowAllFromItem(address: conversation.latest.fromAddress,
                            name: conversation.latest.lastFromMe ? "" : conversation.latest.from)
            Divider()
        }
        CalmRowMenu(conversation: conversation)
        ReceiptMenuItems(conversation: conversation)          // (7.2)
        ScreenerMenuItems(conversation: conversation)         // (7.5)
        SpamMenuItems(conversation: conversation)
        MuteMenuItem(conversation: conversation)
        Divider()
        if targets.count > 1 {
            Button("Merge \(targets.count) conversations") { model.merge(targets); selection = [] }
        }
        if conversation.isMerged {
            Button("Unmerge") { model.unmerge(conversation.id) }
        }
        if let a = model.account(conversation.latest.account), a.isIMAP {
            Link("Open \(a.imap?.provider ?? "webmail") on the web", destination: a.webMailURL)
        } else {
            Link("Open in Gmail", destination: conversation.latest.webURL)
        }
        Divider()
        Button("Report Spam") { Task { for c in targets { await model.spam(c) } } }
        Button("Delete", role: .destructive) { Task { for c in targets { await model.delete(c) } } }
    }
}

/// Shown when several conversations are selected.
struct MultiSelection: View {
    @Environment(AppModel.self) private var model
    let conversations: [Conversation]
    let done: () -> Void
    @State private var title = ""

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "arrow.triangle.merge").font(.system(size: 40)).foregroundStyle(.purple)
            Text("\(conversations.count) conversations selected").font(.title2.bold())
            Text("Merging shows them as one conversation in this app, for when someone changed the subject line. Nothing changes in Gmail, and you can unmerge any time.")
                .multilineTextAlignment(.center).foregroundStyle(.secondary).frame(maxWidth: 420)
            TextField("Name for the merged conversation", text: $title)
                .textFieldStyle(.roundedBorder).frame(width: 340)
            Button("Merge conversations") {
                model.merge(conversations, title: title.isEmpty ? nil : title)
                done()
            }
            .buttonStyle(.borderedProminent)
            HStack {
                Button("Complete all") { Task { for c in conversations { await model.complete(c) } }; done() }
                Button("Set aside all") { Task { for c in conversations { await model.setAside(c) } }; done() }
                Button("Mark all read") { Task { await model.markAllRead(conversations) } }
                Button("Archive all") { Task { for c in conversations { await model.archive(c) } }; done() }
            }
        }
        .padding(40)
        .onAppear { title = conversations.min { $0.date < $1.date }?.title ?? "" }
    }
}

/// The preset times offered for reminders and due dates.
enum QuickTimes {
    static func morning(daysAhead: Int) -> Date {
        let cal = Calendar.current
        let day = cal.date(byAdding: .day, value: daysAhead, to: cal.startOfDay(for: Date()))!
        return cal.date(bySettingHour: 9, minute: 0, second: 0, of: day)!
    }

    static var all: [(name: String, date: Date)] {
        let cal = Calendar.current
        let now = Date()
        func at(_ hour: Int, daysAhead: Int) -> Date {
            let day = cal.date(byAdding: .day, value: daysAhead, to: cal.startOfDay(for: now))!
            return cal.date(bySettingHour: hour, minute: 0, second: 0, of: day)!
        }
        var list: [(name: String, date: Date)] = [
            ("In 1 hour", now.addingTimeInterval(3600)),
            ("In 3 hours", now.addingTimeInterval(3 * 3600))
        ]
        if cal.component(.hour, from: now) < 17 { list.append(("This evening (6 PM)", at(18, daysAhead: 0))) }
        list.append(("Tomorrow morning (9 AM)", at(9, daysAhead: 1)))
        list.append(("Tomorrow afternoon (2 PM)", at(14, daysAhead: 1)))
        let weekday = cal.component(.weekday, from: now) // 1 = Sunday
        let toSaturday = (7 - weekday + 7) % 7
        if toSaturday > 1 { list.append(("This weekend (Sat 9 AM)", at(9, daysAhead: toSaturday))) }
        let toMonday = ((2 - weekday) + 7) % 7 == 0 ? 7 : ((2 - weekday) + 7) % 7
        list.append(("Next week (Mon 9 AM)", at(9, daysAhead: toMonday)))
        list.append(("In 1 week", at(9, daysAhead: 7)))
        list.append(("In a month", cal.date(byAdding: .month, value: 1, to: at(9, daysAhead: 0))!))
        return list
    }
}

/// A thin draggable line between columns. Widths only change when you drag it.
struct ColumnDivider: View {
    @Binding var width: Double
    let range: ClosedRange<Double>
    /// True if dragging right makes the column on the left wider; false for a column on the right.
    let growsRight: Bool
    @State private var startWidth: Double?
    @State private var cursorPushed = false      // (8.3) so the arrow is always put back

    var body: some View {
        Rectangle()
            .fill(Color(nsColor: .separatorColor))
            .frame(width: 1)
            .padding(.horizontal, 3)
            .contentShape(Rectangle())
            .onHover { inside in
                if inside && !cursorPushed { NSCursor.resizeLeftRight.push(); cursorPushed = true }
                else if !inside && cursorPushed { NSCursor.pop(); cursorPushed = false }
            }
            // (8.3) If the divider goes away while you're pointing at it (the window got narrow, ⌘2…),
            // the resize arrow doesn't stay stuck.
            .onDisappear { if cursorPushed { NSCursor.pop(); cursorPushed = false } }
            .gesture(
                DragGesture(minimumDistance: 1, coordinateSpace: .global)
                    .onChanged { g in
                        let start = startWidth ?? width
                        if startWidth == nil { startWidth = width }
                        let delta = growsRight ? g.translation.width : -g.translation.width
                        width = min(max(start + delta, range.lowerBound), range.upperBound)
                    }
                    .onEnded { _ in startWidth = nil }
            )
            .help("Drag to resize")
    }
}
