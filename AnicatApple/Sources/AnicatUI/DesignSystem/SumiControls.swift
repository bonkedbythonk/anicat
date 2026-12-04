import SwiftUI

/// The shared chrome the views are built from, so a tab bar in the Library and
/// one in Search are the same control rather than two lookalikes that drift.

/// Page heading: a 19pt semibold title over a mono subtitle, with
/// controls pinned to the trailing edge. Every top-level view uses it.
public struct SumiPageHeader<Trailing: View>: View {
    let title: String
    let subtitle: String?
    @ViewBuilder let trailing: () -> Trailing
    @Environment(\.sumiPageScope) private var scope

    public init(title: String, subtitle: String? = nil, @ViewBuilder trailing: @escaping () -> Trailing) {
        self.title = title
        self.subtitle = subtitle
        self.trailing = trailing
    }

    private var isHud: Bool {
        ThemeStore.shared.palette.isCyber || ThemeStore.shared.palette.isEva
    }

    public var body: some View {
        HStack(alignment: .bottom) {
            VStack(alignment: .leading, spacing: 4) {
                // The switch sits on the title's line, not at the foot of
                // the block: there it rode up and down between pages with
                // and without a subtitle as the viewer flicked through them.
                HStack(alignment: .firstTextBaseline, spacing: 24) {
                    Text(title)
                        .font(.sumiHeading(size: 19, weight: .semibold))
                        .tracking(-0.3)
                        .foregroundColor(SumiTheme.foreground)
                        .textCase(isHud ? .uppercase : nil)
                        .sumiRoll()
                    if let scope {
                        SumiPageScopeToggle(scope: scope)
                    }
                }
                if ThemeStore.shared.palette.isCyber {
                    // The short underline under a menu title in the game.
                    Rectangle().fill(SumiTheme.indigo).frame(width: 36, height: 2)
                } else if ThemeStore.shared.palette.isEva {
                    SumiHazard().frame(width: 44, height: 5)
                }
                if let subtitle {
                    Text(subtitle)
                        .sumiTabularMono(size: 11.5)
                        .sumiRise(order: 1)
                        .foregroundColor(SumiTheme.muted)
                        .contentTransition(.numericText())
                        .animation(.sumiSpring, value: subtitle)
                }
            }
            Spacer(minLength: 16)
            trailing()
        }
        // A strip of the skin's own picture behind the title, fading out
        // downward, when the folder has one. Behind, not in the layout, so a
        // skin with no picture lays the page out exactly as before.
        .background(alignment: .top) {
            if let url = SkinArt.url("header", skin: ThemeStore.shared.skin) {
                CachedAsyncImage(url: url, fit: .box(width: 2000, height: 400)) { image in
                    image.resizable().scaledToFill()
                } placeholder: {
                    Color.clear
                }
                .frame(height: 170)
                .clipped()
                .mask(LinearGradient(colors: [.black.opacity(0.55), .clear], startPoint: .top, endPoint: .bottom))
                .padding(.horizontal, -SumiPage<EmptyView>.horizontalInset)
                .offset(y: -40)
                .allowsHitTesting(false)
            }
        }
    }
}

/// The switch between sibling pages in a page header: Anime / Manga / Light
/// novels / Films, History / Stats. The rail lost its Manga, Light Novels,
/// cinema and Stats rows to the icon redesign, and this is where they went.
/// `RootView` sets it on the section it belongs to; with none set, nothing
/// draws, so every other header lays out exactly as before.
public struct SumiPageScope {
    public let options: [(id: String, label: String)]
    public let selected: String
    public let select: (String) -> Void

    public init(options: [(id: String, label: String)], selected: String, select: @escaping (String) -> Void) {
        self.options = options
        self.selected = selected
        self.select = select
    }
}

public extension EnvironmentValues {
    @Entry var sumiPageScope: SumiPageScope? = nil
}

struct SumiPageScopeToggle: View {
    let scope: SumiPageScope

    var body: some View {
        SumiSlashToggle(scope.options.map { ($0.id, $0.label) }, selection: scope.selected) { id in
            if id != scope.selected {
                SumiHaptics.selection()
                scope.select(id)
            }
        }
        .font(.system(size: 12.5))
    }
}

/// The same switch for the pages that draw their own title instead of a
/// `SumiPageHeader` (Stats, the cinema shelves).
public struct SumiPageScopeBar: View {
    @Environment(\.sumiPageScope) private var scope

    public init() {}

    public var body: some View {
        if let scope {
            SumiPageScopeToggle(scope: scope)
        }
    }
}

