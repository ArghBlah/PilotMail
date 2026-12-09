import SwiftUI
import AppIntents

// MARK: - Quiet times (macOS UI; shared WorkHours, QuietTimes, PilotFocusFilter, and GmailVacation live in QuietTimesCore.swift)

/// One Gmail account's automatic reply.
struct OutOfOfficeEditor: View {
    @Environment(AppModel.self) private var model
    let account: String
    @State private var v = GmailVacation()
    @State private var loaded = false
    @State private var message = ""
    @State private var hasEnd = false
    @State private var startDate = Date()
    @State private var endDate = Date().addingTimeInterval(7 * 86400)
    @State private var status: String?
    @State private var saving = false

    var body: some View {
        Group {
            if !loaded {
                HStack { ProgressView().controlSize(.small); Text("Checking Gmail…").foregroundStyle(.secondary) }
            } else {
                Toggle("Automatic reply", isOn: $v.enableAutoReply)
                if v.enableAutoReply {
                    TextField("Subject", text: Binding(get: { v.responseSubject ?? "" }, set: { v.responseSubject = $0 }),
                              prompt: Text("Out of office"))
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Message").font(.caption).foregroundStyle(.secondary)
                        TextEditor(text: $message)
                            .font(.body).frame(minHeight: 90)
                            .overlay(RoundedRectangle(cornerRadius: 5).stroke(.quaternary))
                    }
                    DatePicker("From", selection: $startDate, displayedComponents: [.date])
                    Toggle("Until", isOn: $hasEnd)
                    if hasEnd { DatePicker("Last day", selection: $endDate, in: startDate..., displayedComponents: [.date]) }
                    Toggle("Only reply to people in my contacts", isOn: Binding(get: { v.restrictToContacts ?? false },
                                                                                 set: { v.restrictToContacts = $0 }))
                    if account.split(separator: "@").last.map({ !["gmail.com", "googlemail.com"].contains($0.lowercased()) }) ?? false {
                        Toggle("Only reply to people at \(account.split(separator: "@").last ?? "")",
                               isOn: Binding(get: { v.restrictToDomain ?? false }, set: { v.restrictToDomain = $0 }))
                    }
                }
                HStack {
                    Button(saving ? "Saving…" : "Save to Gmail") { Task { await save() } }
                        .disabled(saving || (v.enableAutoReply && message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty))
                    if let status { Text(status).font(.caption).foregroundStyle(.secondary) }
                }
            }
        }
        .task(id: account) { await load() }
    }

    private var api: GmailAPI? { model.mail(account) as? GmailAPI }

    private func load() async {
        guard let api else { return }
        do {
            v = try await api.vacation()
            message = v.responseBodyPlainText ?? MIME.plainText(v.responseBodyHtml ?? "")
            if message.isEmpty { message = "Thanks for your email. I'm away and will reply when I'm back." }
            if v.responseSubject == nil { v.responseSubject = "Out of office" }
            startDate = v.start ?? Date()
            if let e = v.end { endDate = e; hasEnd = true }
            loaded = true
        } catch {
            status = "Couldn't read it from Gmail. If you signed in before 5.0, remove and add this account again so Pilot Mail may change Gmail settings."
            loaded = true
        }
    }

    private func save() async {
        guard let api else { return }
        saving = true
        defer { saving = false }
        var out = v
        out.responseBodyPlainText = message
        out.responseBodyHtml = nil
        let cal = Calendar.current
        out.start = v.enableAutoReply ? cal.startOfDay(for: startDate) : nil
        out.end = v.enableAutoReply && hasEnd ? cal.date(byAdding: .day, value: 1, to: cal.startOfDay(for: endDate)) : nil
        do {
            try await api.setVacation(out)
            v = out
            status = out.enableAutoReply
                ? "On. Gmail replies \(hasEnd ? "until the end of \(endDate.formatted(.dateTime.month().day()))" : "until you turn it off")."
                : "Off."
            QuietTimesStatus.shared.refresh(model)
        } catch {
            status = "Couldn't save: \(error.localizedDescription)"
        }
    }
}

/// Which accounts have an automatic reply on, for the reminder in the sidebar.
@MainActor @Observable
final class QuietTimesStatus {
    static let shared = QuietTimesStatus()
    private(set) var awayAccounts: [String] = []
    @ObservationIgnored private var checkedAt = Date.distantPast

    func refresh(_ model: AppModel, force: Bool = true) {
        guard force || Date().timeIntervalSince(checkedAt) > 3600 else { return }
        checkedAt = Date()
        Task {
            var away: [String] = []
            for a in model.accounts where a.imap == nil {
                guard let api = model.mail(a.email) as? GmailAPI, let v = try? await api.vacation(), v.enableAutoReply else { continue }
                if let e = v.end, e < Date() { continue }
                if let s = v.start, s > Date() { continue }
                away.append(a.email)
            }
            awayAccounts = away
        }
    }
}

