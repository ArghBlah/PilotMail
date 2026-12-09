import SwiftUI
import EventKit

// MARK: - Calendar Invitations on iPhone (backed by InvitationsCore)

@MainActor
enum PhoneInviteResponder {
    static func saved(_ uid: String) -> Invitation.Answer? { InviteAnswerStore.saved(uid) }

    /// Extracts the .ics text directly from the email or downloads its calendar attachment.
    static func text(of m: MailMessage, model: PhoneModel) async -> String? {
        if let t = m.calendarText { return t }
        let part = m.calendarPart ?? (
            m.attachments.first { $0.mimeType.hasPrefix("text/calendar") || $0.filename.lowercased().hasSuffix(".ics") }
        )
        guard let part, let data = await model.attachmentData(part, account: m.account) else { return nil }
        return String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1)
    }

    /// Looks up the invitation in Google Calendar by iCalUID (Gmail accounts).
    static func googleEvent(_ inv: Invitation, account: String, model: PhoneModel) async -> GoogleInvite? {
        guard let c = model.clients[account] else { return nil }
        let url = "https://www.googleapis.com/calendar/v3/calendars/primary/events"
        guard let list = try? await c.get(GoogleInviteList.self, url, query: [("iCalUID", inv.uid), ("showDeleted", "false")])
        else { return nil }
        return list.items?.first { $0.status != "cancelled" }
    }

    /// Sends Yes / Maybe / No response.
    static func answer(_ a: Invitation.Answer, to inv: Invitation, in m: MailMessage, model: PhoneModel) async throws -> String {
        let account = m.account
        let who = inv.organizer?.label ?? "the organizer"
        if let ev = await googleEvent(inv, account: account, model: model), let c = model.clients[account] {
            var guests = ev.attendees ?? []
            if let i = guests.firstIndex(where: { $0.isSelf == true || $0.email?.lowercased() == account.lowercased() }) {
                guests[i].responseStatus = a.google
            } else {
                guests.append(GoogleGuest(email: account, responseStatus: a.google))
            }
            let url = "https://www.googleapis.com/calendar/v3/calendars/primary/events/\(ev.id)?sendUpdates=all"
            _ = try await c.send("PATCH", url, body: GuestPatch(attendees: guests), returning: GoogleInvite.self)
            InviteAnswerStore.remember(a, inv.uid)
            await model.loadEvents()
            return "\(a.word). Your Google Calendar is updated and \(who) has been told."
        }

        // Fall back to iTIP METHOD:REPLY email to organizer
        guard let organizer = inv.organizer?.email, let svc = model.mail(account) else {
            throw MailError.server("This invitation doesn't say who to reply to.")
        }
        try await svc.send(raw: ICS.replyEmail(a, inv: inv, from: account, to: organizer), threadID: nil)
        InviteAnswerStore.remember(a, inv.uid)

        var added = ""
        if a != .declined, !inv.isCancellation {
            if let c = model.clients[account] {
                let body = CalendarAPI.body(title: inv.title, start: inv.start, end: inv.shownEnd,
                                            allDay: inv.allDay, location: inv.location, notes: inv.notes)
                if (try? await CalendarAPI(client: c).create(calendarID: "primary", body)) != nil {
                    added = " Added to your Google Calendar."
                    await model.loadEvents()
                }
            } else if await PhoneAppleCalendar.shared.requestAccess(),
                      let cal = PhoneAppleCalendar.shared.store.defaultCalendarForNewEvents {
                if (try? PhoneAppleCalendar.shared.save(
                    calendarID: cal.calendarIdentifier, eventID: nil,
                    title: inv.title, start: inv.start, end: inv.shownEnd,
                    allDay: inv.allDay, location: inv.location, notes: inv.notes
                )) != nil {
                    added = " Added to Apple Calendar (\(cal.title))."
                    await model.loadEvents()
                }
            }
        }
        return "\(a.word). A reply went to \(who).\(added)"
    }
}

// MARK: - Invitation card above an email in PhoneThreadView

struct PhoneInvitationCard: View {
    @Environment(PhoneModel.self) private var model
    let message: MailMessage
    @State private var inv: Invitation?
    @State private var answer: Invitation.Answer?
    @State private var busy = false
    @State private var result: String?
    @State private var problem: String?
    @State private var dayEvents: [CalEvent] = []

    var body: some View {
        Group {
            if let inv { card(inv) }
        }
        .task(id: message.id) { await load() }
    }

