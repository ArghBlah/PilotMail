import SwiftUI
import EventKit

// MARK: - Calendar invitations and events from email (macOS UI & responder; shared types live in InvitationsCore.swift)

// MARK: Answering

@MainActor
enum InviteResponder {
    /// Answers given in Pilot Mail, by invitation ("uid" → ACCEPTED/TENTATIVE/DECLINED).
    static func saved(_ uid: String) -> Invitation.Answer? { InviteAnswerStore.saved(uid) }

    private static func remember(_ a: Invitation.Answer, _ uid: String) { InviteAnswerStore.remember(a, uid) }

    /// The invitation's text, from the email or its .ics attachment.
    static func text(of m: MailMessage, model: AppModel) async -> String? {
        if let t = m.calendarText { return t }
        let part = m.calendarPart ?? (
            m.attachments.first { $0.mimeType.hasPrefix("text/calendar") || $0.filename.lowercased().hasSuffix(".ics") })
        guard let part, let data = await model.downloadAttachment(part, account: m.account) else { return nil }
        return String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1)
    }

    /// The event in Google Calendar, if Google added it (Gmail accounts).
    static func googleEvent(_ inv: Invitation, account: String, model: AppModel) async -> GoogleInvite? {
        guard let c = model.clients[account] else { return nil }
        let url = "https://www.googleapis.com/calendar/v3/calendars/primary/events"
        guard let list = try? await c.get(GoogleInviteList.self, url, query: [("iCalUID", inv.uid), ("showDeleted", "false")])
        else { return nil }
        return list.items?.first { $0.status != "cancelled" }
    }

    /// Sends your answer. Returns a sentence saying what happened.
    static func answer(_ a: Invitation.Answer, to inv: Invitation, in m: MailMessage, model: AppModel) async throws -> String {
        let account = m.account
        let who = inv.organizer?.label ?? "the organiser"
        if let ev = await googleEvent(inv, account: account, model: model), let c = model.clients[account] {
            var guests = ev.attendees ?? []
            if let i = guests.firstIndex(where: { $0.isSelf == true || $0.email?.lowercased() == account.lowercased() }) {
                guests[i].responseStatus = a.google
            } else {
                guests.append(GoogleGuest(email: account, responseStatus: a.google))
            }
            let url = "https://www.googleapis.com/calendar/v3/calendars/primary/events/\(ev.id)?sendUpdates=all"
            _ = try await c.send("PATCH", url, body: GuestPatch(attendees: guests), returning: GoogleInvite.self)
            remember(a, inv.uid)
            await model.refresh(quiet: true)
            return "\(a.word). Your Google Calendar is updated and \(who) has been told."
        }

        // A reply email to the organiser.
        guard let organizer = inv.organizer?.email, let svc = model.mail(account) else {
            throw MailError.server("This invitation doesn't say who to reply to.")
        }
        try await svc.send(raw: ICS.replyEmail(a, inv: inv, from: account, to: organizer), threadID: nil)
        remember(a, inv.uid)

        var added = ""
        if a != .declined, !inv.isCancellation, !alreadyInCalendar(inv, model: model) {
            if model.clients[account] != nil {
                if await model.saveEvent(account: account, calendarID: account, eventID: nil, title: inv.title,
                                      start: inv.start, end: shownEnd(inv), allDay: inv.allDay,
                                      location: inv.location, notes: inv.notes) {
                    added = " It's in your Google Calendar."
                }
            } else if await AppleCalendar.requestAccess(),
                      let cal = AppleCalendar.store.defaultCalendarForNewEvents {
                if await model.saveEvent(account: AppleCalendar.accountKey, calendarID: cal.calendarIdentifier, eventID: nil,
                                      title: inv.title, start: inv.start, end: shownEnd(inv), allDay: inv.allDay,
                                      location: inv.location, notes: inv.notes) {
                    added = " It's in Apple Calendar (\(cal.title))."
                }
            }
        }
        return "\(a.word). A reply went to \(who).\(added)"
    }

    /// All-day ends in invitations are the day after; the event editor wants the last day.
    private static func shownEnd(_ inv: Invitation) -> Date {
        inv.allDay ? Calendar.current.date(byAdding: .day, value: -1, to: inv.end) ?? inv.end : inv.end
    }

    static func alreadyInCalendar(_ inv: Invitation, model: AppModel) -> Bool {
        model.events.contains { abs($0.start.timeIntervalSince(inv.start)) < 60 && $0.title == inv.title }
    }
}

