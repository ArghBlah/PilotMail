import SwiftUI
import AppKit
import Contacts

// MARK: - A tidier inbox (7.2)
//
// - Receipts: order confirmations, receipts, invoices, shipping and delivery updates, bookings and payment
//   emails get their own tab next to Newsletters, newest first, grouped by month. By default they're kept out
//   of the Inbox (Settings → Calm Mail), except ones with open to-dos or a project.
//   Right-click a conversation → "Not a Receipt" / "Move Sender to Receipts" to teach it.
// - Select All (⌘A in the list, or the ⋯ menu above it) and Mark All as Read (every conversation in the tab,
//   or just the selected ones).
// - Pictures beside senders: coloured initials (the same colour for the same person every time), or their
//   photo from Apple Contacts if you turn that on (it asks for permission once). Settings → Calm Mail.

@MainActor @Observable
final class Receipts {
    static let shared = Receipts()

    var outOfInbox: Bool { didSet { d.set(outOfInbox, forKey: "receiptsOutOfInbox") } }
    var notReceipts: [String] { didSet { d.set(notReceipts, forKey: "notReceipts") } }
    var alwaysReceipts: [String] { didSet { d.set(alwaysReceipts, forKey: "alwaysReceipts") } }
    @ObservationIgnored private let d = UserDefaults.standard

    private init() {
        outOfInbox = d.object(forKey: "receiptsOutOfInbox") as? Bool ?? true
        notReceipts = d.stringArray(forKey: "notReceipts") ?? []
        alwaysReceipts = d.stringArray(forKey: "alwaysReceipts") ?? []
    }

    /// Words in a subject that mean a receipt or something about an order.
    private static let subjectWords: [String] = [
        "receipt", "your order", "order confirm", "order #", "order no", "order number", "order is ", "order has ",
        "has shipped", "have shipped", "shipped:", "shipment", "out for delivery", "delivered:", "was delivered",
        "has been delivered", "delivery update", "tracking number", "invoice", "payment received", "payment confirm",
        "thanks for your payment", "thank you for your payment", "your payment", "purchase", "booking confirm",
        "reservation confirm", "your booking", "your reservation", "your trip", "e-ticket", "itinerary", "refund",
        "subscription renew", "renewal confirm", "your bill", "billing statement", "statement is ready",
        "thank you for your order", "thanks for your order", "order received", "pickup", "ready for pickup"
    ]
    /// Parts of an address that are only ever used for receipts.
    private static let senderWords = ["receipt", "orders@", "order@", "order-update", "shipment", "shipping@",
                                      "billing@", "invoice", "payments@", "auto-confirm", "ship-confirm",
                                      "digital-no-reply", "bookings@", "reservations@", "tickets@"]

    func isReceipt(_ t: MailThread) -> Bool {
        let a = t.fromAddress
        if t.lastFromMe || notReceipts.contains(a) { return false }
        if alwaysReceipts.contains(a) { return true }
        let s = t.subject.lowercased()
        if Self.subjectWords.contains(where: s.contains) { return true }
        return Self.senderWords.contains(where: a.contains)
    }

    func markNotReceipt(_ address: String) {
        alwaysReceipts.removeAll { $0 == address }
        if !notReceipts.contains(address) { notReceipts.append(address) }
    }

    func markReceipt(_ address: String) {
        notReceipts.removeAll { $0 == address }
        if !alwaysReceipts.contains(address) { alwaysReceipts.append(address) }
    }
}

extension AppModel {
    /// The Receipts tab: grouped by month, newest first.
    func receiptSections(_ included: Set<String>, index: ListIndex? = nil) -> [ConversationSection] {      // (8.4)
        let r = Receipts.shared
        let convs = conversations(from: inboxThreads.filter { included.contains($0.account) && r.isReceipt($0) }, index ?? listIndex())
            .sorted { $0.date > $1.date }
        var order: [String] = []
        var buckets: [String: [Conversation]] = [:]
        let cal = Calendar.current
        for c in convs {
            let title = cal.isDate(c.date, equalTo: Date(), toGranularity: .month) ? "This month"
                : c.date.formatted(.dateTime.month(.wide).year())
            if buckets[title] == nil { order.append(title) }
            buckets[title, default: []].append(c)
        }
        return order.map { ConversationSection(title: $0, items: buckets[$0] ?? []) }
    }

    /// Marks conversations as read, all at once: on this Mac straight away, then on the server (one after another,
    /// so a big batch doesn't trip the server's limits).
    func markAllRead(_ list: [Conversation]) async {
        let unread = list.filter(\.unread)
        guard !unread.isEmpty else { return }
        for c in unread { setUnreadLocally(c, unread: false) }
        for c in unread { await relabel(c, remove: ["UNREAD"]) }
    }
}

// MARK: - Pictures beside senders

@MainActor
final class SenderPictures {
    static let shared = SenderPictures()
    static let showKey = "senderPictures"
    static let contactsKey = "senderPhotosFromContacts"

    private var photos: [String: NSImage] = [:]
    private var missing: Set<String> = []
    private let store = CNContactStore()

    /// The photo for an address in Apple Contacts, if you've turned that on and they have one.
    func photo(for address: String) async -> NSImage? {
        guard UserDefaults.standard.bool(forKey: Self.contactsKey), !address.isEmpty else { return nil }
        let a = address.lowercased()
        if let p = photos[a] { return p }
        if missing.contains(a) { return nil }
        guard CNContactStore.authorizationStatus(for: .contacts) == .authorized else { missing.insert(a); return nil }

        let data: Data? = await Task.detached(priority: .utility) {
            let store = CNContactStore()
            let keys = [CNContactThumbnailImageDataKey as CNKeyDescriptor, CNContactImageDataAvailableKey as CNKeyDescriptor]
            let found = try? store.unifiedContacts(matching: CNContact.predicateForContacts(matchingEmailAddress: a), keysToFetch: keys)
            return found?.first(where: \.imageDataAvailable)?.thumbnailImageData
        }.value
        if let data, let img = NSImage(data: data) { photos[a] = img; return img }
        missing.insert(a)
        return nil
    }

