import SwiftUI
import Contacts
import CryptoKit
import UniformTypeIdentifiers

// MARK: - People you write to (for address suggestions in Compose)
//
// Learns from three places: everyone you send to from Pilot Mail (counts the most), the To/Cc of messages
// you sent that Pilot Mail has downloaded, and people who've written to you. Saved on this Mac only.

struct Contact: Codable, Hashable, Identifiable {
    var id: String { address }
    var name: String
    let address: String
    var sent = 0             // times you wrote to them
    var received = 0         // times they wrote to you
    var last = Date.distantPast
    /// Writing to someone matters more than hearing from them; recent counts a little extra.
    var score: Double {
        let recency = max(0, 30 - Date().timeIntervalSince(last) / 86400) / 30   // 1 today … 0 after a month
        return Double(sent) * 3 + Double(received) * 0.5 + recency * 2
    }

    // MARK: - Avatar support

    /// Source of the avatar image.
    enum AvatarSource: String, Codable, Hashable {
        case appleContacts = "apple"
        case gravatar = "gravatar"
        case google = "google"
        case initials = "initials"
        case none = "none"
    }

    /// Cached avatar source (so we don't re-fetch unnecessarily).
    var avatarSource: AvatarSource = .none
    /// Timestamp of last avatar fetch attempt (for Gravatar/Google rate limiting).
    var avatarFetchedAt: Date?
    /// Custom avatar data (base64 encoded, for manually added photos).
    var customAvatarData: String?

    /// Returns a deterministic color for the initials fallback.
    var initialsColor: Color {
        let palette: [Color] = [.blue, .indigo, .purple, .pink, .red, .orange, .brown, .green, .mint, .teal, .cyan, .gray]
        var h: UInt32 = 2166136261
        for b in address.lowercased().utf8 { h = (h ^ UInt32(b)) &* 16777619 }
        return palette[Int(h % UInt32(palette.count))]
    }

    /// Computes initials from name or email.
    var initials: String {
        let cleaned = name.replacingOccurrences(of: "\"", with: "").trimmingCharacters(in: .whitespaces)
        let source = cleaned.isEmpty || cleaned.contains("@") ? String(address.split(separator: "@").first ?? "") : cleaned
        let words = source.split { $0 == " " || $0 == "." || $0 == "_" || $0 == "-" }.filter { $0.first?.isLetter ?? false }
        let letters = words.count >= 2 ? [words.first!.first!, words.last!.first!] : Array(words.first?.prefix(2) ?? "?")
        return String(letters).uppercased()
    }

    /// Gravatar URL for this contact's email.
    var gravatarURL: URL? {
        let email = address.lowercased().trimmingCharacters(in: .whitespaces)
        let hash = Insecure.MD5.hash(data: Data(email.utf8)).map { String(format: "%02x", $0) }.joined()
        return URL(string: "https://www.gravatar.com/avatar/\(hash)?d=404&s=200")
    }

    /// Google profile image URL (if available via Google People API).
    /// For now returns nil - would need OAuth with People API scope.
    var googleProfileURL: URL? { nil }
}

@MainActor
@Observable
final class ContactBook {
    static let shared = ContactBook()
    private var people: [String: Contact] = [:]
    /// Messages already counted (remembered between launches, so nobody gets counted twice).
    /// Kept in the order they were counted, so trimming drops the oldest (not a random handful,
    /// which would get counted again).
    private var harvestOrder = UserDefaults.standard.stringArray(forKey: "contactHarvested") ?? []
    private var harvested: Set<String> { Set(harvestOrder) }
    private let key = "contactBook"

    private func markHarvested(_ id: String) -> Bool {
        var h = harvested
        guard h.insert(id).inserted else { return false }
        harvestOrder.append(id)
        return true
    }

    private func saveHarvested() {
        if harvestOrder.count > 20000 {
            let drop = harvestOrder.prefix(harvestOrder.count - 20000)
            // harvested is a computed property from harvestOrder, so just trim the order
            harvestOrder.removeFirst(drop.count)
        }
        UserDefaults.standard.set(harvestOrder, forKey: "contactHarvested")
    }

