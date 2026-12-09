import SwiftUI

// MARK: - Quiet Times on iPhone (backed by QuietTimesCore)
//
// Gmail Out of Office automatic reply, per-account Work Hours, and iOS Focus Filter status.

@MainActor @Observable
final class PhoneQuietTimesStatus {
    static let shared = PhoneQuietTimesStatus()
    private(set) var awayAccounts: [String] = []
    @ObservationIgnored private var checkedAt = Date.distantPast

    func refresh(_ model: PhoneModel, force: Bool = false) {
        guard force || Date().timeIntervalSince(checkedAt) > 3600 else { return }
        checkedAt = Date()
        Task {
            var away: [String] = []
            for a in model.accounts where !a.isIMAP {
                guard let api = model.mail(a.email) as? GmailAPI,
                      let v = try? await api.vacation(),
                      v.enableAutoReply else { continue }
                if let e = v.end, e < Date() { continue }
                if let s = v.start, s > Date() { continue }
                away.append(a.email)
            }
            awayAccounts = away
        }
    }
}

struct PhoneAwayBanner: View {
    @Environment(PhoneModel.self) private var model
    @State private var status = PhoneQuietTimesStatus.shared
    let openSettings: () -> Void

    var body: some View {
        if !status.awayAccounts.isEmpty {
            Button(action: openSettings) {
                HStack(spacing: 8) {
                    Image(systemName: "airplane.departure").foregroundStyle(.orange)
                    Text(status.awayAccounts.count == 1
                         ? "Automatic reply is on for \(status.awayAccounts[0])"
                         : "Automatic replies are on (\(status.awayAccounts.count) accounts)")
                        .font(.footnote)
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Spacer()
                    Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.secondary)
                }
            }
            .buttonStyle(.plain)
        }
    }
}

struct PhoneQuietTimesSettings: View {
    @Environment(PhoneModel.self) private var model
    @State private var quiet = QuietTimes.shared
    @State private var pickedAway = ""

