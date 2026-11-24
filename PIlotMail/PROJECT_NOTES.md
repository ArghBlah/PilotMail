# Pilot Mail: project notes

Keep this file in the Xcode project and update it when something changes.
When you start a new chat with an assistant, paste this file first, then the files you want changed.

## What it is
A native macOS (SwiftUI) mail client for several Google accounts (Workspace + personal Gmail) plus iCloud Mail (IMAP),
modeled on Mail Pilot: email as a to-do list. Built in Xcode by Erik, with an AI writing the code.

## Setup facts
- Bundle ID: com.ErikSebelinRoss.PilotMail (must match the Google Cloud iOS OAuth client)
- Google Cloud: External app, "In production" (unverified, personal use), Gmail API + Calendar API
- Scopes: gmail.modify, calendar
- Swift 5 language mode; App Sandbox with Outgoing Connections + User Selected File (Read/Write)
- Mac only (iPhone/iPad/Vision destinations removed); macOS 14+ (to-do AI needs macOS 26 + Apple Intelligence)
- Data: Gmail/Calendar stay in Google. To-dos, tags, projects, merges, notes stay on this Mac (SwiftData store "PilotMail2")

## How things map to Gmail
- Complete = archive + marked completed locally
- Archive = remove INBOX label
- Set Aside = label "Pilot/Set Aside", out of inbox
- Remind = label "Pilot/Reminders" + local date; comes back to inbox (unread) when due, only while the app runs
- Folder button = add a Gmail label + archive
- Spam = SPAM label; Delete = Gmail Trash
- Folders in the sidebar = Gmail's system folders + your labels (what IMAP shows as folders)
- Merged conversations = local only (MergeGroup); Gmail is never changed

## Files
- PilotMailApp: app entry, windows. ContentView: window, sidebar, toolbar, search
- Config, Keychain, GoogleAuth, Account: sign-in and authorized requests
- GmailAPI, MIME: Gmail calls, decoding/encoding email. CalendarAPI: calendar calls
- Models: SwiftData types. AppModel (+Actions): all logic
- MailView, ThreadView, MessageWebView: mail list, conversation, safe HTML display
- TodoViews: to-do editor, per-conversation panel, dashboard. ComposeView: writing mail
- CascadeView, EventEditor: calendar (cascade also shows to-do due dates + reminders). SettingsView: settings. SearchQuery: AND/OR/NOT. TaskWriter: on-device AI
- Theme: appearance (system/light/dark), preset color schemes, custom accent
- QuickCapture: global hotkey (Carbon, default ⌃⌥T), floating capture box (with Custom date), "Add Pilot To-do" Shortcuts action, open-at-login
- AppleCalendar: EventKit (Apple Calendar app calendars), account key "apple"
- ArchiveView: Completed & Recently Deleted lists, shown as tabs inside the To-dos page
- MessageCache: saved copies of conversations on disk (Application Support/PilotMail/MessageCache), pruned after 90 days unless a download range is set
- MailDownloader: per-account bulk download (30/60/90/120 days or all), skips saved conversations; asked when adding an account, controls in Settings → Accounts
- Outgoing: signatures (per-account defaults), delayed send (Undo bar), Send Later, Outbox (Application Support/PilotMail/Outbox)
- InsightsView: Settings → Insights (to-do stats with Swift Charts, project/tag/priority breakdowns, mailbox counts, calendar hours)

