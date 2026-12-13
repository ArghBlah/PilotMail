import SwiftUI

// MARK: - Screens for calm email (see CalmMail.swift)

/// Top of the Inbox when delivery is batched: "4 conversations arrive at 12:00 PM · Deliver now".
struct DeliveryBanner: View {
    @Environment(AppModel.self) private var model
    @State private var calm = CalmMail.shared

    var body: some View {
        if calm.isBatching {
            let waiting = calm.held.count
            HStack(spacing: 8) {
                Image(systemName: waiting > 0 ? "tray.and.arrow.down" : "checkmark.circle").foregroundStyle(.teal)
                if let next = calm.nextDelivery() {
                    Text(waiting > 0
                         ? "\(waiting) new conversation\(waiting == 1 ? "" : "s") arriving \(when(next))"
                         : "All caught up. Next delivery \(when(next))")
                } else {
                    Text("\(waiting) new conversation\(waiting == 1 ? "" : "s") waiting")
                }
                Spacer(minLength: 0)
                if waiting > 0 {
                    Button("Deliver now") { calm.deliverNow(model) }.controlSize(.small)
                        .help("Brings waiting mail in now. Your schedule carries on as usual after.")
                }
            }
            .font(.callout)
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(Color.teal.opacity(0.08))
            .help("Batched delivery is on (Settings → Calm Mail). VIPs and replies you're waiting on always come straight through.")
        }
    }

    private func when(_ d: Date) -> String {
        let time = d.formatted(date: .omitted, time: .shortened)
        let cal = Calendar.current
        if cal.isDateInToday(d) { return "at \(time)" }
        if cal.isDateInTomorrow(d) { return "tomorrow at \(time)" }
        return "\(d.formatted(.dateTime.weekday(.wide))) at \(time)"
    }
}

/// The heading over one sender on the Newsletters tab, with what you can do about all of their mail.
struct NewsletterHeader: View {
    @Environment(AppModel.self) private var model
    @State private var calm = CalmMail.shared
    let section: ConversationSection
    @State private var working = false
    @State private var confirmArchive = false

    var body: some View {
        let sender = section.newsletterSender ?? ""
        let thread = section.items.flatMap(\.threads).first(where: { !$0.unsubscribe.isEmpty })
        HStack(spacing: 6) {
            Text(section.title).lineLimit(1)
            if let d = calm.unsubscribed[sender] {
                Text("unsubscribed \(d.formatted(.dateTime.month(.abbreviated).day()))")
                    .font(.caption2).padding(.horizontal, 5).background(.quaternary, in: Capsule())
                    .help("You unsubscribed. If their mail keeps coming after a week, they're ignoring it: report it as spam.")
            }
            Spacer(minLength: 4)
            if working { ProgressView().controlSize(.mini) }
            if let t = thread, calm.unsubscribed[sender] == nil {
                Button("Unsubscribe") {
                    working = true
                    Task {
                        calm.unsubscribeStatus[sender] = await Unsubscribe.run(t, model: model)
                        working = false
                    }
                }
                .controlSize(.small)
                .help(Unsubscribe.parse(t.unsubscribe, oneClick: t.oneClickUnsubscribe).oneClick
                      ? "One click: Pilot Mail tells them to stop. Nothing opens."
                      : "Sends their unsubscribe email, or opens their unsubscribe page.")
            }
            Button("Archive all") { confirmArchive = true }.controlSize(.small)
            Menu {
                Button("Not a Newsletter (Keep in Inbox)") { calm.markNotNewsletter(sender) }
                Button("Make Sender a VIP") { calm.toggleVIPSender(sender); calm.markNotNewsletter(sender) }
            } label: { Image(systemName: "ellipsis.circle") }
                .menuStyle(.borderlessButton).fixedSize()
        }
        .textCase(nil)
        .confirmationDialog("Archive all \(section.items.count) from this sender?", isPresented: $confirmArchive) {
            Button("Archive \(section.items.count)") { Task { for c in section.items { await model.archive(c) } } }
        } message: { Text("They move out of the Inbox to All Mail. Nothing is deleted.") }
        if let msg = calm.unsubscribeStatus[sender] {
            Text(msg).font(.caption).foregroundStyle(.secondary).textCase(nil)
        }
    }
}