    var body: some View {
        Form {
            Section {
                let gmail = model.accounts.filter { !$0.isIMAP }.map(\.email)
                if gmail.isEmpty {
                    Text("Add a Gmail account to set an automatic reply here.")
                        .font(.footnote).foregroundStyle(.secondary)
                } else {
                    if gmail.count > 1 {
                        Picker("Account", selection: $pickedAway) {
                            ForEach(gmail, id: \.self) { Text($0).tag($0) }
                        }
                    }
                    let active = gmail.contains(pickedAway) ? pickedAway : gmail[0]
                    PhoneOutOfOfficeEditor(account: active)
                        .id(active)
                }
                if model.accounts.contains(where: \.isIMAP) {
                    if let url = URL(string: "https://www.icloud.com/mail") {
                        Link(destination: url) {
                            Label("iCloud automatic reply (on icloud.com)", systemImage: "safari")
                        }
                    }
                }
            } header: {
                Text("Out of office")
            } footer: {
                Text("Saves directly to Gmail so automatic replies work even when Pilot Mail is closed.")
            }

            Section {
                if model.accounts.isEmpty {
                    Text("No accounts yet.").foregroundStyle(.secondary)
                }
                ForEach(model.accounts) { a in
                    PhoneWorkHoursRow(account: a.email)
                }
            } header: {
                Text("Work hours")
            } footer: {
                Text("Outside these hours, mail alerts for that account stay quiet. Your mail still arrives normally.")
            }

            Section {
                if let s = quiet.summary {
                    Label(s, systemImage: "moon.fill")
                        .font(.subheadline)
                        .foregroundStyle(.purple)
                } else {
                    Text("No Focus Filter active right now.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            } header: {
                Text("iOS Focus Filter")
            } footer: {
                Text("In iPhone Settings → Focus, pick a Focus (Work, Sleep, Personal…), tap Add Filter → Pilot Mail to pause mail alerts or allow only specific accounts during that Focus.")
            }
        }
        .navigationTitle("Quiet Times")
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct PhoneOutOfOfficeEditor: View {
    @Environment(PhoneModel.self) private var model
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
                HStack(spacing: 8) {
                    ProgressView()
                    Text("Checking Gmail…").font(.footnote).foregroundStyle(.secondary)
                }
            } else {
                Toggle("Automatic reply", isOn: $v.enableAutoReply)
                if v.enableAutoReply {
                    TextField("Subject", text: Binding(get: { v.responseSubject ?? "" }, set: { v.responseSubject = $0 }))
                    TextField("Message", text: $message, axis: .vertical)
                        .lineLimit(3...8)
                    DatePicker("From", selection: $startDate, displayedComponents: [.date])
                    Toggle("End date", isOn: $hasEnd)
                    if hasEnd {
                        DatePicker("Last day", selection: $endDate, in: startDate..., displayedComponents: [.date])
                    }
                    Toggle("Only reply to contacts", isOn: Binding(
                        get: { v.restrictToContacts ?? false },
                        set: { v.restrictToContacts = $0 }
                    ))
                    if let domain = account.split(separator: "@").last.map(String.init),
                       !["gmail.com", "googlemail.com"].contains(domain.lowercased()) {
                        Toggle("Only reply to people at \(domain)", isOn: Binding(
                            get: { v.restrictToDomain ?? false },
                            set: { v.restrictToDomain = $0 }
                        ))
                    }
                }
                Button(saving ? "Saving…" : "Save to Gmail") {
                    Task { await save() }
                }
                .disabled(saving || (v.enableAutoReply && message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty))
                if let status {
                    Text(status).font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .task(id: account) { await load() }
    }

    private var api: GmailAPI? { model.mail(account) as? GmailAPI }

    private func load() async {
        guard let api else { loaded = true; return }
        do {
            v = try await api.vacation()
            message = v.responseBodyPlainText ?? MIME.plainText(v.responseBodyHtml ?? "")
            if message.isEmpty { message = "Thanks for your email. I'm away and will reply when I'm back." }
            if v.responseSubject == nil { v.responseSubject = "Out of office" }
            startDate = v.start ?? Date()
            if let e = v.end { endDate = e; hasEnd = true }
            loaded = true
        } catch {
            status = "Couldn't read Gmail vacation settings. Remove and re-add this account to grant settings permission."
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
                ? "Saved. Gmail replies \(hasEnd ? "until \(endDate.formatted(.dateTime.month().day()))" : "until you turn it off")."
                : "Saved. Automatic reply is off."
            PhoneQuietTimesStatus.shared.refresh(model, force: true)
        } catch {
            status = "Couldn't save: \(error.localizedDescription)"
        }
    }
}

private struct PhoneWorkHoursRow: View {
    let account: String
    @State private var quiet = QuietTimes.shared

    var body: some View {
        let h = quiet.hours(for: account)
        VStack(alignment: .leading, spacing: 8) {
            Toggle(account, isOn: bind(\.on))
            if h.on {
                HStack(spacing: 6) {
                    ForEach([2, 3, 4, 5, 6, 7, 1], id: \.self) { wd in
                        let on = h.days.contains(wd)
                        Button(Calendar.current.veryShortWeekdaySymbols[wd - 1]) {
                            var n = h
                            if on { n.days.remove(wd) } else { n.days.insert(wd) }
                            quiet.setHours(n, for: account)
                        }
                        .buttonStyle(.bordered)
                        .tint(on ? Color.accentColor : nil)
                        .controlSize(.small)
                    }
                }
                DatePicker("From", selection: time(\.start), displayedComponents: .hourAndMinute)
                DatePicker("Until", selection: time(\.end), displayedComponents: .hourAndMinute)
            }
        }
        .padding(.vertical, 2)
    }

    private func bind(_ k: WritableKeyPath<WorkHours, Bool>) -> Binding<Bool> {
        Binding(
            get: { quiet.hours(for: account)[keyPath: k] },
            set: { var h = quiet.hours(for: account); h[keyPath: k] = $0; quiet.setHours(h, for: account) }
        )
    }

    private func time(_ k: WritableKeyPath<WorkHours, Int>) -> Binding<Date> {
        Binding(
            get: {
                let m = quiet.hours(for: account)[keyPath: k]
                return Calendar.current.date(bySettingHour: m / 60, minute: m % 60, second: 0, of: Date()) ?? Date()
            },
            set: {
                let c = Calendar.current.dateComponents([.hour, .minute], from: $0)
                var h = quiet.hours(for: account)
                h[keyPath: k] = (c.hour ?? 0) * 60 + (c.minute ?? 0)
                quiet.setHours(h, for: account)
            }
        )
    }
}