/// "Automatic reply is on" at the bottom of the sidebar, so it isn't forgotten.
struct AwayReminder: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openSettings) private var openSettings
    @State private var status = QuietTimesStatus.shared

    var body: some View {
        Group {
            if !status.awayAccounts.isEmpty {
                Button { SettingsPages.show("day", part: "Quiet Times"); openSettings() } label: {
                    Label(status.awayAccounts.count == 1 ? "Automatic reply is on" : "Automatic replies are on",
                          systemImage: "airplane.departure")
                        .font(.caption).foregroundStyle(.orange)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 12).padding(.vertical, 6)
                .help(status.awayAccounts.joined(separator: ", ") + ". Turn it off in Settings → Your Day → Quiet Times.")
            }
        }
        .task { status.refresh(model, force: false) }
    }
}

// MARK: Settings → Quiet Times

struct QuietTimesSettings: View {
    @Environment(AppModel.self) private var model
    @State private var quiet = QuietTimes.shared
    @State private var pickedAway = ""

    var body: some View {
        Form {
            Section("Out of office") {
                let gmail = model.accounts.filter { $0.imap == nil }.map(\.email)
                if gmail.isEmpty {
                    Text("Add a Gmail account to set an automatic reply from here.").foregroundStyle(.secondary)
                } else {
                    if gmail.count > 1 {
                        Picker("Account", selection: $pickedAway) { ForEach(gmail, id: \.self) { Text($0).tag($0) } }
                    }
                    OutOfOfficeEditor(account: gmail.contains(pickedAway) ? pickedAway : gmail[0])
                        .id(gmail.contains(pickedAway) ? pickedAway : gmail[0])
                }
                if model.accounts.contains(where: { $0.imap != nil }) {
                    HStack {
                        Text("iCloud's automatic reply can only be changed on the iCloud website.").font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        Link("Open iCloud Mail", destination: URL(string: "https://www.icloud.com/mail")!).font(.caption)
                    }
                }
            }

            Section("Work hours") {
                Text("Outside these hours, that account's mail alerts wait. The mail still arrives; you just aren't pinged.")
                    .font(.caption).foregroundStyle(.secondary)
                ForEach(model.accounts.map(\.email), id: \.self) { email in
                    WorkHoursRow(account: email)
                }
            }

            Section("Focus") {
                Text("Pilot Mail can follow your Mac's Focus modes. In System Settings → Focus, choose a Focus (like Work or Sleep), scroll to Focus Filters, click Add Filter → Pilot Mail, and pick what it does during that Focus: pause mail alerts, still let VIPs through, or only alert for some accounts.")
                    .font(.caption).foregroundStyle(.secondary)
                Button("Open Focus Settings") {
                    NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Focus-Settings.extension")!)
                }
                if let s = quiet.summary {
                    Label(s, systemImage: "moon.fill").font(.callout).foregroundStyle(.purple)
                }
                Text("Sign-in codes and “time to leave” alerts always come through.").font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}

private struct WorkHoursRow: View {
    let account: String
    @State private var quiet = QuietTimes.shared

    var body: some View {
        let h = quiet.hours(for: account)
        VStack(alignment: .leading, spacing: 6) {
            Toggle(account, isOn: bind(\.on))
            if h.on {
                HStack(spacing: 4) {
                    ForEach([2, 3, 4, 5, 6, 7, 1], id: \.self) { wd in
                        let on = h.days.contains(wd)
                        Button(Calendar.current.veryShortWeekdaySymbols[wd - 1]) {
                            var n = h
                            if on { n.days.remove(wd) } else { n.days.insert(wd) }
                            quiet.setHours(n, for: account)
                        }
                        .buttonStyle(.bordered).tint(on ? Color.accentColor : nil).controlSize(.small)
                    }
                }
                HStack {
                    DatePicker("From", selection: time(\.start), displayedComponents: .hourAndMinute)
                    DatePicker("to", selection: time(\.end), displayedComponents: .hourAndMinute)
                }
                .fixedSize()
            }
        }
    }

    private func bind(_ k: WritableKeyPath<WorkHours, Bool>) -> Binding<Bool> {
        Binding(get: { quiet.hours(for: account)[keyPath: k] },
                set: { var h = quiet.hours(for: account); h[keyPath: k] = $0; quiet.setHours(h, for: account) })
    }

    private func time(_ k: WritableKeyPath<WorkHours, Int>) -> Binding<Date> {
        Binding(get: {
            let m = quiet.hours(for: account)[keyPath: k]
            return Calendar.current.date(bySettingHour: m / 60, minute: m % 60, second: 0, of: Date()) ?? Date()
        }, set: {
            let c = Calendar.current.dateComponents([.hour, .minute], from: $0)
            var h = quiet.hours(for: account)
            h[keyPath: k] = (c.hour ?? 0) * 60 + (c.minute ?? 0)
            quiet.setHours(h, for: account)
        })
    }
}