/// Small badges in the conversation list: VIP, waiting on a reply.
struct CalmChips: View {
    let conversation: Conversation
    @State private var calm = CalmMail.shared

    var body: some View {
        let vip = calm.isVIP(conversation)
        let w = calm.waiting[conversation.id]
        let hard = CalmRead.shared.isHard(conversation)
        if vip || w != nil || hard {
            HStack(spacing: 4) {
                if hard { Chip(text: "Opens calmly", color: .green, icon: "leaf") }
                if vip { Chip(text: "VIP", color: .yellow, icon: "star.fill") }
                if let w {
                    if let by = w.repliedBy {
                        Chip(text: "\(by) replied", color: .green, icon: "arrowshape.turn.up.left.fill")
                    } else if w.due < Date() {
                        Chip(text: "No reply in \(daysSince(w.since)) days", color: .orange, icon: "hourglass.bottomhalf.filled")
                    } else {
                        Chip(text: "Waiting since \(w.since.formatted(.dateTime.weekday(.abbreviated)))", color: .teal, icon: "hourglass")
                    }
                }
            }
        }
    }
}

func daysSince(_ d: Date) -> Int { max(0, Calendar.current.dateComponents([.day], from: d, to: Date()).day ?? 0) }

/// Extra items for a conversation's right-click menu.
struct CalmRowMenu: View {
    let conversation: Conversation
    @State private var calm = CalmMail.shared

    var body: some View {
        let c = conversation
        let sender = c.threads.map(\.fromAddress).first { !$0.isEmpty } ?? ""
        if calm.waiting[c.id] != nil {
            Button("Stop Waiting for a Reply") { calm.stopWaiting(c.id) }
        } else {
            Menu("Waiting for a Reply") {
                ForEach([1, 2, 3, 5, 7, 14], id: \.self) { n in
                    Button("Nudge me after \(n) day\(n == 1 ? "" : "s")") { calm.track(c, days: n) }
                }
            }
        }
        if c.latest.lastFromMe && calm.waiting[c.id] == nil && !calm.dismissedWaiting.contains(c.id) {
            Button("Not Waiting on This") { calm.dismissSuggestion(c.id) }
        }
        if !sender.isEmpty {
            Button(calm.isVIPSender(sender) ? "Remove \(sender) from VIPs" : "Make \(sender) a VIP") { calm.toggleVIPSender(sender) }
        }
        Button(calm.vipThreads.contains(c.id) ? "Stop Treating This Conversation as VIP" : "VIP This Conversation") {
            calm.toggleVIPThread(c.id)
        }
        Button(CalmRead.shared.isHard(c) ? "Stop Opening This Calmly" : "Always Open This in Calm View") { CalmRead.shared.toggleHard(c) }
        if !sender.isEmpty {
            if calm.alwaysNewsletters.contains(sender) || (c.threads.contains(where: { !$0.unsubscribe.isEmpty }) && !calm.notNewsletters.contains(sender)) {
                Button("Not a Newsletter (Keep in Inbox)") { calm.markNotNewsletter(sender) }
            } else {
                Button("Move Sender to Newsletters") { calm.markNewsletter(sender) }
            }
            Divider()
            SenderRuleItems(sender: sender)
        }
    }
}