// MARK: The card

struct InvitationCard: View {
    @Environment(AppModel.self) private var model
    let message: MailMessage
    @State private var inv: Invitation?
    @State private var answer: Invitation.Answer?
    @State private var inGoogle = false
    @State private var busy = false
    @State private var result: String?
    @State private var problem: String?

    var body: some View {
        Group {
            if let inv { card(inv) }
        }
        .task(id: message.id) { await load() }
    }

    private func load() async {
        guard let text = await InviteResponder.text(of: message, model: model), let i = ICS.parse(text) else { return }
        inv = i
        answer = InviteResponder.saved(i.uid) ?? i.me(message.account).map(\.answer).flatMap { $0 == .unanswered ? nil : $0 }
        if !i.isReply, !i.isCancellation, let ev = await InviteResponder.googleEvent(i, account: message.account, model: model) {
            inGoogle = true
            let mine = ev.attendees?.first { $0.isSelf == true || $0.email?.lowercased() == message.account.lowercased() }
            let a = Invitation.Answer(google: mine?.responseStatus)
            if a != .unanswered { answer = a }
        }
    }

    @ViewBuilder private func card(_ inv: Invitation) -> some View {
        let past = inv.end < Date()
        HStack(alignment: .top, spacing: 14) {
            VStack(alignment: .leading, spacing: 6) {
                Label(inv.isCancellation ? "Cancelled" : inv.isReply ? "Reply to your invitation" : "Invitation",
                      systemImage: inv.isCancellation ? "calendar.badge.minus" : "calendar.badge.plus")
                    .font(.caption.weight(.semibold)).foregroundStyle(inv.isCancellation ? Color.red : Color.accentColor)
                Text(inv.title).font(.headline).strikethrough(inv.isCancellation)
                Text(inv.whenText + (inv.repeats ? " · repeats" : "")).font(.callout)
                if !inv.location.isEmpty {
                    Label(inv.location, systemImage: "mappin").font(.callout).foregroundStyle(.secondary).lineLimit(2)
                }
                if let o = inv.organizer, !inv.isReply {
                    Text(inv.organizedBy(message.account) ? "You're organising this" : "From \(o.label)")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if inv.isReply {
                    ForEach(inv.attendees.filter { $0.answer != .unanswered }, id: \.email) { p in
                        Text("\(p.label): \(p.answer.word)").font(.callout)
                    }
                } else if !inv.attendees.isEmpty {
                    Text("\(inv.attendees.count) \(inv.attendees.count == 1 ? "person" : "people") invited")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if inv.isCancellation {
                    if let e = matching(inv) {
                        Button("Remove from My Calendar") { Task { await model.deleteEvent(e) } }.controlSize(.small)
                    }
                } else if !inv.isReply && !inv.organizedBy(message.account) {
                    if past {
                        Text("This has already happened.").font(.caption).foregroundStyle(.secondary)
                    } else {
                        answerButtons(inv)
                    }
                }
                if let result { Text(result).font(.caption).foregroundStyle(.secondary) }
                if let problem { Text(problem).font(.caption).foregroundStyle(.red) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if !inv.isReply {
                Divider()
                dayBeside(inv).frame(width: 210, alignment: .leading)
            }
        }
        .padding(12)
        .background(Color.accentColor.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.accentColor.opacity(0.25)))
    }

    private func answerButtons(_ inv: Invitation) -> some View {
        HStack(spacing: 6) {
            ForEach([Invitation.Answer.accepted, .tentative, .declined], id: \.rawValue) { a in
                let chosen = answer == a
                Button { Task { await send(a, inv) } } label: {
                    Label(a == .accepted ? "Yes" : a == .tentative ? "Maybe" : "No",
                          systemImage: chosen ? "checkmark.circle.fill" : a == .accepted ? "checkmark" : a == .tentative ? "questionmark" : "xmark")
                }
                .buttonStyle(.bordered)
                .tint(chosen ? (a == .declined ? Color.red : a == .tentative ? Color.orange : Color.green) : nil)
                .disabled(busy)
            }
            if busy { ProgressView().controlSize(.small) }
        }
        .controlSize(.small)
        .pilotTip(inGoogle ? "Your answer is saved in Google Calendar and the organiser is told."
                           : "A reply goes to the organiser, and Yes or Maybe puts it in your calendar.")
    }

    private func send(_ a: Invitation.Answer, _ inv: Invitation) async {
        busy = true; problem = nil
        defer { busy = false }
        do {
            result = try await InviteResponder.answer(a, to: inv, in: message, model: model)
            answer = a
        } catch {
            problem = "Couldn't send your answer: \(error.localizedDescription)"
        }
    }

    /// The rest of that day in your calendars, overlaps in orange.
    private func dayBeside(_ inv: Invitation) -> some View {
        let cal = Calendar.current
        let day = inv.start
        let others = model.events
            .filter { cal.isDate($0.start, inSameDayAs: day) || ($0.allDay && $0.start <= day && $0.end > day) }
            .filter { !(abs($0.start.timeIntervalSince(inv.start)) < 60 && $0.title == inv.title) }
            .sorted { ($0.allDay ? 0 : 1, $0.start) < ($1.allDay ? 0 : 1, $1.start) }
        return VStack(alignment: .leading, spacing: 4) {
            Text(day.formatted(.dateTime.weekday(.wide).month().day())).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            if others.isEmpty {
                Text("Nothing else that day.").font(.caption).foregroundStyle(.secondary)
            }
            ForEach(others.prefix(8)) { e in
                let clash = !inv.allDay && !e.allDay && e.start < inv.end && e.end > inv.start
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    Circle().fill(Color(hex: e.calendarColor)).frame(width: 6, height: 6)
                    Text(e.allDay ? "All day" : e.start.formatted(date: .omitted, time: .shortened))
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    Text(e.title).font(.caption).lineLimit(1)
                }
                .foregroundStyle(clash ? Color.orange : Color.primary)
                .help(clash ? "Overlaps with this invitation" : "")
            }
            if others.contains(where: { !inv.allDay && !$0.allDay && $0.start < inv.end && $0.end > inv.start }) {
                Label("Overlaps", systemImage: "exclamationmark.triangle.fill").font(.caption2).foregroundStyle(.orange)
            }
        }
    }

    private func matching(_ inv: Invitation) -> CalEvent? {
        model.events.first { abs($0.start.timeIntervalSince(inv.start)) < 60 && $0.title == inv.title }
    }
}

// MARK: - Events from email (EventPrefill lives in InvitationsCore.swift)

extension AppModel {
    /// (7.1) A new Google Calendar event with guests, who get an invitation from Google.
    func createEventWithGuests(account: String, calendarID: String, title: String, start: Date, end: Date, allDay: Bool,
                               location: String, notes: String, guests: [String], rule: EventRepeat?) async {
        guard let c = clients[account] else { return }
        let b = CalendarAPI.body(title: title, start: start, end: end, allDay: allDay, location: location, notes: notes)
        let body = GuestEventBody(summary: b.summary, description: b.description, location: b.location, start: b.start, end: b.end,
                                  recurrence: rule.map { [$0.rrule(start: start, allDay: allDay)] },
                                  attendees: guests.map { GoogleGuest(email: $0, responseStatus: "needsAction") })
        let enc = calendarID.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(CharacterSet(charactersIn: "@#/"))) ?? calendarID
        do {
            _ = try await c.send("POST", "https://www.googleapis.com/calendar/v3/calendars/\(enc)/events?sendUpdates=all",
                                 body: body, returning: GoogleInvite.self)
            await refresh(quiet: true)
        } catch { errorMessage = "Couldn't create the event: \(error.localizedDescription)" }
    }
}
