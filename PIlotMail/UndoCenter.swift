import SwiftUI
import AppKit

// MARK: - Mac Undo Center (9.3)
//
// Bridges UndoHistory (UndoCore.swift) to macOS:
// - Registers each reversible action with the key window's NSUndoManager so Edit → Undo (⌘Z) works natively
//   without interfering with text-field typing undo.
// - Logs undo failures to ProblemLog.
// - Provides the floating bottom Undo toast bar and a Recent Actions popover (⌥⌘Z).

@MainActor
enum UndoCenter {
    private static var configured = false

    /// Call once at app startup.
    static func setup() {
        guard !configured else { return }
        configured = true
        UndoHistory.shared.onRecord = { entry in
            registerWithSystemUndo(entry)
        }
        UndoHistory.shared.onError = { msg in
            ProblemLog.shared.note("Undo", msg)
        }
    }

    private static func registerWithSystemUndo(_ entry: UndoHistory.Entry) {
        guard let um = NSApp.keyWindow?.undoManager else { return }
        let entryID = entry.id
        um.registerUndo(withTarget: NSApp) { _ in
            Task { @MainActor in
                if let match = UndoHistory.shared.entries.first(where: { $0.id == entryID }) {
                    await UndoHistory.shared.undo(match)
                }
            }
        }
        um.setActionName(entry.label)
    }
}

/// Floating bottom-center Undo toast with History popover.
struct UndoToastBar: View {
    @State private var showHistory = false
    private var history: UndoHistory { UndoHistory.shared }

    var body: some View {
        if let toast = history.toast {
            HStack(spacing: 12) {
                Image(systemName: "arrow.uturn.backward.circle.fill")
                    .foregroundStyle(.secondary)
                Text(toast.label)
                    .font(.callout)
                    .lineLimit(1)
                Button("Undo") {
                    Task { await history.undo(toast) }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                if history.entries.count > 1 {
                    Button {
                        showHistory.toggle()
                    } label: {
                        Image(systemName: "clock.arrow.circlepath")
                    }
                    .buttonStyle(.borderless)
                    .help("Recent actions (\(history.entries.count))")
                    .popover(isPresented: $showHistory) {
                        UndoHistoryPopover(isPresented: $showHistory)
                    }
                }
                Button {
                    history.dismissToast()
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption)
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .background(.regularMaterial, in: Capsule())
            .overlay(Capsule().strokeBorder(.separator, lineWidth: 0.5))
            .shadow(color: .black.opacity(0.18), radius: 10, y: 4)
            .padding(.bottom, 16)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }
}

struct UndoHistoryPopover: View {
    @Binding var isPresented: Bool
    private var history: UndoHistory { UndoHistory.shared }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Recent Actions")
                    .font(.headline)
                Spacer()
                if !history.entries.isEmpty {
                    Button("Clear") { history.clear(); isPresented = false }
                        .buttonStyle(.borderless)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            if history.entries.isEmpty {
                Text("Nothing to undo yet.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 12)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(history.entries) { entry in
                            HStack(spacing: 8) {
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(entry.label).font(.callout).lineLimit(1)
                                    Text(entry.date, style: .relative).font(.caption2).foregroundStyle(.tertiary)
                                }
                                Spacer()
                                Button("Undo") {
                                    Task { await history.undo(entry) }
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.mini)
                            }
                            .padding(.vertical, 2)
                        }
                    }
                }
                .frame(maxHeight: 280)
            }
        }
        .padding(14)
        .frame(width: 300)
    }
}
