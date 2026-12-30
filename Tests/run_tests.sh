#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="/tmp/pilotmail-core-tests"

swiftc -swift-version 5 \
  -parse-as-library \
  -module-cache-path /tmp/pilotmail-module-cache \
  -sdk "$(xcrun --show-sdk-path --sdk macosx)" \
  -target arm64-apple-macos15.0 \
  "$ROOT/PIlotMail/Account.swift" \
  "$ROOT/PIlotMail/CalendarAPI.swift" \
  "$ROOT/PIlotMail/Config.swift" \
  "$ROOT/PIlotMail/GmailAPI.swift" \
  "$ROOT/PIlotMail/GoogleAuth.swift" \
  "$ROOT/PIlotMail/Keychain.swift" \
  "$ROOT/PIlotMail/MIME.swift" \
  "$ROOT/PIlotMail/MailService.swift" \
  "$ROOT/PIlotMail/Models.swift" \
  "$ROOT/PIlotMail/SearchQuery.swift" \
  "$ROOT/PilotPhone/PhoneSupport.swift" \
  "$ROOT/LinkGuardCore.swift" \
  "$ROOT/OutgoingCore.swift" \
  "$ROOT/SpamFilterCore.swift" \
  "$ROOT/InvitationsCore.swift" \
  "$ROOT/QuietTimesCore.swift" \
  "$ROOT/MailDedupe.swift" \
  "$ROOT/NotesCore.swift" \
  "$ROOT/UndoCore.swift" \
  "$ROOT/AvailabilityCore.swift" \
  "$ROOT/SyncFormat.swift" \
  "$ROOT/Tests/PilotMailCoreTests.swift" \
  -o "$OUT"

"$OUT"