/// A line above the messages: waiting on a reply (with Nudge), or "this is a newsletter" (with Unsubscribe).
struct CalmThreadBanner: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow
    let conversation: Conversation
    let messages: [MailMessage]
    @State private var calm = CalmMail.shared
    @State private var unsubMessage: String?
    @State private var working = false

    var body: some View {
        let c = conversation
        VStack(alignment: .leading, spacing: 6) {
            if let w = calm.waiting[c.id] {
                banner(color: w.repliedAt != nil ? .green : (w.due < Date() ? .orange : .teal), icon: "hourglass") {
                    if let by = w.repliedBy {
                        Text("\(by) replied. You can stop waiting.")
                        Spacer(minLength: 0)
                        Button("Done") { calm.stopWaiting(c.id) }.controlSize(.small)
                    } else if w.due < Date() {
                        Text("No reply in \(daysSince(w.since)) days.")
                        Spacer(minLength: 0)
                        Button("Nudge…") { nudge() }.controlSize(.small).disabled(messages.isEmpty)
                            .help("Opens a short, friendly follow-up you can edit before sending")
                        Button("Give it 2 more days") {
                            var nw = w; nw.days = daysSince(w.since) + 2; calm.waiting[c.id] = nw
                        }.controlSize(.small)
                        Button("Stop waiting") { calm.stopWaiting(c.id) }.controlSize(.small)
                    } else {
                        Text("Waiting for a reply. Pilot Mail will nudge you \(w.due.formatted(.dateTime.weekday(.wide))) if nothing comes.")
                        Spacer(minLength: 0)
                        Button("Stop waiting") { calm.stopWaiting(c.id) }.controlSize(.small)
                    }
                }
            } else if c.latest.lastFromMe && !calm.dismissedWaiting.contains(c.id) {
                banner(color: .secondary, icon: "hourglass") {
                    Text("You wrote last. Waiting for an answer?")
                    Spacer(minLength: 0)
                    Button("Track the reply") { calm.track(c) }.controlSize(.small)
                        .help("Shows it under Waiting On, and nudges you after \(calm.waitingDays) days if there's no answer")
                    Button { calm.dismissSuggestion(c.id) } label: { Image(systemName: "xmark") }
                        .buttonStyle(.borderless).help("Not waiting on this")
                }
            }
            if let t = c.threads.first(where: { calm.isNewsletter($0, model) }) {
                banner(color: .indigo, icon: "newspaper") {
                    if let msg = unsubMessage ?? calm.unsubscribeStatus[t.fromAddress] {
                        Text(msg)
                    } else if let d = calm.unsubscribed[t.fromAddress] {
                        Text("You unsubscribed on \(d.formatted(date: .abbreviated, time: .omitted)).")
                    } else {
                        Text("Newsletter")
                    }
                    Spacer(minLength: 0)
                    if working { ProgressView().controlSize(.mini) }
                    if !t.unsubscribe.isEmpty && calm.unsubscribed[t.fromAddress] == nil {
                        Button("Unsubscribe") {
                            working = true
                            Task { unsubMessage = await Unsubscribe.run(t, model: model); working = false }
                        }.controlSize(.small)
                    }
                    Button("Not a newsletter") { calm.markNotNewsletter(t.fromAddress) }.controlSize(.small)
                }
            }
        }
    }

    private func banner<Content: View>(color: Color, icon: String, @ViewBuilder _ content: () -> Content) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon).foregroundStyle(color)
            content()
        }
        .font(.callout)
        .padding(.horizontal, 10).padding(.vertical, 6)
        .background(color.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
    }

    private func nudge() {
        guard let last = messages.last(where: { MIME.address($0.from).lowercased() == $0.account.lowercased() }) ?? messages.last else { return }
        var d = ComposeDraft.reply(to: last, all: true, me: last.account)
        // Replying to your own message goes back to the same people, not to you.
        if MIME.address(last.from).lowercased() == last.account.lowercased() {
            d.to = last.to
            d.cc = last.cc
        }
        d.body = "Hi, just floating this back to the top of your inbox. Any thoughts when you get a moment?\n"
        d.trackReply = true
        openWindow(value: d)
    }
}

/// "Kitchen remodel hasn't moved in 9 days." With easy ways to get it going (or let it rest).
struct StalledProjectsCard: View {
    @Environment(AppModel.self) private var model
    @State private var calm = CalmMail.shared
    var compact = false

    var body: some View {
        let list = model.stalledProjects
        if !list.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(list.prefix(compact ? 2 : 4)) { s in
                    HStack(spacing: 8) {
                        Circle().fill(Color(hex: s.project.colorHex)).frame(width: 8, height: 8)
                        VStack(alignment: .leading, spacing: 1) {
                            Text("\(s.project.name) hasn't moved in \(s.days) days").font(.callout.bold())
                            if let n = s.next {
                                Text("\(s.open) open · smallest way back in: \(n.nextStep?.text ?? n.title)")
                                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            }
                        }
                        Spacer(minLength: 4)
                        if let n = s.next, !DayRhythm.shared.isPicked(n.id) {
                            Button("Pick for today") { DayRhythm.shared.togglePick(n.id) }.controlSize(.small)
                                .disabled(DayRhythm.shared.picks.count >= 3)
                        }
                        Menu {
                            Button("Snooze for a week") {
                                calm.stalledSnooze[s.project.id] = Date().addingTimeInterval(7 * 86400)
                            }
                            Button("Snooze for a month") {
                                calm.stalledSnooze[s.project.id] = Date().addingTimeInterval(30 * 86400)
                            }
                            Divider()
                            Button("Archive the project") { s.project.archived = true; model.save() }
                        } label: { Image(systemName: "ellipsis.circle") }
                            .menuStyle(.borderlessButton).fixedSize()
                    }
                }
            }
            .padding(.horizontal, 16).padding(.vertical, 8)
            .background(Color.brown.opacity(0.07))
            .help("Projects with open to-dos where nothing has happened for \(calm.stalledDays) days (Settings → Calm Mail).")
        }
    }
}

