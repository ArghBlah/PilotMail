# Pilot Mail v9.3 / iPhone 5.2: Implementation Plan

> [!NOTE]
> **Written so any model can pick it up.** Each phase stands alone and ends with a build, tests, and a git commit. If the conversation runs out of budget or you switch models, start a new chat with: *"Continue the plan in `implementation_plan.md` from Phase X. Read `PIlotMail/PROJECT_NOTES.md` first."* A copy of this plan is also saved to the repo as `docs/PLAN_v9.3.md` in Phase 0.

## Goal
1. Stop the same email showing twice in the unified Inbox.
2. **Notes:** emails from `eriksr@gmail.com` or `erik@sebellin-ross.com` go to a Notes area. An email starting with "to do" becomes a to-do, and one starting with "calendar" becomes an event in **iCloud › Work**. Either way, the email is then **archived**.
3. **Undo** for archive, complete, delete, move, spam, set aside, remind, snooze, and changes to to-dos and calendar events, on Mac and iPhone.
4. **iPhone:** tapping a to-do notification opens that to-do. Pilot Mail will **not** add its own calendar alerts (your answer to #4).

The visual redesign is a **separate, later release**. Below is how it will be protected from dropping features.

## Decisions (from your answers)
| Question | Decision |
|---|---|
| Your own addresses | Only `eriksr@gmail.com` and `erik@sebellin-ross.com` (editable list in Settings) |
| After a command note runs | Archive it |
| Calendar for `calendar` notes | Apple Calendar calendar named **Work** whose source is **iCloud** |
| Pilot Mail event alerts on iPhone | No |
| Redesign | Separate release, gated by a feature inventory (see the end of this plan) |

## Open Questions
> [!IMPORTANT]
> 1. **What counts as a note.** I'll treat an email as a note only if it is **from** one of your two addresses **and every recipient is one of your own connected accounts**. That way, an email you send to someone else with yourself on Cc doesn't become a note. OK?
> 2. **Notes without a command** ("Ideas", "Mail app idea") will **stay in Notes, out of the Inbox, and not be archived**, so you can still read them. Only "to do" and "calendar" notes are archived. OK?

---

## Phase 0: Setup (small)
- Copy this plan to `docs/PLAN_v9.3.md` in the repo.

---

## Phase 1: Duplicate emails

**Cause (confirmed in the code):** one email is in two of your accounts, and the unified Inbox shows each account's copy (`account|threadID`). In the sender's copy, Gmail adds the `SENT` label. [GmailAPI.swift#L198-L210](file:///Users/eriksr/Documents/PilotMail/PilotMailv2/PIlotMail/GmailAPI.swift#L198-L210) skips `SENT` messages when working out `fromAddress`, so it comes out empty. That's why the sender's copy shows a "?" avatar and no VIP badge.

#### [MODIFY] [GmailAPI.swift](file:///Users/eriksr/Documents/PilotMail/PilotMailv2/PIlotMail/GmailAPI.swift)
- `MailThread` gets new fields. They're optional with defaults, so the saved launch snapshot and caches still decode:
  ```swift
  var messageID = ""          // RFC Message-ID of the newest message
  var senderAddress = ""      // From of the newest message, even if it's you
  var recipients: [String] = []   // To + Cc of the newest message, lowercased
  ```
- `summary(_:)` also asks for the `Message-ID`, `To`, and `Cc` metadata headers and fills in the new fields.

#### [MODIFY] [IMAPService.swift](file:///Users/eriksr/Documents/PilotMail/PilotMailv2/PIlotMail/IMAPService.swift), [IMAPSession.swift](file:///Users/eriksr/Documents/PilotMail/PilotMailv2/PIlotMail/IMAPSession.swift)
- Add `TO CC` to `headerFields`. `MESSAGE-ID` is already fetched. Fill in the same three fields.

#### [NEW] `MailDedupe.swift` (root folder, shared by both targets: add it to both in `project.xcproj` like `SyncFormat.swift`)
```swift
enum MailDedupe {
    /// Same email in several of your accounts → one key.
    static func key(_ t: MailThread) -> String {
        if !t.messageID.isEmpty { return "mid|" + t.messageID.lowercased() }
        let minute = Int(t.date.timeIntervalSince1970 / 120)
        return "sfd|\(t.senderAddress)|\(t.subject.lowercased())|\(minute)"
    }
    /// Keeps the received copy (not lastFromMe), else the first. Returns kept + [keptID: [dropped IDs]].
    static func collapse(_ threads: [MailThread]) -> (kept: [MailThread], twins: [String: [String]])
}
```

#### [MODIFY] [AppModel.swift](file:///Users/eriksr/Documents/PilotMail/PilotMailv2/PIlotMail/AppModel.swift)
- New `var twins: [String: [String]]`, recalculated in `loadInbox` after each account's results arrive.
- `inbox()` inside `mailSections`, plus Today, Set Aside, and Waiting, show `MailDedupe.collapse(...)` output.
- `memberKeys(_:)` also returns the twins. **As a result, archive, complete, delete, set aside, and every other action change both copies** (they all go through `memberKeys` in [AppModel+Actions.swift](file:///Users/eriksr/Documents/PilotMail/PilotMailv2/PIlotMail/AppModel+Actions.swift)).

#### [MODIFY] [InboxTidy.swift](file:///Users/eriksr/Documents/PilotMail/PilotMailv2/InboxTidy.swift) / row views
- Avatar fallback: `fromAddress.isEmpty ? senderAddress : fromAddress`, so the sender's copy shows "ER" instead of "?".

#### [MODIFY] [PhoneModel.swift](file:///Users/eriksr/Documents/PilotMail/PilotMailv2/PilotPhone/PhoneModel.swift)
- The same collapse on the iPhone inbox. Archive and delete act on the twins too.

**Commit:** `v9.3 phase 1: one copy per email across accounts`

---

## Phase 2: Notes from yourself

```mermaid
flowchart TD
    A["Inbox loads"] --> B{"From eriksr@gmail.com or erik@sebellin-ross.com, and every recipient is one of your accounts?"}
    B -- No --> Z["Normal inbox"]
    B -- Yes --> C{"Has the label Pilot/Note Done?"}
    C -- Yes --> Z2["Skip: already handled"]
    C -- No --> D{"Subject or first line starts with"}
    D -- "to do / todo / to-do" --> E["Add label Pilot/Note Done (claims the note)"] --> F["Create to-do with id note|Message-ID"] --> H["Archive all copies + log entry"]
    D -- "calendar" --> E2["Add label Pilot/Note Done (claims the note)"] --> G{"Date found and iCloud Work calendar exists?"}
    G -- Yes --> G2["Create event in iCloud › Work"] --> H
    G -- No --> N["Stays in Notes with a warning: Finish… opens the event editor pre-filled"]
    D -- "anything else" --> P["Plain note: shown in Notes, out of the Inbox"]
```

**Doing it once across Mac and iPhone:**
1. The device first **claims** the note by adding the Gmail label `Pilot/Note Done`.
2. Any device that sees that label skips the note.
3. To-dos get a **fixed ID** (`note|<Message-ID>`), so even if both devices race, sync merges them into one to-do.
4. Events get the marker `pilot-note:<Message-ID>` in their notes. Before saving, Pilot Mail looks for an event that already has the marker in Work within ±1 day.
5. The iPhone handles `calendar` notes only when Apple Calendar is on and Pilot Mail has access. Otherwise it leaves them for the Mac.

#### [NEW] `NotesCore.swift` (root folder, shared)
```swift
struct SelfNoteRules {
    static let key = "selfNoteAddresses"
    static let defaults = ["eriksr@gmail.com", "erik@sebellin-ross.com"]
    static var addresses: Set<String>    // from UserDefaults, lowercased
    static func isNote(_ t: MailThread, myAccounts: Set<String>) -> Bool
        // addresses.contains(t.senderAddress) && !t.recipients.isEmpty && t.recipients.allSatisfy(myAccounts.contains)
}
enum NoteCommand: Equatable { case todo(String), calendar(String), plain }
enum NoteParser {
    /// ^\s*(to[\s-]?do|calendar)\b[\s:,\-–]*  (case-insensitive) on the subject;
    /// if the subject is empty or "(no subject)", on the first non-empty body line.
    static func command(subject: String, body: String) -> NoteCommand
    /// NSDataDetector(.date) → date, duration, the matched range; plus timeIsMentioned (am/pm, hh:mm, noon, midnight)
    static func when(in text: String) -> (start: Date, end: Date?, hasTime: Bool, range: Range<String.Index>)?
    /// "… at Blue Bottle" / "… @ Blue Bottle", or a detected address
    static func location(in text: String) -> String?
    /// The title with the date and location phrases removed and trimmed
    static func cleanTitle(_ text: String, removing: [Range<String.Index>]) -> String
    static func todoID(_ messageID: String) -> String { "note|" + messageID.lowercased() }
    static let eventMarker = "pilot-note:"
}
```
Examples, which will also be unit tests:

| Email | Result |
|---|---|
| `to do buy printer ink tomorrow` | To-do "buy printer ink", due tomorrow (no time given → due date only) |
| `To-Do: call HOA Friday 3pm` | To-do "call HOA", due Fri 3:00 PM |
| `TODO renew license` | To-do "renew license", no date |
| `calendar dentist Friday 3pm at Sutter Health` | Event "dentist", Fri 3–4 PM, location "Sutter Health" |
| `calendar Sam's birthday Dec 20` | All-day event Dec 20 |
| `calendar team lunch` | No date found → stays in Notes, shows **Finish…** |

#### [NEW] `PIlotMail/SelfNotes.swift` (Mac)
- `@MainActor @Observable final class SelfNotes`:
  - `process(_ threads:, model:)` is called from `AppModel.loadInbox` right after `VisualRuleBuilderStore.screen`.
  - It fetches the body with `messages(threadID:)` only when the subject is empty.
  - To-do: `model.addTodo(title:notes:due:conversation:message:)`, then sets `t.id = NoteParser.todoID(...)` before it's saved. If a to-do with that ID already exists, it's skipped.
  - Event: picks the calendar with `AppleCalendar.calendars().first { $0.title == "Work" && $0.source.lowercased() == "icloud" }`, then calls `model.saveEvent(account: AppleCalendar.accountKey, calendarID:, eventID: nil, ...)`. The event notes are the email body plus `pilot-note:<Message-ID>`.
  - Then it archives the email (twins included) and appends to `log` (UserDefaults `selfNoteLog`, newest 100: `{date, subject, kind, todoID/eventID, threadKey}`).
  - Each step records an **Undo** entry (Phase 3).
- `MailFilter.notes` adds a **Notes** tab and a sidebar item in [ContentView.swift](file:///Users/eriksr/Documents/PilotMail/PilotMailv2/PIlotMail/ContentView.swift). It has two sections: **Notes**, for plain notes still in the mailbox, and **Recently turned into…**, built from the log, with Open and Undo buttons.
- `inbox()` in `mailSections` leaves notes out.
- Settings → Mail → **Notes to yourself**: the address list, an on/off switch (`selfNotesOn`, default on), and a calendar picker (default "iCloud › Work").

#### [NEW] `PilotPhone/PhoneNotes.swift` (iPhone)
- The same logic using `PhoneTodos` and `PhoneAppleCalendar.shared.save(...)`.
- A **Notes** chip in the [PhoneCalm.swift](file:///Users/eriksr/Documents/PilotMail/PilotMailv2/PilotPhone/PhoneCalm.swift) tab chips.
- Hooked into `PhoneModel`'s inbox load.

**Commit:** `v9.3 phase 2: Notes to yourself with to do / calendar commands`

---

## Phase 3: Undo everywhere

**Today:**
- **Mac:** no undo for mail actions. Only Undo Send exists, plus Recently Deleted for to-dos.
- **iPhone:** a single 5-second Undo, for mail moves only (`PendingMove`).

#### [NEW] `UndoCore.swift` (root folder, shared)
```swift
@MainActor @Observable final class UndoHistory {
    static let shared = UndoHistory()
    struct Entry: Identifiable { let id = UUID(); let label: String; let date: Date; let undo: @MainActor () async -> Bool }
    private(set) var entries: [Entry] = []            // newest first, max 30, only kept while the app is open
    var toast: Entry?                                 // shown for 6 s
    func record(_ label: String, undo: @escaping @MainActor () async -> Bool)
    func undo(_ entry: Entry? = nil) async            // removes it; on failure shows "Couldn't undo" + ProblemLog on the Mac
}
```

**What each undo puts back:**

| Action | What's saved first | How it's undone |
|---|---|---|
| Archive / Complete / File / Spam / Move to Inbox / Set Aside / Remind | Each member thread's `labelIDs`, plus the meta fields (`setAside`, `remindAt`, `completed`, `completedAt`, `projectID`) and which list the thread was in | Restore the meta fields, call `relabel` to add or remove the difference, put the threads back in their lists, reschedule the reminder notification |
| Snooze | The `SnoozedMail` record | `SnoozeManager.unsnooze` / `PhoneSnooze.unsnooze` |
| Delete email | Thread IDs | New `MailService.untrash(_:)`. Gmail: `POST threads/{id}/untrash`, then re-add the saved labels. IMAP: `modify(remove: TRASH, add: INBOX)`; this needs checking against `IMAPService.modify`'s MOVE behaviour. |
| To-do: delete / done / edit / move | `TodoDTO(t)` (already in [SyncFormat.swift](file:///Users/eriksr/Documents/PilotMail/PilotMailv2/SyncFormat.swift)) | `dto.apply(to: t)`, save, reschedule its reminders. It syncs like any edit. |
| Event: delete | The event's fields (title, times, all-day, location, notes, calendar) | `saveEvent(eventID: nil)` re-creates it. Google gives it a new ID. |
| Event: edit / move / drag onto the calendar | The previous fields | `saveEvent(eventID: same)` with the old values |
| Note → to-do or event | What was created | Delete the to-do or event and move the email back to the Inbox |

> [!WARNING]
> Limits: undo history lasts only until you quit the app. Deleting a **whole repeating series** can't be undone; Pilot Mail will say so instead of offering Undo. Re-created Google events lose any RSVP replies guests had already sent.

#### [NEW] `PIlotMail/UndoCenter.swift` (Mac)
- **⌘Z:** `UndoHistory.record` also registers with the key window's `undoManager` (`registerUndo` + `setActionName`). Edit → Undo then reads "Undo Archive". Text fields keep their own undo while you're typing in them.
- **Toast:** a bottom-centre capsule ("Archived 'Ideas' · Undo") in `ContentView`, auto-hiding after 6 seconds.
- **History:** a "Recent Actions" popover (Edit menu → Recent Actions…, ⌥⌘Z) that can undo any of the last 30.

#### [MODIFY] [AppModel+Actions.swift](file:///Users/eriksr/Documents/PilotMail/PilotMailv2/PIlotMail/AppModel+Actions.swift)
- `archive`, `spam`, `complete`, `setAside`, `remind`, `moveToInbox`, `delete`, `file`, `deleteTodo`, `deleteEvent`, and `saveEvent` (edits) each save the state above and call `UndoHistory.shared.record(...)`.
- One shared helper, `snapshot(_ c: Conversation) -> MailSnapshot`, plus `restore(_:)`, so each action adds about 3 lines.
- To-do edits made in `TodoViews` are recorded when the editor closes (one entry per edit session, not one per keystroke).

#### [NEW] `PilotPhone/PhoneUndo.swift` + changes to `PhoneModel`, `PhoneTodos`, `PhoneCalendarStore`
- The existing 5-second `PendingMove` stays. Undo inside those 5 seconds sends nothing to the server.
- After the move is sent, an `UndoHistory` entry undoes it on the server.
- One toast replaces the current Undo bar. **Shake to undo** (via `UIWindow` `motionEnded`). A **Recent Actions** list in Settings.

**Commit:** `v9.3 phase 3: Undo for mail, set aside, snooze, to-dos and events`

---

## Phase 4: iPhone notifications open their item

**Today:**
- To-do reminders (`todo-remind|id`, `todo-due|id` in [PhoneTodos.swift#L274-L292](file:///Users/eriksr/Documents/PilotMail/PilotMailv2/PilotPhone/PhoneTodos.swift#L274-L292)) carry no information about which to-do they're for.
- The app has **no** `UNUserNotificationCenterDelegate`, so a tap only opens the app.

#### [NEW] `PilotPhone/PhoneNotificationRouter.swift`
```swift
final class PhoneAppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    func application(_ a: UIApplication, didFinishLaunchingWithOptions o: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        UNUserNotificationCenter.current().setNotificationCategories([PhoneNotificationRouter.todoCategory])
        return true
    }
    func userNotificationCenter(_ c: UNUserNotificationCenter, didReceive r: UNNotificationResponse) async {
        await PhoneNotificationRouter.shared.handle(r)    // tap → open; actions → Done / Snooze 1 hour
    }
    func userNotificationCenter(_ c: UNUserNotificationCenter, willPresent n: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .sound, .list]                           // still shows while the app is open
    }
}
@MainActor @Observable final class PhoneNotificationRouter {
    static let shared = PhoneNotificationRouter()
    enum Target: Equatable { case todo(String), renew }
    var pending: Target?
}
```
- **Notification content:** `content.userInfo = ["kind": "todo", "id": t.id]` and `content.categoryIdentifier = "TODO"`. The category has two actions: **Mark Done** and **Snooze 1 hour**.
- **[MODIFY] [PhoneApp.swift](file:///Users/eriksr/Documents/PilotMail/PilotMailv2/PilotPhone/PhoneApp.swift):**
  - Add `@UIApplicationDelegateAdaptor(PhoneAppDelegate.self)`.
  - `PhoneRoot` watches `router.pending`. For `.todo(id)` it sets `tab = "todos"`, looks up the `TodoItem`, and opens `PhoneTodoEditor` as a sheet.
  - If the to-do was deleted, it shows "That to-do was deleted," with **Undo** if it's still in the history.
- The renew notification opens Settings → Renew.

**Commit:** `v9.3 phase 4: tapping a to-do notification opens it`

---

## Phase 5: Tests, builds, notes
- `Tests/PilotMailCoreTests.swift`: `NoteParser` (the table above plus edge cases), `SelfNoteRules.isNote` (Cc to an outside person → not a note), `MailDedupe.key`/`collapse` (Message-ID and fallback key), `UndoHistory` (order, limit of 30, failure path).
- Add `MailDedupe.swift`, `NotesCore.swift`, and `UndoCore.swift` to `Tests/run_tests.sh`.
- `PROJECT_NOTES.md` changelog entry: v9.3 / iPhone 5.2.

---

## Redesign release (later): how we make sure no feature gets dropped

You're right: the mockups show only Mail. They dropped the **Mail / To-dos / Calendar / Routines switcher (⌘1–⌘4)**, the Calendar cascade, Month and Plan panel, Focus, Weekly Review, and the menu bar companion. Safeguards:

1. **A feature inventory comes first** (`docs/FEATURE_MAP.md`). It's built from the code, not from memory:
   - every `AppMode` / `SidebarItem` ([ContentView.swift#L5](file:///Users/eriksr/Documents/PilotMail/PilotMailv2/PIlotMail/ContentView.swift#L5))
   - every toolbar item, menu command, and `KeyboardShortcutStore` entry
   - every Settings pane, every `Features.swift` switch, every iPhone tab, chip, and Settings screen

   Each row has: feature, current location, **new location**, shortcut, and mockup reference.
2. **No unplaced rows.** Redesign work doesn't start until every row has a new location, or is marked "intentionally removed" with your approval.
3. **Mockups for every area**, not just Mail:
   - Mac: Mail list and reading view, To-dos dashboard, Calendar cascade, Month, and Plan panel, Routines, Focus, Weekly Review, Settings, menu bar companion
   - iPhone: Inbox, Today, Calendar, To-dos, Settings
   - Each mockup lists which inventory rows it covers.
4. **Check-off pass before shipping:** go through `FEATURE_MAP.md` in the new build and tick every row. Missing ones block the release.
5. **Specific fix for the gap you spotted:** keep the four areas as a top-level switcher at the top of the sidebar (Mail · To-dos · Calendar · Routines, ⌘1–⌘4). The sidebar's "Views" section changes with the area: for Calendar that's Cascade / Month / Plan, and for To-dos it's Today / Upcoming / Projects / Tags.

---

## Verification Plan

### Automated Tests
```bash
./Tests/run_tests.sh
xcodebuild -project PIlotMail.xcodeproj -scheme PIlotMail -configuration Debug -derivedDataPath /tmp/PilotMailDerivedData build CODE_SIGNING_ALLOWED=NO
xcodebuild -project PIlotMail.xcodeproj -scheme PilotPhone -destination "generic/platform=iOS Simulator" -configuration Debug -derivedDataPath /tmp/PilotPhoneDerivedData build CODE_SIGNING_ALLOWED=NO
# then both again with -configuration Release; expect 0 errors and 0 warnings
```
(`xcodebuild` and `git commit` need to run outside the sandbox, as before.)

### Manual Verification
1. From `erik@sebellin-ross.com` to `eriksr@gmail.com`, send "Ideas". It appears **once**, under **Notes**, with an "ER" avatar.
2. Send "to do buy printer ink tomorrow". **One** to-do appears, due tomorrow, and the email is archived. Repeat with both the Mac and iPhone open; there should still be only one.
3. Send "calendar dentist Friday 3pm at Sutter Health". An event appears in **iCloud › Work**, Fri 3–4 PM, and the email is archived.
4. Send an email to an outside address with yourself on Cc. It stays in the **Inbox**, not Notes.
5. Archive, delete, set aside, snooze, and file an email, then press ⌘Z (Mac) or tap Undo / shake (iPhone). Each one comes back. Do the same for deleting and completing a to-do, and for deleting and moving an event.
6. iPhone: set a to-do reminder 1 minute out, lock the phone, and tap the notification. The app opens on that to-do. Try **Mark Done** from the notification too.