public extension SumiPageHeader where Trailing == EmptyView {
    init(title: String, subtitle: String? = nil) {
        self.init(title: title, subtitle: subtitle) { EmptyView() }
    }
}

/// Status filter tabs as words: the chosen one in ink and semibold, the rest
/// muted, no background. It slid an indigo wash between tabs, the motion
/// already removed from the sidebar and Settings.
public struct SumiTabBar: View {
    let tabs: [(key: String, label: String)]
    @Binding var selection: String

    public init(tabs: [(key: String, label: String)], selection: Binding<String>) {
        self.tabs = tabs
        self._selection = selection
    }

    public var body: some View {
        HStack(spacing: 16) {
            ForEach(tabs, id: \.key) { tab in
                let isSelected = selection == tab.key
                Button {
                    if selection != tab.key {
                        SumiHaptics.selection()
                        withAnimation(.snappy) { selection = tab.key }
                    }
                } label: {
                    // Sized by an invisible semibold copy, as in
                    // `SumiSlashToggle`: the weight change alone shifted
                    // every tab after the chosen one sideways.
                    Text(tab.label)
                        .fontWeight(.semibold)
                        .hidden()
                        .overlay {
                            Text(tab.label)
                                .fontWeight(isSelected ? .semibold : .regular)
                                .foregroundColor(isSelected ? SumiTheme.foreground : SumiTheme.muted)
                        }
                        .padding(.vertical, 6)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.sumiPressable)
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
        }
        .font(.system(size: 12.5))
    }
}

/// Two or three choices as words, "Sub / Dub": the chosen one in ink and
/// semibold, the rest muted. It replaced the system segmented picker, grey
/// stock chrome that did not look like the rest of Anicat, and before that
/// a hand-drawn row with a sliding indigo highlight, the web's toggle-group.
public struct SumiSlashToggle<Option: Hashable>: View {
    let options: [(Option, String)]
    let selection: Option
    let select: (Option) -> Void
    let onColor: Color
    let offColor: Color

    /// The colours default to the theme's, which are for the light app
    /// surface; on the black player both words read as near-black.
    public init(_ options: [(Option, String)], selection: Option,
                onColor: Color = SumiTheme.foreground, offColor: Color = SumiTheme.muted,
                select: @escaping (Option) -> Void) {
        self.options = options
        self.selection = selection
        self.onColor = onColor
        self.offColor = offColor
        self.select = select
    }

    private static var hitInset: CGFloat {
        #if os(iOS)
        15
        #else
        0
        #endif
    }

    public var body: some View {
        HStack(spacing: 6) {
            ForEach(Array(options.enumerated()), id: \.offset) { index, option in
                if index > 0 {
                    Text("/").foregroundColor(offColor.opacity(0.6))
                }
                let isOn = option.0 == selection
                Button {
                    if !isOn {
                        SumiHaptics.selection()
                        select(option.0)
                    }
                } label: {
                    // Sized by an invisible semibold copy: the weight change
                    // alone shifted every word after the chosen one sideways
                    // on each switch.
                    Text(option.1)
                        .fontWeight(.semibold)
                        .hidden()
                        .overlay {
                            Text(option.1)
                                .fontWeight(isOn ? .semibold : .regular)
                                .foregroundColor(isOn ? onColor : offColor)
                        }
                        // The bare 12.5pt word is about 15pt tall, a third of
                        // what a thumb needs. The tap area grows, and the
                        // negative padding hands the layout its old height back
                        // so the header does not move.
                        .padding(.vertical, Self.hitInset)
                        .contentShape(Rectangle())
                        .padding(.vertical, -Self.hitInset)
                }
                .buttonStyle(.sumiPressable)
                .accessibilityAddTraits(isOn ? .isSelected : [])
            }
        }
        .font(.system(size: 12.5))
        .fixedSize()
    }
}

/// The joined toggle used for Anime/Manga, Grid/Table and the other
/// one-of-a-few choices, keyed by string.
public struct SumiSegmentedControl: View {
    let options: [(key: String, label: String)]
    @Binding var selection: String

    public init(options: [(key: String, label: String)], selection: Binding<String>) {
        self.options = options
        self._selection = selection
    }

    public var body: some View {
        SumiSlashToggle(options.map { ($0.key, $0.label) }, selection: selection) { key in
            withAnimation(.snappy) { selection = key }
        }
    }
}

/// The secondary push button: "Browse all manga", "Shuffle". Never
/// prominent -- that competes with the one primary action a screen is allowed.
public struct SumiOutlineButton: View {
    let title: String
    var systemImage: String?
    let action: () -> Void

