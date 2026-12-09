import Foundation
import EventKit
import UIKit
import SwiftUI

// MARK: - Apple Calendar (EventKit) on iPhone

struct PhoneAppleCalInfo: Identifiable, Hashable {
    let id: String
    let title: String
    let colorHex: String
    let source: String
    let editable: Bool
}

@MainActor @Observable
final class PhoneAppleCalendar {
    static let shared = PhoneAppleCalendar()
    nonisolated static let accountKey = "apple"

    let store = EKEventStore()

    var enabled: Bool = UserDefaults.standard.bool(forKey: "phoneUseAppleCalendar") {
        didSet { UserDefaults.standard.set(enabled, forKey: "phoneUseAppleCalendar") }
    }

    var hidden: Set<String> = Set(UserDefaults.standard.stringArray(forKey: "phoneHiddenAppleCalendars") ?? []) {
        didSet { UserDefaults.standard.set(Array(hidden), forKey: "phoneHiddenAppleCalendars") }
    }

    private(set) var calendars: [PhoneAppleCalInfo] = []
    private(set) var statusText: String = ""

    private init() {
        refreshStatus()
        if enabled && hasAccess {
            reloadCalendars()
        }
    }

    var hasAccess: Bool {
        EKEventStore.authorizationStatus(for: .event) == .fullAccess
    }

    func refreshStatus() {
        switch EKEventStore.authorizationStatus(for: .event) {
        case .fullAccess: statusText = "Connected"
        case .notDetermined: statusText = "Not connected yet"
        case .denied, .restricted: statusText = "Access is off. Turn it on in iPhone Settings → Privacy & Security → Calendars."
        case .writeOnly: statusText = "Pilot Mail can only add events. Allow Full Access in iPhone Settings → Privacy & Security → Calendars."
        @unknown default: statusText = "Unknown"
        }
    }

    func requestAccess() async -> Bool {
        switch EKEventStore.authorizationStatus(for: .event) {
        case .fullAccess:
            refreshStatus()
            reloadCalendars()
            return true
        case .notDetermined:
            let granted = (try? await store.requestFullAccessToEvents()) ?? false
            refreshStatus()
            if granted {
                reloadCalendars()
                hideGoogleDuplicatesOnce()
            }
            return granted
        default:
            refreshStatus()
            return false
        }
    }

    func reloadCalendars() {
        guard hasAccess else { calendars = []; return }
        calendars = store.calendars(for: .event).map { c in
            PhoneAppleCalInfo(
                id: c.calendarIdentifier,
                title: c.title,
                colorHex: UIColor(cgColor: c.cgColor).hexString,
                source: c.source?.title ?? "",
                editable: c.allowsContentModifications
            )
        }
        .sorted { ($0.source, $0.title) < ($1.source, $1.title) }
    }

    func isVisible(_ id: String) -> Bool {
        !hidden.contains("\(Self.accountKey)|\(id)")
    }

    func setVisible(_ id: String, _ visible: Bool) {
        let key = "\(Self.accountKey)|\(id)"
        if visible { hidden.remove(key) } else { hidden.insert(key) }
    }

    func events(from: Date, to: Date) -> [CalEvent] {
        guard enabled, hasAccess else { return [] }
        let cals = store.calendars(for: .event).filter { isVisible($0.calendarIdentifier) }
        guard !cals.isEmpty else { return [] }
        let predicate = store.predicateForEvents(withStart: from, end: to, calendars: cals)
        return store.events(matching: predicate).map { e in
            CalEvent(
                account: Self.accountKey,
                calendarID: e.calendar.calendarIdentifier,
                calendarName: e.calendar.title,
                calendarColor: UIColor(cgColor: e.calendar.cgColor).hexString,
                eventID: "\(e.eventIdentifier ?? e.calendarItemIdentifier)@\(Int(e.startDate.timeIntervalSince1970))",
                title: e.title ?? "(no title)",
                start: e.startDate,
                end: e.endDate,
                allDay: e.isAllDay,
                location: e.location ?? "",
                notes: e.notes ?? "",
                htmlLink: nil,
                seriesID: e.hasRecurrenceRules ? e.calendarItemIdentifier : nil,
                attendeeCount: (e.attendees ?? []).filter { !$0.isCurrentUser }.count
            )
        }
    }