- MailService: the shared mail interface (+ GmailAPI conformance). IMAPService: IMAP account logic. IMAPSession: IMAP commands. MailSocket: TLS connection + SMTP sending. RawMIME: parses raw emails into Gmail's shape. IMAPAccountViews: Add iCloud account sheet
- FocusEngine: PilotFocus (focus mode state + timer + focus records in UserDefaults "focusRecords"), focus queue scoring, Done today. FocusViews: focus screen, timer panel, toolbar TimerPill, Where-was-I and stretch-done sheets, Done today list/strip, Settings → Focus
- EmailNotes: fills a new email to-do's notes (block starts with "— From the email —"): AI summary + key points, plus NSDataDetector dates/links/phones/addresses and money amounts. Setting key autoEmailNotes (default on). Check-ins catch up: DayRhythm.lastDue(); evening may be yesterday's (within 20h, shown first), morning dropped if the evening is later. Layout: MailView folds the to-do panel, then shrinks the list, then shows one column; ContentView folds the sidebar when narrow (sidebarAutoHidden)
- RepeatRule: shared repeat rules (daily, every N days incl. from-last-done, weekdays every N weeks, Nth weekdays of month incl. last, days of month) + RRULE parsing. Routines: Routine model + RoutineStore (UserDefaults routines / notRoutineSeries / consideredSeries); calendar-linked routines hide their series (CalEvent.seriesKey = account|calendar|recurringEventId, Apple = calendarItemIdentifier) from cascade, next event, heads-ups; occurrences follow calendar events while loaded, else the rule; auto-detect = solo (attendeeCount 0) repeating series, Apple Intelligence classify HABIT/BLOCK/EVENT or whole-word list; each series considered once. RoutineViews: RepeatRuleEditor, TodayRoutinesStrip (Calendar, To-dos, menu bar, morning check-in), RoutinesView (⌘4), RoutineEditor, repeating to-dos (TodoItem.repeatJSON + nextRepeatID, spawned on done), WrapLayout
- Steps: TodoStep + TodoItem.steps (JSON in stepsJSON), needsNewDate, StepHelper (AI break-down), StepsEditor. DayRhythm: check-in + heads-up loop (20s), today's picks (UserDefaults todayPicks/todayPicksDay), reschedule helpers, NeedsNewDateCard, check-in sheets, Settings → Day. MenuBarCompanion: MenuBarExtra label + companion window (main window id "main")
## Decisions
- Email HTML: JavaScript off, remote content blocked until "Load images", links open in browser
- Text is decoded as UTF-8 first if valid (many senders mislabel their charset)
- Sidebar rows are plain buttons, not List selection (List selection stopped responding after visiting Calendar)
- Main areas are switched with the toolbar switcher (top left) or ⌘1 / ⌘2 / ⌘3
- Sidebar folder lists use a hand-made open/close row (the built-in disclosure controls did not open in this sidebar)
- AppModel.shared + PilotStore.container are shared so quick capture and Shortcuts work before a window opens
- Right-click capture is a user-made Shortcut (Quick Action → Services) calling AddPilotTodoIntent; no Info.plist editing needed
- To-do suggestions: Apple on-device model only; fallback is a simple rule
- Done items stay crossed out + faded until "Clear Completed" (⌥⌘K); then they move to Completed. Deleting a to-do is soft (Recently Deleted)
- Ticking off calendar events is local only (stored in UserDefaults "completedEvents"); Google/Apple events are unchanged
- Mail view columns are fixed widths (saved) changed only by dragging the dividers; no HSplitView/inspector
- Apple Calendar needs: App Sandbox → Calendar, and Info "Privacy - Calendars Full Access Usage Description"
- Google sign-in uses a normal (not private) browser session: the private one broke Google's "unverified app" page
- Emails open from the saved copy when its message count matches Gmail; mark-as-read runs in the background; newest 30 inbox threads prefetched
- Clicking a to-do expands it in place (inline editor); right-click and "More options…" still work
- Conversations count as read only after 5 seconds on screen (cancelled if you click away)
- Compose keeps your text, signature and quoted text separate; sent as text + signature + quote. Switching From swaps the signature unless picked by hand
- Mailbox size in GB is not available from the Gmail API (needs Drive scope); Insights shows message counts instead

