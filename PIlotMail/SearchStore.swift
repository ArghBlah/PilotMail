import Foundation

/// Dedicated observable service managing Boolean mail search state, highlighting, and cancellation.
@MainActor
@Observable
final class SearchStore {
    var searchResults: [MailThread]?
    var searchProblem: String?
    var searchText = ""
    /// While a saved search fills in the search box, the tips card stays away.
    @ObservationIgnored var quietSearchText = false
    /// Words from your search, highlighted in the emails found.
    var highlightTerms: [String] = []
    var isSearching = false
    @ObservationIgnored private var searchTask: Task<Void, Never>?

    /// Starts a search, cancelling any search still running.
    func runSearch(services: [(String, MailService)], onError: @escaping @MainActor (String) -> Void) async {
        searchTask?.cancel()
        let task = Task { await performSearch(services: services, onError: onError) }
        searchTask = task
        await task.value
    }

    private func performSearch(services: [(String, MailService)], onError: @escaping @MainActor (String) -> Void) async {
        let text = searchText.trimmingCharacters(in: .whitespaces)
        if !text.isEmpty, let problem = SearchExpr.problem(in: text) {
            searchProblem = problem
            searchResults = []
            highlightTerms = []
            return
        }
        searchProblem = nil
        guard !text.isEmpty, let expr = SearchExpr.parse(text) else {
            searchResults = nil
            highlightTerms = []
            return
        }
        isSearching = true
        defer { isSearching = false }
        let span = PilotPerf.begin("Search"); defer { PilotPerf.end(span) }
        let results: [AccountAnswer<[MailThread]>] = await allAtOnce(services) { job in
            let (email, svc) = job
            let result: Result<[MailThread], Error>
            do { result = .success(try await svc.search(expr, max: 50)) } catch { result = .failure(error) }
            return AccountAnswer(email: email, result: result)
        }
        guard !Task.isCancelled, text == searchText.trimmingCharacters(in: .whitespaces) else { return }
        var out: [MailThread] = []
        for answer in results {
            switch answer.result {
            case .success(let list): out += list
            case .failure(let error): onError("Search in \(answer.email): \(error.localizedDescription)")
            }
        }
        searchResults = out.sorted { $0.date > $1.date }
        highlightTerms = expr.highlightTerms
    }

    func runSaved(_ s: SavedSearch, services: [(String, MailService)], onError: @escaping @MainActor (String) -> Void) async {
        quietSearchText = true
        searchText = s.query
        await runSearch(services: services, onError: onError)
        quietSearchText = false
    }

    func clearSearch() {
        highlightTerms = []
        searchText = ""
        searchResults = nil
        searchProblem = nil
    }
}
