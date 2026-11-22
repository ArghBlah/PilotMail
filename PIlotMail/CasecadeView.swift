import SwiftUI

enum AllDayStyle: String, CaseIterable, Identifiable {
    case full = "Full rows", compact = "Compact", hidden = "Hidden"
    var id: String { rawValue }
}
enum CascadeColor: String, CaseIterable, Identifiable {
    case bar = "Side bar", tint = "Tinted row", corner = "Corner square"
    var id: String { rawValue }
}

/// One continuous, scrollable list of everything coming up, soonest first, across every calendar.
struct CascadeView: View {
    @Environment(AppModel.self) private var model
    @AppStorage("allDayStyle") private var allDayStyle: AllDayStyle = .compact
    @AppStorage("cascadeColor") private var colorStyle: CascadeColor = .bar
    @AppStorage("keepFinished") private var keepFinished = true
    @State private var editing: CalEvent?
    @State private var creating = false
    @State private var showCalendars = false
    @State private var todoDraft: TodoDraft?

    var body: some View {
        @Bindable var model = model
        TimelineView(.periodic(from: .now, by: 30)) { timeline in
            let now = timeline.date
            let list = visible(now: now)
            VStack(spacing: 0) {
                controls
                Divider()
                if list.isEmpty {
                    ContentUnavailableView("Nothing coming up", systemImage: "calendar",
                                           description: Text(model.accounts.isEmpty ? "Add a Google account first." : "Enjoy the free time."))
                } else {
                    ScrollViewReader { proxy in
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 4) {
                                ForEach(Array(list.enumerated()), id: \.element.id) { i, ev in
                                    if showNowLine(before: i, in: list, now: now) { NowLine(now: now).id("now") }
                                    CascadeRow(event: ev, now: now,
                                               firstOfDay: i == 0 || !Calendar.current.isDate(list[i - 1].start, inSameDayAs: ev.start),
                                               compact: ev.allDay && allDayStyle == .compact,
                                               colorStyle: colorStyle)
                                        .onTapGesture { editing = ev }
                                        .contextMenu {
                                            Button("Edit…") { editing = ev }
                                            Button("Add a to-do for this") {
                                                var d = TodoDraft(title: "Prepare for \(ev.title)")
                                                d.due = ev.start
                                                todoDraft = d
                                            }
                                            if let link = ev.htmlLink, let url = URL(string: link) { Link("Open in Google Calendar", destination: url) }
                                            Divider()
                                            Button("Delete event", role: .destructive) { Task { await model.deleteEvent(ev) } }
                                        }
                                }
                                if !list.contains(where: { $0.end > now && !$0.allDay }) { NowLine(now: now).id("now") }
                            }
                            .padding(16)
                        }
                        .onAppear { proxy.scrollTo("now", anchor: .top) }
                    }
                }
            }
        }
        .sheet(item: $editing) { EventEditor(event: $0) }
        .sheet(isPresented: $creating) { EventEditor(event: nil) }
        .sheet(item: $todoDraft) { TodoEditor(draft: $0) }
    }

    private var controls: some View {
        @Bindable var model = model
        return HStack(spacing: 12) {
            Text("Cascade").font(.title2.bold())
            Picker("Look ahead", selection: $model.cascadeMonths) {
                ForEach([1, 2, 3, 6, 12], id: \.self) { Text("\($0) month\($0 == 1 ? "" : "s")").tag($0) }
            }
            .fixedSize()
            .onChange(of: model.cascadeMonths) { Task { await model.refresh() } }
            Picker("All-day", selection: $allDayStyle) { ForEach(AllDayStyle.allCases) { Text($0.rawValue).tag($0) } }
                .fixedSize()
            Picker("Color", selection: $colorStyle) { ForEach(CascadeColor.allCases) { Text($0.rawValue).tag($0) } }
                .fixedSize()
            Toggle("Keep finished", isOn: $keepFinished).toggleStyle(.checkbox)
                .help("Keep today's finished events visible (dimmed)")
            Spacer()
            Button { showCalendars.toggle() } label: { Label("Calendars", systemImage: "line.3.horizontal.decrease.circle") }
                .popover(isPresented: $showCalendars) { CalendarToggles().padding().frame(width: 320) }
            Button { creating = true } label: { Label("New event", systemImage: "plus") }
                .keyboardShortcut("e", modifiers: [.command, .shift])
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
    }

    private func visible(now: Date) -> [CalEvent] {
        let startOfToday = Calendar.current.startOfDay(for: now)
        let included = Set(model.includedAccounts.map(\.email))
        return model.events.filter { ev in
            guard included.contains(ev.account) else { return false }
            if ev.allDay && allDayStyle == .hidden { return false }
            if ev.end > now { return true }
            return keepFinished && ev.end >= startOfToday && !ev.allDay
        }
    }

    private func showNowLine(before i: Int, in list: [CalEvent], now: Date) -> Bool {
        let ev = list[i]
        guard !ev.allDay, ev.end > now else { return false }
        // First timed event that hasn't finished yet.
        return !list[..<i].contains { !$0.allDay && $0.end > now }
    }
}

struct NowLine: View {
    let now: Date
    var body: some View {
        HStack(spacing: 6) {
            Text(now.formatted(date: .omitted, time: .shortened)).font(.caption.bold()).foregroundStyle(.red)
                .frame(width: 92, alignment: .trailing)
            Circle().fill(.red).frame(width: 8, height: 8)
            Rectangle().fill(.red).frame(height: 1.5)
        }
        .padding(.vertical, 4)
    }
}

