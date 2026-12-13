import SwiftUI
import Charts

/// Settings → Insights: how your to-dos are going, plus mailbox and calendar numbers.
struct InsightsView: View {
    @Environment(AppModel.self) private var model
    enum Period: Int, CaseIterable, Identifiable {
        case week = 7, month = 30, quarter = 90, all = 0
        var id: Int { rawValue }
        var label: String { [7: "7 days", 30: "30 days", 90: "90 days", 0: "All time"][rawValue]! }
    }
    @State private var period: Period = .month
    @State private var mail: [String: MailStats] = [:]
    @State private var loadingMail = false

    struct MailStats {
        var messages: Int?
        var threads: Int?
        var inbox: Int?
        var inboxUnread: Int?
        var spam: Int?
    }

    // MARK: Data

    private var all: [TodoItem] { model.todos.filter { $0.deletedAt == nil } }
    private var start: Date {
        period == .all ? .distantPast : Calendar.current.date(byAdding: .day, value: -period.rawValue, to: Date())!
    }
    private var created: [TodoItem] { all.filter { $0.createdAt >= start } }
    private var completed: [TodoItem] { all.filter { $0.done && ($0.doneAt ?? .distantPast) >= start } }
    private var open: [TodoItem] { all.filter { !$0.done } }
    private var overdue: [TodoItem] { open.filter(\.isOverdue) }

    private var completionRate: Double {
        guard !created.isEmpty else { return 0 }
        return Double(created.filter(\.done).count) / Double(created.count)
    }

    private var onTime: (onTime: Int, late: Int) {
        let withDue = completed.filter { $0.dueDate != nil }
        let ok = withDue.filter { ($0.doneAt ?? .distantFuture) <= ($0.dueDate ?? .distantPast) }.count
        return (ok, withDue.count - ok)
    }

    private var medianDaysToFinish: Double? {
        let spans = completed.compactMap { t in t.doneAt.map { $0.timeIntervalSince(t.createdAt) / 86400 } }.sorted()
        guard !spans.isEmpty else { return nil }
        return spans[spans.count / 2]
    }

    /// Days in a row (ending today or yesterday) with at least one thing finished.
    private var streak: Int {
        let cal = Calendar.current
        let days = Set(all.compactMap { $0.doneAt.map { cal.startOfDay(for: $0) } })
        var day = cal.startOfDay(for: Date())
        if !days.contains(day) { day = cal.date(byAdding: .day, value: -1, to: day)! }
        var n = 0
        while days.contains(day) { n += 1; day = cal.date(byAdding: .day, value: -1, to: day)! }
        return n
    }

    private struct DayCount: Identifiable { let id = UUID(); let day: Date; let count: Int; let kind: String }

    /// Added vs finished per day (last 14 days) or per week (longer periods).
    private var activity: [DayCount] {
        let cal = Calendar.current
        let weekly = period != .week
        let buckets = weekly ? (period == .all ? 12 : max(4, period.rawValue / 7)) : 14
        var out: [DayCount] = []
        for i in (0..<buckets).reversed() {
            let comp: Calendar.Component = weekly ? .weekOfYear : .day
            guard let s = cal.date(byAdding: comp, value: -i, to: weekly ? cal.dateInterval(of: .weekOfYear, for: Date())!.start : cal.startOfDay(for: Date())),
                  let e = cal.date(byAdding: comp, value: 1, to: s) else { continue }
            out.append(DayCount(day: s, count: all.filter { $0.createdAt >= s && $0.createdAt < e }.count, kind: "Added"))
            out.append(DayCount(day: s, count: all.filter { ($0.doneAt ?? .distantPast) >= s && ($0.doneAt ?? .distantPast) < e }.count, kind: "Finished"))
        }
        return out
    }

    private var bestWeekday: String? {
        let cal = Calendar.current
        let counts = Dictionary(grouping: all.compactMap(\.doneAt), by: { cal.component(.weekday, from: $0) }).mapValues(\.count)
        guard let best = counts.max(by: { $0.value < $1.value }) else { return nil }
        return cal.weekdaySymbols[best.key - 1]
    }

    private struct Breakdown: Identifiable { let id: String; let name: String; let color: Color; let open: Int; let done: Int }

