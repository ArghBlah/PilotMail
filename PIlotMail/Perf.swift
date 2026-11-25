import Foundation
import os

// MARK: - Performance markers (4.4)
//
// Marks the slow-ish things the app does (checking mail, a full refresh, a search, opening a folder,
// showing an email) so they show up as labelled bars in Instruments, under "Points of Interest".
// Costs next to nothing when Instruments isn't recording.

enum PilotPerf {
    static let signposter = OSSignposter(subsystem: Bundle.main.bundleIdentifier ?? "PilotMail", category: .pointsOfInterest)

    struct Span {
        let name: StaticString
        let state: OSSignpostIntervalState
    }

    /// Start a bar. Pair it with `end`, usually as `let s = PilotPerf.begin("…"); defer { PilotPerf.end(s) }`.
    static func begin(_ name: StaticString) -> Span {
        Span(name: name, state: signposter.beginInterval(name))
    }

    static func end(_ span: Span) {
        signposter.endInterval(span.name, span.state)
    }
}
