import SwiftUI
import UIKit

// MARK: - iPhone Undo (iPhone 5.2)
//
// Combines UndoHistory (UndoCore.swift) with:
// - Floating bottom Undo toast (auto-hides after 6 seconds)
// - Shake-to-Undo gesture (via UIWindow.motionEnded)
// - Recent Actions list in Settings so older actions can be undone too.

extension Notification.Name {
    static let pilotShakeToUndo = Notification.Name("pilotShakeToUndo")
}

extension UIWindow {
    open override func motionEnded(_ motion: UIEvent.EventSubtype, with event: UIEvent?) {
        super.motionEnded(motion, with: event)
        if motion == .motionShake {
            NotificationCenter.default.post(name: .pilotShakeToUndo, object: nil)
        }
    }
}

struct PhoneUndoToast: View {
    private var history: UndoHistory { UndoHistory.shared }

    var body: some View {
        if let toast = history.toast {
            HStack(spacing: 10) {
                Image(systemName: "arrow.uturn.backward.circle.fill")
                    .foregroundStyle(.secondary)
                Text(toast.label)
                    .font(.subheadline)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Button("Undo") {
                    Task { await history.undo(toast) }
                }
                .font(.subheadline.weight(.semibold))
                Button {
                    history.dismissToast()
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.borderless)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(.regularMaterial, in: Capsule())
            .overlay(Capsule().strokeBorder(.separator, lineWidth: 0.5))
            .shadow(color: .black.opacity(0.15), radius: 8, y: 3)
            .padding(.horizontal, 16)
            .padding(.bottom, 10)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }
}

struct PhoneUndoHistoryView: View {
    private var history: UndoHistory { UndoHistory.shared }

    var body: some View {
        List {
            if history.entries.isEmpty {
                Text("No recent actions to undo. Actions you take while Pilot Mail is open appear here (or shake your iPhone to undo the last one).")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(history.entries) { entry in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(entry.label).font(.subheadline)
                            Text(entry.date, style: .relative).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Undo") {
                            Task { await history.undo(entry) }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
                Section {
                    Button("Clear History", role: .destructive) { history.clear() }
                }
            }
        }
        .navigationTitle("Recent Actions")
    }
}
