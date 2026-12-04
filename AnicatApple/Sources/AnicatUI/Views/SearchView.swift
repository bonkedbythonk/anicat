import SwiftUI
import AnicatCoreKit

public struct SearchView: View {
    @Binding public var searchText: String
    public let results: [MediaCard.Item]
    public let discoverItems: [MediaCard.Item]
    public let isLoading: Bool
    public let namespace: Namespace.ID?
    // Which card (if any) is the poster-morph source, as "<shelfKey>:<id>" —
    // "search-discover:<id>" or "search-results:<id>". Both grids can be
    // relevant at once, so a bare id isn't enough to say which one a tap
    // came from — see `AppModel.openingDetailSourceKey`.
    public let openingSourceKey: String?
    /// Query, the AniList media type ("ANIME"/"MANGA"/"NOVEL"), and the
    /// active filters — the search view owns filter state since it's the
    /// only screen that exposes it, and hands the resolved value up rather
    /// than making the caller peek at private @State.
    public let onSearchCommit: (String, String, SearchFilters) -> Void
    // 2nd arg is the poster-morph source key ("search-discover:<id>" or
    // "search-results:<id>") — this view knows which grid the tap came
    // from, the caller doesn't.
    public let onSelectMedia: (MediaCard.Item, String) -> Void
    /// Both take the currently toggled media type ("ANIME"/"MANGA"/"NOVEL")
    /// — Discover used to always show the Home page's fixed, anime-only
    /// trending shelf regardless of this screen's own toggle, which is why
    /// switching it while browsing (no typed query, no filter) visibly did
    /// nothing.
    public let onLoadDiscover: (String) -> Void
    public let onShuffle: (String) -> Void
    public var hasMorePages: Bool = true
    public var isLoadingMore: Bool = false
    public var onLoadMore: (String, String, SearchFilters) -> Void = { _, _, _ in }
    public var hasMoreDiscoverPages: Bool = true
    public var isLoadingMoreDiscover: Bool = false
    public var onLoadMoreDiscover: (String) -> Void = { _ in }
    /// `AppModel.isSectionCovered`.
    public var isCovered: Bool = false
    /// Return on a request ("something like Frieren but darker") hands the
    /// text here instead of searching for it.
    public var onAsk: (String) -> Void = { _ in }
    /// `AppModel.seasonalItems`: the current AniList season, drawn as the
    /// shelf under the season words. Empty leaves the shelf out and makes
    /// the current season a word like the others.
    public var seasonalItems: [MediaCard.Item] = []
    /// `AppModel.isAniListDown`. Replaces the empty or loading state with a
    /// plain sentence and a retry; what is already on screen stays, dimmed.
    public var isAniListDown: Bool = false

    @State private var searchType: String = "ANIME"

    // Filters. Empty string means "Any" / no filter — kept as String state
    // (rather than optionals) because SumiFilterDropdown binds to a plain
    // String, and every value here maps straight onto an AniList enum or a
    // literal year/score the backend already validates.
    @State private var genreFilter: String = ""
    @State private var yearFilter: String = ""
    @State private var seasonFilter: String = ""
    @State private var formatFilter: String = ""
    @State private var minScoreFilter: String = ""
    @State private var statusFilter: String = ""
    @State private var sortFilter: String = ""
    @State private var countryFilter: String = ""

    // Keyboard navigation over whichever grid is showing. `nil` means the
    // caret is in the field; Down from there lands on the first card, Up
    // from the first row goes back. Column count comes from the measured
    // grid width, since an adaptive LazyVGrid never says how many it made.
    @State private var keyboardIndex: Int?
    @State private var pageWidth: CGFloat = 0
    @FocusState private var searchFocused: Bool

    public init(
        searchText: Binding<String>,
        results: [MediaCard.Item],
        discoverItems: [MediaCard.Item] = [],
        isLoading: Bool = false,
        namespace: Namespace.ID? = nil,
        openingSourceKey: String? = nil,
        onSearchCommit: @escaping (String, String, SearchFilters) -> Void = { _, _, _ in },
        onSelectMedia: @escaping (MediaCard.Item, String) -> Void = { _, _ in },
        onLoadDiscover: @escaping (String) -> Void = { _ in },
        onShuffle: @escaping (String) -> Void = { _ in },
        hasMorePages: Bool = true,
        isLoadingMore: Bool = false,
        onLoadMore: @escaping (String, String, SearchFilters) -> Void = { _, _, _ in },
        hasMoreDiscoverPages: Bool = true,
        isLoadingMoreDiscover: Bool = false,
        onLoadMoreDiscover: @escaping (String) -> Void = { _ in },
        isCovered: Bool = false,
        onAsk: @escaping (String) -> Void = { _ in },
        seasonalItems: [MediaCard.Item] = [],
        isAniListDown: Bool = false
    ) {
        self._searchText = searchText
        self.results = results
        self.discoverItems = discoverItems
        self.isLoading = isLoading
        self.namespace = namespace
        self.openingSourceKey = openingSourceKey
        self.onSearchCommit = onSearchCommit
        self.onSelectMedia = onSelectMedia
        self.onLoadDiscover = onLoadDiscover
        self.onShuffle = onShuffle
        self.hasMoreDiscoverPages = hasMoreDiscoverPages
        self.isLoadingMoreDiscover = isLoadingMoreDiscover
        self.onLoadMoreDiscover = onLoadMoreDiscover
        self.hasMorePages = hasMorePages
        self.isLoadingMore = isLoadingMore
        self.onLoadMore = onLoadMore
        self.isCovered = isCovered
        self.onAsk = onAsk
        self.seasonalItems = seasonalItems
        self.isAniListDown = isAniListDown
    }

