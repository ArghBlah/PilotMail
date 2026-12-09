import SwiftUI
import AppKit

// MARK: - Rich-text writing (4.7)
//
// The compose window's message area: bold, italic, underline, bulleted and numbered lists, and links,
// shown as you type (no symbols to remember). It's a Mac text view, so spelling, dictation and
// ⌘Z all work as usual.
//
// Sending: if you used any formatting, the email goes out with a formatted (HTML) version plus a
// plain-text one for apps that want that. If you didn't, it's plain text, as before.
// Drafts keep the formatting (saved as RTF in ComposeDraft.richBody).

/// Lets the formatting bar above the text work on the text view.
@MainActor
final class RichTextController {
    weak var textView: NSTextView?

    static let baseFont = NSFont.systemFont(ofSize: NSFont.systemFontSize + 1)
    static var baseAttributes: [NSAttributedString.Key: Any] {
        [.font: baseFont, .foregroundColor: NSColor.textColor]
    }

    // Bold / italic

    func toggle(_ trait: NSFontTraitMask) {
        guard let tv = textView else { return }
        tv.window?.makeFirstResponder(tv)
        let fm = NSFontManager.shared
        let range = tv.selectedRange()
        if range.length == 0 {
            // Nothing selected: it applies to what you type next.
            let font = (tv.typingAttributes[.font] as? NSFont) ?? Self.baseFont
            let on = fm.traits(of: font).contains(trait)
            tv.typingAttributes[.font] = on ? fm.convert(font, toNotHaveTrait: trait) : fm.convert(font, toHaveTrait: trait)
            return
        }
        guard let storage = tv.textStorage, tv.shouldChangeText(in: range, replacementString: nil) else { return }
        // If every part of the selection already has it, take it off; otherwise put it on everywhere.
        var allOn = true
        storage.enumerateAttribute(.font, in: range) { v, _, stop in
            let f = (v as? NSFont) ?? Self.baseFont
            if !fm.traits(of: f).contains(trait) { allOn = false; stop.pointee = true }
        }
        storage.beginEditing()
        storage.enumerateAttribute(.font, in: range) { v, r, _ in
            let f = (v as? NSFont) ?? Self.baseFont
            storage.addAttribute(.font, value: allOn ? fm.convert(f, toNotHaveTrait: trait) : fm.convert(f, toHaveTrait: trait), range: r)
        }
        storage.endEditing()
        tv.didChangeText()
    }

    func toggleUnderline() {
        guard let tv = textView else { return }
        tv.window?.makeFirstResponder(tv)
        let range = tv.selectedRange()
        if range.length == 0 {
            let on = (tv.typingAttributes[.underlineStyle] as? Int ?? 0) != 0
            tv.typingAttributes[.underlineStyle] = on ? 0 : NSUnderlineStyle.single.rawValue
            return
        }
        guard let storage = tv.textStorage, tv.shouldChangeText(in: range, replacementString: nil) else { return }
        var allOn = true
        storage.enumerateAttribute(.underlineStyle, in: range) { v, _, stop in
            if (v as? Int ?? 0) == 0 { allOn = false; stop.pointee = true }
        }
        if allOn { storage.removeAttribute(.underlineStyle, range: range) }
        else { storage.addAttribute(.underlineStyle, value: NSUnderlineStyle.single.rawValue, range: range) }
        tv.didChangeText()
    }

    // Lists: each line in the selection starts with "• " (or "1. ", "2. "…). Click again to take it off.

    enum ListKind { case bullets, numbers }

