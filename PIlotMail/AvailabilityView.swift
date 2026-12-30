import SwiftUI
import AppKit

// MARK: - Mac Meeting Availability Sheet (next 5 business days across all calendars & email)

struct AvailabilitySheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openWindow) private var openWindow

    /// When opened from ComposeView, inserts the formatted availability directly into the email body.
    var onInsert: ((String) -> Void)? = nil

    @AppStorage("availStartHour") private var startHour = 9
    @AppStorage("availEndHour") private var endHour = 17
    @AppStorage("availMinMinutes") private var minMinutes = 30
    @AppStorage("availBufferMinutes") private var bufferMinutes = 0
    @AppStorage("availAllDayBusy") private var allDayBusy = false
    @AppStorage("availCheckEmailInvites") private var checkEmailInvites = true

    @State private var excludedSlots: Set<String> = []
    @State private var extraAppleEvents: [CalEvent] = []
    @State private var emailHolds: [(title: String, interval: DateInterval)] = []
    @State private var loading = false
    @State private var copied = false

    private var options: AvailabilityOptions {
        AvailabilityOptions(
            businessDays: 5,
            startHour: startHour,
            startMinute: 0,
            endHour: max(startHour + 1, endHour),
            endMinute: 0,
            minimumSlotMinutes: minMinutes,
            bufferMinutes: bufferMinutes,
            includeToday: true,
            treatAllDayAsBusy: allDayBusy
        )
    }

    private var allCalendarEvents: [CalEvent] {
        // Combine all Google calendars from model.events (across every account) + ALL Apple calendars (even hidden ones).
        var byID: [String: CalEvent] = [:]
        for ev in model.events where !model.isCompleted(ev) {
            byID[ev.id] = ev
        }
        for ev in extraAppleEvents {
            byID[ev.id] = ev
        }
        return Array(byID.values)
    }

    private var calendarCount: Int {
        Set(allCalendarEvents.map { "\($0.account)|\($0.calendarID)" }).count
    }

    private var availability: [DayAvailability] {
        let extra = checkEmailInvites ? emailHolds.map(\.interval) : []
        return AvailabilityFinder.compute(events: allCalendarEvents, extraBusy: extra, options: options)
    }

    private var formattedText: String {
        AvailabilityFinder.formatText(availability, excludedSlotIDs: excludedSlots)
    }

    var body: some View {
        VStack(spacing: 0) {
            // Header
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Meeting Availability")
                        .font(.title3.bold())
                    Text("Next 5 business days · checked across all your calendars" + (emailHolds.isEmpty ? "" : " + \(emailHolds.count) email invite\(emailHolds.count == 1 ? "" : "s")"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if loading {
                    ProgressView().controlSize(.small)
                }
                Button { dismiss() } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                        .font(.title3)
                }
                .buttonStyle(.plain)
            }
            .padding(16)

            Divider()

            // Controls bar
            HStack(spacing: 12) {
                HStack(spacing: 4) {
                    Text("Hours:").font(.callout).foregroundStyle(.secondary)
                    Picker("Start", selection: $startHour) {
                        ForEach(6..<20, id: \.self) { h in Text(hourName(h)).tag(h) }
                    }
                    .labelsHidden().fixedSize()
                    Text("to").font(.callout).foregroundStyle(.secondary)
                    Picker("End", selection: $endHour) {
                        ForEach((startHour + 1)...22, id: \.self) { h in Text(hourName(h)).tag(h) }
                    }
                    .labelsHidden().fixedSize()
                }

                Divider().frame(height: 16)

                HStack(spacing: 4) {
                    Text("Min slot:").font(.callout).foregroundStyle(.secondary)
                    Picker("Min slot", selection: $minMinutes) {
                        ForEach([15, 30, 45, 60, 90], id: \.self) { m in Text("\(m) min").tag(m) }
                    }
                    .labelsHidden().fixedSize()
                }

                HStack(spacing: 4) {
                    Text("Buffer:").font(.callout).foregroundStyle(.secondary)
                    Picker("Buffer", selection: $bufferMinutes) {
                        Text("None").tag(0)
                        Text("15 min").tag(15)
                        Text("30 min").tag(30)
                    }
                    .labelsHidden().fixedSize()
                }

                Spacer()
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(Color.secondary.opacity(0.05))

            HStack(spacing: 16) {
                Toggle("All-day events block the day", isOn: $allDayBusy)
                Toggle("Account for pending email invites", isOn: $checkEmailInvites)
                Spacer()
                if !excludedSlots.isEmpty {
                    Button("Select all") { excludedSlots.removeAll() }
                        .buttonStyle(.borderless)
                        .font(.caption)
                }
            }
            .font(.caption)
            .padding(.horizontal, 16)
            .padding(.bottom, 8)
            .background(Color.secondary.opacity(0.05))

            Divider()

            // Day-by-day interactive slot picker
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(availability) { dayAvail in
                        VStack(alignment: .leading, spacing: 6) {
                            Text(dayAvail.day.formatted(.dateTime.weekday(.wide).month(.abbreviated).day()))
                                .font(.callout.weight(.semibold))
                            if dayAvail.slots.isEmpty {
                                Text("No open slots in this window")
                                    .font(.caption)
                                    .foregroundStyle(.tertiary)
                            } else {
                                FlowSlotWrap(slots: dayAvail.slots, excluded: $excludedSlots)
                            }
                        }
                    }

                    Divider().padding(.vertical, 4)

                    VStack(alignment: .leading, spacing: 6) {
                        Text("Preview (click any slot above to include or exclude it)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(formattedText)
                            .font(.system(.callout, design: .default))
                            .textSelection(.enabled)
                            .padding(10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
                    }
                }
                .padding(16)
            }

            Divider()

            // Footer actions
            HStack {
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(formattedText, forType: .string)
                    copied = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2) { copied = false }
                } label: {
                    Label(copied ? "Copied!" : "Copy to Clipboard", systemImage: copied ? "checkmark" : "doc.on.doc")
                }
                .buttonStyle(.bordered)

                Spacer()

                if let onInsert {
                    Button {
                        onInsert(formattedText)
                        dismiss()
                    } label: {
                        Label("Insert into Email", systemImage: "text.insert")
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                } else {
                    Button {
                        let acct = model.accounts.first?.email ?? ""
                        let draft = ComposeDraft(from: acct, subject: "Meeting availability", body: formattedText)
                        openWindow(value: draft)
                        dismiss()
                    } label: {
                        Label("New Email with Availability", systemImage: "square.and.pencil")
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                }
            }
            .padding(14)
        }
        .frame(width: 600, height: 560)
        .task { await loadAllSources() }
    }

    private func loadAllSources() async {
        loading = true
        defer { loading = false }

        let days = AvailabilityFinder.nextBusinessDays(count: 5)
        let from = days.first ?? Date()
        let to = Calendar.current.date(byAdding: .day, value: 2, to: days.last ?? Date()) ?? Date()

        // 1. Pull ALL Apple Calendar events (including calendars hidden from the visual Cascade/Week view).
        if await AppleCalendar.requestAccess() {
            extraAppleEvents = AppleCalendar.events(from: from, to: to, hidden: [])
        }

        // 2. Scan recent inbox threads for unaccepted meeting invitations / dated meeting proposals.
        var found: [(String, DateInterval)] = []
        let recent = model.inboxThreads.filter { $0.date > Date().addingTimeInterval(-14 * 86400) }.prefix(25)
        for t in recent {
            let subj = t.subject.lowercased()
            let looksLikeInvite = subj.contains("invitation:") || subj.contains("invite") || subj.contains("meeting") || subj.contains("interview") || subj.contains("call")
            guard looksLikeInvite else { continue }
            if let cached = model.messageCache[t.id] {
                for m in cached {
                    if let ics = m.calendarText, let inv = ICS.parse(ics), !inv.isCancellation, inv.start >= from, inv.start <= to {
                        found.append((inv.title, DateInterval(start: inv.start, end: inv.shownEnd)))
                    }
                }
            } else if let w = NoteParser.when(in: t.subject + " " + t.snippet), !w.allDay, w.start >= from, w.start <= to {
                found.append((t.subject, DateInterval(start: w.start, end: w.end)))
            }
        }
        emailHolds = found
    }

    private func hourName(_ h: Int) -> String {
        if h == 12 { return "12 PM" }
        return h < 12 ? "\(h) AM" : "\(h - 12) PM"
    }
}

/// Simple wrapping row of clickable availability slot pills.
private struct FlowSlotWrap: View {
    let slots: [AvailabilitySlot]
    @Binding var excluded: Set<String>

    var body: some View {
        WrapLayout(spacing: 6) {
            ForEach(slots) { slot in
                let active = !excluded.contains(slot.id)
                Button {
                    if active { excluded.insert(slot.id) } else { excluded.remove(slot.id) }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: active ? "checkmark.circle.fill" : "circle")
                            .font(.caption2)
                        Text(slot.formattedRange)
                            .font(.caption.weight(.medium))
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5)
                    .background(active ? Color.accentColor.opacity(0.16) : Color.secondary.opacity(0.08), in: Capsule())
                    .foregroundStyle(active ? Color.accentColor : .secondary)
                    .overlay(Capsule().strokeBorder(active ? Color.accentColor.opacity(0.4) : Color.clear, lineWidth: 0.5))
                }
                .buttonStyle(.plain)
            }
        }
    }
}