    /// Titles to complete the query with, from the results already on screen
    /// (the engine corrects a misspelling before they arrive). Gone once the
    /// field holds one of them exactly, so picking one closes the list.
    private var suggestions: [String] {
        let typed = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !typed.isEmpty else { return [] }
        let titles = results.map(\.title)
        guard !titles.contains(where: { $0.lowercased() == typed }) else { return [] }
        var seen = Set<String>()
        return titles.filter { seen.insert($0.lowercased()).inserted }.prefix(5).map { $0 }
    }

    private var searchPlaceholder: String {
        switch searchType {
        case "MANGA": return "Search manga, authors, genres…"
        case "NOVEL": return "Search light novels, authors, genres…"
        // Where Ask works the field itself says so: nothing else tells a viewer
        // that a sentence is welcome here.
        default: return AskSearch.isAvailable ? "Search anime, or describe what you want…" : "Title or studio. Try genre:romance year:2024"
        }
    }

    /// The browse layout: nothing typed and no filter the query uses. A
    /// filter alone runs a real search via `commitSearch`; showing trending
    /// under a picked genre read as the genre silently doing nothing.
    private var isBrowsing: Bool {
        searchText.isEmpty && !hasActiveFilters
    }

    /// The current AniList season and the three before it, as
    /// ("<SEASON>-<year>", "Autumn 2026"). From `currentAniListSeason`, so
    /// December is next year's Winter here as on the home shelf.
    private static var recentSeasons: [(key: String, label: String)] {
        let order = ["WINTER", "SPRING", "SUMMER", "FALL"]
        let words = ["WINTER": "Winter", "SPRING": "Spring", "SUMMER": "Summer", "FALL": "Autumn"]
        let now = AppModel.currentAniListSeason()
        var index = order.firstIndex(of: now.season) ?? 0
        var year = now.year
        var out: [(key: String, label: String)] = []
        for _ in 0..<4 {
            out.append(("\(order[index])-\(year)", "\(words[order[index]] ?? "") \(year)"))
            if index == 0 { index = order.count - 1; year -= 1 } else { index -= 1 }
        }
        return out
    }

    private func pickSeason(_ key: String) {
        let parts = key.split(separator: "-")
        guard parts.count == 2 else { return }
        seasonFilter = String(parts[0])
        yearFilter = String(parts[1])
    }

    /// The genre tiles: sentence-case words over the AniList values, which
    /// are exact strings ("Slice of Life", "Sci-Fi"), so the label is never
    /// what gets sent.
    private static let genreTiles: [(value: String, label: String)] = [
        ("Action", "Action"), ("Romance", "Romance"), ("Slice of Life", "Slice of life"),
        ("Fantasy", "Fantasy"), ("Mystery", "Mystery"), ("Comedy", "Comedy"),
        ("Sci-Fi", "Sci-fi"), ("Sports", "Sports"), ("Drama", "Drama"),
        ("Psychological", "Psychological"), ("Horror", "Horror"), ("Music", "Music")
    ]

    private var resultsHeading: String {
        switch searchType {
        case "MANGA": return "Manga"
        case "NOVEL": return "Light novels"
        default: return "Anime"
        }
    }

    /// Moves `genre:`, `year:` and `format:` words out of the query into the
    /// dropdowns, which stay the one place a filter lives (Clear filters
    /// resets them). Left in the query they would reach AniList as search
    /// text, which matches titles, not filters.
    /// A word whose value is not an option stays in the query untouched.
    private func absorbTokens() {
        let normalize: (String) -> String = {
            $0.lowercased().replacingOccurrences(of: "-", with: " ").replacingOccurrences(of: "_", with: " ")
        }
        func match(_ raw: String, _ options: [(value: String, label: String)]) -> String? {
            let wanted = normalize(raw)
            return options.first { !$0.value.isEmpty && (normalize($0.value) == wanted || normalize($0.label) == wanted) }?.value
        }
        var kept: [Substring] = []
        var changed = false
        for word in searchText.split(separator: " ", omittingEmptySubsequences: true) {
            let pair = word.split(separator: ":", maxSplits: 1)
            guard pair.count == 2 else { kept.append(word); continue }
            let value = String(pair[1])
            switch pair[0].lowercased() {
            case "genre":
                if let hit = match(value, Self.genreOptions) { genreFilter = hit; changed = true; continue }
            case "year":
                if let hit = match(value, Self.yearOptions) { yearFilter = hit; changed = true; continue }
            case "format":
                if let options = formatOptions, let hit = match(value, options) { formatFilter = hit; changed = true; continue }
            default: break
            }
            kept.append(word)
        }
        if changed { searchText = kept.joined(separator: " ") }
    }