    func toggleList(_ kind: ListKind) {
        guard let tv = textView, let storage = tv.textStorage else { return }
        tv.window?.makeFirstResponder(tv)
        let ns = storage.string as NSString
        let lines = ns.lineRange(for: tv.selectedRange())
        var paragraphs: [NSRange] = []
        ns.enumerateSubstrings(in: lines, options: [.byParagraphs, .substringNotRequired]) { _, r, _, _ in paragraphs.append(r) }
        if paragraphs.isEmpty { paragraphs = [NSRange(location: lines.location, length: 0)] }

        let isListed: (String) -> Bool = { kind == .bullets ? RichText.bulletPrefix($0) != nil : RichText.numberPrefix($0) != nil }
        let allListed = paragraphs.allSatisfy { isListed(ns.substring(with: $0)) }

        guard tv.shouldChangeText(in: lines, replacementString: nil) else { return }
        storage.beginEditing()
        var number = 1
        // Back to front, so earlier ranges stay right while the text changes.
        for (i, r) in paragraphs.enumerated().reversed() {
            let line = ns.substring(with: r)
            // Take off any marker the line already has (bullet or number).
            let existing = RichText.bulletPrefix(line) ?? RichText.numberPrefix(line) ?? 0
            let markerRange = NSRange(location: r.location, length: existing)
            if allListed {
                storage.replaceCharacters(in: markerRange, with: "")
            } else {
                number = i + 1
                let marker = kind == .bullets ? "• " : "\(number). "
                let attrs = storage.length > r.location && r.length > 0
                    ? storage.attributes(at: r.location, effectiveRange: nil) : tv.typingAttributes
                storage.replaceCharacters(in: markerRange, with: NSAttributedString(string: marker, attributes: attrs))
            }
        }
        storage.endEditing()
        tv.didChangeText()
    }

    // Links

    /// The selected text, to suggest as the link's words.
    var selectedText: String {
        guard let tv = textView else { return "" }
        return (tv.string as NSString).substring(with: tv.selectedRange())
    }

    /// The link already on the selection, if any (so it can be edited or removed).
    var selectedLink: String? {
        guard let tv = textView, let storage = tv.textStorage, storage.length > 0 else { return nil }
        let at = min(tv.selectedRange().location, storage.length - 1)
        let v = storage.attribute(.link, at: at, effectiveRange: nil)
        return (v as? URL)?.absoluteString ?? (v as? String)
    }

    /// Makes the selection a link. With nothing selected, inserts the link's words (or the address itself).
    func setLink(_ address: String, words: String) {
        guard let tv = textView, let url = RichText.url(from: address) else { return }
        tv.window?.makeFirstResponder(tv)
        let range = tv.selectedRange()
        if range.length == 0 {
            var attrs = tv.typingAttributes
            attrs[.link] = url
            let text = words.trimmingCharacters(in: .whitespaces).isEmpty ? address : words
            if tv.shouldChangeText(in: range, replacementString: text) {
                tv.textStorage?.replaceCharacters(in: range, with: NSAttributedString(string: text, attributes: attrs))
                tv.didChangeText()
            }
        } else if tv.shouldChangeText(in: range, replacementString: nil) {
            tv.textStorage?.addAttribute(.link, value: url, range: range)
            tv.didChangeText()
        }
    }

    func removeLink() {
        guard let tv = textView, let storage = tv.textStorage else { return }
        var range = tv.selectedRange()
        if range.length == 0, storage.length > 0 {
            var eff = NSRange()
            if storage.attribute(.link, at: min(range.location, storage.length - 1), effectiveRange: &eff) != nil { range = eff }
        }
        guard range.length > 0, tv.shouldChangeText(in: range, replacementString: nil) else { return }
        storage.removeAttribute(.link, range: range)
        tv.didChangeText()
    }

    /// (5.4) Every bit of formatting gone, for a plain-text email.
    func clearAllFormatting() {
        guard let tv = textView, let storage = tv.textStorage, storage.length > 0 else { return }
        let all = NSRange(location: 0, length: storage.length)
        storage.setAttributes(Self.baseAttributes, range: all)
        tv.typingAttributes = Self.baseAttributes
        tv.didChangeText()
    }

    /// Back to plain text for the selection (or everything, if nothing is selected).
    func clearFormatting() {
        guard let tv = textView, let storage = tv.textStorage else { return }
        tv.window?.makeFirstResponder(tv)
        var range = tv.selectedRange()
        if range.length == 0 { range = NSRange(location: 0, length: storage.length) }
        guard range.length > 0, tv.shouldChangeText(in: range, replacementString: nil) else { return }
        storage.setAttributes(Self.baseAttributes, range: range)
        tv.typingAttributes = Self.baseAttributes
        tv.didChangeText()
    }
}

