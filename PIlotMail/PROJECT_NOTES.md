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
- Design (4.0): the Modern/Classic look and its helpers, hover actions on mail rows, loading rows, inbox zero.
- CommandBar (4.1): the ⌘K command bar.
- Warmth (4.2): time-of-day colour (DayPhase, DaySky, DayPhaseIcon) and the warmer empty screens (PilotEmpty).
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
- Estimates: TodoItem.estimateMinutes; learning = median of actual (focusSeconds) ÷ estimate, clamped 0.25–4, needs 3 finished examples, by project then tag then overall; plannedMinutes; DayFit (today's picks + due today vs free minutes from 9:00/now to the evening check-in, minus meetings; routines and to-do blocks don't count as busy); EstimateRow, DayFitBanner, EstimateInsights (Settings → Insights)
- TimeBlocking: freeSlot (first gap 9:00/now–21:00 around meetings and other to-do blocks), blockTime (creates a real event via saveEvent; calendar remembered in UserDefaults "blockCalendar"; sets TodoItem.blockStart/blockEnd), BlockTimeSheet, PlanPanel (Calendar's right-hand To-dos panel, shown when the Calendar is 760+ wide; rows are .draggable(todo.id), each Calendar day is a dropDestination; past days refuse drops)
- CalmMail (store, UserDefaults): batched delivery (schedule[7] of minutes, Sunday=0; cutoff = latest scheduled time or Deliver now; `held` = inbox thread IDs newer than cutoff, not VIP, not your own, not an awaited reply, not already shown; tick() each minute releases them + "Mail delivered" notification), VIPs (addresses or "@domain", plus conversation keys; notify on new VIP mail), newsletters (List-Unsubscribe header or CATEGORY_PROMOTIONS; per-sender overrides; kept out of Inbox unless open to-dos/project), Waiting On (waiting[key] = WaitInfo since/days/repliedAt; pendingTracks matched against Sent by subject; suggestions = Gmail Sent where you wrote last 1–14 days ago), stalled projects (open to-dos + no activity for stalledDays; snooze per project). Unsubscribe: one-click POST (RFC 8058) → mailto via model.send → open web page.
- MailThread gained fromAddress, unsubscribe, oneClickUnsubscribe, lastFromMe (Gmail metadata headers List-Unsubscribe/-Post; IMAP HEADER.FIELDS adds them). `unread` is now var. AppModel.sentThreads = last 30 SENT per account. MailFilter adds .waiting and .newsletters; ConversationSection.newsletterSender.
- CalmMailViews: DeliveryBanner, NewsletterHeader, CalmChips, CalmRowMenu, CalmThreadBanner (Nudge = reply to the same people with a short follow-up), StalledProjectsCard, CalmMailSettings (Settings → Calm Mail), ScheduleEditor. ComposeDraft.trackReply (optional for old drafts).
- MailTabBar (in CalmMailViews): hand-built mail tabs (not a segmented Picker, whose changing count labels made the toolbar re-lay out and clip). Style by window width: full ≥1320, icons+counts ≥940, otherwise a Menu.
- EnergyContext: TodoItem.energyRaw (0/1/2/3) and placeRaw (computer/phone/errand/home); likelyPlace guesses computer for email to-dos. EnergyNow (level resets daily via DayRhythm loop; place + onlyFits saved). fits / goodFit / score (+30 good fit, −60 mismatch, added to focusQueue). EnergyBar (To-dos page, focus mode, morning check-in, menu bar), EnergyRow (editor), EnergyChips.
- CalmRead: hard ones (hardThreads, hardSenders) open behind CalmGate; heavy-word check (whole words, skips newsletters) offers calm view; TaskWriter.calmRead (Gist / Asks / Deadline / First step) with a simple non-AI fallback + NSDataDetector date; TaskWriter.draftReply ([brackets] for unknowns); CalmReadView actions: Draft a reply, Give it 10 minutes (to-do + 10-min focus timer), Make it a to-do (low energy, 10 min), Remind tomorrow 9 AM, Always open calmly.
- EventRepeat: Google-Calendar-style repeat presets (worded for the start date) + Custom (every N days/weeks/months/years, weekdays, monthly by date or Nth/last weekday, ends never/on date/after N). RRULE in/out (Google), EKRecurrenceRule in/out (Apple). Editing a series asks This event / All events (Google: PATCH the recurringEventId master, shifting by the same delta; Apple: save first occurrence with .futureEvents). deleteSeries. EventBody.recurrence.
- MonthCalendar: Calendar → Month: big month grid (6 weeks, first weekday aware, 3 items + "+N more", click = day detail, double-click = new event, drop a to-do = block time) + 3 mini months (previous, next, next+1 relative to the big one). Events now load from the start of last month to max(look-ahead, 3 months); Routines.candidates ignores series with nothing upcoming.
- PassedTray (CascadeView): today's ended-but-unticked events + overdue to-dos pinned above the list; Let go (PassedStore, UserDefaults "passedDismissed", 3 days) / tick / New date.
- Contacts: ContactBook (sent ×3, received ×0.5, recency) from sends, cached messages, inbox senders; ComposeField(addresses:) shows AddressSuggestions inline (↑↓, Return/Tab, Esc).
- Search highlights: SearchExpr.highlightTerms → AppModel.highlightTerms (cleared when not a real search) → MessageWebView marks text nodes with <mark class="pilot-hit"> via JS in the app's own world; matching messages auto-expand.
- Unified folders: MailFolder.unified (account "*", SENT/TRASH) + sidebar Inbox row (unified inbox); openFolder loops included accounts.
- DayBrief: DayBriefCard in morning/evening check-ins; AppModel.briefFacts → TaskWriter.dayBrief (on-device), plain fallback; cached per day for an hour.
- CustomDuration popover (Estimates) used by EstimateRow and BlockTimeSheet for lengths over 4 h. TodoEditor: label-less left-aligned title, Steps section with Break it down before the to-do exists.
- SwipeActions: SwipeAction (16 actions), SwipeSettings (right/left lists, max 4 each, first = outermost = full swipe; fullRight/fullLeft; presets Pilot Mail, To-do first, Apple Mail, Gmail, Spark/Airmail), ConversationSwipes modifier on MailView rows (.swipeActions leading/trailing; picker actions set selection + ActionSheet; "To-do" sets AppModel.pendingNewTodo which ThreadView picks up), Settings → Swipes with preview.
- Contacts 3.7: suggestions only after typing; Delete/⌦ removes the highlighted (after ↑↓) suggestion → ContactBook.forget (UserDefaults "contactForgotten", returns only if you send to them later); hover ✕ too; harvested message IDs persisted ("contactHarvested") so counts don't grow every launch.
- Month minis 3.7: "Before" month muted with dashed border, then an "Ahead" divider, then the next two.
- LaunchCache (3.8): LaunchSnapshot (inbox, reminders, aside, sent, events, Gmail summaries) in Application Support/PilotMail/launch.json, shown at launch before any network (showLaunchSnapshot), saved after refresh/checkMail/background work and on quit. SummaryCache: Gmail summaries keyed account|threadID, reused while threads.list reports the same historyId (MailThread.historyID); capped at 4000. AppActivity: app active/inactive (pauses HappeningBand).
- Startup order (3.8): accounts + default folders → snapshot → refresh: inboxes (all accounts in parallel, each shown when it lands; held mail recomputed so it never flashes) ‖ calendars (accounts and calendars in parallel, + Apple) → Reminder/Set Aside lists → backgroundRefresh: +2 s folders/labels (launch, new accounts, then hourly), Sent → checkWaiting → +3 s routines → +3 s prefetch (disk only). +3 s notification permission, +28 s cache prune + contact harvest. Unreachable accounts keep their last lists/events. Wake from sleep → refresh after 5 s.
- Memory (3.8): messageCache holds the 80 most recently used conversations (cacheOrder; everything else reads from disk); inline images cached ~40 MB; CalmRead cache ≤300; one shared nonPersistent WKWebsiteDataStore for all emails + dismantleNSView; MessageCache writes on a serial background queue (loads wait for pending writes).
- Speed (3.8): mailSections builds a ListIndex once (group of each thread, members, titles, open to-dos by key) instead of scanning groups/to-dos per conversation; tabs that don't need the inbox don't build it. Date formatters cached (CalendarAPI, IMAPSession). nextEvent binary-searches (events is always kept sorted by start). MenuClock publishes every 1 s only during focus, else every 15 s. Search runs all accounts at once and ignores stale results.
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
- Lists load 75 inbox / 100 folder conversations per account, then "Load 100 more" (up to 500)
- IMAP: no preview line (snippet) under each conversation in the list; your replies live in Sent, not inside the conversation; no push (checks every 2 minutes)
- Inline images are not cached (downloaded again when shown); drafts saved locally (not in Gmail Drafts); rich-text compose (bold, italic, underline, lists, links)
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
- v3.2.1–3.2.3: build fixes (dayKey nonisolated, RepeatRule.daily), appearance applied app-wide via NSApp.appearance, Calendar grouped by day with Today always first, to-do editor uses TodoLayout (label column 120, max width 640), Routines is the 4th area in the switcher (AppMode.routines)
- v3.3 (Phase 3 part 2): time estimates that learn from the focus timer ("plan ~X" beside your guess, day-fit banner, Insights card), drag a to-do onto a Calendar day (or "Block time…") to put a real event on your calendar in the first free slot
- v3.4 (Phase 4, calm email): batched delivery per weekday + Deliver now, VIPs, Waiting On tab (track from thread/menu/compose, nudge, reply notifications, suggestions from Sent), Newsletters tab grouped by sender with Unsubscribe / Archive all, stalled-project card (To-dos + morning check-in), Settings → Calm Mail. Also: ⓘ "how estimates learn" popover; To-dos tabs pinned to the top (Recently Deleted no longer jumps)
- v3.5: fixes (mail tabs no longer clip; VIP Add rebuilt with feedback + "Recent senders" menu). Later list done: energy & context for to-dos, calm view for dreaded emails.
- v3.6: left-aligned new to-do title; custom lengths over 4 h; Month view with 3 mini months; search words highlighted; address suggestions; unified Inbox/Sent/Deleted Items; Break it down in the new to-do window; repeating events (presets, custom, this/all); passed-not-done tray; bigger thread buttons; AI briefings in check-ins.
- v3.7: swipe actions (staggered, full swipe, customizable in Settings → Swipes, presets); month view shows the previous month as "Before" vs "Ahead"; address suggestions wait for typing and Delete removes one.
- v3.8 (housekeeping): instant launch from a saved snapshot; inboxes and calendars load in parallel across accounts, rarer things later in timed steps; Gmail only re-downloads changed conversations; memory caps; reminders no longer lost when offline; search across accounts in parallel; no crash if saved data can't open; lighter animations and menu bar clock.
- v3.9: search tips card (SearchTipsCard in ContentView) appears under the search box while it's active (searchable isPresented) or has text, hides on Return/Hide, filters are click-to-insert; setting "showSearchTips"; ⌘F opens search.
- v3.10: to-do fields use TodoFieldRow (TodoViews): label + controls side by side, else controls under the label in a WrapLayout (ViewThatFits). Environment todoCompact (set by ThreadTodos): no 30 pt editor indent, 100 pt label column, tighter padding/list insets. Due date omits the year when it's this year. WrapLayout never lets an item exceed the row width.
- v3.10.1: IMAP queue and SMTP/test work pinned to .default QoS with .enforceQoS (CFStream threads run at Default; userInitiated caused a priority-inversion warning). Removed redundant SearchExpr Sendable extension in MailService (declared on the enum since 3.8).
- v3.10.2: MailTabBar(available:) picks full/icons/menu by its own measured widths (hidden copies in background) against ContentView.tabRoom (window width minus a conservative estimate of everything else in the toolbar). Check Mail shows its title only at ≥1500 pt (SwitchableLabelStyle).
- v4.0 (design): requires macOS 27. Design.swift: PilotLook (UserDefaults "classicLook"; Settings → Appearance → Look: Modern/Classic). Helpers gate every 4.0 change: pilotAnimation, pilotRollingNumber, pilotBounce, pilotBusy, pilotFeedback(+WhenSet), pilotFloating (glassEffect vs old material card), pilotDimWhenInactive (appearsActive), pilotGlassButtons(prominent:classic:) — use instead of .buttonStyle. RowHoverActions (Complete, Set Aside, Remind…, To-do), LoadingRows (first launch), InboxZeroView. MailTabBar: no track in Modern, sliding capsule (matchedGeometryEffect; not on measuring copies), rolling counts. Next: command bar (⌘K).
- v4.0.1: AreaSwitcher (Design.swift) replaces the segmented area Picker in Modern (sliding capsule). Search prompt shortened to "Search mail". RowHoverActions: hover tracked on row and on the buttons (overlay intercepts the row's hover), hide after 180 ms; buttons centred on the trailing edge.
- v4.1: CommandBar.swift (⌘K overlay in ContentView): actions (on model.mailSelection, mirrored from MailView), go-to, mail tabs, focus, compose, look, settings; typed text → new to-do / search; matching conversations (≤6) and open to-dos (≤5). Every word must match; prefix first. Hover buttons: solid tinted circles on an opaque capsule with shadow, instant name label (tip). Look renamed Original (key unchanged).
- v4.1.1: hover/swipe actions that open a sheet set selection first and the sheet ~120 ms later (selection + sheet in one update hung SwiftUI's graph once). model.commandBarOpen disables MailList single-letter shortcuts. Command bar: focus via defaultFocus + delayed FocusState; fixed list height; empty query shows a sampler (Suggestions) + example hint; keywords on commands; word-prefix matching; typed text (new to-do / search) always listed, first unless a command matches its start; New to-do… (model.newTodoRequest → TodoDashboard), Mark read/unread, Move back to Inbox.
- v4.2: Warmth.swift. DayPhase (dawn 5–10, day 10–16, golden 16–19, dusk 19–22, night), DaySky / .daySkyBackground (dimmed in dark mode, masked to fade), DayPhaseIcon; on morning (dawn) and evening (dusk) check-ins and the To-dos header (live, 0.45). Setting "timeOfDayColour" (Appearance, Modern only). PilotEmpty replaces ContentUnavailableView everywhere except "Folder not found"; Original look gets the plain system view. MailList.emptyTab per tab.
- v4.3: Good fits right now: GoodFitsHeader (mint card, "Picked from your list below for: …", Hide/Show, "goodFitsFolded"), mint row backgrounds, ⚡ on the same to-dos in the main list. Dashboard tiles (Settings → Appearance → Layout, "dashboardTiles", off by default): InsightsView tileLayout (Grid: 4 big tiles, chart ×3 + at-a-glance, …) vs listLayout (pieces shared); MorningCheckIn tileBody (880 wide, two columns) vs list. DashTile in Warmth.swift. To-do panel: compact inline editor folds Repeat/Estimate/Energy/Calendar/Project/Tags under "More" (open if any set); default panel width 320.
- v4.3.1: Insights tiles rebuilt with HStacks of equal-share tiles (Grid sized to widest content and overflowed the Settings window); DashTile minWidth 0; big numbers scale down. To-do panel: "More fields" is a full-width accent Button (DisclosureGroup label wasn't clickable).
- v4.3.2: Freeze after "Load images" (AttributeGraph cycle): MessageWebView now answers sizeThatFits itself (SwiftUI no longer asks WKWebView for a size); height writes are deferred to the next run loop, unanimated, rounded; a bounce between two heights (scroll bar on/off changing the width) settles on the taller and stops re-measuring until the width changes by >40; answers arriving after dismantle are ignored (coordinator.alive).
- v4.4: Customizable toolbar (.toolbar(id: "pilotMain") with ToolbarItem ids; area switcher, mail tabs, timer, outbox have customizationBehavior(.disabled)); AppKit overflow » menu; ToolbarCommands in the View menu; toolbar shortcuts moved to the hidden background buttons so they work when a button is removed. Perf.swift: PilotPerf OSSignposter (Points of Interest) around Refresh everything, Check mail, Search, Open folder, Show email (MessageWebView load→didFinish). Glass app icon: AppIcon.icon made in Icon Composer (envelope + check layers, blue gradient background); old asset-catalog AppIcon removed.
- v4.4.1: Narrow-window freeze/SIGABRT: ContentView width now quantized to 40pt and applied via DispatchQueue.main.async (applyWidth) so toolbar items aren't rebuilt per pixel and NavigationSplitView columns never change mid-layout; sidebar re-show hysteresis 80; Check Mail always icon-only (checkMailTitled removed); MailTabBar measuring copies only write widths when changed >1. Search crash (EXC_BAD_ACCESS in swift::TaskGroup::offer): Gmail summary fetch uses a non-throwing TaskGroup of Result (throws only if a whole chunk fails), checkCancellation per chunk; runSearch cancels the previous search (searchTask) and ignores cancelled results. Speed: RoutineStore.occurrences caches per day + series-key index of events, invalidated by AppModel.eventsVersion (didSet on events), routinesVersion (didSet on routines and rules), the date and cascadeMonths (Time Profiler: occurrences rebuilt seriesKey strings for every event x routine, called 366x per streak).
- v4.5: Reply/Reply All/Forward/Mark Unread/Add to-do bar moved to the top of each open message (MessageCard.actionBar, above the From line, ViewThatFits drops labels when narrow). Load more: AppModel.inboxLimit (75, +100) / folderLimit (100, +100), Config.maxListSize 500, inboxFull/folderFull set when a list fills its limit, canLoadMore + loadMore(); LoadMoreRow at the end of the mail List; limits reset at launch. Saved searches: SavedSearches.swift (SavedSearch {name, query}, UserDefaults "savedSearches"), SaveSearchButton next to Clear search, sidebar Saved Searches section (click runs, right-click rename/remove, drag to reorder), ⌘K items; model.runSaved uses quietSearchText so the tips card stays hidden. Next: v4.6 drafts, v4.7 rich-text replies.
- v4.5.1: 4.5 guide shipped Config.swift with the placeholder client ID → invalid_client; maxListSize moved to AppModel so Config.swift is never shipped again (user restores theirs via Discard Changes). Save/Clear search moved to their own row under the filter bar with the query shown. Search tips card lists saved searches at the top (SavedSearchTipRow, not focusable so typing continues).
- v4.6: Saved drafts. Drafts.swift: SavedDraft {draft, attachments, savedAt}, DraftStore (one JSON per draft in Application Support/PilotMail/Drafts, written detached; openWindows map so reopening brings an open window forward), DraftRows (sidebar section "Drafts (n)", click reopens, right-click delete with confirm), HostWindow/HostWindowReader. ComposeView: autosave via .task(id: draft) 1 s after typing stops, on attachment change and onDisappear; only saves when something was typed/changed vs. how it opened (or it is already a draft); "Draft saved 4:51 PM" note by the signature; Discard toolbar button (confirm); send/queue removes the draft (Undo reopens the window, which saves again); restored windows pick up the newer saved version. ⌘K: "Continue draft: …" (up to 10). Drafts are local only, not synced to Gmail Drafts.
- v4.6.1: Discard now closes the compose window (host.window.performClose after 0.15 s; dismiss() from inside the confirmationDialog only closed the dialog).
- v4.7: Rich-text compose. RichText.swift: RichTextEditor (NSViewRepresentable, PilotTextView: NSTextView subclass; ⌘B/⌘I/⌘U via performKeyEquivalent; Return continues/ends • and 1. lists), RichTextController (toggle bold/italic via NSFontManager traits, underline, list markers as text "• " / "n. ", links via .link attribute with popover, clear formatting), FormattingBar above the message, RichText helpers (hasFormatting, html(), plainHTML, quoteHTML blockquote, url(from:) adds https:// or mailto:). ComposeDraft.richBody: RTF Data? (nil when unformatted; body stays the plain text so drafts/templates/Calm features work). finalHTML(signature:) builds HTML only when formatting is used; MIME.build(html:) sends multipart/alternative (plain + HTML), nested inside multipart/mixed with attachments; AppModel.send(html:).
- v4.7.1: Address suggestions showed the user's own name on other people's addresses: ContactBook.harvest took MailThread.from (newest sender, often you) with fromAddress (latest sender who isn't you). Now uses no name when t.lastFromMe. One-time repair (UserDefaults contactNamesRepaired471) clears names matching your sent-message names on addresses that aren't yours (addresses containing a 4+ letter word of the name are kept).

## Ideas under discussion
- (Built in v2.3) Capture to-dos from other apps via hotkey, copied text, Shortcuts action
- Slack: pull messages you mark with a chosen emoji reaction (needs a Slack app with a user token)
- Apple Messages: no official API; reading its database needs Full Disk Access and no sandbox (not recommended)

## Roadmap (agreed Nov 2026)
- Phase 1 / v3.0 Focus: DONE (focus mode, timer + Pomodoro, Where was I, Done today)
- Phase 2 / v3.1: DONE (built Nov 23)
- Phase 2 / v3.1 Always visible: menu bar companion (task, timer, next event, transition warnings), morning + evening check-ins, gentle overdue ("Needs a new date"), "Break it down" with on-device AI
- Phase 3: DONE. v3.2 (routines, repeating to-dos, open email in app), v3.3 (time estimates that learn, drag to-dos onto the calendar). Next: Phase 4 = v3.4.
- Phase 3 / v3.2 Routines and time (original plan): routines as their own thing, separate from the calendar flow but very visible (examples from the user: move car for street sweeping every 1st and 3rd Tue and Thu; shave every other day; work), repeating to-dos, time estimates that learn (uses TodoItem.focusSeconds), drag to-do onto calendar, open a to-do's email inside Pilot Mail even when it's not in a loaded list (today: falls back to Gmail on the web)
- Phase 4 / v3.4 Calm email: DONE (in 3.4): batched delivery with times per weekday + VIP senders/threads + Deliver now, waiting-on tracking, stalled-project alerts, Newsletters tab with one-click unsubscribe
- Later list: DONE in v3.5 (energy and context; calm view for dreaded emails). Roadmap complete; new ideas welcome.