    private static let genreOptions: [(value: String, label: String)] = [
        ("", "Any"), ("Action", "Action"), ("Adventure", "Adventure"), ("Comedy", "Comedy"),
        ("Drama", "Drama"), ("Ecchi", "Ecchi"), ("Fantasy", "Fantasy"), ("Horror", "Horror"),
        ("Mahou Shoujo", "Mahou Shoujo"), ("Mecha", "Mecha"), ("Music", "Music"), ("Mystery", "Mystery"),
        ("Psychological", "Psychological"), ("Romance", "Romance"), ("Sci-Fi", "Sci-Fi"),
        ("Slice of Life", "Slice of Life"), ("Sports", "Sports"), ("Supernatural", "Supernatural"),
        ("Thriller", "Thriller")
    ]

    private static var yearOptions: [(value: String, label: String)] {
        // Next year too: in December the current season is next year's
        // Winter, and a year outside this list shows "Any" in the dropdown
        // while the query filters by it.
        let currentYear = Calendar.current.component(.year, from: Date())
        return [("", "Any")] + (1970...(currentYear + 1)).reversed().map { (String($0), String($0)) }
    }

    private static let seasonOptions: [(value: String, label: String)] = [
        ("", "Any"), ("WINTER", "Winter"), ("SPRING", "Spring"), ("SUMMER", "Summer"), ("FALL", "Fall")
    ]

    private static let animeFormatOptions: [(value: String, label: String)] = [
        ("", "Any"), ("TV", "TV"), ("TV_SHORT", "TV Short"), ("MOVIE", "Movie"),
        ("SPECIAL", "Special"), ("OVA", "OVA"), ("ONA", "ONA"), ("MUSIC", "Music")
    ]

    private static let mangaFormatOptions: [(value: String, label: String)] = [
        ("", "Any"), ("MANGA", "Manga"), ("NOVEL", "Novel"), ("ONE_SHOT", "One Shot")
    ]

    /// `nil` hides the dropdown: the Novels mode *is* `type: MANGA, format:
    /// [NOVEL]`, and the engine refuses to let a filter overwrite that, so a
    /// format picker there would be a control whose every setting is ignored.
    private var formatOptions: [(value: String, label: String)]? {
        switch searchType {
        case "NOVEL": return nil
        case "MANGA": return Self.mangaFormatOptions
        default: return Self.animeFormatOptions
        }
    }

    /// The format actually sent. `formatFilter` survives a media-type toggle,
    /// and "TV" under Manga is not a filter AniList can honour — the dropdown
    /// already falls back to showing "Any" for a value outside its own option
    /// list, so what is displayed and what is searched agree here.
    private var effectiveFormat: String {
        guard let options = formatOptions, options.contains(where: { $0.value == formatFilter }) else { return "" }
        return formatFilter
    }

    /// AniList's `countryOfOrigin`. Manga, manhwa and manhua are the same
    /// `MANGA` format there, told apart only by country, so under Manga the
    /// options carry the names readers know them by.
    nonisolated static func countryOptions(for type: String) -> [(value: String, label: String)] {
        type == "MANGA"
            ? [("", "Any"), ("JP", "Manga (Japan)"), ("KR", "Manhwa (Korea)"), ("CN", "Manhua (China)")]
            : [("", "Any"), ("JP", "Japan"), ("KR", "Korea"), ("CN", "China")]
    }

    private static let scoreOptions: [(value: String, label: String)] = [
        ("", "Any"), ("90", "90+"), ("80", "80+"), ("70", "70+"), ("60", "60+"), ("50", "50+")
    ]

    private static let statusOptions: [(value: String, label: String)] = [
        ("", "Any"), ("RELEASING", "Releasing"), ("FINISHED", "Finished"),
        ("NOT_YET_RELEASED", "Not Yet Released"), ("HIATUS", "Hiatus"), ("CANCELLED", "Cancelled")
    ]

    private static let sortOptions: [(value: String, label: String)] = [
        ("", "Popularity"), ("SCORE_DESC", "Score"), ("TRENDING_DESC", "Trending"),
        ("START_DATE_DESC", "Newest"), ("TITLE_ROMAJI", "Title A-Z")
    ]

    /// Whether the Season dropdown is offered at all. AniList populates
    /// `Media.season` for anime and leaves it null on very nearly every manga
    /// and light novel, so a season picker there filters everything away.
    private var showsSeasonFilter: Bool { searchType == "ANIME" }