    /// People you removed from suggestions. They only come back if you write to them again.
    private var forgotten: [String: Date] = UserDefaults.standard.dictionary(forKey: "contactForgotten") as? [String: Date] ?? [:]

    func forget(_ address: String) {
        let a = address.lowercased()
        forgotten[a] = Date()
        people[a] = nil
        UserDefaults.standard.set(forgotten, forKey: "contactForgotten")
        persist()
    }

    private init() {
        if let d = UserDefaults.standard.data(forKey: key), let list = try? JSONDecoder().decode([Contact].self, from: d) {
            for c in list { people[c.address] = c }
        }
    }

    private func persist() {
        // Keep the 1,500 most useful so it stays small.
        let keep = people.values.sorted { $0.score > $1.score }.prefix(1500)
        if let d = try? JSONEncoder().encode(Array(keep)) { UserDefaults.standard.set(d, forKey: key) }
    }

    /// (5.1) You have written to them at least once (the spam filter never suspects these).
    func hasWritten(to address: String) -> Bool { (people[address.lowercased()]?.sent ?? 0) > 0 }
    /// (5.3) What Pilot Mail knows about someone (nil if nothing).
    func contact(_ address: String) -> Contact? { people[address.lowercased()] }

    private func bump(_ name: String, _ address: String, sent: Bool, at: Date) {
        let a = address.lowercased().trimmingCharacters(in: .whitespaces)
        guard a.contains("@"), !a.contains("noreply"), !a.contains("no-reply"), !a.hasPrefix("notifications@") else { return }
        // Removed from suggestions: stays gone unless you write to them again after removing them.
        if let f = forgotten[a] {
            guard sent, at > f else { return }
            forgotten[a] = nil
            UserDefaults.standard.set(forgotten, forKey: "contactForgotten")
        }
        var c = people[a] ?? Contact(name: "", address: a)
        if !name.isEmpty && name.lowercased() != a { c.name = name }
        if sent { c.sent += 1 } else { c.received += 1 }
        c.last = max(c.last, at)
        people[a] = c
    }

    /// Once: takes your own name off other people's addresses (saved before 4.7.1). Your names are the ones on
    /// messages you sent. Your other addresses (like a work address with your name in it) keep it.
    /// The right name comes back the next time that person's mail is read.
    private func repairMyName(_ model: AppModel, mine: Set<String>) -> Bool {
        let flag = "contactNamesRepaired471"
        guard !UserDefaults.standard.bool(forKey: flag) else { return false }
        var myNames = Set<String>()
        for msgs in model.messageCache.values {
            for m in msgs where mine.contains(MIME.address(m.from).lowercased()) && !m.fromName.isEmpty {
                myNames.insert(m.fromName.lowercased())
            }
        }
        for t in model.inboxThreads where t.lastFromMe && !t.from.isEmpty { myNames.insert(t.from.lowercased()) }
        guard !myNames.isEmpty else { return false }      // nothing to go on yet: try again next time
        var changed = false
        for (a, c) in people where myNames.contains(c.name.lowercased()) && !mine.contains(a) {
            // Keep it on addresses that are clearly yours too (e.g. erik.sebellin-ross@work.com).
            let words = c.name.lowercased().split(whereSeparator: { !$0.isLetter && $0 != "-" }).filter { $0.count >= 4 }
            if words.contains(where: { a.contains($0) }) { continue }
            people[a]?.name = ""
            changed = true
        }
        UserDefaults.standard.set(true, forKey: flag)
        return changed
    }

    /// Called when you send: To, Cc and Bcc all count.
    func recordSent(_ fields: [String]) {
        for f in fields { for (n, a) in Self.split(f) { bump(n, a, sent: true, at: Date()) } }
        persist()
    }