// MARK: - Settings → Calm Mail

struct CalmMailSettings: View {
    @State private var calm = CalmMail.shared
    @Environment(AppModel.self) private var model
    @State private var newVIP = ""
    @State private var vipMessage: String?

    var body: some View {
        @Bindable var calm = calm
        Form {
            Section("Batched delivery") {
                Toggle("Deliver new mail at set times", isOn: $calm.batchOn)
                Text("New mail waits out of sight until the next delivery time, so it can't interrupt you all day. VIPs and replies you're waiting on always come straight through. “Deliver now” is always one click away at the top of the Inbox.")
                    .font(.caption).foregroundStyle(.secondary)
                if calm.batchOn {
                    ScheduleEditor()
                    HStack {
                        Text("Quick set:").font(.caption).foregroundStyle(.secondary)
                        Button("3 a day on weekdays") { preset(weekdays: CalmMail.threeADay, weekend: [10 * 60]) }
                        Button("Twice a day") { preset(weekdays: [9 * 60, 15 * 60], weekend: [10 * 60]) }
                        Button("Once a day") { preset(weekdays: [9 * 60], weekend: [10 * 60]) }
                    }
                    .controlSize(.small)
                }
            }
            Section("VIPs") {
                Toggle("Notify me when a VIP writes", isOn: $calm.vipNotify)
                LabeledContent("Add a VIP") {
                    HStack(spacing: 6) {
                        TextField("", text: $newVIP, prompt: Text("name@example.com or @company.com"))
                            .labelsHidden()
                            .textFieldStyle(.roundedBorder)
                            .frame(minWidth: 220)
                            .onSubmit { addVIP() }
                        Button("Add") { addVIP() }
                            .buttonStyle(.borderedProminent)
                    }
                }
                LabeledContent("Or pick someone") {
                    Menu("Recent senders") {
                        let recent = recentSenders
                        if recent.isEmpty { Text("No recent mail yet") }
                        ForEach(recent, id: \.address) { s in
                            Button("\(s.name) <\(s.address)>") { add([s.address]) }
                        }
                    }
                    .fixedSize()
                }
                if let vipMessage {
                    Text(vipMessage).font(.caption).foregroundStyle(vipMessage.hasPrefix("Added") ? .green : .orange)
                }
                if calm.vipSenders.isEmpty && calm.vipThreads.isEmpty {
                    Text("No VIPs yet. You can also right-click any conversation → Make … a VIP, or VIP just that conversation.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                ForEach(calm.vipSenders, id: \.self) { v in
                    HStack {
                        Image(systemName: "star.fill").foregroundStyle(.yellow)
                        Text(v)
                        Spacer()
                        Button("Remove") { calm.vipSenders.removeAll { $0 == v } }.controlSize(.small)
                    }
                }
                if !calm.vipThreads.isEmpty {
                    HStack {
                        Text("\(calm.vipThreads.count) VIP conversation\(calm.vipThreads.count == 1 ? "" : "s")")
                        Spacer()
                        Button("Clear") { calm.vipThreads = [] }.controlSize(.small)
                    }
                }
            }
            TidyInboxSettings()                 // (7.2) Receipts, and pictures beside senders
            ScreenerSettings()                  // (7.5) First-time senders (off unless you turn it on)
            Section("Newsletters") {
                Toggle("Keep newsletters out of the Inbox", isOn: $calm.newslettersOutOfInbox)
                Text("Mail with an unsubscribe link (and Gmail's Promotions) goes to the Newsletters tab, grouped by sender, with Unsubscribe and Archive all. Ones with open to-dos or a project stay in the Inbox.")
                    .font(.caption).foregroundStyle(.secondary)
                if !calm.notNewsletters.isEmpty {
                    DisclosureGroup("Always kept in the Inbox (\(calm.notNewsletters.count))") {
                        ForEach(calm.notNewsletters, id: \.self) { s in
                            HStack { Text(s); Spacer(); Button("Remove") { calm.notNewsletters.removeAll { $0 == s } }.controlSize(.small) }
                        }
                    }
                }
                if !calm.unsubscribed.isEmpty {
                    DisclosureGroup("Unsubscribed (\(calm.unsubscribed.count))") {
                        ForEach(calm.unsubscribed.sorted { $0.value > $1.value }, id: \.key) { item in
                            HStack { Text(item.key); Spacer(); Text(item.value.formatted(date: .abbreviated, time: .omitted)).foregroundStyle(.secondary) }
                        }
                    }
                }
            }
            Section("Waiting On") {
                Stepper("Nudge me after \(calm.waitingDays) day\(calm.waitingDays == 1 ? "" : "s") without a reply",
                        value: $calm.waitingDays, in: 1...30)
                Toggle("Suggest sent mail that hasn't had an answer", isOn: $calm.suggestWaiting)
                Text("Track a reply from the conversation (“Track the reply”), the right-click menu, or by ticking “Track the reply” when you send. Replies show up under Waiting On and in a notification. Suggestions come from Gmail's Sent folder over the last two weeks.")
                    .font(.caption).foregroundStyle(.secondary)
                if !calm.dismissedWaiting.isEmpty {
                    Button("Show dismissed suggestions again (\(calm.dismissedWaiting.count))") { calm.dismissedWaiting = [] }
                }
            }
            Section("Calm view") {
                Text("For emails that are hard to open. Click the leaf at the top of any conversation and Pilot Mail reads it first: the gist in plain words, what they're asking, any deadline, and one tiny step, plus “Draft a reply for me” and “Give it 10 minutes”. Conversations or senders you mark as hard ones always open this way.")
                    .font(.caption).foregroundStyle(.secondary)
                let hard = CalmRead.shared
                if hard.hardSenders.isEmpty && hard.hardThreads.isEmpty {
                    Text("Nothing marked yet. In calm view, choose More → Always Open This Calmly.").font(.caption).foregroundStyle(.secondary)
                }
                ForEach(hard.hardSenders, id: \.self) { s in
                    HStack {
                        Image(systemName: "leaf").foregroundStyle(.green)
                        Text(s)
                        Spacer()
                        Button("Remove") { hard.toggleHardSender(s) }.controlSize(.small)
                    }
                }
                if !hard.hardThreads.isEmpty {
                    HStack {
                        Text("\(hard.hardThreads.count) conversation\(hard.hardThreads.count == 1 ? "" : "s") open calmly")
                        Spacer()
                        Button("Clear") { hard.hardThreads = [] }.controlSize(.small)
                    }
                }
            }
            Section("Stalled projects") {
                Toggle("Tell me when a project stalls", isOn: $calm.stalledOn)
                if calm.stalledOn {
                    Stepper("After \(calm.stalledDays) days with nothing moving", value: $calm.stalledDays, in: 3...60)
                }
                Text("A project stalls when it has open to-dos but nothing happened for a while: no to-do added, finished or worked on, and no new mail in its conversations. It shows calmly on the To-dos page and in the morning check-in, with the smallest next step.")
                    .font(.caption).foregroundStyle(.secondary)
                if !calm.stalledSnooze.isEmpty {
                    Button("Un-snooze all projects") { calm.stalledSnooze = [:] }
                }
            }
        }
        .formStyle(.grouped)
    }

    /// Adds what you typed. Several at once is fine (separate with commas or spaces).
    private func addVIP() {
        let parts = newVIP.split(whereSeparator: { ",; \n".contains($0) }).map(String.init)
        guard !parts.isEmpty else {
            vipMessage = "Type an email address (like sam@example.com) or a whole company (like @example.com) first."
            return
        }
        add(parts)
    }

    private func add(_ raw: [String]) {
        var added: [String] = [], skipped: [String] = []
        for r in raw {
            let v = MIME.address(r.replacingOccurrences(of: "mailto:", with: ""))
                .trimmingCharacters(in: CharacterSet(charactersIn: " <>\"'")).lowercased()
            guard v.contains("@"), v.count >= 3 else { skipped.append(r); continue }
            if !calm.vipSenders.contains(v) { calm.vipSenders.append(v) }
            added.append(v)
        }
        if !added.isEmpty {
            newVIP = ""
            vipMessage = "Added \(added.joined(separator: ", ")) ✓"
        } else {
            vipMessage = "“\(skipped.joined(separator: " "))” doesn't look like an email address or @company.com."
        }
    }

    /// People who've written to you recently (not newsletters), most recent first.
    private struct Sender: Hashable { let name: String; let address: String }

    private var recentSenders: [Sender] {
        var seen = Set<String>(calm.vipSenders)
        var out: [Sender] = []
        for t in model.inboxThreads.sorted(by: { $0.date > $1.date })
        where !t.fromAddress.isEmpty && t.unsubscribe.isEmpty && !t.lastFromMe {
            if seen.insert(t.fromAddress).inserted { out.append(Sender(name: t.from, address: t.fromAddress)) }
            if out.count >= 15 { break }
        }
        return out
    }

    private func preset(weekdays: [Int], weekend: [Int]) {
        calm.schedule = (0..<7).map { $0 == 0 || $0 == 6 ? weekend : weekdays }
    }
}

/// One row per weekday with its delivery times. Click a time to remove it; + adds one.
private struct ScheduleEditor: View {
    @State private var calm = CalmMail.shared
    private let order = [1, 2, 3, 4, 5, 6, 0]   // Monday first

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(order, id: \.self) { wd in
                HStack(spacing: 6) {
                    Text(Calendar.current.shortWeekdaySymbols[wd]).frame(width: 40, alignment: .leading)
                    if calm.schedule[wd].isEmpty {
                        Text("No delivery (mail waits for the next day)").font(.caption).foregroundStyle(.secondary)
                    }
                    ForEach(calm.schedule[wd].sorted(), id: \.self) { m in
                        Button { calm.schedule[wd].removeAll { $0 == m } } label: {
                            HStack(spacing: 3) { Text(clock(m)); Image(systemName: "xmark").font(.caption2) }
                        }
                        .controlSize(.small)
                        .help("Remove this delivery")
                    }
                    AddTimeButton { m in if !calm.schedule[wd].contains(m) { calm.schedule[wd].append(m) } }
                    Spacer()
                    if wd == 1 {
                        Button("Copy to weekdays") { for d in 2...5 { calm.schedule[d] = calm.schedule[1] } }
                            .controlSize(.small).buttonStyle(.link)
                    }
                }
            }
        }
    }

    private func clock(_ m: Int) -> String {
        let d = Calendar.current.date(bySettingHour: m / 60, minute: m % 60, second: 0, of: Date()) ?? Date()
        return d.formatted(date: .omitted, time: .shortened)
    }
}

