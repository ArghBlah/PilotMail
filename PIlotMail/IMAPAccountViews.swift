import SwiftUI

/// Adding an iCloud Mail account (or another IMAP account, under "Other").
struct AddIMAPAccountSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var provider = "iCloud"
    @State private var email = ""
    @State private var password = ""
    @State private var username = ""
    @State private var settings = IMAPSettings.iCloud
    @State private var checking = false
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("Add an iCloud Mail account", systemImage: "icloud").font(.title3.bold())

            Picker("Account type", selection: $provider) {
                Text("iCloud Mail").tag("iCloud")
                Text("Other IMAP account").tag("Other")
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .onChange(of: provider) {
                settings = provider == "iCloud" ? .iCloud
                    : IMAPSettings(provider: "Mail", imapHost: "", imapPort: 993, smtpHost: "", smtpPort: 587, username: "", webURL: nil)
            }

            Form {
                TextField("Email address", text: $email, prompt: Text("you@icloud.com"))
                SecureField("App-specific password", text: $password, prompt: Text("xxxx-xxxx-xxxx-xxxx"))
                if provider == "iCloud" {
                    TextField("iCloud username (optional)", text: $username, prompt: Text("Only if you use your own domain"))
                } else {
                    TextField("Username", text: $username, prompt: Text("Usually your email address"))
                    TextField("Incoming (IMAP) server", text: $settings.imapHost, prompt: Text("imap.example.com"))
                    TextField("IMAP port (TLS)", value: $settings.imapPort, format: .number.grouping(.never))
                    TextField("Outgoing (SMTP) server", text: $settings.smtpHost, prompt: Text("smtp.example.com"))
                    TextField("SMTP port (587 or 465)", value: $settings.smtpPort, format: .number.grouping(.never))
                }
            }
            .formStyle(.grouped)
            .frame(height: provider == "iCloud" ? 170 : 300)

            if provider == "iCloud" {
                VStack(alignment: .leading, spacing: 4) {
                    Text("You need an **app-specific password**, not your Apple Account password:")
                    Text("1. Go to account.apple.com and sign in.")
                    Text("2. Open **Sign-In and Security → App-Specific Passwords**.")
                    Text("3. Click **+**, name it “Pilot Mail”, and paste the password here.")
                    Link("Open account.apple.com", destination: URL(string: "https://account.apple.com")!)
                }
                .font(.callout)
            }
            if let error {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.callout).foregroundStyle(.orange).textSelection(.enabled)
            }
            Text("Your password is kept in the macOS Keychain. Pilot Mail connects straight to the mail server; nothing passes through anyone else.")
                .font(.caption).foregroundStyle(.secondary)

            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                Button {
                    Task { await add() }
                } label: {
                    if checking { ProgressView().controlSize(.small) } else { Text("Add Account") }
                }
                .buttonStyle(.borderedProminent)
                .disabled(checking || !email.contains("@") || password.isEmpty
                          || (provider == "Other" && (settings.imapHost.isEmpty || settings.smtpHost.isEmpty)))
            }
        }
        .padding(24)
        .frame(width: 500)
    }

    private func add() async {
        checking = true
        error = nil
        defer { checking = false }
        var s = settings
        s.username = username.trimmingCharacters(in: .whitespaces)
        do {
            let added = try await model.addIMAPAccount(email: email, settings: s, password: password)
            dismiss()
            // Ask how much mail to keep on this Mac, once this sheet has closed.
            if let added {
                try? await Task.sleep(for: .milliseconds(500))
                model.askDownloadFor = added
            }
        } catch {
            self.error = error.localizedDescription
        }
    }
}