    /// Asks for Contacts access (once). Returns whether it's allowed.
    func requestAccess() async -> Bool {
        switch CNContactStore.authorizationStatus(for: .contacts) {
        case .authorized: return true
        case .notDetermined:
            let ok = (try? await store.requestAccess(for: .contacts)) ?? false
            missing.removeAll()
            return ok
        default: return false
        }
    }

    var denied: Bool {
        let s = CNContactStore.authorizationStatus(for: .contacts)
        return s == .denied || s == .restricted
    }

    func forget() { photos.removeAll(); missing.removeAll() }
}

/// A round picture: their Contacts photo, or their initials on a colour that's always the same for them.
struct SenderAvatar: View {
    let name: String
    let address: String
    var size: CGFloat = 30
    @AppStorage(SenderPictures.contactsKey) private var fromContacts = false
    @State private var photo: NSImage?

    var body: some View {
        ZStack {
            if let photo {
                Image(nsImage: photo).resizable().scaledToFill()
            } else {
                Circle().fill(colour.gradient)
                Text(initials).font(.system(size: size * 0.4, weight: .semibold, design: .rounded)).foregroundStyle(.white)
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .accessibilityHidden(true)
        .task(id: "\(address)|\(fromContacts)") { photo = await SenderPictures.shared.photo(for: address) }
    }

    private var initials: String {
        let cleaned = name.replacingOccurrences(of: "\"", with: "").trimmingCharacters(in: .whitespaces)
        let source = cleaned.isEmpty || cleaned.contains("@") ? String(address.split(separator: "@").first ?? "") : cleaned
        let words = source.split { $0 == " " || $0 == "." || $0 == "_" || $0 == "-" }.filter { $0.first?.isLetter ?? false }
        let letters = words.count >= 2 ? [words.first!.first!, words.last!.first!] : Array(words.first?.prefix(2) ?? "?")
        return String(letters).uppercased()
    }

    /// One of 12 calm colours, picked from the address so it never changes.
    private var colour: Color {
        let palette: [Color] = [.blue, .indigo, .purple, .pink, .red, .orange, .brown, .green, .mint, .teal, .cyan, .gray]
        var h: UInt32 = 2166136261
        for b in (address.isEmpty ? name : address).lowercased().utf8 { h = (h ^ UInt32(b)) &* 16777619 }
        return palette[Int(h % UInt32(palette.count))]
    }
}

// MARK: - Settings

/// Settings → Calm Mail: Receipts, and pictures beside senders.
struct TidyInboxSettings: View {
    @State private var receipts = Receipts.shared
    @AppStorage(SenderPictures.showKey) private var showPictures = true
    @AppStorage(SenderPictures.contactsKey) private var fromContacts = false
    @State private var contactsProblem = false

    var body: some View {
        @Bindable var receipts = receipts
        Section("Receipts") {
            Toggle("Keep receipts out of the Inbox", isOn: $receipts.outOfInbox)
            Text("Order confirmations, receipts, invoices, shipping and delivery updates, bookings and payment emails go to the Receipts tab. Ones with open to-dos or a project stay in the Inbox. Right-click a conversation to teach it: Not a Receipt, or Move Sender to Receipts.")
                .font(.caption).foregroundStyle(.secondary)
            if !receipts.notReceipts.isEmpty {
                DisclosureGroup("Never receipts (\(receipts.notReceipts.count))") {
                    ForEach(receipts.notReceipts, id: \.self) { s in
                        HStack { Text(s); Spacer(); Button("Remove") { receipts.notReceipts.removeAll { $0 == s } }.controlSize(.small) }
                    }
                }
            }
            if !receipts.alwaysReceipts.isEmpty {
                DisclosureGroup("Always receipts (\(receipts.alwaysReceipts.count))") {
                    ForEach(receipts.alwaysReceipts, id: \.self) { s in
                        HStack { Text(s); Spacer(); Button("Remove") { receipts.alwaysReceipts.removeAll { $0 == s } }.controlSize(.small) }
                    }
                }
            }
        }
        Section("Pictures beside senders") {
            Toggle("Show a picture beside each conversation", isOn: $showPictures)
            Toggle("Use photos from Apple Contacts", isOn: $fromContacts)
                .disabled(!showPictures)
                .onChange(of: fromContacts) { _, on in
                    SenderPictures.shared.forget()
                    guard on else { return }
                    Task {
                        if !(await SenderPictures.shared.requestAccess()) { fromContacts = false; contactsProblem = true }
                    }
                }
            Text(contactsProblem || SenderPictures.shared.denied
                 ? "Contacts access is off for Pilot Mail. Turn it on in System Settings → Privacy & Security → Contacts."
                 : "Otherwise each person gets their initials, always on the same colour. Photos stay on your Mac.")
                .font(.caption).foregroundStyle(contactsProblem ? Color.orange : Color.secondary)
        }
    }
}

/// Right-click a conversation: teach the Receipts tab.
struct ReceiptMenuItems: View {
    let conversation: Conversation
    @State private var receipts = Receipts.shared

    var body: some View {
        let t = conversation.latest
        let sender = t.fromAddress
        if !sender.isEmpty && !t.lastFromMe {
            if receipts.isReceipt(t) {
                Button("Not a Receipt") { receipts.markNotReceipt(sender) }
            } else {
                Button("Move Sender to Receipts") { receipts.markReceipt(sender) }
            }
        }
    }
}
