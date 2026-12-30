import Foundation
import CryptoKit

// MARK: - Minimal zero-dependency test harness

private var passedCount = 0
private var failedMessages: [String] = []

private func expect(_ condition: @autoclosure () -> Bool, _ message: String, file: String = #fileID, line: Int = #line) {
    if condition() {
        passedCount += 1
    } else {
        failedMessages.append("FAIL [\(file):\(line)] \(message)")
    }
}

private func expectEqual<T: Equatable>(_ actual: T, _ expected: T, _ message: String = "", file: String = #fileID, line: Int = #line) {
    if actual == expected {
        passedCount += 1
    } else {
        let prefix = message.isEmpty ? "" : "\(message): "
        failedMessages.append("FAIL [\(file):\(line)] \(prefix)expected \(expected), got \(actual)")
    }
}

// MARK: - 1. MIME Tests

private func testMIME() {
    let split = MIME.splitAddressList(#""Smith, Anna" <anna@example.com>, Bob <bob@test.org>; carol@site.net"#)
    expectEqual(split.count, 3, "splitAddressList quote-aware count")
    expectEqual(MIME.address(split[0]), "anna@example.com", "MIME.address extracts from angle brackets")
    expectEqual(MIME.displayName(split[0]), "Smith, Anna", "MIME.displayName strips quotes")
    expectEqual(MIME.address("PLAIN@EXAMPLE.COM"), "PLAIN@EXAMPLE.COM", "MIME.address plain")

    let plain = MIME.plainText("<p>Hello <b>world</b></p><br><div>Line&nbsp;2 &amp; more</div>")
    expect(plain.contains("Hello") && plain.contains("world") && plain.contains("Line") && plain.contains("& more"),
           "MIME.plainText strips HTML and decodes entities: \(plain)")

    let raw = MIME.build(
        from: "me@example.com",
        to: "Anna <anna@example.com>",
        cc: "",
        bcc: "",
        subject: "Test Subject",
        body: "Hello plain",
        html: "<p>Hello <strong>HTML</strong></p>",
        inReplyTo: nil,
        references: nil,
        attachments: [MIME.OutgoingAttachment(filename: "note.txt", data: Data("hi".utf8))]
    )
    let padded = raw.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        + String(repeating: "=", count: (4 - raw.count % 4) % 4)
    let decoded = Data(base64Encoded: padded).flatMap { String(data: $0, encoding: .utf8) } ?? ""
    expect(decoded.contains("multipart/mixed"), "MIME.build with attachment uses multipart/mixed")
    expect(decoded.contains("multipart/alternative"), "MIME.build with html uses multipart/alternative")
    expect(decoded.contains("filename=\"note.txt\""), "MIME.build includes attachment filename")
}

// MARK: - 2. SearchQuery Tests

private func testSearchQuery() {
    expect(SearchExpr.problem(in: "from:anna subject:invoice") == nil, "Valid query has no problem")
    expect(SearchExpr.problem(in: "\"unclosed quote") != nil, "Unclosed quote reported")
    expect(SearchExpr.problem(in: "(from:anna") != nil, "Unclosed paren reported")
    expect(SearchExpr.problem(in: "from:anna)") != nil, "Stray closing paren reported")
    expect(SearchExpr.problem(in: "from:anna OR") != nil, "Dangling OR reported")

    let expr = SearchExpr.parse("from:anna (invoice OR receipt) NOT spam")
    expect(expr != nil, "SearchExpr parses boolean query")
    expect(expr?.gmail.contains("OR") == true && expr?.gmail.contains("-spam") == true, "SearchExpr translates to Gmail syntax")
    expect(expr?.imap.contains("FROM \"anna\"") == true && expr?.imap.contains("NOT") == true, "SearchExpr translates to IMAP syntax")
    expect(expr?.matches("Anna Your Invoice Attached") == true, "SearchExpr matches positive text")
    expect(expr?.matches("Anna Invoice spam") == false, "SearchExpr excludes NOT term")
}

// MARK: - 3. LinkGuardCore Tests

private func testLinkGuard() {
    let html = """
    <a href="https://paypal-login.evil.com/verify">https://www.paypal.com</a>
    <a href="http://192.0.2.44/login">Sign in</a>
    <a href="https://user@phish.example/x">Click</a>
    <a href="https://bit.ly/abc">Short</a>
    <a href="https://example.com/setup.exe">Download</a>
    <a href="https://www.google.de/search?q=test">Google DE</a>
    <a href="https://xn--pypal-4ve.com/login">PayPal</a>
    <a href="mailto:hi@example.com">Mail</a>
    """
    let links = LinkGuardCore.links(in: html)
    expectEqual(links.count, 7, "LinkGuardCore extracts 7 http/https links and skips mailto")

    let paypalSpoof = LinkGuardCore.localCheck(links[0], sender: "alerts@evil.com")
    expectEqual(paypalSpoof?.risk, .danger, "Spoofed PayPal link is danger")

    let bareIP = LinkGuardCore.localCheck(links[1], sender: "alerts@evil.com")
    expectEqual(bareIP?.risk, .danger, "Bare IP link is danger")

    let atAuth = LinkGuardCore.localCheck(links[2], sender: "alerts@evil.com")
    expectEqual(atAuth?.risk, .danger, "@ in authority is danger")

    let shortener = LinkGuardCore.localCheck(links[3], sender: "someone@unknown.com")
    expectEqual(shortener?.risk, .caution, "Shortener link is caution")

    let download = LinkGuardCore.localCheck(links[4], sender: "someone@unknown.com")
    expectEqual(download?.risk, .caution, "Executable download is caution")

    let googleDE = LinkGuardCore.localCheck(links[5], sender: "no-reply@google.com")
    expect(googleDE == nil, "Brand country TLD (google.de) is allowed")

    let punycode = LinkGuardCore.localCheck(links[6], sender: "a@b.com")
    expectEqual(punycode?.risk, .danger, "Punycode xn-- host is danger")

    let exprs = LinkGuardCore.expressions(URL(string: "https://a.b.example.com/foo/bar/baz.html?x=1")!)
    expect(exprs.contains("example.com/"), "Safe Browsing expressions include base site root")
    expect(exprs.contains("a.b.example.com/foo/bar/baz.html?x=1"), "Safe Browsing expressions include full URL")
}

// MARK: - 4. OutgoingCore (Markdown, Templates, SnoozeOption) Tests

private func testOutgoingCore() {
    // MarkdownRenderer
    let md = """
    # Heading
    Hello **bold** and _italic_ with snake_case_name.

    > Quoted line

    ```swift
    let x = `not_inline` *not_italic*
    ```

    [Safe](https://example.com/a_b_c) and [Bad](javascript:alert(1))
    """
    let html = MarkdownRenderer.html(from: md)
    expect(html.contains("<h1>Heading</h1>"), "Markdown renders H1")
    expect(html.contains("<strong>bold</strong>"), "Markdown renders bold")
    expect(html.contains("<em>italic</em>"), "Markdown renders italic")
    expect(html.contains("snake_case_name"), "Markdown does not italicize snake_case")
    expect(html.contains("<blockquote>Quoted line</blockquote>"), "Markdown renders blockquotes")
    expect(html.contains("<pre><code>") && html.contains("`not_inline`"), "Markdown preserves fenced code blocks")
    expect(html.contains("<a href=\"https://example.com/a_b_c\">Safe</a>"), "Markdown renders safe link with underscores intact")
    expect(!html.contains("href=\"javascript:"), "Markdown blocks javascript: anchor links")

    // TemplateRenderer
    let filled = TemplateRenderer.fill("Hi {first name}, from {my name}", to: "Anna Smith <anna@example.com>", myName: "Erik")
    expectEqual(filled, "Hi Anna, from Erik", "TemplateRenderer extracts name before <email>")

    let filledQuoted = TemplateRenderer.fill("Hi {first name}!", to: "\"Jane Doe\" <jane@work.org>", myName: "Erik")
    expectEqual(filledQuoted, "Hi Jane!", "TemplateRenderer strips quotes from display name")

    let filledShared = TemplateRenderer.fill("Hi {first name}!", to: "support@company.com", myName: "Erik")
    expectEqual(filledShared, "Hi there!", "TemplateRenderer skips shared inbox addresses")

    let extracted = TemplateRenderer.extractFirstNamePlaceholder("Hi Anna,\nThanks Anna!", to: "Anna Smith <anna@example.com>")
    expectEqual(extracted, "Hi {first name},\nThanks {first name}!", "extractFirstNamePlaceholder replaces whole words")

    // SnoozeOption
    let now = Date()
    for opt in SnoozeOption.allCases {
        if opt == .pickDate {
            expect(opt.date(from: now) == nil, "pickDate returns nil")
        } else {
            let d = opt.date(from: now)
            expect(d != nil && d! > now, "SnoozeOption.\(opt.rawValue) returns future date")
        }
    }
}

// MARK: - 5. InvitationsCore Tests

private func testInvitations() {
    let ics = [
        "BEGIN:VCALENDAR",
        "VERSION:2.0",
        "METHOD:REQUEST",
        "BEGIN:VEVENT",
        "UID:test-uid-12345",
        "SEQUENCE:2",
        "DTSTART;TZID=Pacific Standard Time:20261215T100000",
        "DURATION:PT1H30M",
        "SUMMARY:Project Sync ",
        " (Q4 Review)",
        "LOCATION:Room 4B",
        "ORGANIZER;CN=\"Alice Manager\":mailto:alice@example.com",
        "ATTENDEE;CN=\"Erik\";PARTSTAT=NEEDS-ACTION:mailto:erik@example.com",
        "END:VEVENT",
        "END:VCALENDAR"
    ].joined(separator: "\r\n")

    let inv = ICS.parse(ics)
    expect(inv != nil, "ICS.parse succeeds")
    expectEqual(inv?.uid, "test-uid-12345", "ICS UID")
    expectEqual(inv?.title, "Project Sync (Q4 Review)", "ICS unfolds folded lines")
    expectEqual(inv?.location, "Room 4B", "ICS location")
    expectEqual(inv?.organizer?.email, "alice@example.com", "ICS organizer email")
    expectEqual(inv?.me("erik@example.com")?.answer, .unanswered, "ICS attendee status")
    if let inv {
        expectEqual(Int(inv.end.timeIntervalSince(inv.start)), 5400, "ICS DURATION PT1H30M = 5400s")
        let replyRaw = ICS.replyEmail(.accepted, inv: inv, from: "erik@example.com", to: "alice@example.com")
        let padded = replyRaw.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
            + String(repeating: "=", count: (4 - replyRaw.count % 4) % 4)
        let decoded = Data(base64Encoded: padded).flatMap { String(data: $0, encoding: .utf8) } ?? ""
        expect(decoded.contains("method=REPLY"), "ICS.replyEmail builds text/calendar method=REPLY")
    }

    let msg = MailMessage(
        id: "m1", threadID: "t1", account: "erik@example.com",
        from: "Alice <alice@example.com>", fromName: "Alice",
        to: "erik@example.com, bob@example.com, noreply@service.com",
        cc: "", subject: "Re: Fwd: Lunch Friday",
        date: Date(), snippet: "Let's meet", unread: false,
        messageIDHeader: "", references: "", replyTo: "",
        html: "<p>Let's meet tomorrow at 2pm</p>",
        attachments: [], inline: [:]
    )
    let pre = EventPrefill.from(msg)
    expectEqual(pre.title, "Lunch Friday", "EventPrefill strips Re:/Fwd:")
    expect(pre.guests.contains("alice@example.com") && pre.guests.contains("bob@example.com"), "EventPrefill collects guests")
    expect(!pre.guests.contains("erik@example.com") && !pre.guests.contains("noreply@service.com"), "EventPrefill excludes me & noreply")
}

// MARK: - 6. SpamFilterCore Tests

@MainActor
private func testSpamFilter() {
    let filename = "test-spam-\(UUID().uuidString).json"
    let engine = BayesianSpamEngine(filename: filename)
    defer { engine.forgetEverything() }

    var spams: [MailThread] = []
    var hams: [MailThread] = []
    for i in 0..<20 {
        spams.append(MailThread(
            account: "a@b.com", threadID: "s\(i)", subject: "URGENT FREE CRYPTO PRIZE!!!",
            from: "Promo Bot", participants: [], snippet: "Claim your free bitcoin lottery payout now",
            date: Date(), unread: true, messageCount: 1, labelIDs: ["SPAM"],
            fromAddress: "bot\(i)@spammer.biz", unsubscribe: "http://unsub"
        ))
        hams.append(MailThread(
            account: "a@b.com", threadID: "h\(i)", subject: "Quarterly architecture review notes",
            from: "Sarah Chen", participants: [], snippet: "Here are the roadmap notes from our team meeting yesterday",
            date: Date(), unread: false, messageCount: 2, labelIDs: ["INBOX"],
            fromAddress: "sarah@company.org"
        ))
    }
    engine.learn(spams, spam: true)
    engine.learn(hams, spam: false)

    expect(engine.ready, "BayesianSpamEngine ready after 20 spam + 20 ham")
    expectEqual(engine.spamCount, 20, "spamCount == 20")
    expectEqual(engine.hamCount, 20, "hamCount == 20")

    let testSpam = MailThread(
        account: "a@b.com", threadID: "probe-s", subject: "FREE CRYPTO LOTTERY!!!",
        from: "Promo", participants: [], snippet: "Claim your bitcoin prize payout",
        date: Date(), unread: true, messageCount: 1, labelIDs: ["INBOX"],
        fromAddress: "deal@spammer.biz"
    )
    let testHam = MailThread(
        account: "a@b.com", threadID: "probe-h", subject: "Architecture roadmap notes",
        from: "Sarah Chen", participants: [], snippet: "Meeting notes for our team review",
        date: Date(), unread: true, messageCount: 1, labelIDs: ["INBOX"],
        fromAddress: "sarah@company.org"
    )
    expect(engine.score(testSpam) >= BayesianSpamEngine.cutoff, "Obvious spam scores >= 0.90 (got \(engine.score(testSpam)))")
    expect(engine.score(testHam) < 0.2, "Obvious ham scores < 0.20 (got \(engine.score(testHam)))")
}

// MARK: - 7. SyncFormat & QuietTimesCore Tests

private func testSyncAndQuietTimes() {
    let now = Date(timeIntervalSince1970: 1_796_000_000)
    let snoozed = SnoozedMail(
        id: "me@example.com|t99", account: "me@example.com", threadID: "t99",
        subject: "Follow up", from: "Bob", fromAddress: "bob@example.com",
        snippet: "Later", unsnoozeAt: now.addingTimeInterval(3600),
        messageCount: 3, date: now
    )
    let dto = SnoozeDTO(snoozed)
    let text1 = SyncCoding.text(dto)
    let text2 = SyncCoding.text(dto)
    expect(text1 != nil && text1 == text2, "SyncCoding.text is deterministic")
    if let text1 {
        let decoded = SyncCoding.decode(SnoozeDTO.self, text1)?.mail
        expectEqual(decoded?.id, snoozed.id, "SnoozeDTO round-trip id")
        expectEqual(decoded?.subject, snoozed.subject, "SnoozeDTO round-trip subject")
        expectEqual(decoded?.messageCount, 3, "SnoozeDTO round-trip messageCount")
    }

    // WorkHours
    var wh = WorkHours(on: true, days: [2, 3, 4, 5, 6], start: 9 * 60, end: 17 * 60)
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = .current
    // Wednesday 2026-12-09 10:30 AM
    let wedMorning = cal.date(from: DateComponents(year: 2026, month: 12, day: 9, hour: 10, minute: 30))!
    let wedNight = cal.date(from: DateComponents(year: 2026, month: 12, day: 9, hour: 21, minute: 0))!
    let satMorning = cal.date(from: DateComponents(year: 2026, month: 12, day: 12, hour: 10, minute: 30))!
    expect(wh.contains(wedMorning), "WorkHours allows Wednesday 10:30")
    expect(!wh.contains(wedNight), "WorkHours blocks Wednesday 21:00")
    expect(!wh.contains(satMorning), "WorkHours blocks Saturday 10:30")

    wh.on = false
    expect(wh.contains(satMorning), "WorkHours disabled always allows")
}

// MARK: - 8. MailDedupe, NotesCore, UndoCore Tests (9.3)

private func testDedupeNotesAndUndo() async {
    // MailDedupe: prefers received copy over sent copy and tracks twin ID
    let now = Date()
    let sentCopy = MailThread(
        account: "erik@sebellin-ross.com", threadID: "t1", subject: "Ideas",
        from: "Erik", participants: ["Erik"], snippet: "Automate logistics",
        date: now, unread: false, messageCount: 1, labelIDs: ["INBOX", "SENT"],
        fromAddress: "", lastFromMe: true,
        messageID: "abc-123@sebellin-ross.com",
        senderAddress: "erik@sebellin-ross.com",
        recipients: ["eriksr@gmail.com"]
    )
    let receivedCopy = MailThread(
        account: "eriksr@gmail.com", threadID: "t2", subject: "Ideas",
        from: "Erik", participants: ["Erik"], snippet: "Automate logistics",
        date: now, unread: true, messageCount: 1, labelIDs: ["INBOX", "UNREAD"],
        fromAddress: "erik@sebellin-ross.com", lastFromMe: false,
        messageID: "abc-123@sebellin-ross.com",
        senderAddress: "erik@sebellin-ross.com",
        recipients: ["eriksr@gmail.com"]
    )
    let collapsed = MailDedupe.collapse([sentCopy, receivedCopy])
    expectEqual(collapsed.kept.count, 1, "MailDedupe collapses twin copies into 1")
    expectEqual(collapsed.kept.first?.id, receivedCopy.id, "MailDedupe prefers received copy")
    expectEqual(collapsed.twins[receivedCopy.id] ?? [], [sentCopy.id], "MailDedupe maps kept ID to twin ID")

    // SelfNoteRules: from own address + only own recipients = note; outside recipient = not a note
    let myAccounts: Set<String> = ["erik@sebellin-ross.com", "eriksr@gmail.com", "erik.sr@icloud.com"]
    expect(SelfNoteRules.isNote(receivedCopy, myAccounts: myAccounts), "Self-sent email to own account is a note")
    var ccOutside = receivedCopy
    ccOutside.recipients = ["eriksr@gmail.com", "friend@example.com"]
    expect(!SelfNoteRules.isNote(ccOutside, myAccounts: myAccounts), "Email with outside recipient is NOT a note")
    var fromOther = receivedCopy
    fromOther.senderAddress = "erik.sr@icloud.com"
    expect(!SelfNoteRules.isNote(fromOther, myAccounts: myAccounts), "Only configured note addresses count")

    // NoteParser commands
    expectEqual(NoteParser.command(subject: "to do buy printer ink tomorrow", body: ""), .todo("buy printer ink tomorrow"), "NoteParser parses 'to do'")
    expectEqual(NoteParser.command(subject: "To-Do: call HOA Friday 3pm", body: ""), .todo("call HOA Friday 3pm"), "NoteParser parses 'To-Do:'")
    expectEqual(NoteParser.command(subject: "TODO renew license", body: ""), .todo("renew license"), "NoteParser parses 'TODO'")
    expectEqual(NoteParser.command(subject: "calendar dentist Friday 3pm at Sutter Health", body: ""), .calendar("dentist Friday 3pm at Sutter Health"), "NoteParser parses 'calendar'")
    expectEqual(NoteParser.command(subject: "(no subject)", body: "to do grab milk"), .todo("grab milk"), "NoteParser falls back to body when subject empty")
    expectEqual(NoteParser.command(subject: "Ideas", body: "Just a note"), .plain, "Plain note stays .plain")

    // NoteParser date, location, tags, cleanTitle
    let calLine = "dentist Friday 3pm at Sutter Health"
    let w = NoteParser.when(in: calLine)
    expect(w != nil && w?.allDay == false, "NoteParser detects date+time")
    let loc = NoteParser.location(in: calLine)
    expectEqual(loc?.value, "Sutter Health", "NoteParser detects 'at Place' location")
    let allDayW = NoteParser.when(in: "Sam's birthday Dec 20")
    expect(allDayW != nil && allDayW?.allDay == true, "NoteParser marks dateless-time as allDay")
    let meta = NoteParser.tagsAndProject(in: "call HOA #HOA +SFMTA")
    expectEqual(meta.tags, ["HOA"], "NoteParser extracts #tag")
    expectEqual(meta.project, "SFMTA", "NoteParser extracts +project")

    // UndoHistory
    await MainActor.run {
        let h = UndoHistory.shared
        h.clear()
        var undone = false
        h.record("Test action") {
            undone = true
            return true
        }
        expectEqual(h.entries.count, 1, "UndoHistory records entry")
        expectEqual(h.toast?.label, "Test action", "UndoHistory shows toast")
        _ = undone
    }
    let ok = await UndoHistory.shared.undo()
    expect(ok, "UndoHistory.undo returns true on success")
    await MainActor.run {
        expectEqual(UndoHistory.shared.entries.count, 0, "UndoHistory pops entry after undo")
    }
}

// MARK: - 9. AvailabilityCore Tests

private func testAvailability() {
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = TimeZone(identifier: "America/Los_Angeles")!
    // Wednesday Dec 16, 2026 at 8:00 AM
    let wed8am = cal.date(from: DateComponents(year: 2026, month: 12, day: 16, hour: 8, minute: 0))!
    let days = AvailabilityFinder.nextBusinessDays(count: 5, from: wed8am, includeToday: true, endHour: 17, calendar: cal)
    expectEqual(days.count, 5, "nextBusinessDays returns 5 days")
    // Wed 16, Thu 17, Fri 18, Mon 21, Tue 22 (skips Sat 19 & Sun 20)
    let dayNums = days.map { cal.component(.day, from: $0) }
    expectEqual(dayNums, [16, 17, 18, 21, 22], "nextBusinessDays skips weekend")

    // Two overlapping events on Wed Dec 16 from two different calendars: 10:00-11:30 (Google) and 11:00-12:00 (Apple)
    let e1Start = cal.date(from: DateComponents(year: 2026, month: 12, day: 16, hour: 10, minute: 0))!
    let e1End = cal.date(from: DateComponents(year: 2026, month: 12, day: 16, hour: 11, minute: 30))!
    let e2Start = cal.date(from: DateComponents(year: 2026, month: 12, day: 16, hour: 11, minute: 0))!
    let e2End = cal.date(from: DateComponents(year: 2026, month: 12, day: 16, hour: 12, minute: 0))!
    let ev1 = CalEvent(account: "eriksr@gmail.com", calendarID: "primary", calendarName: "Gmail",
                       calendarColor: "#2E86AB", eventID: "1", title: "Standup",
                       start: e1Start, end: e1End, allDay: false, location: "", notes: "", htmlLink: nil)
    let ev2 = CalEvent(account: "apple", calendarID: "work", calendarName: "Work",
                       calendarColor: "#FF9500", eventID: "2", title: "1:1",
                       start: e2Start, end: e2End, allDay: false, location: "", notes: "", htmlLink: nil)

    var opts = AvailabilityOptions()
    opts.startHour = 9
    opts.endHour = 17
    opts.minimumSlotMinutes = 30
    opts.bufferMinutes = 0

    let avail = AvailabilityFinder.compute(events: [ev1, ev2], options: opts, now: wed8am, calendar: cal)
    expectEqual(avail.count, 5, "compute returns 5 days")
    expectEqual(avail[0].slots.count, 2, "Wed has 2 free slots (9-10 and 12-5)")
    expectEqual(avail[0].slots[0].durationMinutes, 60, "First slot is 60 min (9-10)")
    expectEqual(avail[0].slots[1].durationMinutes, 300, "Second slot is 300 min (12-5)")
    expectEqual(avail[1].slots.count, 1, "Thu has 1 full-day free slot")
    expectEqual(avail[1].slots[0].durationMinutes, 480, "Thu full window is 480 min")

    // With 15-min buffer, 9:00-9:45 (45 min) and 12:15-5:00 (285 min)
    opts.bufferMinutes = 15
    let buffered = AvailabilityFinder.compute(events: [ev1, ev2], options: opts, now: wed8am, calendar: cal)
    expectEqual(buffered[0].slots[0].durationMinutes, 45, "Buffer trims 15 min before meeting")
    expectEqual(buffered[0].slots[1].durationMinutes, 285, "Buffer trims 15 min after meeting")

    let text = AvailabilityFinder.formatText(avail, timeZone: cal.timeZone)
    expect(text.contains("Wed, Dec 16") && text.contains("Tue, Dec 22"), "formatText lists business days")
}

// MARK: - Main Entry

@main
struct PilotMailCoreTestRunner {
    static func main() async {
        testMIME()
        testSearchQuery()
        testLinkGuard()
        testOutgoingCore()
        testInvitations()
        testSpamFilter()
        testSyncAndQuietTimes()
        await testDedupeNotesAndUndo()
        testAvailability()

        if failedMessages.isEmpty {
            print("✅ All \(passedCount) PilotMail core unit tests passed!")
        } else {
            for msg in failedMessages { print(msg) }
            print("❌ \(failedMessages.count) failed, \(passedCount) passed.")
            exit(1)
        }
    }
}