/// The text view itself: ⌘B, ⌘I and ⌘U work while you're typing in it.
final class PilotTextView: NSTextView {
    weak var controller: RichTextController?
    /// (7.0) Files and pictures dropped or pasted here become attachments instead of going into the text.
    var onFiles: (([URL]) -> Void)?
    var onPicture: ((Data) -> Void)?

    private func fileURLs(_ pb: NSPasteboard) -> [URL] {
        (pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
    }
    private func picture(_ pb: NSPasteboard) -> Data? {
        pb.data(forType: .png) ?? pb.data(forType: .tiff)
    }
    /// Something to attach: files, or a picture without text (copying text from a web page can carry a picture too).
    private func attachable(_ pb: NSPasteboard) -> Bool {
        (!fileURLs(pb).isEmpty && onFiles != nil) || (pb.string(forType: .string) == nil && picture(pb) != nil && onPicture != nil)
    }
    private func attach(_ pb: NSPasteboard) -> Bool {
        let files = fileURLs(pb)
        if !files.isEmpty, let onFiles { onFiles(files); return true }
        if pb.string(forType: .string) == nil, let p = picture(pb), let onPicture { onPicture(p); return true }
        return false
    }

    /// (7.0) The text view takes files and pictures too (the text kinds it takes already stay).
    override var acceptableDragTypes: [NSPasteboard.PasteboardType] {
        super.acceptableDragTypes + [.fileURL, .png, .tiff]
    }

    override func paste(_ sender: Any?) {
        if attach(NSPasteboard.general) { return }
        super.paste(sender)
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        attachable(sender.draggingPasteboard) ? .copy : super.draggingEntered(sender)
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        attachable(sender.draggingPasteboard) ? .copy : super.draggingUpdated(sender)
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        attach(sender.draggingPasteboard) || super.performDragOperation(sender)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard window?.firstResponder === self,
              event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
              isRichText,                                  // (5.4) plain-text emails have no formatting
              let key = event.charactersIgnoringModifiers?.lowercased(), let c = controller else {
            return super.performKeyEquivalent(with: event)
        }
        switch key {
        case "b": c.toggle(.boldFontMask); return true
        case "i": c.toggle(.italicFontMask); return true
        case "u": c.toggleUnderline(); return true
        default: return super.performKeyEquivalent(with: event)
        }
    }

    /// Return on a list line starts the next item; Return on an empty item ends the list.
    override func insertNewline(_ sender: Any?) {
        let ns = string as NSString
        let caret = selectedRange().location
        let line = ns.substring(with: ns.lineRange(for: NSRange(location: caret, length: 0)))
            .trimmingCharacters(in: .newlines)
        if let n = RichText.bulletPrefix(line) ?? RichText.numberPrefix(line) {
            if line.count == n {
                // Empty item: take the marker off instead of adding another.
                let start = ns.lineRange(for: NSRange(location: caret, length: 0)).location
                let r = NSRange(location: start, length: n)
                if shouldChangeText(in: r, replacementString: "") {
                    textStorage?.replaceCharacters(in: r, with: "")
                    didChangeText()
                }
                return
            }
            super.insertNewline(sender)
            if RichText.bulletPrefix(line) != nil {
                insertText("• ", replacementRange: selectedRange())
            } else if let num = Int(line.prefix { $0.isNumber }) {
                insertText("\(num + 1). ", replacementRange: selectedRange())
            }
            return
        }
        super.insertNewline(sender)
    }
}

/// The message area of the compose window.
struct RichTextEditor: NSViewRepresentable {
    @Binding var text: String          // plain text (drafts, "anything typed?", the plain-text part)
    @Binding var rich: Data?           // RTF, or nil when there's no formatting
    let controller: RichTextController
    var plain = false                  // (5.4) a plain-text email: no formatting at all
    var onFiles: (([URL]) -> Void)? = nil       // (7.0) files dropped or pasted in
    var onPicture: ((Data) -> Void)? = nil      // (7.0) a picture pasted or dropped in

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder

