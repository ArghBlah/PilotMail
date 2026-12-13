import SwiftUI

/// Archive, complete, set aside, spam, trash, filing, and 5-second undo moves on iOS.
extension PhoneModel {

    func archive(_ t: MailThread) {
        PhoneSpamFilter.shared.learnHandled(t)
        PhoneTodos.shared.updateMeta(for: t.id, title: t.subject, from: t.from) { m in
            m.setAside = false; m.remindAt = nil
        }
        move(t, .archive)
    }

    func complete(_ t: MailThread) {
        PhoneSpamFilter.shared.learnHandled(t)
        PhoneTodos.shared.updateMeta(for: t.id, title: t.subject, from: t.from) { m in
            m.completed = true; m.completedAt = Date(); m.setAside = false; m.remindAt = nil
        }
        move(t, .complete)
    }

    func setAside(_ t: MailThread) {
        PhoneSpamFilter.shared.learnHandled(t)
        PhoneTodos.shared.updateMeta(for: t.id, title: t.subject, from: t.from) { m in
            m.setAside = true; m.remindAt = nil; m.completed = false
        }
        move(t, .setAside)
    }

    func spam(_ t: MailThread) {
        PhoneSpamFilter.shared.learn([t], spam: true)
        move(t, .spam)
    }

    func trash(_ t: MailThread) { move(t, .trash) }

    func file(_ t: MailThread, into f: MailFolder) {
        guard let id = f.labelID else { archive(t); return }
        PhoneSpamFilter.shared.learnHandled(t)
        move(t, .file(labelID: id, name: f.name))
    }

    func moveToInbox(_ t: MailThread) {
        if t.labelIDs.contains("SPAM") || PhoneSpamFilter.shared.isSuspect(t) {
            PhoneSpamFilter.shared.notSpam(t)
        }
        PhoneTodos.shared.updateMeta(for: t.id, title: t.subject, from: t.from) { m in
            m.setAside = false; m.remindAt = nil; m.completed = false
        }
        move(t, .toInbox)
    }

    func isAway(_ t: MailThread) -> Bool { away.contains(t.id) }

    func hideFromInbox(_ id: String) {
        hidden.insert(id)
        away.insert(id)
    }

    func unhideFromInbox(_ id: String) {
        hidden.remove(id)
        away.remove(id)
    }