private struct AddTimeButton: View {
    let add: (Int) -> Void
    @State private var open = false
    @State private var time = Calendar.current.date(bySettingHour: 12, minute: 0, second: 0, of: Date()) ?? Date()

    var body: some View {
        Button { open = true } label: { Image(systemName: "plus") }
            .controlSize(.small)
            .help("Add a delivery time")
            .popover(isPresented: $open) {
                HStack {
                    DatePicker("Time", selection: $time, displayedComponents: .hourAndMinute).labelsHidden()
                    Button("Add") {
                        let c = Calendar.current.dateComponents([.hour, .minute], from: time)
                        add((c.hour ?? 12) * 60 + (c.minute ?? 0))
                        open = false
                    }
                    .keyboardShortcut(.defaultAction)
                }
                .padding(12)
            }
    }
}

// MARK: - The mail views (Sidebar + Toolbar view pill)

extension MailFilter {
    /// Human-facing label (keeps `.upcoming` rawValue intact for persistence while displaying "Snoozed").
    var displayTitle: String {
        self == .upcoming ? "Snoozed" : rawValue
    }

    var icon: String {
        switch self {
        case .inbox: return "tray"
        case .today: return "sun.max"
        case .notes: return "note.text"
        case .setAside: return "rectangle.stack"      // (8.0.1) a stack of papers, everywhere Set Aside appears
        case .upcoming: return "moon.zzz"
        case .waiting: return "hourglass"
        case .newsletters: return "newspaper"
        case .receipts: return "bag"
        case .screener: return "person.crop.circle.badge.questionmark"
        }
    }
    var helpText: String {
        switch self {
        case .inbox: return "Inbox"
        case .today: return "Today: conversations with something due or a reminder today"
        case .notes: return "Notes: emails you sent yourself (start with “to do” or “calendar” to auto-create)"
        case .setAside: return "Set Aside: out of the Inbox until you're ready"
        case .upcoming: return "Snoozed: conversations set to return later"
        case .waiting: return "Waiting On: replies you're expecting"
        case .newsletters: return "Newsletters: mail with an unsubscribe link, grouped by sender"
        case .receipts: return "Receipts: orders, receipts, invoices, deliveries and bookings, by month"
        case .screener: return "Screener: people writing to you for the first time. Let them in or keep them out"
        }
    }

