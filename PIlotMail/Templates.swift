import SwiftUI
import AppKit

// MARK: - Templates and snippets (7.8)
//
// Ready-made words you drop into a message: a whole reply ("Thanks, I'll look at this by Friday") or a bit you
// type often (your address, your opening hours…). One list for both. In an empty message a template fills it
// all in, the subject too; anywhere else it goes in where the cursor is, like a snippet.
// Placeholders like {first name} and {date} are filled in as it goes in.

struct MailTemplate: Codable, Identifiable, Hashable {
    var id = UUID().uuidString
    var name: String
    var subject = ""
    var body = ""
}

@MainActor
@Observable
final class Templates {
    static let shared = Templates()
    static let key = "mailTemplates"
    static let myNameKey = "templatesMyName"

    var all: [MailTemplate] = Templates.load() {
        didSet {
            if let data = try? JSONEncoder().encode(all) { UserDefaults.standard.set(data, forKey: Templates.key) }
        }
    }

    private static func load() -> [MailTemplate] {
        if let data = UserDefaults.standard.data(forKey: key),
           let list = try? JSONDecoder().decode([MailTemplate].self, from: data) { return list }
        // Two to start you off. Change or delete them in Settings → Writing → Templates.
        return [
            MailTemplate(name: "Thanks, I'll get back to you",
                         body: "Hi {first name},\n\nThanks for this. I'll get back to you by the end of the week.\n\nBest,\n{my name}"),
            MailTemplate(name: "Sorry for the slow reply",
                         body: "Hi {first name},\n\nSorry for the slow reply! ")
        ]
    }

    /// What you can put in a template, for the help in Settings.
    static let placeholders: [(token: String, meaning: String)] = [
        ("{first name}", "First name of the person you're writing to"),
        ("{name}", "Their full name"),
        ("{my name}", "Your name, from below"),
        ("{date}", "Today's date"),
        ("{day}", "Today's weekday"),
        ("{tomorrow}", "Tomorrow's date")
    ]

    /// Fills in the placeholders. `to` is the To field; the first person in it is who {first name} means.
    func fill(_ text: String, to: String) -> String {
        let person = Templates.recipientName(to)
        let first = Templates.firstName(person)
        let myName = UserDefaults.standard.string(forKey: Templates.myNameKey) ?? ""
        let cal = Calendar.current
        let tomorrow = cal.date(byAdding: .day, value: 1, to: Date()) ?? Date()
        let values: [(String, String)] = [
            ("{first name}", first), ("{firstname}", first), ("{first_name}", first),
            ("{name}", person.isEmpty ? first : person),
            ("{my name}", myName), ("{myname}", myName),
            ("{date}", Date().formatted(.dateTime.day().month(.wide).year())),
            ("{day}", Date().formatted(.dateTime.weekday(.wide))),
            ("{tomorrow}", tomorrow.formatted(.dateTime.weekday(.wide).day().month(.wide)))
        ]
        var out = text
        for (token, value) in values {
            out = out.replacingOccurrences(of: token, with: value, options: .caseInsensitive)
        }
        return out
    }

    /// The first person's name: as written in the To field, or as Pilot Mail knows them, or from their address.
    static func recipientName(_ to: String) -> String {
        guard let first = ContactBook.split(to).first else { return "" }
        let address = first.1
        var name = first.0.trimmingCharacters(in: CharacterSet(charactersIn: "\"' "))
        if name.isEmpty || name.contains("@") { name = ContactBook.shared.contact(address)?.name ?? "" }
        if name.isEmpty || name.contains("@") { name = nameFromAddress(address) }
        // "Lee, Sam" → "Sam Lee"
        let parts = name.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        if parts.count == 2, !parts[1].isEmpty { name = "\(parts[1]) \(parts[0])" }
        return name
    }

    /// "Hi {first name}" with nobody to name reads "Hi there".
    static func firstName(_ full: String) -> String {
        guard let w = full.split(separator: " ").first else { return "there" }
        let word = String(w)
        // ALL CAPS or all lowercase names look better with a capital first letter only.
        if word == word.lowercased() || word == word.uppercased() { return word.prefix(1).uppercased() + word.dropFirst().lowercased() }
        return word
    }