    /// Looks through downloaded mail once per message. Cheap enough to run whenever Compose opens.
    func harvest(_ model: AppModel) {
        let mine = Set(model.accounts.map { $0.email.lowercased() })
        var changed = false
        for msgs in model.messageCache.values {
            for m in msgs where markHarvested(m.id) {
                let from = MIME.address(m.from).lowercased()
                if mine.contains(from) {
                    for (n, a) in Self.split(m.to) + Self.split(m.cc) where !mine.contains(a.lowercased()) {
                        bump(n, a, sent: true, at: m.date)
                    }
                } else if !from.isEmpty {
                    bump(m.fromName, from, sent: false, at: m.date)
                }
                changed = true
            }
        }
        // People who wrote to you recently, from the inbox list (newsletters left out).
        // The list's name is whoever sent the newest message: when that was you, it's your name, not theirs,
        // so the address is learned without a name (4.7.1; it used to label other people with your name).
        for t in model.inboxThreads where t.unsubscribe.isEmpty && !t.fromAddress.isEmpty && !mine.contains(t.fromAddress) {
            let k = "t|\(t.id)|\(t.messageCount)"
            if markHarvested(k) { bump(t.lastFromMe ? "" : t.from, t.fromAddress, sent: false, at: t.date); changed = true }
        }
        if repairMyName(model, mine: mine) { changed = true }
        if changed {
            persist()
            saveHarvested()
        }
    }

    /// Best matches for what you've typed so far. Empty text gives the people you write to most.
    func suggestions(for typed: String, excluding: Set<String>, limit: Int = 6) -> [Contact] {
        let q = typed.lowercased().trimmingCharacters(in: .whitespaces)
        let pool = people.values.filter { !excluding.contains($0.address) }
        guard !q.isEmpty else {
            return Array(pool.filter { $0.sent > 0 }.sorted { $0.score > $1.score }.prefix(limit))
        }
        func rank(_ c: Contact) -> Int? {
            let name = c.name.lowercased(), addr = c.address
            if addr.hasPrefix(q) || name.hasPrefix(q) { return 0 }
            if name.split(separator: " ").contains(where: { $0.hasPrefix(q) }) { return 1 }
            if addr.split(whereSeparator: { "@._-".contains($0) }).contains(where: { $0.hasPrefix(q) }) { return 2 }
            if addr.contains(q) || name.contains(q) { return 3 }
            return nil
        }
        return pool.compactMap { c in rank(c).map { (c, $0) } }
            .sorted { ($0.1, -$0.0.score) < ($1.1, -$1.0.score) }
            .prefix(limit).map(\.0)
    }

    /// "Sam Lee <sam@x.com>, pat@y.com" → [("Sam Lee", "sam@x.com"), ("", "pat@y.com")]. Commas inside quotes are kept.
    static func split(_ field: String) -> [(String, String)] {
        MIME.splitAddressList(field).compactMap { s in      // (8.3) the shared splitter: commas in quotes or <…> are kept
            guard !s.isEmpty else { return nil }
            let a = MIME.address(s)
            guard a.contains("@") else { return nil }
            let n = MIME.displayName(s)
            return (n == s ? "" : n, a)
        }
    }

    /// How a chosen person is written into the field. (Commas in names are dropped, since commas separate people.)
    static func formatted(_ c: Contact) -> String {
        let name = c.name.replacingOccurrences(of: ",", with: "").replacingOccurrences(of: "\"", with: "")
            .trimmingCharacters(in: .whitespaces)
        return name.isEmpty ? c.address : "\(name) <\(c.address)>"
    }
}

// MARK: - Avatar Fetching

/// Async image loader for contact avatars with multiple fallback sources.
@MainActor
@Observable
final class ContactAvatarLoader {
    static let shared = ContactAvatarLoader()

    private var cache: [String: NSImage] = [:]
    private var cacheOrder: [String] = []
    private let maxCacheSize = 500
    private var loading: [String: Task<NSImage?, Never>] = [:]

    private init() {}