    private var byProject: [Breakdown] {
        var rows = model.projects.map { p in
            Breakdown(id: p.id, name: p.name, color: Color(hex: p.colorHex),
                      open: open.filter { $0.projectID == p.id }.count,
                      done: completed.filter { $0.projectID == p.id }.count)
        }
        rows.append(Breakdown(id: "none", name: "No project", color: .gray,
                              open: open.filter { $0.projectID == nil }.count, done: completed.filter { $0.projectID == nil }.count))
        return rows.filter { $0.open + $0.done > 0 }.sorted { $0.open + $0.done > $1.open + $1.done }
    }

    private var byTag: [Breakdown] {
        model.tags.map { t in
            Breakdown(id: t.id, name: t.name, color: Color(hex: t.colorHex),
                      open: open.filter { $0.tagIDs.contains(t.id) }.count,
                      done: completed.filter { $0.tagIDs.contains(t.id) }.count)
        }
        .filter { $0.open + $0.done > 0 }
        .sorted { $0.open + $0.done > $1.open + $1.done }
    }

    private var sources: [(String, Int)] {
        let fromEmail = created.filter { $0.conversationKey != nil }.count
        let captured = created.filter { $0.conversationKey == nil && $0.notes.contains("Captured") }.count
        return [("From emails", fromEmail), ("Quick capture", captured), ("Typed in", created.count - fromEmail - captured)]
    }