    /// The season actually sent. The engine drops `season` when no `year`
    /// came with it, so "Winter" on its own ran a plain unfiltered browse
    /// while the dropdown, the Clear button and the hidden Discover shelf all
    /// claimed the page was filtered.
    private var effectiveSeason: String {
        guard showsSeasonFilter, !yearFilter.isEmpty else { return "" }
        return seasonFilter
    }

    /// The Season dropdown holds a value the query cannot use yet.
    private var showsSeasonYearHint: Bool {
        showsSeasonFilter && !seasonFilter.isEmpty && yearFilter.isEmpty
    }

    private var activeFilters: SearchFilters {
        SearchFilters(
            genre: genreFilter.isEmpty ? nil : genreFilter,
            year: Int32(yearFilter),
            season: effectiveSeason.isEmpty ? nil : effectiveSeason,
            format: effectiveFormat.isEmpty ? nil : effectiveFormat,
            minScore: Int32(minScoreFilter),
            status: statusFilter.isEmpty ? nil : statusFilter,
            sort: sortFilter.isEmpty ? nil : sortFilter,
            country: countryFilter.isEmpty ? nil : countryFilter
        )
    }

    private var hasActiveFilters: Bool {
        !genreFilter.isEmpty || !yearFilter.isEmpty || !effectiveSeason.isEmpty || !effectiveFormat.isEmpty
            || !minScoreFilter.isEmpty || !statusFilter.isEmpty || !sortFilter.isEmpty || !countryFilter.isEmpty
    }

    /// What "Clear filters" is for, which is not the same question as
    /// `hasActiveFilters`: a season with no year changes no query, so gating
    /// the button on that predicate left the one dropdown that can strand
    /// itself with no button to reset it.
    private var hasAnyFilterSet: Bool {
        hasActiveFilters || showsSeasonYearHint
    }

    /// The grid the arrows walk: results when a search has run, Discover
    /// otherwise, which is also what the eye is on.
    private var keyboardItems: [MediaCard.Item] {
        results.isEmpty ? discoverItems : results
    }

    /// Same arithmetic as the grid's `.adaptive(minimum: 165)` with 20pt
    /// gaps: how many 165pt columns plus gaps fit the measured width.
    private var keyboardColumns: Int {
        // The page column (`SumiContentWidth`) inset 40pt each side, the
        // same frames the grids sit in.
        let gridWidth = SumiContentWidth.forAvailable(pageWidth) - 80
        return max(1, Int((gridWidth + 20) / (165 + 20)))
    }

    private func moveKeyboard(by delta: Int) -> KeyPress.Result {
        let items = keyboardItems
        guard !items.isEmpty else { return .ignored }
        let next: Int
        if let current = keyboardIndex {
            next = current + delta
        } else if delta > 0 {
            next = 0
        } else {
            return .ignored
        }
        if next < 0 {
            // Up past the first row: back to the query text.
            keyboardIndex = nil
            return .handled
        }
        keyboardIndex = min(next, items.count - 1)
        return .handled
    }

    private func openKeyboardItem(at index: Int) {
        let item = keyboardItems[index]
        let key = results.isEmpty ? "search-discover:\(item.id)" : "search-results:\(item.id)"
        onSelectMedia(item, key)
    }

    /// A request, with the model there to take it. Typing one must not search
    /// for the sentence word by word, and Return asks it.
    private var isRequest: Bool {
        searchType == "ANIME" && !hasActiveFilters && AskSearch.looksLikeRequest(searchText) && AskSearch.isAvailable
    }

    /// A few words that found no title. "a cozy romance with magic" does not
    /// open with a request word, so it is searched like a title and the page said
    /// "No titles found" with the model one Return away and nothing saying so.
    private var asksInstead: Bool { canAsk && !isLoading && results.isEmpty }

    /// Enough words to be a description, with the model there to read it.
    private var canAsk: Bool {
        searchType == "ANIME" && !hasActiveFilters
            && searchText.split(whereSeparator: \.isWhitespace).count >= 3 && AskSearch.isAvailable
    }

    private func commitSearch() {
        absorbTokens()
        let trimmed = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        // A blank query with a filter set is a legitimate browse ("show me
        // Action anime"), not a no-op — AniList's `Page.media` accepts a
        // null `search` and just returns a filtered, popularity-sorted list.
        // Requiring text here is what made picking a genre alone do nothing.
        guard !trimmed.isEmpty || hasActiveFilters else { return }
        onSearchCommit(trimmed, searchType, activeFilters)
    }

    private func loadMore() {
        guard hasMorePages, !isLoadingMore else { return }
        let trimmed = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty || hasActiveFilters else { return }
        onLoadMore(trimmed, searchType, activeFilters)
    }

