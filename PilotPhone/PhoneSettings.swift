import SwiftUI

// MARK: - Settings (iPhone 1.0 – 4.1)

struct PhoneSettings: View {
    @Environment(PhoneModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @AppStorage(PhoneModel.badgeKey) private var badge = false
    @State private var addingICloud = false
    @State private var working = false
    @State private var error: String?
    @State private var removing: Account?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    ForEach(model.accounts) { a in
                        HStack(spacing: 10) {
                            Circle().fill(Color(hex: a.colorHex)).frame(width: 10, height: 10)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(a.email).lineLimit(1)
                                Text(a.isIMAP ? "iCloud Mail" : "Gmail").font(.caption).foregroundStyle(.secondary)
                                if let p = model.accountProblems[a.email] {
                                    Text(p).font(.caption).foregroundStyle(.orange)
                                }
                            }
                        }
                        .swipeActions {
                            Button("Remove", role: .destructive) { removing = a }
                        }
                    }
                    Button {
                        working = true
                        Task { error = await model.addGoogle(); working = false }
                    } label: {
                        Label("Add Gmail or Google Workspace", systemImage: "plus.circle")
                    }
                    .disabled(working)
                    Button { addingICloud = true } label: { Label("Add iCloud Mail", systemImage: "plus.circle") }
                    if let error { Text(error).font(.caption).foregroundStyle(.red) }
                } header: {
                    Text("Accounts")
                } footer: {
                    Text("Swipe left on an account to remove it from this iPhone. That doesn't touch your mail or your Mac.")
                }

                Section {
                    Toggle("Show unread count on the app icon", isOn: $badge)
                        .onChange(of: badge) { _, _ in model.updateBadge() }
                } header: {
                    Text("Inbox")
                } footer: {
                    Text("Pilot Mail checks for new mail when you open it, every 2 minutes while it's open, and when you pull down on the Inbox. iOS doesn't let it check in the background, so it can't alert you to new mail yet.")
                }

                // (4.1) The same calm Inbox as your Mac.
                Section {
                    NavigationLink {
                        PhoneCalmSettings()
                    } label: {
                        Label("Calm Mail", systemImage: "leaf")
                    }
                } footer: {
                    Text("Newsletters, receipts, the Screener for first-time senders, VIPs and delivery times. They follow your Mac when Sync To-dos is on.")
                }

                // (3.0) To-dos from your Mac, through Google Drive or Dropbox.
                Section {
                    NavigationLink {
                        PhoneSyncSettings()
                    } label: {
                        LabeledContent("Sync To-dos", value: PhoneSync.shared.service == .off ? "Off" : PhoneSync.shared.service.title)
                    }
                } footer: {
                    Text("Keeps your to-dos, tags, projects and Calm Mail choices the same as your Mac's, and turns to-do reminders on or off for this iPhone.")
                }

                Section {
                    NavigationLink {
                        PhoneComposeSettings()
                    } label: {
                        Label("Compose & Signatures", systemImage: "pencil.and.scribble")
                    }
                    NavigationLink {
                        PhoneSafetySettings()
                    } label: {
                        Label("Safety & Privacy", systemImage: "hand.raised")
                    }
                    NavigationLink {
                        PhoneQuietTimesSettings()
                    } label: {
                        Label("Quiet Times", systemImage: "moon")
                    }
                    NavigationLink {
                        PhoneCalendarSettings()
                    } label: {
                        Label("Calendars", systemImage: "calendar")
                    }
                    NavigationLink {
                        PhoneUndoHistoryView()
                    } label: {
                        Label("Recent Actions", systemImage: "arrow.uturn.backward.circle")
                    }
                } footer: {
                    Text("Signatures, Undo Send, templates, scam-link warnings, spam filter, work hours, and Gmail Out of Office.")
                }

                Section("Keeping Pilot Mail working") { PhoneRenewInfo() }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
            .sheet(isPresented: $addingICloud) { PhoneAddICloud() }
            .confirmationDialog("Remove \(removing?.email ?? "") from this iPhone?",
                                isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
                                titleVisibility: .visible) {
                Button("Remove", role: .destructive) {
                    if let a = removing { model.remove(a.email) }
                    removing = nil
                }
            } message: {
                Text("Your mail stays on the server and on your Mac. You can add it again any time.")
            }
        }
    }
}

/// When the 7 days are up, and how to renew.
struct PhoneRenewInfo: View {
    var body: some View {
        if let d = PhoneExpiry.date {
            LabeledContent("Opens until", value: d.formatted(date: .abbreviated, time: .shortened))
        } else {
            Text("Running in the Simulator, which has no time limit.")
        }
        Text("Apple's free developer sign-in lets Pilot Mail open for 7 days at a time. To renew it: plug your iPhone into your Mac, open the project in Xcode, choose your iPhone at the top, and press Run (▶). Your accounts and settings stay. Pilot Mail reminds you the day before, and 2 hours before.")
            .font(.footnote)
            .foregroundStyle(.secondary)
    }
}

/// Adding an iCloud Mail account with an app-specific password.
struct PhoneAddICloud: View {
    @Environment(PhoneModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var email = ""
    @State private var password = ""
    @State private var working = false
    @State private var error: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("you@icloud.com", text: $email)
                        .textContentType(.emailAddress)
                        .keyboardType(.emailAddress)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    SecureField("App-specific password", text: $password)
                        .textContentType(.password)
                } footer: {
                    Text("This isn't your Apple Account password. Make one at account.apple.com → Sign-In and Security → App-Specific Passwords, and call it \"Pilot Mail iPhone\". It looks like abcd-efgh-ijkl-mnop.")
                }
                if let error {
                    Section { Text(error).foregroundStyle(.red) }
                }
            }
            .navigationTitle("iCloud Mail")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    if working {
                        ProgressView()
                    } else {
                        Button("Add") {
                            working = true
                            error = nil
                            Task {
                                if let e = await model.addICloud(email: email, password: password) { error = e } else { dismiss() }
                                working = false
                            }
                        }
                        .disabled(!email.contains("@") || password.count < 8)
                    }
                }
            }
        }
    }
}