    public init(_ title: String, systemImage: String? = nil, action: @escaping () -> Void) {
        self.title = title
        self.systemImage = systemImage
        self.action = action
    }

    public var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Text(title)
                if let systemImage {
                    Image(anicat: systemImage)
                }
            }
        }
        .sumiSecondaryButton()
    }
}

/// A labelled dropdown for a filter row: "Any" plus a fixed option list,
/// where the empty string means "no filter" rather than a real value — kept
/// distinct from `SettingsView`'s private `SumiDropdown` because a filter
/// needs a clearable "Any" state that a settings picker never does.
public struct SumiFilterDropdown: View {
    let label: String
    let options: [(value: String, label: String)]
    @Binding var selected: String

    public init(label: String, options: [(value: String, label: String)], selected: Binding<String>) {
        self.label = label
        self.options = options
        self._selected = selected
    }

    private var selectedLabel: String {
        options.first(where: { $0.value == selected })?.label ?? "Any"
    }

    public var body: some View {
        Menu {
            ForEach(options, id: \.value) { option in
                Button {
                    selected = option.value
                } label: {
                    HStack {
                        Text(option.label)
                        if option.value == selected {
                            Image(anicat: "checkmark")
                        }
                    }
                }
            }
        } label: {
            HStack(spacing: 6) {
                // A `Menu` under `.menuStyle(.borderlessButton)` renders as an
                // NSPopUpButton on macOS, which only honors the FIRST `Text`
                // in the label — a second sibling `Text` (the selected value)
                // silently never draws, so picking a filter looked like it
                // did nothing even though the search itself re-ran correctly.
                // `+` concatenates into one `Text` node instead of two, which
                // NSPopUpButton's title extraction does pick up.
                (Text(label).foregroundColor(SumiTheme.muted)
                    + Text(" " + selectedLabel)
                        .foregroundColor(selected.isEmpty ? SumiTheme.foreground.opacity(0.6) : SumiTheme.indigo))
                Image(anicat: "chevron.up.chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundColor(SumiTheme.muted)
            }
            .font(.system(size: 12, weight: .medium))
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(selected.isEmpty ? Color.clear : SumiTheme.indigo.opacity(0.10))
            .clipShape(SumiRect(cornerRadius: SumiTheme.radiusMd))
            .overlay(
                SumiRect(cornerRadius: SumiTheme.radiusMd)
                    .stroke(selected.isEmpty ? SumiTheme.border : SumiTheme.indigo.opacity(0.4), lineWidth: 1)
            )
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
    }
}

/// "This list is empty" as a plain sentence where the content would be. It
/// was a dashed drop-zone box with 80pt of padding, a web upload target that
/// about twenty screens drew.
public struct SumiEmptyState: View {
    let headline: String
    let detail: String?
    let art: String?

    /// `art` names a picture in the active skin's `SkinArt` folder, drawn
    /// above the sentence on page-level empties only; the many inline ones
    /// ("No cast listed") stay a sentence.
    public init(headline: String, detail: String? = nil, art: String? = nil) {
        self.headline = headline
        self.detail = detail
        self.art = art
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let art, let url = SkinArt.url(art, skin: ThemeStore.shared.skin) {
                CachedAsyncImage(url: url, fit: .box(width: 1600, height: 480)) { image in
                    image.resizable().scaledToFill()
                } placeholder: {
                    Color.clear
                }
                .frame(maxWidth: .infinity)
                .frame(height: 190)
                .clipShape(SumiRect(cornerRadius: SumiTheme.radiusMd))
                .padding(.bottom, 10)
            }
            Text(headline)
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundColor(SumiTheme.foreground)
            if let detail {
                Text(detail)
                    .font(.system(size: 12.5))
                    .foregroundColor(SumiTheme.muted)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 12)
    }
}

/// A shelf heading: 15pt semibold with a mono count on the right.
public struct SumiSectionHeader: View {
    let title: String
    let trailing: String?

    public init(_ title: String, trailing: String? = nil) {
        self.title = title
        self.trailing = trailing
    }

    public var body: some View {
        HStack(alignment: .firstTextBaseline) {
            if ThemeStore.shared.palette.isCyber || ThemeStore.shared.palette.isEva {
                // An objective line: a pip (hazard stripes on Evangelion), the
                // title in the accent, and a hairline running out to the count.
                Group {
                    if ThemeStore.shared.palette.isEva {
                        SumiHazard().frame(width: 22, height: 6)
                    } else {
                        Rectangle().fill(SumiTheme.indigo).frame(width: 6, height: 6)
                    }
                }
                .alignmentGuide(.firstTextBaseline) { $0[.bottom] + 3 }
                Text(title)
                    .font(.sumiHeading(size: 15, weight: .semibold))
                    .textCase(.uppercase)
                    .foregroundColor(SumiTheme.indigo)
                Rectangle().fill(SumiTheme.border).frame(height: 1)
                    .alignmentGuide(.firstTextBaseline) { $0[.bottom] + 3 }
            } else {
                Text(title)
                    .font(.sumiHeading(size: 15, weight: .semibold))
                    .tracking(-0.2)
                    .foregroundColor(SumiTheme.foreground)
                Spacer()
            }
            if let trailing {
                Text(trailing)
                    .sumiTabularMono(size: 11.5)
                    .foregroundColor(SumiTheme.muted)
            }
        }
    }
}

/// The six-column poster grid the Library and Search results share.
public struct SumiPosterGrid: View {
    let items: [MediaCard.Item]
    let namespace: Namespace.ID?
    // Which card (if any) is the poster-morph source, as "<shelfKey>:<id>".
    // Gated per-card here rather than passing `namespace` straight through,
    // since the same title can be visible in more than one grid/shelf on
    // the same screen — see `AppModel.openingDetailSourceKey`.
    let openingSourceKey: String?
    let shelfKey: String
    /// The Library's tab switch: the last slot that stays across it. Given,
    /// cards are keyed by slot instead of by show, so a slot that exists on
    /// both tabs keeps its place and swaps its poster, slots the new tab
    /// adds grow out of this one, and slots it drops fade out last first.
    let keptSlot: Int?
    let onSelect: (MediaCard.Item) -> Void
    @State private var gridWidth: CGFloat = 0
    @State private var cardHeight: CGFloat = 0

    public init(
        items: [MediaCard.Item],
        namespace: Namespace.ID? = nil,
        openingSourceKey: String? = nil,
        shelfKey: String = "grid",
        keptSlot: Int? = nil,
        onSelect: @escaping (MediaCard.Item) -> Void
    ) {
        self.items = items
        self.namespace = namespace
        self.openingSourceKey = openingSourceKey
        self.shelfKey = shelfKey
        self.keptSlot = keptSlot
        self.onSelect = onSelect
    }

    // The grid's own item: 165pt minimum, 20pt spacing.
    private var columns: Int { max(1, Int((gridWidth + 20) / 185)) }

    /// How far slot `index` sits from slot `from`, for a card that grows
    /// out of or folds into it.
    private func travel(from: Int, to index: Int) -> CGSize {
        let pitchX = (gridWidth - 20 * CGFloat(columns - 1)) / CGFloat(columns) + 20
        let pitchY = cardHeight + 20
        return CGSize(
            width: CGFloat(from % columns - index % columns) * pitchX,
            height: CGFloat(from / columns - index / columns) * pitchY
        )
    }

    private func card(_ item: MediaCard.Item, index: Int) -> some View {
        MediaCard(
            item: item,
            namespace: openingSourceKey == "\(shelfKey):\(item.id)" ? namespace : nil
        ) { onSelect(item) }
        // As on the shelves and in Search: without it every card in
        // the grid re-ran its body on each body of the grid's parent.
        .equatable()
        .sumiRise(order: index, distance: 14)
    }

    private func slot(_ index: Int, kept: Int) -> some View {
        let item = items[index]
        let path = travel(from: kept, to: index)
        let grown = AnyTransition.offset(path).combined(with: .scale(scale: 0.6)).combined(with: .opacity)
        return ZStack {
            // Keyed by show inside the slot, so a swap cross-fades the two
            // posters in place instead of rewriting the card's text under
            // the old picture.
            card(item, index: index)
                .id(item.id)
                .sumiTransition(.asymmetric(insertion: .scale(scale: 0.92).combined(with: .opacity), removal: .opacity))
        }
        .background {
            if index == 0 {
                GeometryReader { proxy in
                    Color.clear.onAppear { cardHeight = proxy.size.height }
                        .onChange(of: proxy.size.height) { _, height in cardHeight = height }
                }
            }
        }
        .sumiTransition(.asymmetric(
            insertion: grown.animation(.sumi(.arrive).delay(Double(min(max(index - kept - 1, 0), 16)) * 0.045 * MotionPolicy.slowMotion)),
            // Each dropped card fades where it sits, last card first. Folded
            // into the last kept slot instead, they all piled onto one
            // card and vanished there.
            removal: AnyTransition.scale(scale: 0.85).combined(with: .opacity)
                .animation(.easeIn(duration: 0.25 * MotionPolicy.slowMotion)
                    .delay(Double(min(items.count - 1 - index, 16)) * 0.03 * MotionPolicy.slowMotion))
        ))
    }

    public var body: some View {
        LazyVGrid(
            columns: [GridItem(.adaptive(minimum: 165, maximum: 200), spacing: 20, alignment: .top)],
            alignment: .leading,
            spacing: 20
        ) {
            if let keptSlot {
                ForEach(items.indices, id: \.self) { index in
                    slot(index, kept: keptSlot)
                }
            } else {
                ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                    card(item, index: index)
                }
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { gridWidth = $0 }
    }
}

/// The standard page container: 40pt gutters, 40/32 top and bottom, and the
/// same centred column as the home page (`SumiContentWidth`). It was pinned
/// left under a flat 1200pt cap, so in a wide window Manga and Light Novels
/// started at a different x from Anime next to them.
public struct SumiPage<Content: View>: View {
    @ViewBuilder let content: () -> Content

    // Computed: a generic type cannot hold a static stored property.
    static var horizontalInset: CGFloat {
        #if os(iOS)
        return 16
        #else
        return 40
        #endif
    }

    public init(@ViewBuilder content: @escaping () -> Content) {
        self.content = content
    }

    public var body: some View {
        GeometryReader { viewport in
            ScrollView(.vertical, showsIndicators: true) {
                VStack(alignment: .leading, spacing: 20) {
                    SumiCascade { content() }
                }
                // 40pt is a window gutter; on a 402pt phone it left 322pt for
                // the person pages' grids, one column of a 190pt-minimum grid.
                .padding(.horizontal, Self.horizontalInset)
                .padding(.top, 40)
                .padding(.bottom, 32)
                .frame(maxWidth: SumiContentWidth.forAvailable(viewport.size.width), alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .top)
            }
        }
        .sumiGround()
    }
}

/// A horizontal row that wraps onto further lines instead of running past its
/// container. `HStack` does neither: the search filter row's widest Anime
/// state ("Genre Slice of Life", "Status Not Yet Released", "Sort Title A-Z"
/// and "Clear filters" all at once) measures wider than the 1020pt of content
/// the page's 1100pt cap leaves after its 40pt gutters, so the trailing
/// dropdowns and the clear button were pushed off the right edge with nothing
/// to scroll them back into view.
public struct SumiWrapHStack: Layout {
    private let spacing: CGFloat
    private let lineSpacing: CGFloat

    public init(spacing: CGFloat = 8, lineSpacing: CGFloat = 8) {
        self.spacing = spacing
        self.lineSpacing = lineSpacing
    }

    private struct Line {
        var indices: [Int] = []
        var width: CGFloat = 0
        var height: CGFloat = 0
    }

    private func lines(_ subviews: Subviews, maxWidth: CGFloat) -> [Line] {
        var result: [Line] = []
        var current = Line()
        for index in subviews.indices {
            let size = subviews[index].sizeThatFits(.unspecified)
            let advance = current.indices.isEmpty ? size.width : size.width + spacing
            // An empty line takes the subview whatever its width: a single
            // item wider than `maxWidth` would otherwise be moved to a fresh
            // line it does not fit on either, forever.
            if !current.indices.isEmpty, current.width + advance > maxWidth {
                result.append(current)
                current = Line(indices: [index], width: size.width, height: size.height)
            } else {
                current.indices.append(index)
                current.width += advance
                current.height = max(current.height, size.height)
            }
        }
        if !current.indices.isEmpty { result.append(current) }
        return result
    }

    public func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        let lines = lines(subviews, maxWidth: maxWidth)
        let width = lines.map(\.width).max() ?? 0
        let height = lines.map(\.height).reduce(0, +) + lineSpacing * CGFloat(max(0, lines.count - 1))
        return CGSize(width: min(width, maxWidth), height: height)
    }

    public func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for line in lines(subviews, maxWidth: bounds.width) {
            var x = bounds.minX
            for index in line.indices {
                let size = subviews[index].sizeThatFits(.unspecified)
                subviews[index].place(
                    at: CGPoint(x: x, y: y + (line.height - size.height) / 2),
                    proposal: ProposedViewSize(size)
                )
                x += size.width + spacing
            }
            y += line.height + lineSpacing
        }
    }
}
