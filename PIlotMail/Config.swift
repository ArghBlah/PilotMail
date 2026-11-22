import Foundation

/// Paste your Google OAuth client ID here (same one as before).
/// It looks like: 1234567890-abc123def456.apps.googleusercontent.com
enum Config {
    static let googleClientID = "1048446062486-rn8lckf27hgpnnuo2d304qlc1urrb3co.apps.googleusercontent.com"

    /// Google expects iOS-type clients to redirect to the "reversed" client ID.
    static var redirectScheme: String {
        let prefix = googleClientID.replacingOccurrences(of: ".apps.googleusercontent.com", with: "")
        return "com.googleusercontent.apps.\(prefix)"
    }
    static var redirectURI: String { "\(redirectScheme):/oauth2redirect" }

    static let scopes = [
        "https://www.googleapis.com/auth/gmail.modify",   // read, send, archive, label, trash
        "https://www.googleapis.com/auth/calendar"        // read + create/edit events
    ]

    /// Gmail labels the app creates to hold mail that has left the inbox.
    static let reminderLabelName = "Pilot/Reminders"   // comes back on a date
    static let setAsideLabelName = "Pilot/Set Aside"   // parked, no date

    /// How many inbox conversations to load per account.
    static let inboxPageSize = 75
}