        let tv = PilotTextView(frame: .zero)
        tv.minSize = .zero
        tv.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        tv.isVerticallyResizable = true
        tv.isHorizontallyResizable = false
        tv.autoresizingMask = [.width]
        tv.textContainer?.containerSize = NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude)
        tv.textContainer?.widthTracksTextView = true
        scroll.documentView = tv

        tv.controller = controller
        controller.textView = tv
        tv.onFiles = onFiles
        tv.onPicture = onPicture
        tv.delegate = context.coordinator
        tv.isRichText = !plain
        tv.importsGraphics = false
        tv.allowsUndo = true
        tv.drawsBackground = false
        tv.usesAdaptiveColorMappingForDarkAppearance = true
        tv.isAutomaticLinkDetectionEnabled = true
        tv.isAutomaticQuoteSubstitutionEnabled = false
        tv.isContinuousSpellCheckingEnabled = true
        tv.textContainerInset = NSSize(width: 6, height: 8)
        tv.typingAttributes = RichTextController.baseAttributes
        tv.linkTextAttributes = [.foregroundColor: NSColor.linkColor, .underlineStyle: NSUnderlineStyle.single.rawValue,
                                 .cursor: NSCursor.pointingHand]
        context.coordinator.load(into: tv, text: text, rich: rich)
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let tv = scroll.documentView as? NSTextView else { return }
        if let p = tv as? PilotTextView { p.onFiles = onFiles; p.onPicture = onPicture }
        // Only when the text was replaced from outside (a saved draft taking over, a template…).
        if tv.string != text { context.coordinator.load(into: tv, text: text, rich: rich) }
        // (Plain: the compose window strips the formatting first, when you switch; this keeps pasting plain too.)
        if tv.isRichText == plain { tv.isRichText = !plain }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: RichTextEditor
        private var loading = false
        init(_ p: RichTextEditor) { parent = p }

        func load(into tv: NSTextView, text: String, rich: Data?) {
            loading = true
            defer { loading = false }
            let content: NSAttributedString
            if let rich, let a = NSAttributedString(rtf: rich, documentAttributes: nil), a.string == text {
                content = a
            } else {
                content = NSAttributedString(string: text, attributes: RichTextController.baseAttributes)
            }
            tv.textStorage?.setAttributedString(content)
            tv.typingAttributes = RichTextController.baseAttributes
        }

        func textDidChange(_ notification: Notification) {
            guard !loading, let tv = notification.object as? NSTextView, let storage = tv.textStorage else { return }
            let plain = tv.string
            let data = RichText.hasFormatting(storage)
                ? storage.rtf(from: NSRange(location: 0, length: storage.length), documentAttributes: [:])
                : nil
            if parent.text != plain { parent.text = plain }
            if parent.rich != data { parent.rich = data }
        }
    }
}

// MARK: - Turning it into an email

@MainActor
enum RichText {
    /// "• " at the start of a line: how many characters the marker takes, or nil.
    static func bulletPrefix(_ line: String) -> Int? {
        line.hasPrefix("• ") ? 2 : nil
    }

    /// "12. " at the start of a line: how many characters the marker takes, or nil.
    static func numberPrefix(_ line: String) -> Int? {
        let digits = line.prefix { $0.isNumber }
        guard !digits.isEmpty, digits.count <= 3 else { return nil }
        let rest = line.dropFirst(digits.count)
        return rest.hasPrefix(". ") ? digits.count + 2 : nil
    }

    /// "example.com" → https://example.com; email addresses become mailto: links.
    static func url(from typed: String) -> URL? {
        let s = typed.trimmingCharacters(in: .whitespaces)
        guard !s.isEmpty, !s.contains(" ") else { return nil }
        if s.contains("@") && !s.contains("/") && !s.lowercased().hasPrefix("mailto:") { return URL(string: "mailto:" + s) }
        if s.contains("://") || s.lowercased().hasPrefix("mailto:") { return URL(string: s) }
        guard s.contains(".") else { return nil }
        return URL(string: "https://" + s)
    }