    private func load() async {
        guard message.mayBeInvitation,
              let raw = await PhoneInviteResponder.text(of: message, model: model),
              let parsed = ICS.parse(raw) else { return }
        inv = parsed
        let myAnswer = parsed.me(message.account)?.answer
        answer = (myAnswer != nil && myAnswer != .unanswered) ? myAnswer : PhoneInviteResponder.saved(parsed.uid)
        if let g = await PhoneInviteResponder.googleEvent(parsed, account: message.account, model: model),
           let me = g.attendees?.first(where: { $0.isSelf == true || $0.email?.lowercased() == message.account.lowercased() }) {
            let a = Invitation.Answer(google: me.responseStatus)
            if a != .unanswered { answer = a }
        }
        // Check same-day events from PhoneCalendarStore (or model.events)
        let store = PhoneCalendarStore.shared
        if store.events(for: parsed.start) == nil {
            await store.load(parsed.start, model: model)
        }
        let all = store.events(on: parsed.start, in: parsed.start)
        dayEvents = all.filter { !(abs($0.start.timeIntervalSince(parsed.start)) < 60 && $0.title == parsed.title) }
    }

    @ViewBuilder
    private func card(_ inv: Invitation) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: inv.isCancellation ? "calendar.badge.minus" : "calendar")
                    .foregroundStyle(inv.isCancellation ? .red : .accentColor)
                Text(inv.isCancellation ? "Cancelled Event" : (inv.isReply ? "Invitation Reply" : "Calendar Invitation"))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(inv.isCancellation ? .red : .accentColor)
                if inv.repeats {
                    Image(systemName: "repeat")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if let answer, answer != .unanswered, !inv.isCancellation, !inv.isReply {
                    Text(answer.word)
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 7).padding(.vertical, 2)
                        .background(badgeColor(answer).opacity(0.15), in: Capsule())
                        .foregroundStyle(badgeColor(answer))
                }
            }

            Text(inv.title)
                .font(.subheadline.weight(.semibold))
            Text(inv.whenText)
                .font(.caption)
                .foregroundStyle(.secondary)
            if !inv.location.isEmpty {
                Label(inv.location, systemImage: "mappin.and.ellipse")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            if let org = inv.organizer {
                Text("Organizer: \(org.label)")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            // Reply summary (for replies to your own invitations)
            if inv.isReply {
                let who = inv.attendees.first { $0.answer != .unanswered }
                if let who {
                    Text("\(who.label): \(who.answer.word)")
                        .font(.caption.weight(.medium))
                }
            } else if !inv.isCancellation && !inv.organizedBy(message.account) {
                // Yes / Maybe / No buttons
                HStack(spacing: 8) {
                    rsvpButton("Yes", .accepted, inv)
                    rsvpButton("Maybe", .tentative, inv)
                    rsvpButton("No", .declined, inv)
                    if busy { ProgressView().controlSize(.small) }
                }
                .disabled(busy)
            }

            // Same-day overlap notice
            let overlaps = dayEvents.filter { !inv.allDay && !$0.allDay && $0.start < inv.end && $0.end > inv.start }
            if !overlaps.isEmpty {
                Label("Overlaps with \(overlaps.map(\.title).joined(separator: ", "))", systemImage: "exclamationmark.triangle.fill")
                    .font(.caption2)
                    .foregroundStyle(.orange)
            } else if !dayEvents.isEmpty {
                Text("\(dayEvents.count) other \(dayEvents.count == 1 ? "event" : "events") that day · no overlap")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            if let result {
                Text(result).font(.caption2).foregroundStyle(.green)
            }
            if let problem {
                Text(problem).font(.caption2).foregroundStyle(.red)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.accentColor.opacity(0.07), in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.accentColor.opacity(0.22)))
    }

    @ViewBuilder
    private func rsvpButton(_ label: String, _ choice: Invitation.Answer, _ inv: Invitation) -> some View {
        let selected = answer == choice
        Button(label) {
            Task { await respond(choice, to: inv) }
        }
        .font(.caption.weight(.medium))
        .buttonStyle(.bordered)
        .tint(selected ? badgeColor(choice) : nil)
        .controlSize(.small)
    }

    private func badgeColor(_ a: Invitation.Answer) -> Color {
        switch a {
        case .accepted: .green
        case .tentative: .orange
        case .declined: .red
        case .unanswered: .secondary
        }
    }

    private func respond(_ choice: Invitation.Answer, to inv: Invitation) async {
        busy = true
        problem = nil
        result = nil
        do {
            result = try await PhoneInviteResponder.answer(choice, to: inv, in: message, model: model)
            answer = choice
        } catch {
            problem = error.localizedDescription
        }
        busy = false
    }
}