- Every mail call goes through MailService (Gmail = GmailAPI, IMAP = IMAPService), using Gmail-style label IDs; IMAP turns them into folder moves and flags
- IMAP: Archive = "Archive" folder, Set Aside / Reminders = "Pilot/Set Aside" / "Pilot/Reminders" folders, Spam = Junk, Trash = Deleted Messages
- IMAP conversations are rebuilt from References / In-Reply-To (thread ID = first message's Message-ID); only messages in the same folder are grouped
- iCloud needs an app-specific password (Keychain key "imap:<email>"); IMAP login tries the name before @, then the full address; SMTP 587 STARTTLS
- POP3 deliberately not supported (no folders, read state doesn't sync)
- Marking one message unread sets keepUnread so the 5-second timer doesn't undo it
## Known limits / ideas for later
- Focus timer only runs while Pilot Mail is open (the menu bar companion in Phase 2 helps keep it visible)
- Reminders only fire while the app is running
- Lists load 75 inbox / 100 folder conversations per account (no "load more" yet)
- IMAP: no preview line (snippet) under each conversation in the list; your replies live in Sent, not inside the conversation; no push (checks every 2 minutes)
- Inline images are not cached (downloaded again when shown); no drafts saving; no rich-text compose
- Ideas: menu-bar mini list, recurring to-dos, saved searches, rich-text replies, desktop widget

## Change log
- v1: to-do layer over Gmail + calendar list
- v2: full mail client, action bar, tabs, Boolean search, merging, per-conversation to-dos, dashboard, cascade
- v2.1: UTF-8 text fix, Check Mail button, Archive/Spam/Unread, Folders sidebar, Mail/To-dos/Calendar switcher fix
- v2.2: one switcher (toolbar), working folder lists, to-dos in the Cascade, Appearance settings and color themes
- v2.3: quick capture (hotkey, copied text, Shortcuts action, right-click via Quick Action), open at login, folder list fix
- v2.4: quick capture layout fix + Custom date, tick off calendar events, done items stay crossed out, Clear Completed, Completed & Recently Deleted, Apple Calendar, fixed column widths
- v2.5: Gmail sign-in fix, emails saved on this Mac (instant opening), click-to-expand to-dos, Completed & Deleted moved into To-dos as tabs
- v2.6: read after 5 seconds, signatures, delayed send + Send Later + Outbox, mail download ranges, Insights
- v2.7: iCloud Mail (IMAP + SMTP), mark single messages read/unread, compose fields left-aligned with labels that hide when you click in
- v2.7.1: Sendable fix, iCloud sign-in tries more username/password forms (worked)
- v3.0 (Phase 1, Focus): focus mode (one to-do / emails one by one), focus + Pomodoro timer, "Where was I?" notes, Done today
- v3.1 (Phase 2, Always visible): menu bar companion, morning/evening check-ins + today's 3 picks, heads-ups before events, gentle overdue ("Needs a new date" card, brown not red), Break it down (steps)
- v3.1.1: email summary + key details copied into notes for to-dos from emails (EmailNotes), Break it down fixed (no blank steps; uses the email notes), double-click steps to edit, date pop-up closes on click, missed check-ins catch up, columns fold away instead of squishing (min window 720 wide), clearer Open email link
- v3.2 (Phase 3 part 1): Routines (habits + time blocks, separate from the calendar flow; spotted automatically or ticked; un-routine any time), repeating to-dos, open a to-do's email inside Pilot Mail even if not in a loaded list

## Ideas under discussion
- (Built in v2.3) Capture to-dos from other apps via hotkey, copied text, Shortcuts action
- Slack: pull messages you mark with a chosen emoji reaction (needs a Slack app with a user token)
- Apple Messages: no official API; reading its database needs Full Disk Access and no sandbox (not recommended)

## Roadmap (agreed Nov 2026)
- Phase 1 / v3.0 Focus: DONE (focus mode, timer + Pomodoro, Where was I, Done today)
- Phase 2 / v3.1: DONE (built Nov 23)
- Phase 2 / v3.1 Always visible: menu bar companion (task, timer, next event, transition warnings), morning + evening check-ins, gentle overdue ("Needs a new date"), "Break it down" with on-device AI
- Phase 3 part 1 / v3.2: DONE (routines, repeating to-dos, open email in app). Part 2 / v3.3: time estimates that learn + drag a to-do onto the calendar. (Phase 4 becomes v3.4.)
- Phase 3 / v3.2 Routines and time (original plan): routines as their own thing, separate from the calendar flow but very visible (examples from the user: move car for street sweeping every 1st and 3rd Tue and Thu; shave every other day; work), repeating to-dos, time estimates that learn (uses TodoItem.focusSeconds), drag to-do onto calendar, open a to-do's email inside Pilot Mail even when it's not in a loaded list (today: falls back to Gmail on the web)
- Phase 4 / v3.3 Calm email: batched delivery with times per weekday + VIP senders/threads + Deliver now, waiting-on tracking, stalled-project alerts, Newsletters tab with one-click unsubscribe
- Later: energy and context tags; calm view for dreaded emails (AI summary + starter reply)