    /// Whether the text uses any bold, italic, underline or links (lists alone look fine as plain text too,
    /// but they count as well, so they arrive as real lists).
    static func hasFormatting(_ s: NSAttributedString) -> Bool {
        var found = false
        let all = NSRange(location: 0, length: s.length)
        s.enumerateAttributes(in: all) { attrs, _, stop in
            if attrs[.link] != nil || (attrs[.underlineStyle] as? Int ?? 0) != 0 { found = true }
            if let f = attrs[.font] as? NSFont {
                let t = NSFontManager.shared.traits(of: f)
                if t.contains(.boldFontMask) || t.contains(.italicFontMask) { found = true }
            }
            if found { stop.pointee = true }
        }
        if found { return true }
        return s.string.split(separator: "\n").contains { bulletPrefix(String($0)) != nil || numberPrefix(String($0)) != nil }
    }

    static func escape(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }

    /// One line's formatting as HTML: <b>, <i>, <u> and <a href>.
    private static func inlineHTML(_ s: NSAttributedString) -> String {
        var out = ""
        s.enumerateAttributes(in: NSRange(location: 0, length: s.length)) { attrs, r, _ in
            var piece = escape((s.string as NSString).substring(with: r))
            if let f = attrs[.font] as? NSFont {
                let t = NSFontManager.shared.traits(of: f)
                if t.contains(.italicFontMask) { piece = "<i>\(piece)</i>" }
                if t.contains(.boldFontMask) { piece = "<b>\(piece)</b>" }
            }
            if (attrs[.underlineStyle] as? Int ?? 0) != 0 && attrs[.link] == nil { piece = "<u>\(piece)</u>" }
            let link = (attrs[.link] as? URL)?.absoluteString ?? (attrs[.link] as? String)
            if let link { piece = "<a href=\"\(escape(link))\">\(piece)</a>" }
            out += piece
        }
        return out
    }

    /// The message as HTML: lines, bulleted and numbered lists, and the inline formatting.
    static func html(_ s: NSAttributedString) -> String {
        let ns = s.string as NSString
        var out = ""
        var openList: String?            // "ul" or "ol" while inside one
        var lineStart = 0
        func close() { if let l = openList { out += "</\(l)>"; openList = nil } }

        while lineStart <= ns.length {
            let lineEnd: Int = {
                let r = ns.range(of: "\n", range: NSRange(location: lineStart, length: ns.length - lineStart))
                return r.location == NSNotFound ? ns.length : r.location
            }()
            let lineRange = NSRange(location: lineStart, length: lineEnd - lineStart)
            let line = ns.substring(with: lineRange)
            let marker: (tag: String, length: Int)? = bulletPrefix(line).map { ("ul", $0) } ?? numberPrefix(line).map { ("ol", $0) }
            if let m = marker {
                let tag = m.tag, n = m.length
                if openList != tag { close(); out += "<\(tag) style=\"margin:4px 0;padding-left:24px\">"; openList = tag }
                let content = s.attributedSubstring(from: NSRange(location: lineRange.location + n, length: lineRange.length - n))
                out += "<li>\(inlineHTML(content))</li>"
            } else {
                close()
                let content = s.attributedSubstring(from: lineRange)
                out += content.length == 0 ? "<br>" : inlineHTML(content) + "<br>"
            }
            if lineEnd >= ns.length { break }
            lineStart = lineEnd + 1
        }
        close()
        // A trailing line break adds nothing useful.
        while out.hasSuffix("<br>") { out.removeLast(4) }
        return out
    }

    /// Plain text (signatures, quoted mail) as HTML, keeping its line breaks.
    static func plainHTML(_ text: String) -> String {
        escape(text).replacingOccurrences(of: "\n", with: "<br>")
    }

    /// A quoted message ("> " lines) as an email-style quote block.
    static func quoteHTML(_ quote: String) -> String {
        var lines = quote.components(separatedBy: "\n")
        var intro = ""
        if let first = lines.first, !first.hasPrefix(">") { intro = plainHTML(first) + "<br>"; lines.removeFirst() }
        if !lines.isEmpty, lines.allSatisfy({ $0.hasPrefix(">") || $0.isEmpty }) {
            let inner = lines.map { l -> String in
                var t = l
                if t.hasPrefix("> ") { t.removeFirst(2) } else if t.hasPrefix(">") { t.removeFirst() }
                return t
            }.joined(separator: "\n")
            return intro + "<blockquote style=\"margin:0 0 0 .8ex;border-left:2px solid #ccc;padding-left:1ex;color:#555\">\(plainHTML(inner))</blockquote>"
        }
        return intro + plainHTML(lines.joined(separator: "\n"))   // a forwarded message
    }
}