    /// Triage smart views shown at the top of the Sidebar and View Pill.
    @MainActor static var triageViews: [MailFilter] {
        let order: [MailFilter] = [.inbox, .today, .setAside, .upcoming, .waiting]
        let vis = Set(visible)
        return order.filter { vis.contains($0) }
    }

    /// Calm Mail smart views shown cleanly grouped below Triage.
    @MainActor static var calmViews: [MailFilter] {
        let order: [MailFilter] = [.screener, .newsletters, .receipts, .notes]
        let vis = Set(visible)
        return order.filter { vis.contains($0) }
    }
}

/// Compact Liquid Glass view-title pill for the toolbar's `.principal` slot.
/// Keeps instant switching across all smart views even when the sidebar is collapsed.
struct MailViewPill: View {
    @Environment(AppModel.self) private var model
    @AppStorage(PilotLook.key) private var classic = false
    @State private var snooze = SnoozeManager.shared

    private var activeCount: Int {
        guard model.currentFolder == nil, model.searchResults == nil else { return 0 }
        let ix = model.listIndex()
        if model.mailFilter == .inbox {
            let included = Set(model.includedAccounts.map(\.email))
            return model.inboxThreads.filter { $0.unread && included.contains($0.account) }.count
        }
        let base = model.count(model.mailFilter, index: ix)
        return model.mailFilter == .upcoming ? base + snooze.snoozed.count : base
    }

