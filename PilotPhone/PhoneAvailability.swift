import SwiftUI
import UIKit

// MARK: - iPhone Meeting Availability Sheet (next 5 business days across Google + Apple calendars)

struct PhoneAvailabilitySheet: View {
    @Environment(PhoneModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    var onInsert: ((String) -> Void)? = nil

    @AppStorage("availStartHour") private var startHour = 9
    @AppStorage("availEndHour") private var endHour = 17
    @AppStorage("availMinMinutes") private var minMinutes = 30
    @AppStorage("availBufferMinutes") private var bufferMinutes = 0
    @AppStorage("availAllDayBusy") private var allDayBusy = false

    @State private var excludedSlots: Set<String> = []
    @State private var allEvents: [CalEvent] = []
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

    private var availability: [DayAvailability] {
        AvailabilityFinder.compute(events: allEvents, options: options)
    }

    private var formattedText: String {
        AvailabilityFinder.formatText(availability, excludedSlotIDs: excludedSlots)
    }

    var body: some View {
        NavigationStack {
            List {
                Section("Window") {
                    Picker("Start", selection: $startHour) {
                        ForEach(6..<20, id: \.self) { h in Text(hourName(h)).tag(h) }
                    }
                    Picker("End", selection: $endHour) {
                        ForEach((startHour + 1)...22, id: \.self) { h in Text(hourName(h)).tag(h) }
                    }
                    Picker("Minimum slot", selection: $minMinutes) {
                        ForEach([15, 30, 45, 60, 90], id: \.self) { m in Text("\(m) min").tag(m) }
                    }
                    Picker("Buffer", selection: $bufferMinutes) {
                        Text("None").tag(0)
                        Text("15 min").tag(15)
                        Text("30 min").tag(30)
                    }
                    Toggle("All-day events block day", isOn: $allDayBusy)
                }

                Section {
                    if loading {
                        HStack { ProgressView(); Text("Checking all calendars…").foregroundStyle(.secondary) }
                    } else {
                        ForEach(availability) { dayAvail in
                            VStack(alignment: .leading, spacing: 6) {
                                Text(dayAvail.day.formatted(.dateTime.weekday(.wide).month(.abbreviated).day()))
                                    .font(.subheadline.weight(.semibold))
                                if dayAvail.slots.isEmpty {
                                    Text("No open slots")
                                        .font(.caption).foregroundStyle(.secondary)
                                } else {
                                    ForEach(dayAvail.slots) { slot in
                                        let active = !excludedSlots.contains(slot.id)
                                        Button {
                                            if active { excludedSlots.insert(slot.id) } else { excludedSlots.remove(slot.id) }
                                        } label: {
                                            HStack {
                                                Image(systemName: active ? "checkmark.circle.fill" : "circle")
                                                    .foregroundStyle(active ? Color.accentColor : .secondary)
                                                Text(slot.formattedRange)
                                                    .foregroundStyle(active ? .primary : .secondary)
                                                Spacer()
                                            }
                                        }
                                        .buttonStyle(.plain)
                                    }
                                }
                            }
                            .padding(.vertical, 2)
                        }
                    }
                } header: {
                    Text("Next 5 Business Days")
                }

                Section("Preview") {
                    Text(formattedText)
                        .font(.footnote)
                        .textSelection(.enabled)
                }
            }
            .navigationTitle("Availability")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if let onInsert {
                        Button("Insert") {
                            onInsert(formattedText)
                            dismiss()
                        }
                    } else {
                        Button(copied ? "Copied!" : "Copy") {
                            UIPasteboard.general.string = formattedText
                            copied = true
                        }
                    }
                }
            }
            .task { await loadAllCalendars() }
        }
    }

    private func loadAllCalendars() async {
        loading = true
        defer { loading = false }

        let days = AvailabilityFinder.nextBusinessDays(count: 5)
        let from = days.first ?? Date()
        let to = Calendar.current.date(byAdding: .day, value: 2, to: days.last ?? Date()) ?? Date()

        var merged: [String: CalEvent] = [:]
        // 1. All already-loaded events from model + PhoneCalendarStore
        for ev in model.events { merged[ev.id] = ev }
        for monthEvents in PhoneCalendarStore.shared.months.values {
            for ev in monthEvents { merged[ev.id] = ev }
        }
        // 2. Fetch fresh Google events across all accounts for this 5-business-day window
        for a in model.accounts where !a.isIMAP {
            guard let client = model.clients[a.email] else { continue }
            let api = CalendarAPI(client: client)
            if let cals = try? await api.calendars() {
                for c in cals {
                    if let evs = try? await api.events(in: c, from: from, to: to) {
                        for ev in evs { merged[ev.id] = ev }
                    }
                }
            }
        }
        // 3. Apple Calendar events
        if PhoneAppleCalendar.shared.hasAccess {
            for ev in PhoneAppleCalendar.shared.events(from: from, to: to) {
                merged[ev.id] = ev
            }
        }
        allEvents = Array(merged.values)
    }

    private func hourName(_ h: Int) -> String {
        if h == 12 { return "12 PM" }
        return h < 12 ? "\(h) AM" : "\(h - 12) PM"
    }
}