    /// Fetches avatar for a contact, trying multiple sources in order:
    /// 1. Custom avatar (user-added)
    /// 2. Apple Contacts (if authorized)
    /// 3. Gravatar
    /// 4. Google profile (if OAuth scope granted)
    /// 5. Initials fallback (always available)
    func avatar(for contact: Contact, size: CGFloat = 40) async -> NSImage? {
        let key = contact.address.lowercased()

        // Return cached if available
        if let cached = cache[key] {
            // Move to end (LRU)
            if let idx = cacheOrder.firstIndex(of: key) {
                cacheOrder.remove(at: idx)
            }
            cacheOrder.append(key)
            return cached
        }

        // Prevent duplicate loads - if already loading, wait for that task
        if let existingTask = loading[key] {
            return await existingTask.value
        }

        // Create new loading task
        let task = Task { await loadAvatar(for: contact, key: key) }
        loading[key] = task
        defer { loading[key] = nil }

        return await task.value
    }

    private func loadAvatar(for contact: Contact, key: String) async -> NSImage? {
        var image: NSImage?

        // 1. Custom avatar
        if let customData = contact.customAvatarData,
           let data = Data(base64Encoded: customData),
           let img = NSImage(data: data) {
            image = img
        }

        // 2. Apple Contacts
        if image == nil, UserDefaults.standard.bool(forKey: SenderPictures.contactsKey) {
            image = await fetchFromAppleContacts(key)
        }

        // 3. Gravatar
        if image == nil, let url = contact.gravatarURL {
            image = await fetchFromURL(url)
        }

        // 4. Google profile (placeholder - would need People API scope)
        if image == nil, let url = contact.googleProfileURL {
            image = await fetchFromURL(url)
        }

        // Cache and return (nil is fine - caller will use initials fallback)
        if let img = image {
            cache[key] = img
            cacheOrder.append(key)
            // Evict oldest if over limit
            while cacheOrder.count > maxCacheSize {
                let oldest = cacheOrder.removeFirst()
                cache.removeValue(forKey: oldest)
            }
        }
        return image
    }

    private func fetchFromAppleContacts(_ email: String) async -> NSImage? {
        guard CNContactStore.authorizationStatus(for: .contacts) == .authorized else { return nil }

        return await Task.detached(priority: .utility) {
            let store = CNContactStore()
            let keys = [CNContactThumbnailImageDataKey as CNKeyDescriptor, CNContactImageDataAvailableKey as CNKeyDescriptor]
            let predicate = CNContact.predicateForContacts(matchingEmailAddress: email)
            let found = try? store.unifiedContacts(matching: predicate, keysToFetch: keys)
            return found?.first(where: \.imageDataAvailable)?.thumbnailImageData
        }.value.flatMap { NSImage(data: $0) }
    }

    private func fetchFromURL(_ url: URL) async -> NSImage? {
        do {
            let (data, _) = try await URLSession.shared.data(from: url)
            return NSImage(data: data)
        } catch {
            return nil
        }
    }

    func clearCache() { cache.removeAll(); cacheOrder.removeAll() }
    func clearCache(for email: String) {
        let key = email.lowercased()
        cache.removeValue(forKey: key)
        cacheOrder.removeAll { $0 == key }
    }
}

/// SwiftUI view that displays a contact's avatar with loading states.
struct ContactAvatar: View {
    let contact: Contact
    var size: CGFloat = 40
    @State private var image: NSImage?
    @State private var isLoading = false