struct CascadeRow: View {
    @Environment(AppModel.self) private var model
    let event: CalEvent
    let now: Date
    let firstOfDay: Bool
    let compact: Bool
    let colorStyle: CascadeColor

    var body: some View {
        let color = Color(hex: event.calendarColor)
        let happening = !event.allDay && event.start <= now && event.end > now
        let finished = event.end <= now
        HStack(alignment: .top, spacing: 10) {
            // Date column (bold on the first event of each day)
            VStack(alignment: .trailing, spacing: 0) {
                if firstOfDay {
                    Text(dayLabel).font(.caption.bold())
                }
                if !event.allDay {
                    Text(event.start.formatted(date: .omitted, time: .shortened)).font(.caption).foregroundStyle(.secondary)
                }
            }
            .frame(width: 92, alignment: .trailing)

            HStack(alignment: .top, spacing: 8) {
                if colorStyle == .bar {
                    RoundedRectangle(cornerRadius: 2).fill(color).frame(width: 4)
                }
                VStack(alignment: .leading, spacing: 2) {
                    HStack {
                        Text(event.title).font(compact ? .callout : .body.weight(.medium)).lineLimit(1)
                        if event.allDay { Text("all day").font(.caption2).foregroundStyle(.secondary) }
                        Spacer()
                        Text(relative).font(.caption).foregroundStyle(happening ? .red : .secondary)
                    }
                    if !compact {
                        HStack(spacing: 8) {
                            if !event.allDay {
                                Text("\(event.start.formatted(date: .omitted, time: .shortened)) – \(event.end.formatted(date: .omitted, time: .shortened))")
                            }
                            if !event.location.isEmpty { Label(event.location, systemImage: "mappin").lineLimit(1) }
                            Text(event.calendarName).foregroundStyle(color)
                        }
                        .font(.caption).foregroundStyle(.secondary)
                    }
                }
                if colorStyle == .corner {
                    RoundedRectangle(cornerRadius: 2).fill(color).frame(width: 10, height: 10)
                }
            }
            .padding(.horizontal, 10).padding(.vertical, compact ? 4 : 8)
            .background {
                RoundedRectangle(cornerRadius: 8)
                    .fill(colorStyle == .tint ? color.opacity(0.14) : Color(nsColor: .controlBackgroundColor))
            }
            .overlay { if happening { HappeningBand(color: color) } }
            .opacity(finished ? 0.45 : 1)
        }
        .contentShape(Rectangle())
    }

    private var dayLabel: String {
        let cal = Calendar.current
        if cal.isDateInToday(event.start) { return "Today" }
        if cal.isDateInTomorrow(event.start) { return "Tomorrow" }
        return event.start.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day())
    }

    /// "in 25 min", "now · 10 min left", "in 3 days" — helps with time blindness.
    private var relative: String {
        if event.end <= now { return "finished" }
        if event.start <= now {
            let left = Int(event.end.timeIntervalSince(now) / 60)
            return event.allDay ? "today" : "now · \(left) min left"
        }
        let mins = Int(event.start.timeIntervalSince(now) / 60)
        if mins < 60 { return "in \(mins) min" }
        if mins < 60 * 24 { return "in \(mins / 60) h \(mins % 60) m" }
        let days = Calendar.current.dateComponents([.day], from: Calendar.current.startOfDay(for: now),
                                                   to: Calendar.current.startOfDay(for: event.start)).day ?? 0
        return days == 1 ? "tomorrow" : "in \(days) days"
    }
}

/// The animated glow on whatever is happening right now.
struct HappeningBand: View {
    let color: Color
    @State private var phase = false
    var body: some View {
        GeometryReader { geo in
            RoundedRectangle(cornerRadius: 8)
                .stroke(color, lineWidth: 2)
                .overlay(
                    LinearGradient(colors: [.clear, color.opacity(0.35), .clear], startPoint: .leading, endPoint: .trailing)
                        .frame(width: geo.size.width / 3)
                        .offset(x: phase ? geo.size.width : -geo.size.width / 3)
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                    , alignment: .leading)
                .clipShape(RoundedRectangle(cornerRadius: 8))
        }
        .allowsHitTesting(false)
        .onAppear { withAnimation(.linear(duration: 2.4).repeatForever(autoreverses: false)) { phase = true } }
    }
}

/// Per-calendar show/hide switches (also in Settings).
struct CalendarToggles: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(model.accounts) { a in
                Text(a.email).font(.caption.bold()).foregroundStyle(.secondary)
                ForEach(model.calendars[a.email] ?? [], id: \.id) { cal in
                    let key = "\(a.email)|\(cal.id)"
                    Toggle(isOn: Binding(
                        get: { !model.hiddenCalendars.contains(key) },
                        set: { show in
                            if show { model.hiddenCalendars.remove(key) } else { model.hiddenCalendars.insert(key) }
                            Task { await model.refresh() }
                        })) {
                        HStack {
                            Circle().fill(Color(hex: cal.backgroundColor ?? "#888888")).frame(width: 10, height: 10)
                            Text(cal.name).lineLimit(1)
                        }
                    }
                    .toggleStyle(.checkbox)
                }
            }
        }
    }
}