/// A Markdown editor with live preview for the compose window.
struct MarkdownEditor: NSViewRepresentable {
    @Binding var text: String
    var onFiles: (([URL]) -> Void)? = nil
    var onPicture: ((Data) -> Void)? = nil

    func makeCoordinator() -> MarkdownCoordinator { MarkdownCoordinator(self) }

    func makeNSView(context: Context) -> NSSplitView {
        let splitView = NSSplitView()
        splitView.isVertical = true
        splitView.dividerStyle = .thin
        splitView.autoresizingMask = [.width, .height]

        // Editor pane (top)
        let editorScroll = NSScrollView()
        editorScroll.drawsBackground = false
        editorScroll.hasVerticalScroller = true
        editorScroll.autohidesScrollers = true
        editorScroll.borderType = .noBorder

        let editorView = PilotTextView(frame: .zero)
        editorView.minSize = .zero
        editorView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        editorView.isVerticallyResizable = true
        editorView.isHorizontallyResizable = false
        editorView.autoresizingMask = [.width]
        editorView.textContainer?.containerSize = NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude)
        editorView.textContainer?.widthTracksTextView = true
        editorScroll.documentView = editorView

        editorView.onFiles = onFiles
        editorView.onPicture = onPicture
        editorView.delegate = context.coordinator
        editorView.isRichText = false
        editorView.importsGraphics = false
        editorView.allowsUndo = true
        editorView.drawsBackground = false
        editorView.usesAdaptiveColorMappingForDarkAppearance = true
        editorView.isAutomaticLinkDetectionEnabled = false
        editorView.isAutomaticQuoteSubstitutionEnabled = false
        editorView.isContinuousSpellCheckingEnabled = true
        editorView.textContainerInset = NSSize(width: 6, height: 8)
        editorView.font = NSFont.monospacedSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        editorView.typingAttributes = [.font: editorView.font!, .foregroundColor: NSColor.textColor]

        context.coordinator.editorView = editorView

        // Preview pane (bottom)
        let previewScroll = NSScrollView()
        previewScroll.drawsBackground = false
        previewScroll.hasVerticalScroller = true
        previewScroll.autohidesScrollers = true
        previewScroll.borderType = .noBorder

        let previewView = MarkdownPreviewView(frame: .zero)
        previewView.minSize = .zero
        previewView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        previewView.isVerticallyResizable = true
        previewView.isHorizontallyResizable = false
        previewView.autoresizingMask = [.width]
        previewView.textContainer?.containerSize = NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude)
        previewView.textContainer?.widthTracksTextView = true
        previewScroll.documentView = previewView

        previewView.isEditable = false
        previewView.isSelectable = true
        previewView.drawsBackground = false
        previewView.textContainerInset = NSSize(width: 6, height: 8)

        context.coordinator.previewView = previewView

        splitView.addArrangedSubview(editorScroll)
        splitView.addArrangedSubview(previewScroll)
        splitView.setPosition(splitView.frame.height / 2, ofDividerAt: 0)

        context.coordinator.load(text: text)
        return splitView
    }

    func updateNSView(_ splitView: NSSplitView, context: Context) {
        context.coordinator.parent = self
        // Update editor if text changed externally
        if let scrollView = splitView.arrangedSubviews.first as? NSScrollView,
           let editor = scrollView.documentView as? NSTextView {
            if editor.string != text {
                context.coordinator.load(text: text)
            }
        }
    }

    @MainActor
    final class MarkdownCoordinator: NSObject, NSTextViewDelegate {
        var parent: MarkdownEditor
        var editorView: NSTextView?
        var previewView: NSTextView?
        private var loading = false

        init(_ p: MarkdownEditor) { parent = p }

        func load(text: String) {
            loading = true
            defer { loading = false }
            editorView?.string = text
            updatePreview(text)
        }

        func textDidChange(_ notification: Notification) {
            guard !loading, let tv = notification.object as? NSTextView else { return }
            let newText = tv.string
            if parent.text != newText { parent.text = newText }
            updatePreview(newText)
        }

        private func updatePreview(_ markdown: String) {
            guard let preview = previewView else { return }
            // Parse Markdown to HTML on background thread
            Task.detached(priority: .userInitiated) {
                let html = MarkdownRenderer.html(from: markdown)
                guard let data = html.data(using: .utf8) else {
                    await MainActor.run { preview.string = markdown }
                    return
                }
                // Create attributed string on main actor to avoid Sendable issues with NSAttributedString
                await MainActor.run {
                    let attributed = try? NSAttributedString(
                        data: data,
                        options: [.documentType: NSAttributedString.DocumentType.html,
                                  .characterEncoding: String.Encoding.utf8.rawValue],
                        documentAttributes: nil
                    )
                    if let attributed {
                        let mutable = NSMutableAttributedString(attributedString: attributed)
                        let range = NSRange(location: 0, length: mutable.length)
                        mutable.addAttribute(.font, value: NSFont.systemFont(ofSize: NSFont.systemFontSize), range: range)
                        mutable.addAttribute(.foregroundColor, value: NSColor.textColor, range: range)
                        preview.textStorage?.setAttributedString(mutable)
                    } else {
                        preview.string = markdown
                    }
                }
            }
        }
    }
}

