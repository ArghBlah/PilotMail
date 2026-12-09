import Foundation
import AppIntents

// MARK: - Quiet Times Core (Cross-platform, shared by macOS & iOS)
//
// Work hours per account, Focus Filters (SetFocusFilterIntent works on both macOS and iOS),
// and Gmail automatic reply (vacation settings) API.

struct WorkHours: Codable, Equatable {
    var on = false
    var days: Set<Int> = [2, 3, 4, 5, 6]          // Calendar weekdays: 1 = Sunday … 7 = Saturday
    var start = 9 * 60                            // minutes after midnight
    var end = 17 * 60 + 30

    func contains(_ date: Date) -> Bool {
        guard on else { return true }
        let cal = Calendar.current
        let c = cal.dateComponents([.weekday, .hour, .minute], from: date)
        guard let wd = c.weekday, days.contains(wd) else { return false }
        let m = (c.hour ?? 0) * 60 + (c.minute ?? 0)
        return start <= end ? (m >= start && m < end) : (m >= start || m < end)
    }
}

@MainActor @Observable
final class QuietTimes {
    static let shared = QuietTimes()

    private(set) var hours: [String: WorkHours] = [:]
    @ObservationIgnored private let d = UserDefaults.standard

    private init() {
        if let data = d.data(forKey: "workHours"), let h = try? JSONDecoder().decode([String: WorkHours].self, from: data) {
            hours = h
        }
    }

    func hours(for account: String) -> WorkHours { hours[account] ?? WorkHours() }

    func setHours(_ h: WorkHours, for account: String) {
        hours[account] = h
        if let data = try? JSONEncoder().encode(hours) { d.set(data, forKey: "workHours") }
    }

    var focusPausesMail: Bool { d.bool(forKey: "focusPauseMail") }
    var focusAllowsVIPs: Bool { d.object(forKey: "focusAllowVIPs") as? Bool ?? true }
    var focusAccounts: [String] { d.stringArray(forKey: "focusAccounts") ?? [] }

    /// Whether a mail alert for this account should go out now. `important`: a VIP or an awaited reply.
    func allowsAlert(account: String, important: Bool, at date: Date = Date()) -> Bool {
        guard hours(for: account).contains(date) else { return false }
        let only = focusAccounts
        if !only.isEmpty && !only.contains(account.lowercased()) { return false }
        if focusPausesMail { return important && focusAllowsVIPs }
        return true
    }

    /// What's quiet right now, if anything.
    var summary: String? {
        if focusPausesMail { return focusAllowsVIPs ? "Focus: mail alerts paused (VIPs still come through)" : "Focus: mail alerts paused" }
        if !focusAccounts.isEmpty { return "Focus: alerts only for \(focusAccounts.joined(separator: ", "))" }
        return nil
    }
}

// MARK: Focus filter (works in macOS System Settings → Focus & iOS Settings → Focus)

struct PilotFocusFilter: SetFocusFilterIntent {
    static let title: LocalizedStringResource = "Pilot Mail"
    static let description: IntentDescription? = IntentDescription("Choose which mail alerts Pilot Mail sends during this Focus.")

    @Parameter(title: "Pause mail alerts", default: true)
    var pauseMail: Bool

    @Parameter(title: "Still alert for VIPs and awaited replies", default: true)
    var allowVIPs: Bool

    @Parameter(title: "Only these accounts (leave empty for all)", default: [])
    var accounts: [String]

    var displayRepresentation: DisplayRepresentation {
        let what = pauseMail ? (allowVIPs ? "Alerts paused, VIPs still come through" : "Mail alerts paused") : "Mail alerts on"
        let which = accounts.isEmpty ? "" : " · \(accounts.joined(separator: ", "))"
        return DisplayRepresentation(title: "Pilot Mail", subtitle: "\(what)\(which)")
    }

    func perform() async throws -> some IntentResult {
        let d = UserDefaults.standard
        d.set(pauseMail, forKey: "focusPauseMail")
        d.set(allowVIPs, forKey: "focusAllowVIPs")
        d.set(accounts.map { $0.lowercased().trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }, forKey: "focusAccounts")
        return .result()
    }
}

// MARK: Out of office (Gmail API)

struct GmailVacation: Codable, Sendable, Equatable {
    var enableAutoReply: Bool = false
    var responseSubject: String? = nil
    var responseBodyPlainText: String? = nil
    var responseBodyHtml: String? = nil
    var restrictToContacts: Bool? = nil
    var restrictToDomain: Bool? = nil
    var startTime: String? = nil
    var endTime: String? = nil

    var start: Date? {
        get { startTime.flatMap(Double.init).map { Date(timeIntervalSince1970: $0 / 1000) } }
        set { startTime = newValue.map { String(Int64($0.timeIntervalSince1970 * 1000)) } }
    }
    var end: Date? {
        get { endTime.flatMap(Double.init).map { Date(timeIntervalSince1970: $0 / 1000) } }
        set { endTime = newValue.map { String(Int64($0.timeIntervalSince1970 * 1000)) } }
    }
}

extension GmailAPI {
    private static let vacationURL = "https://gmail.googleapis.com/gmail/v1/users/me/settings/vacation"

    func vacation() async throws -> GmailVacation {
        try await client.get(GmailVacation.self, Self.vacationURL)
    }

    func setVacation(_ v: GmailVacation) async throws {
        _ = try await client.request("PUT", Self.vacationURL, body: try JSONEncoder().encode(v))
    }
}