    var body: some View {
        ZStack {
            if let image {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                Circle().fill(contact.initialsColor.gradient)
                Text(contact.initials)
                    .font(.system(size: size * 0.4, weight: .semibold, design: .rounded))
                    .foregroundStyle(.white)
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .overlay(
            Circle().stroke(Color.primary.opacity(0.08), lineWidth: 0.5)
        )
        .task(id: contact.address) {
            await loadAvatar()
        }
    }

    private func loadAvatar() async {
        isLoading = true
        defer { isLoading = false }
        image = await ContactAvatarLoader.shared.avatar(for: contact, size: size)
    }
}

/// The list that drops down under To / Cc / Bcc while you type.
struct AddressSuggestions: View {
    let items: [Contact]
    let highlighted: Int              // -1 while you're just typing
    let pick: (Contact) -> Void
    var forget: (Contact) -> Void = { _ in }
    @State private var hovering: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(items.enumerated()), id: \.element.id) { i, c in
                HStack(spacing: 8) {
                    Button { pick(c) } label: {
                        HStack(spacing: 8) {
                            Circle().fill(Color.accentColor.opacity(0.18)).frame(width: 22, height: 22)
                                .overlay(Text(String((c.name.isEmpty ? c.address : c.name).prefix(1)).uppercased())
                                    .font(.caption.bold()).foregroundStyle(Color.accentColor))
                            VStack(alignment: .leading, spacing: 0) {
                                Text(c.name.isEmpty ? c.address : c.name).lineLimit(1)
                                if !c.name.isEmpty { Text(c.address).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
                            }
                            Spacer(minLength: 8)
                            if c.sent > 0 {
                                Text("wrote \(c.sent)×").font(.caption2).foregroundStyle(.secondary)
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    if hovering == c.id || i == highlighted {
                        Button { forget(c) } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
                            .buttonStyle(.plain)
                            .help("Remove from suggestions (or press Delete when it's highlighted)")
                    }
                }
                .padding(.horizontal, 10).padding(.vertical, 5)
                .background(i == highlighted ? Color.accentColor.opacity(0.16) : .clear)
                .onHover { hovering = $0 ? c.id : (hovering == c.id ? nil : hovering) }
            }
            Text(highlighted >= 0 ? "Return or Tab to add · Delete to remove from suggestions · Esc to close"
                                  : "Return or Tab adds the first · ↓ to choose · Esc to close")
                .font(.caption2).foregroundStyle(.tertiary)
                .padding(.horizontal, 10).padding(.vertical, 4)
        }
        .frame(width: 400, alignment: .leading)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.quaternary))
        .shadow(color: .black.opacity(0.15), radius: 8, y: 3)
    }
}

// MARK: - Contact Manager Settings

/// Settings → Contacts: manage your learned contacts, add custom photos, import from Apple Contacts.
struct ContactManagerSettings: View {
    @Environment(ContactBook.self) private var contactBook
    @State private var searchText = ""
    @State private var showingAddContact = false
    @State private var newContactName = ""
    @State private var newContactEmail = ""
    @State private var selectedContact: Contact?
    @State private var showingPhotoPicker = false
    @State private var importedCount = 0

    private var filteredContacts: [Contact] {
        let q = searchText.lowercased().trimmingCharacters(in: .whitespaces)
        if q.isEmpty {
            return contactBook.allContacts.sorted { $0.score > $1.score }
        }
        return contactBook.allContacts.filter { c in
            c.name.lowercased().contains(q) || c.address.lowercased().contains(q)
        }.sorted { $0.score > $1.score }
    }