    private func move(_ t: MailThread, _ kind: PendingMove.Kind) {
        flushPending()
        let index = inbox.firstIndex { $0.id == t.id }
        let twinIDs = twinsOf[t.id] ?? []
        let allIDs = [t.id] + twinIDs
        withAnimation {
            if kind == .toInbox {
                for id in allIDs { hidden.remove(id); away.remove(id) }
                setAsideThreads.removeAll { allIDs.contains($0.id) }
            } else {
                for id in allIDs { hidden.insert(id); away.insert(id) }
                if let index { inbox.remove(at: index) }
                if kind == .setAside {
                    if !setAsideThreads.contains(where: { $0.id == t.id }) { setAsideThreads.insert(t, at: 0) }
                } else {
                    setAsideThreads.removeAll { allIDs.contains($0.id) }
                }
            }
            pending = PendingMove(thread: t, kind: kind, index: index ?? 0, wasInInbox: index != nil)
        }
        saveInbox()
        updateBadge()
        commitTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(5), tolerance: .seconds(0.5))
            guard !Task.isCancelled else { return }
            self?.flushPending()
        }
    }

    func undo() {
        commitTask?.cancel()
        commitTask = nil
        guard let p = pending else { return }
        let twinIDs = twinsOf[p.thread.id] ?? []
        let allIDs = [p.thread.id] + twinIDs
        withAnimation {
            pending = nil
            if p.kind == .toInbox {
                for id in allIDs { away.insert(id) }
            } else {
                for id in allIDs { hidden.remove(id); away.remove(id) }
                if p.wasInInbox && !inbox.contains(where: { $0.id == p.thread.id }) {
                    inbox.insert(p.thread, at: min(p.index, inbox.count))
                }
            }
        }
        saveInbox()
        updateBadge()
    }

    func flushPending() {
        commitTask?.cancel()
        commitTask = nil
        guard let p = pending else { return }
        withAnimation { pending = nil }
        guard let svc = mail(p.thread.account) else { return }
        let t = p.thread
        let twinTargets: [(MailService, String)] = (twinsOf[t.id] ?? []).compactMap { key in
            let parts = key.split(separator: "|", maxSplits: 1).map(String.init)
            guard parts.count == 2, let s = mail(parts[0]) else { return nil }
            return (s, parts[1])
        }
        let allTargets: [(MailService, String)] = [(svc, t.threadID)] + twinTargets
        withBackgroundTime("Archive") { [weak self] in
            do {
                for (targetSvc, targetThreadID) in allTargets {
                    switch p.kind {
                    case .archive, .complete:
                        var rem = ["INBOX"]
                        if let asideID = try? await targetSvc.labelID(named: Config.setAsideLabelName) { rem.append(asideID) }
                        try await targetSvc.modify(targetThreadID, add: [], remove: rem)
                    case .setAside:
                        let asideID = try await targetSvc.labelID(named: Config.setAsideLabelName)
                        try await targetSvc.modify(targetThreadID, add: [asideID], remove: ["INBOX"])
                    case .spam:
                        try await targetSvc.modify(targetThreadID, add: ["SPAM"], remove: ["INBOX"])
                    case .trash:
                        try await targetSvc.trash(targetThreadID)
                    case .file(let id, _):
                        if targetThreadID == t.threadID && targetSvc.isGmail == svc.isGmail {
                            try await targetSvc.modify(targetThreadID, add: [id], remove: ["INBOX"])
                        } else {
                            try await targetSvc.modify(targetThreadID, add: [], remove: ["INBOX"])
                        }
                    case .toInbox:
                        var rem = targetSvc.isGmail ? ["SPAM", "TRASH"] : []
                        if let asideID = try? await targetSvc.labelID(named: Config.setAsideLabelName) { rem.append(asideID) }
                        try await targetSvc.modify(targetThreadID, add: ["INBOX"], remove: rem)
                    }
                }
                if p.kind == .toInbox {
                    await self?.refresh()
                }
                if let self {
                    UndoHistory.shared.record("\(p.kind.done) “\(t.subject)”") { [weak self] in
                        guard let self else { return false }
                        do {
                            for (targetSvc, targetThreadID) in allTargets {
                                switch p.kind {
                                case .trash:
                                    try await targetSvc.untrash(targetThreadID)
                                    if p.wasInInbox { try await targetSvc.modify(targetThreadID, add: ["INBOX"], remove: []) }
                                case .archive, .complete:
                                    if p.wasInInbox { try await targetSvc.modify(targetThreadID, add: ["INBOX"], remove: []) }
                                case .setAside:
                                    let asideID = try? await targetSvc.labelID(named: Config.setAsideLabelName)
                                    let rem = asideID.map { [$0] } ?? []
                                    try await targetSvc.modify(targetThreadID, add: p.wasInInbox ? ["INBOX"] : [], remove: rem)
                                case .spam:
                                    try await targetSvc.modify(targetThreadID, add: p.wasInInbox ? ["INBOX"] : [], remove: ["SPAM"])
                                case .file(let id, _):
                                    let rem = (targetThreadID == t.threadID && targetSvc.isGmail == svc.isGmail) ? [id] : []
                                    try await targetSvc.modify(targetThreadID, add: p.wasInInbox ? ["INBOX"] : [], remove: rem)
                                case .toInbox:
                                    try await targetSvc.modify(targetThreadID, add: [], remove: ["INBOX"])
                                }
                            }
                            withAnimation {
                                if p.kind == .toInbox {
                                    self.inbox.removeAll { $0.id == t.id }
                                } else {
                                    self.hidden.remove(t.id)
                                    self.away.remove(t.id)
                                    self.setAsideThreads.removeAll { $0.id == t.id }
                                    if p.wasInInbox && !self.inbox.contains(where: { $0.id == t.id }) {
                                        self.inbox.insert(t, at: min(p.index, self.inbox.count))
                                    }
                                }
                            }
                            self.saveInbox()
                            self.updateBadge()
                            return true
                        } catch {
                            return false
                        }
                    }
                }
            } catch {
                guard let self else { return }
                withAnimation {
                    if p.kind == .toInbox {
                        self.away.insert(t.id)
                    } else {
                        self.hidden.remove(t.id)
                        self.away.remove(t.id)
                        if p.wasInInbox && !self.inbox.contains(where: { $0.id == t.id }) {
                            self.inbox.insert(t, at: min(p.index, self.inbox.count))
                        }
                    }
                }
                self.problem = "Couldn't \(p.kind.verb) “\(t.subject)”. \(error.localizedDescription)"
                self.saveInbox()
                self.updateBadge()
            }
        }
    }

    func archiveQuietly(_ list: [MailThread]) {
        guard !list.isEmpty else { return }
        let ids = Set(list.map(\.id))
        hidden.formUnion(ids)
        away.formUnion(ids)
        withAnimation { inbox.removeAll { ids.contains($0.id) } }
        saveInbox()
        updateBadge()
        for t in list {
            guard let svc = mail(t.account) else { continue }
            withBackgroundTime("Archive") { try? await svc.modify(t.threadID, add: [], remove: ["INBOX"]) }
        }
    }
}