    /// anna.lee@… → "Anna Lee". Not for shared inboxes like info@ or support@.
    private static func nameFromAddress(_ address: String) -> String {
        let local = String(address.split(separator: "@").first ?? "").lowercased()
        let shared: Set<String> = ["info", "hello", "hi", "support", "help", "team", "contact", "admin", "sales", "billing",
                                   "office", "mail", "noreply", "no-reply", "accounts", "service", "enquiries", "inquiries"]
        let words = local.split(whereSeparator: { ".-_".contains($0) }).map(String.init)
        guard let f = words.first, !shared.contains(f), words.count <= 3,
              words.allSatisfy({ $0.count >= 2 && $0.allSatisfy(\.isLetter) }) else { return "" }
        return words.map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined(separator: " ")
    }
}

extension RichTextController {
    /// (7.8) Puts text in where the cursor is (replacing what's selected), as if you'd typed it, so ⌘Z takes it out.
    func insert(_ text: String) {
        guard let tv = textView else { return }
        tv.window?.makeFirstResponder(tv)
        tv.insertText(text, replacementRange: tv.selectedRange())
    }
}

/// The Templates button in a compose window.
struct TemplateMenu: View {
    let use: (MailTemplate) -> Void
    let saveCurrent: () -> Void
    var canSave = true
    @Environment(\.openSettings) private var openSettings
    let templates = Templates.shared

    var body: some View {
        Menu {
            if templates.all.isEmpty {
                Text("No templates yet")
            }
            ForEach(templates.all) { t in
                Button(t.name.isEmpty ? "Untitled template" : t.name) { use(t) }
            }
            Divider()
            Button("Save This Message as a Template") { saveCurrent() }
                .disabled(!canSave)
            Button("Edit Templates…") {
                SettingsPages.show("writing", part: "Templates")
                openSettings()
            }
        } label: {
            Label("Templates", systemImage: "text.badge.plus")
        }
        .help("Put in a ready-made message, or a bit of text you use often. {first name} and {date} are filled in for you")
    }
}

/// Settings → Writing → Templates.
struct TemplatesSettings: View {
    @Bindable var templates = Templates.shared
    @AppStorage(Templates.myNameKey) private var myName = ""
    @State private var selected: String?

    var body: some View {
        Form {
            Section {
                TextField("Your name", text: $myName, prompt: Text("e.g. Sam"))
            } header: {
                Text("Your name")
            } footer: {
                Text("Used wherever a template says {my name}.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section("Templates and snippets") {
                HStack(alignment: .top, spacing: 12) {
                    VStack(alignment: .leading) {
                        List(selection: $selected) {
                            ForEach(templates.all) { t in Text(t.name.isEmpty ? "Untitled" : t.name).tag(t.id) }
                                .onMove { templates.all.move(fromOffsets: $0, toOffset: $1) }
                        }
                        .frame(width: 190, height: 230)
                        HStack {
                            Button {
                                let t = MailTemplate(name: "New template")
                                templates.all.append(t)
                                selected = t.id
                            } label: { Image(systemName: "plus") }
                            Button {
                                if let id = selected {
                                    templates.all.removeAll { $0.id == id }
                                    selected = nil
                                }
                            } label: { Image(systemName: "minus") }
                            .disabled(selected == nil)
                        }
                        .buttonStyle(.borderless)
                    }
                    if let i = templates.all.firstIndex(where: { $0.id == selected }) {
                        VStack(alignment: .leading, spacing: 6) {
                            TextField("Name (what the menu shows)", text: $templates.all[i].name)
                            TextField("Subject (optional, for new messages)", text: $templates.all[i].subject)
                            TextEditor(text: $templates.all[i].body)
                                .font(.body)
                                .frame(height: 170)
                                .overlay(RoundedRectangle(cornerRadius: 4).stroke(.quaternary))
                        }
                    } else {
                        Text(templates.all.isEmpty ? "Click + to write your first template." : "Select a template to edit it. Drag to change the order.")
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, minHeight: 230)
                    }
                }
                Text("In a compose window, click Templates. In an empty message, a template fills in everything, the subject too. If you've already started writing, it goes in where the cursor is, so short ones work as snippets: your address, opening hours, a link you share a lot. ⌘Z takes it back out.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section("Filled in for you") {
                ForEach(Templates.placeholders, id: \.token) { p in
                    LabeledContent {
                        Text(p.meaning).foregroundStyle(.secondary)
                    } label: {
                        Text(p.token).font(.body.monospaced())
                    }
                }
                Text("{first name} comes from the first person in To: the name written there, the name Pilot Mail knows for them, or their address (anna.lee@… becomes Anna). If there's no name to use, \"Hi {first name}\" becomes \"Hi there\". Fill in To before choosing a template, or it's always \"there\".")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}