/// Preview view for Markdown rendering
private final class MarkdownPreviewView: NSTextView {
    override var acceptsFirstResponder: Bool { false }
}

/// The bar of formatting buttons above the message.
struct FormattingBar: View {
    let controller: RichTextController
    @State private var linkOpen = false
    @State private var address = ""
    @State private var words = ""
    @State private var hadLink = false

    var body: some View {
        HStack(spacing: 2) {
            button("bold", "Bold (⌘B)") { controller.toggle(.boldFontMask) }
            button("italic", "Italic (⌘I)") { controller.toggle(.italicFontMask) }
            button("underline", "Underline (⌘U)") { controller.toggleUnderline() }
            Divider().frame(height: 16).padding(.horizontal, 4)
            button("list.bullet", "Bulleted list") { controller.toggleList(.bullets) }
            button("list.number", "Numbered list") { controller.toggleList(.numbers) }
            Divider().frame(height: 16).padding(.horizontal, 4)
            button("link", "Add a link (select some words first, or just add the address)") {
                words = controller.selectedText
                let existing = controller.selectedLink
                hadLink = existing != nil
                address = existing ?? ""
                linkOpen = true
            }
            .popover(isPresented: $linkOpen, arrowEdge: .bottom) { linkForm }
            button("textformat.slash", "Clear formatting (the selection, or everything)") { controller.clearFormatting() }
            Spacer()
        }
        .padding(.horizontal, 8).padding(.vertical, 3)
    }

    private func button(_ symbol: String, _ tip: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .frame(width: 24, height: 20)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .focusable(false)                      // keeps the cursor in the message
        .help(tip)
    }

    private var linkForm: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(hadLink ? "Edit link" : "Add a link").font(.headline)
            TextField("Address, e.g. example.com", text: $address)
                .textFieldStyle(.roundedBorder)
                .frame(width: 280)
                .onSubmit(apply)
            if controller.selectedText.isEmpty {
                TextField("Words to show (optional)", text: $words)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 280)
                    .onSubmit(apply)
            } else {
                Text("Links: “\(controller.selectedText)”").font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            HStack {
                if hadLink {
                    Button("Remove link", role: .destructive) { controller.removeLink(); linkOpen = false }
                }
                Spacer()
                Button("Cancel") { linkOpen = false }.keyboardShortcut(.cancelAction)
                Button(hadLink ? "Update" : "Add", action: apply)
                    .keyboardShortcut(.defaultAction)
                    .disabled(RichText.url(from: address) == nil)
            }
        }
        .padding(14)
    }

    private func apply() {
        guard RichText.url(from: address) != nil else { return }
        controller.setLink(address, words: words)
        linkOpen = false
    }
}