    var body: some View {
        Form {
            Section {
                HStack {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(.secondary)
                    TextField("Search contacts…", text: $searchText)
                        .textFieldStyle(.plain)
                    if !searchText.isEmpty {
                        Button { searchText = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
                            .buttonStyle(.plain)
                    }
                }
                .padding(.vertical, 4)
            }

            Section("Contacts (\(contactBook.allContacts.count))") {
                if filteredContacts.isEmpty {
                    Text(searchText.isEmpty ? "No contacts yet. They're learned from emails you send and receive." : "No matches for \"\(searchText)\".")
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .center)
                        .padding(.vertical, 20)
                } else {
                    List(filteredContacts, selection: $selectedContact) { contact in
                        ContactRow(contact: contact, onEditPhoto: { showingPhotoPicker = true; selectedContact = contact })
                            .tag(contact)
                    }
                    .frame(minHeight: 300)
                }
            }

            Section {
                Button("Import from Apple Contacts…") {
                    Task { await importFromAppleContacts() }
                }
                .disabled(!canAccessAppleContacts)

                HStack {
                    Button("Add Contact Manually…") { showingAddContact = true }
                    Spacer()
                    if importedCount > 0 {
                        Text("Imported \(importedCount) contacts").font(.caption).foregroundStyle(.secondary)
                    }
                }
            } header: {
                Text("Add Contacts")
            } footer: {
                if !canAccessAppleContacts {
                    Text("Grant Contacts access in System Settings → Privacy & Security → Contacts to import.")
                        .foregroundStyle(.secondary)
                } else {
                    Text("Contacts are learned automatically from emails you send/receive. Manual additions persist across launches.")
                        .foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
        .sheet(isPresented: $showingAddContact) { AddContactSheet(onAdd: { name, email in addManualContact(name, email) }) }
        .sheet(isPresented: $showingPhotoPicker) {
            if let contact = selectedContact {
                PhotoPickerSheet(contact: contact) { image in
                    if let image = image { contactBook.setCustomAvatar(image, for: contact.address) }
                }
            }
        }
    }

    private var canAccessAppleContacts: Bool {
        CNContactStore.authorizationStatus(for: .contacts) == .authorized
    }

    private func importFromAppleContacts() async {
        guard CNContactStore.authorizationStatus(for: .contacts) == .authorized else { return }

        let store = CNContactStore()
        let keys = [CNContactGivenNameKey, CNContactFamilyNameKey, CNContactEmailAddressesKey, CNContactThumbnailImageDataKey, CNContactImageDataAvailableKey] as [CNKeyDescriptor]
        let request = CNContactFetchRequest(keysToFetch: keys)

        var count = 0
        do {
            try store.enumerateContacts(with: request) { cnContact, _ in
                for email in cnContact.emailAddresses {
                    let address = email.value as String
                    let name = "\(cnContact.givenName) \(cnContact.familyName)".trimmingCharacters(in: .whitespaces)
                    if !address.isEmpty && !name.isEmpty {
                        contactBook.addOrUpdateContact(name: name, address: address)
                        if cnContact.imageDataAvailable, let data = cnContact.thumbnailImageData {
                            contactBook.setCustomAvatar(NSImage(data: data)!, for: address)
                        }
                        count += 1
                    }
                }
            }
        } catch {
            // Ignore errors - partial import is fine
        }

        await MainActor.run { importedCount = count }
    }

    private func addManualContact(_ name: String, _ email: String) {
        let cleanEmail = email.lowercased().trimmingCharacters(in: .whitespaces)
        guard cleanEmail.contains("@") else { return }
        contactBook.addOrUpdateContact(name: name.trimmingCharacters(in: .whitespaces), address: cleanEmail)
    }
}

/// Row in the contact list.
private struct ContactRow: View {
    let contact: Contact
    let onEditPhoto: () -> Void
    @Environment(ContactBook.self) private var contactBook

    var body: some View {
        HStack(spacing: 12) {
            ContactAvatar(contact: contact, size: 36)

            VStack(alignment: .leading, spacing: 2) {
                Text(contact.name.isEmpty ? contact.address : contact.name)
                    .lineLimit(1)
                Text(contact.address)
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }

            Spacer()

            if contact.sent > 0 {
                Text("wrote \(contact.sent)×").font(.caption2).foregroundStyle(.secondary)
            }

            if contact.avatarSource != .none && contact.avatarSource != .initials {
                Image(systemName: contact.avatarSource.iconName)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .help("Photo from \(contact.avatarSource.rawValue.capitalized)")
            }

            Button(action: onEditPhoto) {
                Image(systemName: "camera.fill").font(.caption)
            }
            .buttonStyle(.borderless)
            .help("Change photo")

            Button(role: .destructive) {
                contactBook.forget(contact.address)
            } label: { Image(systemName: "trash").font(.caption) }
                .buttonStyle(.borderless)
                .help("Remove from suggestions")
        }
        .padding(.vertical, 4)
    }
}

/// Sheet for adding a new contact manually.
private struct AddContactSheet: View {
    @Environment(\.dismiss) private var dismiss
    let onAdd: (String, String) -> Void
    @State private var name = ""
    @State private var email = ""

    var body: some View {
        VStack(spacing: 20) {
            Text("Add Contact").font(.title2.bold())

            Form {
                TextField("Name", text: $name)
                TextField("Email", text: $email)
            }
            .formStyle(.grouped)
            .frame(width: 350)

            HStack {
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Add") {
                    onAdd(name, email)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty || !email.contains("@"))
            }
        }
        .padding(24)
        .frame(width: 400)
    }
}

/// Sheet for picking a photo for a contact.
private struct PhotoPickerSheet: View {
    @Environment(\.dismiss) private var dismiss
    let contact: Contact
    let onPick: (NSImage?) -> Void
    @State private var image: NSImage?
    @State private var showingImporter = false

    var body: some View {
        VStack(spacing: 20) {
            Text("Photo for \(contact.name.isEmpty ? contact.address : contact.name)").font(.title2.bold())

            ZStack {
                if let image {
                    Image(nsImage: image).resizable().scaledToFill()
                } else {
                    Circle().fill(contact.initialsColor.gradient)
                    Text(contact.initials).font(.system(size: 40, weight: .semibold, design: .rounded)).foregroundStyle(.white)
                }
            }
            .frame(width: 120, height: 120)
            .clipShape(Circle())

            HStack {
                Button("Choose Photo…") { showingImporter = true }
                if image != nil {
                    Button("Remove", role: .destructive) { image = nil }
                }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save") {
                    onPick(image)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(image == nil && contact.customAvatarData == nil)
            }
        }
        .padding(24)
        .frame(width: 400)
        .fileImporter(
            isPresented: $showingImporter,
            allowedContentTypes: [.image],
            allowsMultipleSelection: false
        ) { result in
            if case .success(let urls) = result, let url = urls.first,
               let data = try? Data(contentsOf: url),
               let img = NSImage(data: data) {
                image = img
            }
        }
    }
}

// Extend ContactBook with additional methods for the manager
extension ContactBook {
    /// All contacts for display in the manager.
    var allContacts: [Contact] {
        Array(people.values)
    }

    /// Add or update a contact (used for manual additions and imports).
    func addOrUpdateContact(name: String, address: String) {
        let a = address.lowercased().trimmingCharacters(in: .whitespaces)
        guard a.contains("@") else { return }

        var c = people[a] ?? Contact(name: "", address: a)
        if !name.isEmpty { c.name = name }
        people[a] = c
        persist()
    }

    /// Set a custom avatar image for a contact.
    func setCustomAvatar(_ image: NSImage, for address: String) {
        let a = address.lowercased().trimmingCharacters(in: .whitespaces)
        guard var c = people[a] else { return }

        // Resize to reasonable size (max 200px)
        let maxSize: CGFloat = 200
        let resized: NSImage
        if image.size.width > maxSize || image.size.height > maxSize {
            let scale = min(maxSize / image.size.width, maxSize / image.size.height)
            let newSize = NSSize(width: image.size.width * scale, height: image.size.height * scale)
            resized = NSImage(size: newSize)
            resized.lockFocus()
            image.draw(in: NSRect(origin: .zero, size: newSize), from: NSRect(origin: .zero, size: image.size), operation: .copy, fraction: 1)
            resized.unlockFocus()
        } else {
            resized = image
        }

        // Encode as PNG base64
        if let tiff = resized.tiffRepresentation,
           let bitmap = NSBitmapImageRep(data: tiff),
           let pngData = bitmap.representation(using: .png, properties: [:]) {
            c.customAvatarData = pngData.base64EncodedString()
            c.avatarSource = .none  // Custom avatar
            people[a] = c
            persist()
            ContactAvatarLoader.shared.clearCache(for: a)
        }
    }
}

/// Avatar source icon names for UI.
extension Contact.AvatarSource {
    var iconName: String {
        switch self {
        case .appleContacts: return "person.crop.circle.badge.checkmark"
        case .gravatar: return "globe"
        case .google: return "g.circle"
        case .initials: return "textformat.alt"
        case .none: return "questionmark.circle"
        }
    }
}