    var body: some View {
        let ix = model.listIndex()
        let counts = Dictionary(uniqueKeysWithValues: MailFilter.visible.map { f -> (MailFilter, Int) in
            if f == .inbox { return (f, 0) }
            let n = model.count(f, index: ix)
            return (f, f == .upcoming ? n + snooze.snoozed.count : n)
        })
        let currentTitle = model.searchResults != nil
            ? "Search"
            : (model.currentFolder?.name ?? model.mailFilter.displayTitle)
        let currentIcon = model.searchResults != nil
            ? "magnifyingglass"
            : (model.currentFolder?.icon ?? model.mailFilter.icon)

        Menu {
            Section("Triage") {
                ForEach(MailFilter.triageViews) { f in
                    Button {
                        model.clearSearch()
                        model.closeFolder()
                        withPilotAnimation { model.mailFilter = f }
                    } label: {
                        let c = counts[f, default: 0]
                        Label(c > 0 ? "\(f.displayTitle) (\(c))" : f.displayTitle, systemImage: f.icon)
                    }
                }
            }
            if !MailFilter.calmViews.isEmpty {
                Section("Calm Mail") {
                    ForEach(MailFilter.calmViews) { f in
                        Button {
                            model.clearSearch()
                            model.closeFolder()
                            withPilotAnimation { model.mailFilter = f }
                        } label: {
                            let c = counts[f, default: 0]
                            Label(c > 0 ? "\(f.displayTitle) (\(c))" : f.displayTitle, systemImage: f.icon)
                        }
                    }
                }
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: currentIcon)
                    .font(.callout.weight(.medium))
                    .foregroundStyle(Color.accentColor)
                Text(currentTitle)
                    .font(.callout.weight(.semibold))
                    .lineLimit(1)
                if activeCount > 0 {
                    Text(activeCount > 99 ? "99+" : "\(activeCount)")
                        .font(.caption2.monospacedDigit().bold())
                        .pilotRollingNumber(activeCount)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 5).padding(.vertical, 1)
                        .background(Color.primary.opacity(0.08), in: Capsule())
                }
                Image(systemName: "chevron.down")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 10).padding(.vertical, 4)
            .background {
                if classic {
                    Capsule().fill(Color.primary.opacity(0.07))
                }
            }
            .contentShape(Capsule())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .pilotDimWhenInactive()
        .help("Switch mail view")
    }
}