    public var body: some View {
        // The page's own width is the one number the arrow keys need (see
        // `keyboardColumns`); a preference bubbled up from the grid arrived
        // as 0 and every Down stepped one card instead of one row.
        GeometryReader { page in
        ScrollViewReader { proxy in
        ScrollView(.vertical, showsIndicators: true) {
            VStack(alignment: .leading, spacing: 24) {
                SumiCascade {
                    // Header & Search Input
                    VStack(alignment: .leading, spacing: 12) {
                        SumiPageHeader(title: "Discover") {
                            HStack(spacing: 12) {
                                SumiSegmentedControl(
                                    options: [("ANIME", "Anime"), ("MANGA", "Manga"), ("NOVEL", "Novels")],
                                    selection: $searchType
                                )
                                SumiOutlineButton("Shuffle", systemImage: "shuffle", action: { onShuffle(searchType) })
                            }
                        }

                        HStack(spacing: 12) {
                            Image(anicat: "magnifyingglass")
                                .font(.system(size: 16))
                                .foregroundColor(SumiTheme.muted)

                            TextField(searchPlaceholder, text: $searchText)
                                .textFieldStyle(.plain)
                                .font(.system(size: 15))
                                .foregroundColor(SumiTheme.foreground)
                                .focused($searchFocused)
                                .onSubmit {
                                    if let index = keyboardIndex, keyboardItems.indices.contains(index) {
                                        openKeyboardItem(at: index)
                                    } else if isRequest || asksInstead {
                                        onAsk(searchText.trimmingCharacters(in: .whitespacesAndNewlines))
                                    } else {
                                        commitSearch()
                                    }
                                }
                                .onKeyPress(.downArrow) { moveKeyboard(by: keyboardColumns) }
                                .onKeyPress(.upArrow) { moveKeyboard(by: -keyboardColumns) }
                                // Left and right only once a card is chosen, so
                                // the caret still moves through the query text.
                                .onKeyPress(.rightArrow) { keyboardIndex == nil ? .ignored : moveKeyboard(by: 1) }
                                .onKeyPress(.leftArrow) { keyboardIndex == nil ? .ignored : moveKeyboard(by: -1) }
                                .onChange(of: searchText) { _, _ in keyboardIndex = nil }

                            if !searchText.isEmpty {
                                Button(action: { searchText = "" }) {
                                    Image(anicat: "xmark.circle.fill")
                                        .foregroundColor(SumiTheme.muted)
                                        .padding(4)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.sumiPressable)
                                .accessibilityLabel("Clear search")
                            }

                            if isLoading {
                                ProgressView()
                                    .scaleEffect(0.8)
                                    .tint(SumiTheme.indigo)
                            }
                        }
                        // `bg-transparent border border-border rounded-lg`: the
                        // field is a hairline over the page ground, not a filled
                        // surface. Filling it made the one input on the page read
                        // as a card and pulled more weight than the results.
                        .padding(.horizontal, 16)
                        .padding(.vertical, 12)
                        .clipShape(SumiRect(cornerRadius: SumiTheme.radiusLg))
                        .overlay(
                            SumiRect(cornerRadius: SumiTheme.radiusLg)
                                .stroke(SumiTheme.border, lineWidth: 1)
                        )

                        if searchFocused, !suggestions.isEmpty {
                            VStack(alignment: .leading, spacing: 0) {
                                ForEach(suggestions, id: \.self) { title in
                                    Button {
                                        searchText = title
                                    } label: {
                                        Text(title)
                                            .font(.system(size: 14))
                                            .foregroundColor(SumiTheme.foreground)
                                            .lineLimit(1)
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                            .padding(.horizontal, 16)
                                            .padding(.vertical, 8)
                                            .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.sumiPressable)
                                }
                            }
                            .padding(.vertical, 4)
                            .overlay(
                                SumiRect(cornerRadius: SumiTheme.radiusLg)
                                    .stroke(SumiTheme.border, lineWidth: 1)
                            )
                        }

                        // Filter row. Always visible rather than behind a
                        // disclosure toggle — a hidden panel is easy to forget is
                        // holding a filter from an earlier search. It wraps
                        // instead of staying on one line: seven dropdowns showing
                        // their longest labels overran the 1020pt the page's old
                        // 1100pt cap left, and an `HStack` answered
                        // that by pushing Sort and "Clear filters" off the edge.
                        SumiWrapHStack(spacing: 8, lineSpacing: 8) {
                            SumiFilterDropdown(label: "Sort", options: Self.sortOptions, selected: $sortFilter)
                            SumiFilterDropdown(label: "Year", options: Self.yearOptions, selected: $yearFilter)
                            SumiFilterDropdown(label: "Status", options: Self.statusOptions, selected: $statusFilter)
                            SumiFilterDropdown(label: "Genre", options: Self.genreOptions, selected: $genreFilter)
                            if showsSeasonFilter {
                                SumiFilterDropdown(label: "Season", options: Self.seasonOptions, selected: $seasonFilter)
                            }
                            if let formatOptions {
                                SumiFilterDropdown(label: "Format", options: formatOptions, selected: $formatFilter)
                            }
                            SumiFilterDropdown(label: "Origin", options: Self.countryOptions(for: searchType), selected: $countryFilter)
                            SumiFilterDropdown(label: "Score", options: Self.scoreOptions, selected: $minScoreFilter)

                            if hasAnyFilterSet {
                                Button {
                                    withAnimation(.snappy) {
                                        genreFilter = ""
                                        yearFilter = ""
                                        seasonFilter = ""
                                        formatFilter = ""
                                        minScoreFilter = ""
                                        statusFilter = ""
                                        sortFilter = ""
                                        countryFilter = ""
                                    }
                                } label: {
                                    Text("Clear filters")
                                        .font(.system(size: 12, weight: .medium))
                                        .foregroundColor(SumiTheme.muted)
                                        .padding(.vertical, 4)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.sumiPressable)
                                .transition(.opacity)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .animation(.snappy, value: hasAnyFilterSet)

                        if showsSeasonYearHint {
                            Text("Season needs a year")
                                .font(.system(size: 11))
                                .foregroundColor(SumiTheme.muted)
                        }
                    }
                    .onChange(of: searchType) { _, newType in
                        // `commitSearch()` no-ops on an empty query with no
                        // filter (that's what Discover is for) — Discover needs
                        // its own explicit refresh for the newly toggled type.
                        if searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !hasActiveFilters {
                            onLoadDiscover(newType)
                        } else {
                            commitSearch()
                        }
                    }
                    // One handler on the combined value rather than five on the
                    // individual @State vars — "Clear filters" sets all five at
                    // once, and five separate onChange handlers would each fire
                    // their own redundant search for that single tap.
                    .onChange(of: activeFilters) { _, _ in commitSearch() }
                    // `.task(id:)` cancels the previous debounce automatically
                    // when `searchText` changes again, so only the last keystroke
                    // in a burst actually fires a search. Without this, typing
                    // did nothing until Return was pressed — the only visible
                    // feedback was the (also broken, see SumiFilterDropdown) filter
                    // row, so the whole search page read as unresponsive.
                    .task(id: searchText) {
                        guard !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !isRequest else { return }
                        try? await Task.sleep(nanoseconds: 350_000_000)
                        guard !Task.isCancelled else { return }
                        commitSearch()
                    }
                    .padding(.horizontal, 40)

                    if isAniListDown {
                        outageNotice
                            .padding(.horizontal, 40)
                    }

                    // Browse: seasons, genres, then trending. Each season word
                    // and genre tile writes the same filter state the dropdowns
                    // hold, so the page turns into those results with the
                    // dropdowns showing what was picked.
                    if isBrowsing {
                        VStack(alignment: .leading, spacing: 24) {
                            if showsSeasonFilter {
                                seasonsSection
                            }
                            genresSection
                        }
                        .padding(.horizontal, 40)
                        .opacity(isAniListDown ? 0.55 : 1)

                        if !discoverItems.isEmpty {
                            VStack(alignment: .leading, spacing: 16) {
                                SumiSectionHeader("Trending")
                                    .padding(.horizontal, 40)

                                LazyVGrid(
                                    columns: [GridItem(.adaptive(minimum: 165, maximum: 200), spacing: 20, alignment: .top)],
                                    alignment: .leading,
                                    spacing: 20
                                ) {
                                    ForEach(Array(discoverItems.enumerated()), id: \.element.id) { index, item in
                                        MediaCard(
                                            item: item,
                                            namespace: openingSourceKey == "search-discover:\(item.id)" ? namespace : nil
                                        ) {
                                            onSelectMedia(item, "search-discover:\(item.id)")
                                        }
                                        .equatable()
                                        .searchKeyboardRing(results.isEmpty && keyboardIndex == index)
                                        .id(item.id)
                                        // Same "a few cards early" pattern as the
                                        // results grid below — Discover used to
                                        // just stop at a fixed 24 items with
                                        // nothing more ever loading.
                                        .onAppear {
                                            if index == discoverItems.count - 6 {
                                                guard hasMoreDiscoverPages, !isLoadingMoreDiscover else { return }
                                                onLoadMoreDiscover(searchType)
                                            }
                                        }
                                    }
                                }
                                .padding(.horizontal, 40)
                                .opacity(isLoading ? 0.5 : (isAniListDown ? 0.55 : 1))
                                .animation(.snappy, value: isLoading)

                                if isLoadingMoreDiscover {
                                    ProgressView()
                                        .scaleEffect(0.8)
                                        .tint(SumiTheme.indigo)
                                        .frame(maxWidth: .infinity)
                                        .padding(.vertical, 12)
                                }
                            }
                        } else if isLoading {
                            VStack(alignment: .leading, spacing: 16) {
                                SumiSectionHeader("Trending")
                                    .padding(.horizontal, 40)

                                MediaGridSkeleton(count: 12)
                                    .padding(.horizontal, 40)
                            }
                        }
                    }

                    // Results Count
                    Group {
                        if !results.isEmpty {
                            // One heading for the toggled type: a search covers one
                            // AniList type at a time, so this is the whole grouping
                            // the results carry.
                            HStack(alignment: .firstTextBaseline, spacing: 12) {
                                SumiSectionHeader(resultsHeading, trailing: "\(results.count) results")
                                // Loose matches for a description are still matches, so
                                // the page showed them and never said the model could
                                // read the sentence instead.
                                if canAsk {
                                    SumiOutlineButton("Ask Anicat instead") {
                                        onAsk(searchText.trimmingCharacters(in: .whitespacesAndNewlines))
                                    }
                                }
                            }
                            .padding(.horizontal, 40)

                            // `gap-5` (20pt) both ways, five to six columns wide. The
                            // adaptive range brackets the poster width the shelves on
                            // the home page use so a card is the same size in both.
                            LazyVGrid(
                                columns: [GridItem(.adaptive(minimum: 165, maximum: 200), spacing: 20, alignment: .top)],
                                alignment: .leading,
                                spacing: 20
                            ) {
                                ForEach(Array(results.enumerated()), id: \.element.id) { index, item in
                                    MediaCard(
                                        item: item,
                                        namespace: openingSourceKey == "search-results:\(item.id)" ? namespace : nil
                                    ) {
                                        onSelectMedia(item, "search-results:\(item.id)")
                                    }
                                    .equatable()
                                    .searchKeyboardRing(keyboardIndex == index)
                                    .id(item.id)
                                    // Firing the next page a few cards before the
                                    // true end means the next row is already
                                    // loading by the time the viewer scrolls to
                                    // it, instead of hitting a dead stop and then
                                    // a pop-in once the request lands.
                                    .onAppear {
                                        if index == results.count - 6 {
                                            loadMore()
                                        }
                                    }
                                }
                            }
                            .padding(.horizontal, 40)
                            .opacity(isLoading ? 0.5 : (isAniListDown ? 0.55 : 1))
                            .animation(.snappy, value: isLoading)
                            // The first result's id, and deliberately not the
                            // count: a page appended by `loadMore` leaves the id
                            // alone, so those rows insert immediately instead of
                            // fading in under a viewer who is already scrolling.
                            .animation(.smooth(duration: 0.3), value: results.first?.id ?? -1)

                            if isLoadingMore {
                                ProgressView()
                                    .scaleEffect(0.8)
                                    .tint(SumiTheme.indigo)
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 12)
                            }
                        } else if isLoading {
                            MediaGridSkeleton(count: 12)
                                .padding(.horizontal, 40)
                        } else if isRequest {
                            // "No titles found for" a sentence would be wrong: Return
                            // asks it. Preloading the model here hides its first-call
                            // load while the viewer is still typing.
                            SumiEmptyState(headline: "Press Return to ask", detail: "Anicat will pick from AniList and from what you have watched.")
                                .padding(.horizontal, 40)
                                .task { AskSearch.prewarm() }
                        } else if asksInstead {
                            SumiEmptyState(headline: "No title matches that", detail: "Press Return to ask Anicat to find it instead.")
                                .padding(.horizontal, 40)
                                .task { AskSearch.prewarm() }
                        } else if !isAniListDown, !searchText.isEmpty || hasActiveFilters {
                            SumiEmptyState(headline: searchText.isEmpty ? "No titles found" : "No titles found for \"\(searchText)\"")
                                .padding(.horizontal, 40)
                        }
                    }
                    .animation(.smooth, value: results.isEmpty)
                    .animation(.smooth, value: searchType)
                }
            }
            .padding(.top, 40)
            .padding(.bottom, 32)
            .frame(maxWidth: SumiContentWidth.forAvailable(page.size.width), alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .top)
        }
        .onChange(of: keyboardIndex) { _, index in
            guard let index, keyboardItems.indices.contains(index) else { return }
            withAnimation(.snappy) { proxy.scrollTo(keyboardItems[index].id, anchor: .center) }
        }
        .onChange(of: results.count) { _, _ in keyboardIndex = nil }
        // Asked again a beat after appearing. Written only from `onAppear`
        // the focus did not take when the page was opened from the sidebar:
        // the page is inserted inside the navigation's transaction, before
        // the field is in the window, and the write was dropped. Typing then
        // went to the global letter shortcuts, so "hyouka" jumped back to
        // Up Next on the "h".
        .task {
            searchFocused = true
            try? await Task.sleep(nanoseconds: 80_000_000)
            if !searchFocused { searchFocused = true }
        }
        // Back on the page the caret returns, or typing goes to the global
        // letter shortcuts -- the "hyouka" jump above.
        .onChange(of: isCovered) { _, covered in searchFocused = !covered }
        .onChange(of: page.size.width, initial: true) { _, width in pageWidth = width }
        }
        }
        .sumiGround()
        // `RootView` remounts this view (`.id(currentNavSection)`) on every
        // nav switch, so an unconditional `onAppear` refetched trending —
        // already sitting in `discoverItems` from startup — and flashed the
        // global loading scrim on every visit to Search for no new data.
        .onAppear { if discoverItems.isEmpty { onLoadDiscover(searchType) } }
    }

    /// No quote of AniList's own wording: the model keeps only a flag, and
    /// the same flag rises after three plain network failures, when there
    /// is no AniList message to quote.
    private var outageNotice: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("AniList isn't answering searches right now")
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundColor(SumiTheme.foreground)
            // Only with something below to point at: a retry or a type
            // toggle empties the arrays before fetching.
            Text((isBrowsing ? discoverItems.isEmpty : results.isEmpty)
                 ? "This is usually on AniList's side and clears on its own."
                 : "This is usually on AniList's side and clears on its own. What is below is from the last time it answered.")
                .font(.system(size: 12.5))
                .foregroundColor(SumiTheme.muted)
                .fixedSize(horizontal: false, vertical: true)
            SumiOutlineButton("Try again") {
                if isBrowsing { onLoadDiscover(searchType) } else { commitSearch() }
            }
            .padding(.top, 4)
        }
        .frame(maxWidth: 560, alignment: .leading)
    }

    private var seasonsSection: some View {
        let seasons = Self.recentSeasons
        // With no seasonal shelf to show, nothing is "on": every word,
        // the current season included, then runs that season's search.
        let current = seasonalItems.isEmpty ? "" : (seasons.first?.key ?? "")
        return VStack(alignment: .leading, spacing: 12) {
            SumiSectionHeader("Seasons")
            HStack(spacing: 6) {
                SumiSlashToggle(seasons.map { ($0.key, $0.label) }, selection: current) { key in
                    pickSeason(key)
                }
                Text("/").foregroundColor(SumiTheme.muted.opacity(0.6))
                    .font(.system(size: 12.5))
                yearMenu
            }
            if !seasonalItems.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(alignment: .top, spacing: 20) {
                        // No `.id(item.id)` here: the same show sits in
                        // Trending below, and the arrow keys' `scrollTo`
                        // would land on this copy instead of the grid's.
                        ForEach(Array(seasonalItems.enumerated()), id: \.element.id) { index, item in
                            MediaCard(
                                item: item,
                                namespace: openingSourceKey == "search-seasonal:\(item.id)" ? namespace : nil
                            ) {
                                onSelectMedia(item, "search-seasonal:\(item.id)")
                            }
                            .equatable()
                            .frame(width: 165)
                                .sumiSlideIn(order: index)
                        }
                    }
                    .padding(.vertical, 4)
                }
            }
        }
    }

    /// "Pick a year" as the last word of the season row. One `Text` as the
    /// label: a borderless `Menu` on macOS is an NSPopUpButton, which draws
    /// only the first `Text` it finds.
    private var yearMenu: some View {
        Menu {
            ForEach(Self.yearOptions.dropFirst(), id: \.value) { option in
                Button(option.label) {
                    seasonFilter = ""
                    yearFilter = option.value
                }
            }
        } label: {
            Text("Pick a year")
                .font(.system(size: 12.5))
                .foregroundColor(SumiTheme.muted)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
    }

    private var genresSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            SumiSectionHeader("Genres")
            LazyVGrid(
                columns: [GridItem(.adaptive(minimum: 140), spacing: 12)],
                alignment: .leading,
                spacing: 12
            ) {
                ForEach(Self.genreTiles, id: \.value) { genre in
                    Button {
                        genreFilter = genre.value
                    } label: {
                        Text(genre.label)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundColor(SumiTheme.foreground)
                            .padding(.horizontal, 12)
                            .padding(.bottom, 10)
                            .frame(maxWidth: .infinity, minHeight: 72, alignment: .bottomLeading)
                            .background(SumiTheme.card)
                            .clipShape(SumiRect(cornerRadius: SumiTheme.radiusMd))
                            .overlay(
                                SumiRect(cornerRadius: SumiTheme.radiusMd)
                                    .stroke(SumiTheme.border, lineWidth: 1)
                            )
                            .contentShape(SumiRect(cornerRadius: SumiTheme.radiusMd))
                    }
                    .buttonStyle(.sumiPressable)
                }
            }
        }
    }
}

private extension View {
    /// The keyboard cursor over a card: a 2pt accent ring, drawn outside the
    /// card so it never covers the poster.
    func searchKeyboardRing(_ active: Bool) -> some View {
        overlay(
            SumiRect(cornerRadius: SumiTheme.radiusLg + 3)
                .stroke(SumiTheme.indigo, lineWidth: 2)
                .padding(-4)
                .opacity(active ? 1 : 0)
                .animation(.snappy(duration: 0.2), value: active)
                .allowsHitTesting(false)
        )
    }
}