    /// Editable Apple calendars formatted as PhoneCalendarChoice for the Calendar picker.
    func editableChoices() -> [PhoneCalendarChoice] {
        guard enabled, hasAccess else { return [] }
        reloadCalendars()
        return calendars.filter(\.editable).map { c in
            let entry = CalListEntry(
                id: c.id,
                summary: c.source.isEmpty ? c.title : "\(c.title) (\(c.source))",
                summaryOverride: nil,
                backgroundColor: c.colorHex,
                accessRole: "owner",
                selected: isVisible(c.id)
            )
            return PhoneCalendarChoice(account: Self.accountKey, entry: entry)
        }
    }

    private func find(_ eventID: String) -> EKEvent? {
        let parts = eventID.split(separator: "@").map(String.init)
        guard parts.count == 2, let ts = Double(parts[1]) else { return store.event(withIdentifier: eventID) }
        let start = Date(timeIntervalSince1970: ts)
        let predicate = store.predicateForEvents(withStart: start.addingTimeInterval(-60), end: start.addingTimeInterval(60), calendars: nil)
        return store.events(matching: predicate).first { $0.eventIdentifier == parts[0] }
            ?? store.event(withIdentifier: parts[0])
    }

    func save(calendarID: String, eventID: String?, title: String, start: Date, end: Date,
              allDay: Bool, location: String, notes: String) throws {
        let e = eventID.flatMap(find) ?? EKEvent(eventStore: store)
        if let cal = store.calendar(withIdentifier: calendarID) { e.calendar = cal }
        else if e.calendar == nil { e.calendar = store.defaultCalendarForNewEvents }
        e.title = title
        e.startDate = start
        e.endDate = allDay ? (Calendar.current.date(bySettingHour: 23, minute: 59, second: 0, of: end) ?? end) : end
        e.isAllDay = allDay
        e.location = location.isEmpty ? nil : location
        e.notes = notes.isEmpty ? nil : notes
        try store.save(e, span: .thisEvent, commit: true)
    }

    func delete(eventID: String) throws {
        guard let e = find(eventID) else { return }
        try store.remove(e, span: .thisEvent, commit: true)
    }

    /// Hide Google-sourced calendars inside Apple Calendar once to avoid showing duplicates next to Gmail calendars.
    private func hideGoogleDuplicatesOnce() {
        guard !UserDefaults.standard.bool(forKey: "phoneAppleDuplicatesHidden") else { return }
        for c in calendars where c.source.lowercased().contains("google") || c.source.lowercased().contains("gmail") {
            hidden.insert("\(Self.accountKey)|\(c.id)")
        }
        UserDefaults.standard.set(true, forKey: "phoneAppleDuplicatesHidden")
    }
}

private extension UIColor {
    var hexString: String {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        guard getRed(&r, green: &g, blue: &b, alpha: &a) else { return "#2E86AB" }
        return String(format: "#%02X%02X%02X", Int(round(r * 255)), Int(round(g * 255)), Int(round(b * 255)))
    }
}

// MARK: - Settings → Calendars

struct PhoneCalendarSettings: View {
    @Environment(PhoneModel.self) private var model
    @State private var apple = PhoneAppleCalendar.shared

    var body: some View {
        Form {
            Section {
                Toggle("Show Apple Calendar (iCloud, Exchange…)", isOn: Binding(
                    get: { apple.enabled },
                    set: { on in
                        if on {
                            Task {
                                let ok = await apple.requestAccess()
                                apple.enabled = ok
                                await reloadAll()
                            }
                        } else {
                            apple.enabled = false
                            Task { await reloadAll() }
                        }
                    }
                ))
                if !apple.statusText.isEmpty {
                    Text(apple.statusText)
                        .font(.caption)
                        .foregroundStyle(apple.hasAccess ? Color.secondary : Color.orange)
                }
            } header: {
                Text("Apple Calendar")
            } footer: {
                Text("Shows events from your iPhone's Calendar app alongside your Google calendars in Today and Calendar, and lets you add or edit events in them.")
            }

            if apple.enabled && apple.hasAccess && !apple.calendars.isEmpty {
                Section("Apple Calendars") {
                    ForEach(apple.calendars) { c in
                        Toggle(isOn: Binding(
                            get: { apple.isVisible(c.id) },
                            set: { v in
                                apple.setVisible(c.id, v)
                                Task { await reloadAll() }
                            }
                        )) {
                            HStack(spacing: 8) {
                                Circle().fill(Color(hex: c.colorHex)).frame(width: 10, height: 10)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(c.title)
                                    if !c.source.isEmpty {
                                        Text(c.source).font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
        .navigationTitle("Calendars")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            apple.refreshStatus()
            if apple.enabled && apple.hasAccess { apple.reloadCalendars() }
        }
    }

    private func reloadAll() async {
        await PhoneCalendarStore.shared.load(Date(), model: model, force: true)
        await model.loadEvents()
    }
}