/// Inbox / Today / Set Aside / Snoozed / Waiting On / Newsletters.
/// Hand-built rather than a segmented control, so counts changing can't make the toolbar rearrange or clip.
/// Full labels when the window is wide, icons with counts when it's narrower, a menu when it's tight.
struct MailTabBar: View {
    enum Style { case full, icons, menu }
    @Environment(AppModel.self) private var model
    /// Room left in the toolbar for the tabs (window width minus everything else up there).
    let available: CGFloat
    // The tabs' real widths, measured from invisible copies, so the choice never depends on guesses
    // (counts and translations change how wide they are).
    @State private var fullWidth: CGFloat = 640
    @State private var iconsWidth: CGFloat = 300
    @AppStorage(PilotLook.key) private var classic = false
    @Namespace private var tabSpace

    private var style: Style {
        available >= fullWidth ? .full : available >= iconsWidth ? .icons : .menu
    }

    var body: some View {
        // (8.4) One set of lookups for every tab, instead of each tab building its own.
        let ix = model.listIndex()
        let counts = Dictionary(uniqueKeysWithValues: MailFilter.visible.map { ($0, $0 == .inbox ? 0 : model.count($0, index: ix)) })
        Group {
            if style == .menu {
                Menu {
                    ForEach(MailFilter.visible) { f in
                        Button { model.mailFilter = f } label: {
                            Label(counts[f, default: 0] > 0 ? "\(f.displayTitle) (\(counts[f, default: 0]))" : f.displayTitle, systemImage: f.icon)
                        }
                    }
                } label: {
                    Label(model.mailFilter.displayTitle, systemImage: model.mailFilter.icon).labelStyle(.titleAndIcon)
                }
                .fixedSize()
            } else {
                tabs(style, counts)
            }
        }
        // Invisible measuring copies (they take no space).
        .background(alignment: .leading) {
            ZStack(alignment: .leading) {
                tabs(.full, counts, measuring: true).onGeometryChange(for: CGFloat.self) { $0.size.width.rounded() } action: { w in if abs(fullWidth - w) > 1 { fullWidth = w } }
                tabs(.icons, counts, measuring: true).onGeometryChange(for: CGFloat.self) { $0.size.width.rounded() } action: { w in if abs(iconsWidth - w) > 1 { iconsWidth = w } }
            }
            .hidden()
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }

    private func tabs(_ style: Style, _ counts: [MailFilter: Int], measuring: Bool = false) -> some View {
        HStack(spacing: 2) {
            ForEach(MailFilter.visible) { f in
                tab(f, style: style, count: counts[f, default: 0], measuring: measuring)
            }
        }
        .padding(2)
        // Classic: its own grey track. Modern: the toolbar's Liquid Glass is the track.
        .background(RoundedRectangle(cornerRadius: 8).fill(classic ? Color.secondary.opacity(0.12) : .clear))
        .fixedSize()
        .pilotDimWhenInactive()
    }

    private func tab(_ f: MailFilter, style: Style, count: Int, measuring: Bool) -> some View {
        let on = model.mailFilter == f
        return Button { withPilotAnimation { model.mailFilter = f } } label: {
            HStack(spacing: 4) {
                Image(systemName: f.icon)
                if style == .full { Text(f.displayTitle).lineLimit(1) }
                if count > 0 {
                    Text(count > 99 ? "99+" : "\(count)")
                        .font(.caption2.monospacedDigit().bold())
                        .pilotRollingNumber(count)
                        .frame(minWidth: 16)
                        .padding(.horizontal, 4).padding(.vertical, 1)
                        .background(Capsule().fill(on ? Color.white.opacity(0.25) : Color.secondary.opacity(0.18)))
                }
            }
            .padding(.horizontal, 9).padding(.vertical, 4)
            .foregroundStyle(on ? Color.white : Color.primary)
            .background {
                if on {
                    // Modern: the highlight slides from tab to tab.
                    if classic || measuring {
                        RoundedRectangle(cornerRadius: 6).fill(Color.accentColor)
                    } else {
                        Capsule().fill(Color.accentColor.gradient).matchedGeometryEffect(id: "selectedTab", in: tabSpace)
                    }
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(f.helpText)
    }
}