    // MARK: Layout

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                HStack {
                    HStack(spacing: 8) {
                        Text("Insights").font(.title.bold())
                        DayPhaseIcon()
                    }
                    Spacer()
                    PilotSegments(selection: $period, options: Period.allCases.map { ($0, $0.label) }).fixedSize()
                }
                if tiles { tileLayout } else { listLayout }
            }
            .padding(20)
        }
        .themedBackground()
        .task { await loadMailStats() }
    }

    @AppStorage(DashboardTiles.key) private var tiles = false

    /// The usual layout: headline numbers, then cards stacked down the page.
    @ViewBuilder private var listLayout: some View {
        headlineNumbers
        card("Added vs. finished") { activityChart }
        card("Your estimates") { EstimateInsights() }
        HStack(alignment: .top, spacing: 14) {
            card("By project") { projectBreakdown }
            card("By tag") { tagBreakdown }
        }
        HStack(alignment: .top, spacing: 14) {
            card("By priority") { priorityBreakdown }
            card("Where to-dos come from") { sourcesList }
        }
        card("Mailboxes") { mailboxes }
        card("Calendar") { calendarNumbers }
    }

    /// Tiles: a dashboard grid. The four numbers that matter most are big, everything else is a tile
    /// you can take in at a glance. Every tile shares the width it's given (none can push the
    /// others off the edge, which a Grid sized to its widest content did in 4.3).
    @ViewBuilder private var tileLayout: some View {
        VStack(spacing: 12) {
            HStack(spacing: 12) {
                bigTile("\(completed.count)", "finished", "checkmark.circle.fill", .green)
                bigTile("\(streak)", "day streak", "flame.fill", .orange)
                bigTile("\(overdue.count)", "overdue", "exclamationmark.triangle.fill", overdue.isEmpty ? .gray : .red)
                bigTile("\(Int((completionRate * 100).rounded()))%", "done of added", "percent", .purple)
            }
            HStack(alignment: .top, spacing: 12) {
                DashTile(title: "Added vs. finished", symbol: "chart.bar.fill", tint: .blue) { activityChart }
                    .layoutPriority(1)
                DashTile(title: "At a glance", symbol: "sparkles", tint: .indigo) {
                    VStack(alignment: .leading, spacing: 8) {
                        miniStat("\(created.count)", "added")
                        miniStat("\(open.count)", "still open")
                        miniStat("\(onTime.onTime)/\(onTime.onTime + onTime.late)", "on time")
                        miniStat(medianDaysToFinish.map { $0 < 1 ? "<1" : String(format: "%.0f", $0) } ?? "–", "days to finish")
                    }
                }
                .frame(width: 190)
            }
            .fixedSize(horizontal: false, vertical: true)
            HStack(alignment: .top, spacing: 12) {
                DashTile(title: "By project", symbol: "folder.fill", tint: .teal) { projectBreakdown }
                DashTile(title: "By tag", symbol: "tag.fill", tint: .pink) { tagBreakdown }
            }
            .fixedSize(horizontal: false, vertical: true)
            HStack(alignment: .top, spacing: 12) {
                DashTile(title: "By priority", symbol: "flag.fill", tint: .red) { priorityBreakdown }
                DashTile(title: "Where to-dos come from", symbol: "tray.and.arrow.down.fill", tint: .blue) { sourcesList }
                DashTile(title: "Calendar", symbol: "calendar", tint: .orange) { calendarNumbers }
            }
            .fixedSize(horizontal: false, vertical: true)
            DashTile(title: "Your estimates", symbol: "hourglass", tint: .purple) { EstimateInsights() }
            DashTile(title: "Mailboxes", symbol: "envelope.fill", tint: .blue) { mailboxes }
        }
        .frame(maxWidth: .infinity)
    }

    private func bigTile(_ value: String, _ label: String, _ icon: String, _ color: Color) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Image(systemName: icon).font(.title3).foregroundStyle(color)
            Text(value).font(.system(size: 34, weight: .bold, design: .rounded)).monospacedDigit()
                .lineLimit(1).minimumScaleFactor(0.6)
                .pilotRollingNumber(value)
            Text(label).font(.callout).foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.8)
        }
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(LinearGradient(colors: [color.opacity(0.18), color.opacity(0.05)], startPoint: .topLeading, endPoint: .bottomTrailing),
                    in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(color.opacity(0.18)))
    }

    private func miniStat(_ value: String, _ label: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(value).font(.headline).monospacedDigit()
            Text(label).font(.caption).foregroundStyle(.secondary)
        }
    }

    // MARK: Pieces (shared by both layouts)

    private var headlineNumbers: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 4), spacing: 10) {
            tile("\(completed.count)", "finished", "checkmark.circle.fill", .green)
            tile("\(created.count)", "added", "plus.circle.fill", .blue)
            tile("\(Int((completionRate * 100).rounded()))%", "of added are done", "percent", .purple)
            tile("\(streak)", "day streak", "flame.fill", .orange)
            tile("\(open.count)", "still open", "circle", .secondary)
            tile("\(overdue.count)", "overdue", "exclamationmark.triangle.fill", .red)
            tile("\(onTime.onTime)/\(onTime.onTime + onTime.late)", "finished on time", "clock.badge.checkmark", .teal)
            tile(medianDaysToFinish.map { $0 < 1 ? "<1" : String(format: "%.0f", $0) } ?? "–", "days to finish (typical)", "hourglass", .indigo)
        }
    }

    @ViewBuilder private var activityChart: some View {
        Chart(activity) { d in
            BarMark(x: .value("Date", d.day, unit: period == .week ? .day : .weekOfYear),
                    y: .value("Count", d.count))
                .foregroundStyle(by: .value("Kind", d.kind))
                .position(by: .value("Kind", d.kind))
        }
        .chartForegroundStyleScale(["Added": Color.blue.opacity(0.6), "Finished": Color.green])
        .frame(height: 180)
        if let d = bestWeekday {
            Text("You finish the most on \(d)s.").font(.caption).foregroundStyle(.secondary)
        }
    }

    private var projectBreakdown: some View { breakdownList(byProject) }

    @ViewBuilder private var tagBreakdown: some View {
        if byTag.isEmpty { Text("No tagged to-dos yet.").font(.caption).foregroundStyle(.secondary) }
        else { breakdownList(byTag) }
    }

    @ViewBuilder private var priorityBreakdown: some View {
        ForEach(Priority.allCases.reversed()) { p in
            let made = created.filter { $0.priority == p }
            let rate = made.isEmpty ? 0 : Double(made.filter(\.done).count) / Double(made.count)
            HStack {
                Text(p.label).frame(width: 60, alignment: .leading)
                ProgressView(value: rate).tint(p == .high ? .red : p == .normal ? .accentColor : .gray)
                Text(made.isEmpty ? "–" : "\(Int(rate * 100))%").font(.caption).frame(width: 40, alignment: .trailing)
            }
        }
        Text("Share of to-dos added in this period that are done.").font(.caption2).foregroundStyle(.secondary)
    }

    @ViewBuilder private var sourcesList: some View {
        ForEach(sources, id: \.0) { s in
            HStack { Text(s.0); Spacer(); Text("\(s.1)").monospacedDigit() }
        }
    }

    @ViewBuilder private var mailboxes: some View {
        if loadingMail { ProgressView().controlSize(.small) }
        ForEach(model.accounts) { a in
            let s = mail[a.email]
            HStack(alignment: .firstTextBaseline) {
                Circle().fill(Color(hex: a.colorHex)).frame(width: 8, height: 8)
                Text(a.email).lineLimit(1)
                Spacer()
                stat(s?.messages, "messages")
                stat(s?.threads, "conversations")
                stat(s?.inbox, "in inbox")
                stat(s?.inboxUnread, "unread")
            }
        }
        Divider()
        HStack {
            Text("Waiting for reminders: \(model.reminderThreads.count) · Set aside: \(model.setAsideThreads.count)")
            Spacer()
            Text("Saved on this Mac: \(MessageCache.sizeDescription())")
        }
        .font(.caption).foregroundStyle(.secondary)
        Text("Google doesn't share each mailbox's size in gigabytes with apps like this one, so these are message counts. You can see storage at one.google.com/storage.")
            .font(.caption2).foregroundStyle(.tertiary)
    }

    @ViewBuilder private var calendarNumbers: some View {
        let cal = Calendar.current
        let week = cal.dateInterval(of: .weekOfYear, for: Date()) ?? DateInterval(start: Date(), duration: 7 * 86400)
        let thisWeek = model.events.filter { !$0.allDay && $0.start >= week.start && $0.start < week.end }
        let hours = thisWeek.reduce(0.0) { $0 + $1.end.timeIntervalSince($1.start) } / 3600
        if tiles {
            VStack(alignment: .leading, spacing: 6) {
                miniStat("\(thisWeek.count)", "events this week")
                miniStat(String(format: "%.1f", hours), "hours booked")
                miniStat("\(model.completedEvents.count)", "ticked off")
            }
        } else {
            HStack {
                Text("This week: \(thisWeek.count) events, \(String(format: "%.1f", hours)) hours booked")
                Spacer()
                Text("Events ticked off: \(model.completedEvents.count)")
            }
            .font(.callout)
        }
    }

    private func tile(_ value: String, _ label: String, _ icon: String, _ color: Color) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Image(systemName: icon).foregroundStyle(color)
            Text(value).font(.system(.title2, design: .rounded, weight: .bold)).monospacedDigit()
                .pilotRollingNumber(value)
            Text(label).font(.caption).foregroundStyle(.secondary).lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.85), in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(color.opacity(0.16)))
        .shadow(color: .black.opacity(0.04), radius: 5, y: 2)
    }

    private func card<Content: View>(_ title: String, @ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title).font(.headline)
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.85), in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Color.primary.opacity(0.07)))
        .shadow(color: .black.opacity(0.04), radius: 6, y: 2)
    }

    private func breakdownList(_ rows: [Breakdown]) -> some View {
        let maxTotal = max(1, rows.map { $0.open + $0.done }.max() ?? 1)
        return VStack(alignment: .leading, spacing: 6) {
            ForEach(rows) { r in
                VStack(alignment: .leading, spacing: 2) {
                    HStack {
                        Circle().fill(r.color).frame(width: 8, height: 8)
                        Text(r.name).lineLimit(1)
                        Spacer()
                        Text("\(r.done) done · \(r.open) open").font(.caption).foregroundStyle(.secondary)
                    }
                    GeometryReader { geo in
                        HStack(spacing: 0) {
                            Rectangle().fill(r.color).frame(width: geo.size.width * CGFloat(r.done) / CGFloat(maxTotal))
                            Rectangle().fill(r.color.opacity(0.25)).frame(width: geo.size.width * CGFloat(r.open) / CGFloat(maxTotal))
                            Spacer(minLength: 0)
                        }
                        .clipShape(Capsule())
                    }
                    .frame(height: 6)
                }
            }
        }
    }

    private func stat(_ n: Int?, _ label: String) -> some View {
        VStack(alignment: .trailing, spacing: 0) {
            Text(n.map { $0.formatted() } ?? "–").monospacedDigit()
            Text(label).font(.caption2).foregroundStyle(.secondary)
        }
        .frame(width: 90, alignment: .trailing)
    }

    private func loadMailStats() async {
        loadingMail = true
        defer { loadingMail = false }
        for a in model.accounts {
            guard let svc = model.mail(a.email) else { continue }
            var s = MailStats()
            if let c = try? await svc.counts() {
                s.messages = c.messages; s.threads = c.threads; s.inbox = c.inbox; s.inboxUnread = c.inboxUnread
            }
            mail[a.email] = s
        }
    }
}
