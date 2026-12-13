import Foundation

// MARK: - Shared Calm Mail classification & delivery rules (macOS + iOS)
//
// Single source of truth for receipt detection, newsletter detection, VIP matching,
// Screener domain normalization, and batched delivery schedule cutoffs so Mac and iPhone
// always classify the same email identically.

enum CalmMailRules {

    /// Words in a subject that indicate a receipt, order, shipment, booking, or bill.
    static let receiptSubjectWords: [String] = [
        "receipt", "your order", "order confirm", "order #", "order no", "order number", "order is ", "order has ",
        "has shipped", "have shipped", "shipped:", "shipment", "out for delivery", "delivered:", "was delivered",
        "has been delivered", "delivery update", "tracking number", "invoice", "payment received", "payment confirm",
        "thanks for your payment", "thank you for your payment", "your payment", "purchase", "booking confirm",
        "reservation confirm", "your booking", "your reservation", "your trip", "e-ticket", "itinerary", "refund",
        "subscription renew", "renewal confirm", "your bill", "billing statement", "statement is ready",
        "thank you for your order", "thanks for your order", "order received", "pickup", "ready for pickup"
    ]

    /// Sender address fragments used specifically for receipts and confirmations.
    static let receiptSenderWords: [String] = [
        "receipt", "orders@", "order@", "order-update", "shipment", "shipping@",
        "billing@", "invoice", "payments@", "auto-confirm", "ship-confirm",
        "digital-no-reply", "bookings@", "reservations@", "tickets@"
    ]

    /// Major consumer email providers where domain-wide rules ("everyone at gmail.com") are never offered.
    static let sharedDomains: Set<String> = [
        "gmail.com", "googlemail.com", "icloud.com", "me.com", "mac.com", "outlook.com", "hotmail.com", "live.com",
        "msn.com", "yahoo.com", "aol.com", "proton.me", "protonmail.com", "gmx.com", "mail.com", "comcast.net",
        "att.net", "verizon.net"
    ]

    static func isReceipt<C: Collection>(_ t: MailThread, notReceipts: C, alwaysReceipts: C) -> Bool where C.Element == String {
        let a = t.fromAddress
        if t.lastFromMe || notReceipts.contains(a) { return false }
        if alwaysReceipts.contains(a) { return true }
        let s = t.subject.lowercased()
        if receiptSubjectWords.contains(where: s.contains) { return true }
        return receiptSenderWords.contains(where: a.contains)
    }

    static func isNewsletter<C: Collection>(_ t: MailThread, isVIP: Bool, notNewsletters: C, alwaysNewsletters: C) -> Bool where C.Element == String {
        let a = t.fromAddress
        if t.lastFromMe || notNewsletters.contains(a) || isVIP { return false }
        if alwaysNewsletters.contains(a) { return true }
        return !t.unsubscribe.isEmpty || t.labelIDs.contains("CATEGORY_PROMOTIONS")
    }

    static func isVIPSender<C: Collection>(_ address: String, vipSenders: C) -> Bool where C.Element == String {
        let a = address.lowercased()
        guard !a.isEmpty else { return false }
        return vipSenders.contains { v in v.hasPrefix("@") ? a.hasSuffix(v) : v == a }
    }

    static func normalizeEntry(_ s: String) -> String? {
        var t = MIME.address(s).lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        if !t.contains("@") { t = "@" + t }
        guard !t.contains(" "), let at = t.lastIndex(of: "@") else { return nil }
        let domain = t[t.index(after: at)...]
        guard domain.contains("."), !domain.hasPrefix("."), !domain.hasSuffix(".") else { return nil }
        return t
    }

    static func domain(of address: String) -> String? {
        guard let at = address.lastIndex(of: "@") else { return nil }
        let d = String(address[address.index(after: at)...])
        return d.isEmpty ? nil : d
    }

    /// "@example.com" also matches subdomains like "news.example.com".
    static func matches(_ address: String, _ entry: String) -> Bool {
        if entry.hasPrefix("@") { return address.hasSuffix(entry) || address.hasSuffix("." + entry.dropFirst()) }
        return address == entry
    }

    private static func deliveryDate(_ minutes: Int, on day: Date, calendar: Calendar = .current) -> Date {
        calendar.date(bySettingHour: minutes / 60, minute: minutes % 60, second: 0, of: day) ?? day
    }

    /// Most recent scheduled delivery time (or manual "Deliver now" override). Mail newer than this waits.
    static func cutoff(schedule: [[Int]], deliveredUntil: Date?, now: Date = Date(), calendar: Calendar = .current) -> Date {
        guard schedule.count == 7 else { return deliveredUntil ?? .distantPast }
        var best = Date.distantPast
        for back in 0...7 {
            guard let day = calendar.date(byAdding: .day, value: -back, to: calendar.startOfDay(for: now)) else { continue }
            let wd = calendar.component(.weekday, from: day) - 1
            if let t = schedule[wd].map({ deliveryDate($0, on: day, calendar: calendar) }).filter({ $0 <= now }).max() {
                best = t
                break
            }
        }
        return max(best, deliveredUntil ?? .distantPast)
    }

    /// Next upcoming scheduled delivery time within the next 7 days.
    static func nextDelivery(schedule: [[Int]], now: Date = Date(), calendar: Calendar = .current) -> Date? {
        guard schedule.count == 7 else { return nil }
        for ahead in 0...7 {
            guard let day = calendar.date(byAdding: .day, value: ahead, to: calendar.startOfDay(for: now)) else { continue }
            let wd = calendar.component(.weekday, from: day) - 1
            if let t = schedule[wd].map({ deliveryDate($0, on: day, calendar: calendar) }).filter({ $0 > now }).min() {
                return t
            }
        }
        return nil
    }
}
