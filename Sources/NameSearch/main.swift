import SwiftUI
import AppKit

// UI language: Japanese when the preferred language is Japanese,
// English otherwise. Raw values of SortOrder/NameMatchMode stay
// Japanese because they are persisted settings keys.
enum L10n {
    static let isJapanese = Locale.preferredLanguages.first?
        .hasPrefix("ja") ?? false
    static func t(_ ja: String, _ en: String) -> String {
        isJapanese ? ja : en
    }
}

// MARK: - Models

struct SearchItem: Identifiable, Hashable {
    let url: URL
    let name: String
    let isDirectory: Bool
    let modified: Date?
    let size: Int64?
    // Stored, not computed: id and parentPath are read per row render,
    // per hit-test, and per sort comparison.
    let parentPath: String
    let kind: String
    let id: String
}

struct VolumeInfo: Identifiable, Hashable {
    let url: URL
    let name: String
    let isLocal: Bool
    var included: Bool
    var id: String { url.path }
}

enum SortOrder: String, CaseIterable, Identifiable {
    case name = "ファイル名"
    case size = "サイズ"
    case modified = "更新日"
    case volume = "パス"
    case kind = "種類"
    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .name: return L10n.t("ファイル名", "Name")
        case .size: return L10n.t("サイズ", "Size")
        case .modified: return L10n.t("更新日", "Date Modified")
        case .volume: return L10n.t("パス", "Path")
        case .kind: return L10n.t("種類", "Kind")
        }
    }

    var defaultAscending: Bool {
        switch self {
        case .name, .volume, .kind: return true
        case .size, .modified: return false
        }
    }

    /// Narrowest width at which the column label is not truncated,
    /// including room for the sort chevron (and, for the name column,
    /// the file icon offset).
    var minWidth: Double {
        Self.minWidths[self] ?? 80
    }

    private static let minWidths: [SortOrder: Double] = {
        var widths: [SortOrder: Double] = [:]
        for column in SortOrder.allCases {
            let labelWidth = (column.displayName as NSString)
                .size(withAttributes: [.font: NSFont.systemFont(ofSize: 11)]).width
            let chevronAllowance: Double = 14
            let iconOffset: Double = column == .name ? 28 : 0
            widths[column] = ceil(labelWidth) + chevronAllowance + iconOffset
        }
        return widths
    }()
}

enum NameMatchMode: String, CaseIterable, Identifiable {
    case contains = "を含む"
    case prefix = "で始まる"
    case suffix = "で終わる"
    var id: String { rawValue }
    var displayName: String {
        switch self {
        case .contains: return L10n.t("を含む", "Contains")
        case .prefix: return L10n.t("で始まる", "Starts With")
        case .suffix: return L10n.t("で終わる", "Ends With")
        }
    }
}

struct SearchOptions {
    var includeHidden = false
    var matchPath = false
    var nameMatchMode: NameMatchMode = .contains
    var extensionFilter = ""
}

// MARK: - Search engine (no index, walk every time)

enum SearchEngine {
    static let excludedDirNames: Set<String> = [
        ".Trash", "node_modules", ".git", "DerivedData", "CoreSimulator"
    ]
    static let maxResults = 10_000

    static let locale = Locale(identifier: "ja_JP")

    static func normalize(_ s: String) -> String {
        // Fast path: folding is the main per-file cost during a scan,
        // and plain ASCII names only need lowercasing.
        if s.utf8.allSatisfy({ $0 < 128 }) {
            return s.lowercased()
        }
        return s.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive],
                         locale: locale)
    }

    static func normalizedExtensionFilter(_ raw: String) -> String {
        normalize(raw.trimmingCharacters(in: .whitespaces)
            .trimmingCharacters(in: CharacterSet(charactersIn: ".")))
    }

    /// Split on whitespace for AND search, except inside double
    /// quotes: "foo bar" is one token, so spaces themselves can be
    /// searched. An unclosed quote treats the rest as one token.
    static func tokenize(_ query: String) -> [String] {
        var tokens: [String] = []
        var current = ""
        var inQuotes = false
        for ch in query {
            if ch == "\"" {
                inQuotes.toggle()
            } else if ch.isWhitespace && !inQuotes {
                if !current.isEmpty {
                    tokens.append(current)
                    current = ""
                }
            } else {
                current.append(ch)
            }
        }
        if !current.isEmpty { tokens.append(current) }
        return tokens
    }

    static func makeItem(url: URL, tokens: [String], extFilter: String,
                         options: SearchOptions) -> SearchItem? {
        let name = url.lastPathComponent
        // Extension filter (exact match, AND with the name condition)
        if !extFilter.isEmpty, normalize(url.pathExtension) != extFilter {
            return nil
        }
        // Name condition applies to the base name without extension
        let baseName = url.deletingPathExtension().lastPathComponent
        if options.matchPath {
            let target = url.deletingLastPathComponent().path + "/" + baseName
            let normalized = normalize(target)
            for token in tokens where !normalized.contains(token) {
                return nil
            }
        } else {
            let normalized = normalize(baseName)
            for token in tokens {
                let matched: Bool
                switch options.nameMatchMode {
                case .contains: matched = normalized.contains(token)
                case .prefix: matched = normalized.hasPrefix(token)
                case .suffix: matched = normalized.hasSuffix(token)
                }
                if !matched { return nil }
            }
        }
        let values = try? url.resourceValues(forKeys: [
            .isDirectoryKey, .contentModificationDateKey, .fileSizeKey,
            .localizedTypeDescriptionKey
        ])
        return SearchItem(
            url: url,
            name: name,
            isDirectory: values?.isDirectory ?? false,
            modified: values?.contentModificationDate,
            size: values?.fileSize.map(Int64.init),
            parentPath: url.deletingLastPathComponent().path,
            kind: values?.localizedTypeDescription
                ?? (url.pathExtension.isEmpty ? L10n.t("書類", "Document") : url.pathExtension),
            id: url.path
        )
    }

    /// Expand a root into work units two levels deep so that large trees
    /// (~/Library, SMB shares) can be walked in parallel.
    /// Entries seen during expansion are matched immediately.
    static func collectUnits(root: URL, tokens: [String], extFilter: String, options: SearchOptions,
                             into matches: inout [SearchItem],
                             scanned: inout Int, denied: inout Int) -> [URL] {
        var units: [URL] = []
        func expand(_ dir: URL, depth: Int) {
            let fm = FileManager.default
            var opts: FileManager.DirectoryEnumerationOptions = []
            if !options.includeHidden { opts.insert(.skipsHiddenFiles) }
            guard let children = try? fm.contentsOfDirectory(
                at: dir, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                options: opts) else {
                denied += 1
                return
            }
            for child in children {
                if Task.isCancelled { return }
                scanned += 1
                if !excludedDirNames.contains(child.lastPathComponent),
                   let item = makeItem(url: child, tokens: tokens, extFilter: extFilter, options: options) {
                    matches.append(item)
                }
                let values = try? child.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                let isDir = values?.isDirectory ?? false
                let isLink = values?.isSymbolicLink ?? false
                guard isDir, !isLink else { continue }
                if excludedDirNames.contains(child.lastPathComponent) { continue }
                // 起動ボリューム直下のシステム領域と重複経路は走査しない
                if dir.path == "/",
                   ["Volumes", "System", "private", "dev", "home", "net", "cores"]
                    .contains(child.lastPathComponent) { continue }
                if child.pathExtension == "app" || child.pathExtension == "photoslibrary" { continue }
                if depth < 2 {
                    expand(child, depth: depth + 1)
                } else {
                    units.append(child)
                }
            }
        }
        expand(root, depth: 1)
        return units
    }

    static func walk(unit: URL, tokens: [String], extFilter: String, options: SearchOptions,
                     onBatch: @escaping @MainActor ([SearchItem], Int, Int) -> Void) async {
        var batch: [SearchItem] = []
        var scanned = 0
        var denied = 0
        var lastFlush = Date()

        func flush() async {
            if batch.isEmpty && scanned == 0 && denied == 0 { return }
            let b = batch, s = scanned, d = denied
            batch = []; scanned = 0; denied = 0
            lastFlush = Date()
            await onBatch(b, s, d)
        }

        let fm = FileManager.default
        var opts: FileManager.DirectoryEnumerationOptions = [.skipsPackageDescendants]
        if !options.includeHidden { opts.insert(.skipsHiddenFiles) }
        guard let enumerator = fm.enumerator(
            at: unit,
            includingPropertiesForKeys: nil,
            options: opts,
            errorHandler: { _, _ in
                denied += 1
                return true
            }) else {
            await onBatch([], 0, 1)
            return
        }

        for case let url as URL in enumerator {
            if Task.isCancelled { return }
            scanned += 1
            if excludedDirNames.contains(url.lastPathComponent) {
                enumerator.skipDescendants()
                continue
            }
            if let item = makeItem(url: url, tokens: tokens, extFilter: extFilter, options: options) {
                batch.append(item)
            }
            if batch.count >= 200
                || (scanned & 0xFF == 0 && Date().timeIntervalSince(lastFlush) > 0.25) {
                await flush()
            }
        }
        await flush()
    }

    static func search(query: String, roots: [URL], options: SearchOptions,
                       onBatch: @escaping @MainActor ([SearchItem], Int, Int) -> Void) async {
        let tokens = tokenize(query).map(normalize)
        let extFilter = normalizedExtensionFilter(options.extensionFilter)
        guard !tokens.isEmpty || !extFilter.isEmpty else { return }

        // Roots run concurrently, each with its own walk concurrency,
        // so scanning the boot volume cannot starve network volumes.
        await withTaskGroup(of: Void.self) { rootGroup in
            for root in roots {
                rootGroup.addTask {
                    var initialMatches: [SearchItem] = []
                    var scanned = 0
                    var denied = 0
                    let units = collectUnits(root: root, tokens: tokens,
                                             extFilter: extFilter, options: options,
                                             into: &initialMatches,
                                             scanned: &scanned, denied: &denied)
                    if Task.isCancelled { return }
                    await onBatch(initialMatches, scanned, denied)

                    let limit = 8
                    await withTaskGroup(of: Void.self) { group in
                        var index = 0
                        while index < min(limit, units.count) {
                            let unit = units[index]
                            group.addTask {
                                await walk(unit: unit, tokens: tokens, extFilter: extFilter,
                                           options: options, onBatch: onBatch)
                            }
                            index += 1
                        }
                        for await _ in group {
                            if Task.isCancelled { group.cancelAll(); return }
                            if index < units.count {
                                let unit = units[index]
                                group.addTask {
                                    await walk(unit: unit, tokens: tokens, extFilter: extFilter,
                                               options: options, onBatch: onBatch)
                                }
                                index += 1
                            }
                        }
                    }
                }
            }
        }
    }
}

// MARK: - View model

@MainActor
final class SearchModel: ObservableObject {
    @Published var results: [SearchItem] = []
    @Published var isSearching = false
    @Published var statusText = ""
    @Published var truncated = false
    private(set) var resultsByID: [String: SearchItem] = [:]

    private var task: Task<Void, Never>?
    private var generation = 0
    private var scannedCount = 0
    private var deniedCount = 0
    private var startTime = Date()
    var sortOrder: SortOrder = .modified
    var sortAscending = false

    func start(query: String, roots: [URL], options: SearchOptions) {
        task?.cancel()
        generation += 1
        let gen = generation
        results = []
        resultsByID = [:]
        scannedCount = 0
        deniedCount = 0
        truncated = false
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        let hasExtension = !SearchEngine
            .normalizedExtensionFilter(options.extensionFilter).isEmpty
        guard (!trimmed.isEmpty || hasExtension), !roots.isEmpty else {
            isSearching = false
            statusText = roots.isEmpty ? L10n.t("検索範囲が選ばれていません", "No search scope selected") : ""
            return
        }
        isSearching = true
        startTime = Date()
        statusText = L10n.t("検索中…", "Searching…")
        task = Task { [weak self] in
            await SearchEngine.search(query: trimmed, roots: roots, options: options) { batch, scanned, denied in
                guard let self, self.generation == gen else { return }
                self.append(batch: batch, scanned: scanned, denied: denied)
            }
            guard let self, !Task.isCancelled, self.generation == gen else { return }
            self.isSearching = false
            self.sortResults()
            let elapsed = Date().timeIntervalSince(self.startTime)
            var text = String(format: L10n.t("%d件 / 走査 %d件 / %.1f秒", "%d items / scanned %d / %.1fs"),
                              self.results.count, self.scannedCount, elapsed)
            if self.deniedCount > 0 { text += L10n.t(" / 読めなかった場所 \(self.deniedCount)件", " / \(self.deniedCount) unreadable") }
            if self.truncated { text += L10n.t(" / 上限\(SearchEngine.maxResults)件で打ち切り", " / truncated at \(SearchEngine.maxResults)") }
            self.statusText = text
        }
    }

    private func append(batch: [SearchItem], scanned: Int, denied: Int) {
        if truncated { return }
        scannedCount += scanned
        deniedCount += denied
        if !batch.isEmpty {
            if results.count + batch.count > SearchEngine.maxResults {
                let room = max(0, SearchEngine.maxResults - results.count)
                let kept = Array(batch.prefix(room))
                results.append(contentsOf: kept)
                for item in kept { resultsByID[item.id] = item }
                truncated = true
                task?.cancel()
                isSearching = false
                sortResults()
                let elapsed = Date().timeIntervalSince(startTime)
                var text = String(format: L10n.t("%d件 / 走査 %d件 / %.1f秒", "%d items / scanned %d / %.1fs"),
                                  results.count, scannedCount, elapsed)
                if deniedCount > 0 {
                    text += L10n.t(" / 読めなかった場所 \(deniedCount)件", " / \(deniedCount) unreadable")
                }
                text += L10n.t(" / 上限\(SearchEngine.maxResults)件で打ち切り", " / truncated at \(SearchEngine.maxResults)")
                statusText = text
            } else {
                results.append(contentsOf: batch)
                for item in batch { resultsByID[item.id] = item }
            }
        }
        if isSearching {
            statusText = L10n.t("検索中… \(results.count)件 / 走査 \(scannedCount)件", "Searching… \(results.count) items / scanned \(scannedCount)")
        }
    }

    func sortResults() {
        let ascending = sortAscending
        func ordered<T: Comparable>(_ a: T, _ b: T) -> Bool {
            ascending ? a < b : a > b
        }
        switch sortOrder {
        case .modified:
            results.sort { ordered($0.modified ?? .distantPast, $1.modified ?? .distantPast) }
        case .name:
            results.sort {
                let cmp = $0.name.localizedStandardCompare($1.name)
                return ascending ? cmp == .orderedAscending : cmp == .orderedDescending
            }
        case .size:
            results.sort { ordered($0.size ?? -1, $1.size ?? -1) }
        case .volume:
            sortByString(ascending) { $0.parentPath }
        case .kind:
            sortByString(ascending) { $0.kind }
        }
    }

    private func sortByString(_ ascending: Bool, key: (SearchItem) -> String) {
        results.sort {
            let cmp = key($0).localizedStandardCompare(key($1))
            if cmp != .orderedSame {
                return ascending ? cmp == .orderedAscending : cmp == .orderedDescending
            }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }

    /// Move items to Trash. On network volumes this may delete immediately.
    /// Returns (succeeded, failed) counts and removes succeeded items from results.
    func removeMovedItems(ids: Set<String>) {
        results.removeAll { ids.contains($0.id) }
        for id in ids { resultsByID[id] = nil }
    }

    func trashItems(_ items: [SearchItem]) -> (Int, Int) {
        var succeededIDs: Set<String> = []
        var failed = 0
        for item in items {
            do {
                try FileManager.default.trashItem(at: item.url, resultingItemURL: nil)
                succeededIDs.insert(item.id)
            } catch {
                failed += 1
            }
        }
        results.removeAll { succeededIDs.contains($0.id) }
        for id in succeededIDs { resultsByID[id] = nil }
        statusText = failed == 0
            ? L10n.t("\(succeededIDs.count)件をゴミ箱へ移しました", "Moved \(succeededIDs.count) items to Trash")
            : L10n.t("\(succeededIDs.count)件をゴミ箱へ移し、\(failed)件は失敗しました", "Moved \(succeededIDs.count) items to Trash, \(failed) failed")
        return (succeededIDs.count, failed)
    }

    func cancel() {
        task?.cancel()
        isSearching = false
    }
}

// MARK: - Volumes

func mountedVolumes() -> [VolumeInfo] {
    let fm = FileManager.default
    guard let entries = try? fm.contentsOfDirectory(
        at: URL(fileURLWithPath: "/Volumes"),
        includingPropertiesForKeys: [.volumeIsLocalKey, .volumeLocalizedNameKey, .isSymbolicLinkKey],
        options: [.skipsHiddenFiles]) else { return [] }
    var volumes: [VolumeInfo] = []
    for entry in entries {
        let values = try? entry.resourceValues(forKeys: [
            .volumeIsLocalKey, .volumeLocalizedNameKey, .isSymbolicLinkKey
        ])
        if values?.isSymbolicLink == true {
            // 起動ボリューム（Macintosh HD -> /）はローカルとして個別表示
            let dest = entry.resolvingSymlinksInPath()
            if dest.path == "/" {
                volumes.append(VolumeInfo(
                    url: URL(fileURLWithPath: "/"),
                    name: entry.lastPathComponent,
                    isLocal: true,
                    included: true
                ))
            }
            continue
        }
        let isLocal = values?.volumeIsLocal ?? true
        volumes.append(VolumeInfo(
            url: entry,
            name: values?.volumeLocalizedName ?? entry.lastPathComponent,
            isLocal: isLocal,
            included: false
        ))
    }
    return volumes.sorted {
        if $0.isLocal != $1.isLocal { return $0.isLocal }
        if ($0.url.path == "/") != ($1.url.path == "/") { return $0.url.path == "/" }
        return $0.name.localizedStandardCompare($1.name) == .orderedAscending
    }
}

// MARK: - UI

/// Row frames for mouse hit-testing. Not @Published: writing frames
/// during scrolling must not invalidate the view tree.
final class RowFrameStore: ObservableObject {
    var frames: [String: CGRect] = [:]
}

struct ContentView: View {
    @StateObject private var model = SearchModel()
    @State private var query = ""
    @State private var includeNetwork: Bool
    @State private var volumes: [VolumeInfo] = []
    @State private var options = SearchOptions()
    @State private var sortOrder: SortOrder = .modified
    @State private var sortAscending = false
    @State private var selection: Set<String> = []
    @State private var showDeleteConfirmation = false
    @State private var pendingDeleteItems: [SearchItem] = []
    @State private var extensionQuery = ""
    @State private var nameWidth: Double
    @State private var volumeWidth: Double
    @State private var sizeWidth: Double
    @State private var dateWidth: Double
    @State private var trailingSpace: Double
    @State private var kindWidth: Double
    @State private var columnOrder: [SortOrder]
    @State private var draggingColumn: SortOrder?
    @State private var dragStartOrder: [SortOrder]?
    @State private var debounceTask: Task<Void, Never>?
    @State private var savedVolumeIncluded: [String: Bool]
    @FocusState private var searchFocused: Bool
    @StateObject private var fileDragSource = FileDragSource()
    @State private var listFrame: CGRect = .zero
    @StateObject private var rowFrameStore = RowFrameStore()
    @State private var mouseDownPoint: NSPoint?
    @State private var pendingCollapse: String?
    @State private var selectionAnchor: String?
    @State private var eventMonitor: Any?

    init() {
        let settings = SettingsStore.load()
        _includeNetwork = State(initialValue: settings.includeNetwork)
        _options = State(initialValue: SearchOptions(
            includeHidden: settings.includeHidden,
            matchPath: settings.matchPath,
            nameMatchMode: NameMatchMode(rawValue: settings.nameMatchModeRaw == "含む" ? "を含む" : settings.nameMatchModeRaw) ?? .contains
        ))
        _sortOrder = State(initialValue: SortOrder(
            rawValue: settings.sortOrderRaw == "ボリューム名" ? "パス" : settings.sortOrderRaw) ?? .modified)
        _sortAscending = State(initialValue: settings.sortAscending)
        _savedVolumeIncluded = State(initialValue: settings.volumeIncluded)
        _nameWidth = State(initialValue: settings.nameWidth)
        _volumeWidth = State(initialValue: settings.volumeWidth)
        _sizeWidth = State(initialValue: settings.sizeWidth)
        _dateWidth = State(initialValue: settings.dateWidth)
        _trailingSpace = State(initialValue: settings.trailingSpace)
        _kindWidth = State(initialValue: settings.kindWidth)
        let savedOrder = settings.columnOrderRaw.compactMap {
            SortOrder(rawValue: $0 == "ボリューム名" ? "パス" : $0)
        }
        let missing = SortOrder.allCases.filter { !savedOrder.contains($0) }
        _columnOrder = State(initialValue: savedOrder + missing)
    }

    private var roots: [URL] {
        var roots = volumes.filter { $0.isLocal && $0.included }.map(\.url)
        if includeNetwork {
            roots += volumes.filter { !$0.isLocal }.map(\.url)
        }
        return roots
    }

    private var selectedItems: [SearchItem] {
        selection.compactMap { model.resultsByID[$0] }
    }

    private func startFileDrag(event: NSEvent) {
        let items = selectedItems
        guard !items.isEmpty, let view = event.window?.contentView else { return }
        fileDragSource.onMoveEnded = { ids in
            model.removeMovedItems(ids: ids)
            selection = []
        }
        fileDragSource.begin(items: items, event: event, in: view)
    }

    /// Finder-style selection and dragging, driven by raw mouse events.
    /// SwiftUI List's drag-to-select behaviour cannot be turned off, so
    /// the results are a plain stack and selection is handled here:
    /// click selects, Command-click toggles, Shift-click extends the
    /// range, double-click opens, and dragging a selected row drags
    /// the files. There is no rubber-band selection.
    private func installDragMonitor() {
        guard eventMonitor == nil else { return }
        eventMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp]
        ) { event in
            guard let window = event.window,
                  window == NSApp.keyWindow else { return event }
            // SwiftUI global coordinates: origin at top-left of the
            // content view, below the title bar.
            guard let contentView = window.contentView else { return event }
            let point = NSPoint(
                x: event.locationInWindow.x - contentView.frame.origin.x,
                y: contentView.bounds.height
                    - (event.locationInWindow.y - contentView.frame.origin.y))
            switch event.type {
            case .leftMouseDown:
                guard listFrame.contains(point) else { return event }
                mouseDownPoint = point
                pendingCollapse = nil
                // Hit-test only current results, in order: rowFrames can
                // hold stale frames from a previous search at the same
                // position, and dictionary order is arbitrary.
                guard let item = model.results.first(where: {
                          rowFrameStore.frames[$0.id]?.contains(point) == true
                      }) else {
                    selection = []
                    selectionAnchor = nil
                    return event
                }
                let id = item.id
                if event.clickCount == 2 {
                    selection = [id]
                    selectionAnchor = id
                    mouseDownPoint = nil
                    open(item)
                    return event
                }
                let flags = event.modifierFlags
                if flags.contains(.command) {
                    if selection.contains(id) { selection.remove(id) }
                    else { selection.insert(id) }
                    selectionAnchor = id
                } else if flags.contains(.shift),
                          let anchor = selectionAnchor,
                          let a = model.results.firstIndex(where: { $0.id == anchor }),
                          let b = model.results.firstIndex(where: { $0.id == id }) {
                    selection = Set(model.results[min(a, b)...max(a, b)].map(\.id))
                } else if selection.contains(id) {
                    // Keep the multi-selection so it can be dragged;
                    // collapse to this row on mouse-up if no drag happens.
                    pendingCollapse = id
                } else {
                    selection = [id]
                    selectionAnchor = id
                }
            case .leftMouseDragged:
                if let start = mouseDownPoint,
                   hypot(point.x - start.x, point.y - start.y) > 4,
                   !selection.isEmpty {
                    mouseDownPoint = nil
                    pendingCollapse = nil
                    startFileDrag(event: event)
                }
            case .leftMouseUp:
                if let id = pendingCollapse {
                    selection = [id]
                    selectionAnchor = id
                }
                mouseDownPoint = nil
                pendingCollapse = nil
            default:
                break
            }
            return event
        }
    }

    private func moveSelection(by offset: Int) {
        guard !model.results.isEmpty else { return }
        let current = selectionAnchor.flatMap { anchor in
            model.results.firstIndex { $0.id == anchor }
        } ?? (offset > 0 ? -1 : model.results.count)
        let next = min(max(current + offset, 0), model.results.count - 1)
        let id = model.results[next].id
        selection = [id]
        selectionAnchor = id
    }

    var body: some View {
        let selected = selectedItems
        let widths = columnOrder.map { widthBinding(for: $0).wrappedValue }
        return VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                TextField(L10n.t("ファイル名で検索（拡張子を除く、スペース区切りでAND、\" \"でスペースも検索）", "Search by file name (without extension, space-separated AND, quotes keep spaces)"), text: $query)
                    .textFieldStyle(.plain)
                    .font(.title3)
                    .focused($searchFocused)
                    .onSubmit { openSelectedOrFirst() }
                Picker("", selection: $options.nameMatchMode) {
                    ForEach(NameMatchMode.allCases) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .frame(width: 280)
                TextField(L10n.t("拡張子", "Extension"), text: $extensionQuery)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 90)
                    .onSubmit { openSelectedOrFirst() }
                if model.isSearching {
                    ProgressView().controlSize(.small)
                    Button(L10n.t("中止", "Cancel")) { model.cancel() }
                }
            }
            .padding(12)

            Divider()

            HStack(spacing: 14) {
                ForEach($volumes) { $volume in
                    if volume.isLocal {
                        Toggle(volume.name, isOn: $volume.included)
                    }
                }
                if volumes.contains(where: { !$0.isLocal }) {
                    Toggle(L10n.t("ネットワーク", "Network"), isOn: $includeNetwork)
                }
                Button {
                    refreshVolumes()
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .help(L10n.t("マウント中のボリュームを再読み込み", "Reload mounted volumes"))
                Spacer()
                Toggle(L10n.t("隠しファイル", "Hidden files"), isOn: $options.includeHidden)
                Toggle(L10n.t("パスも対象", "Include path"), isOn: $options.matchPath)
            }
            .toggleStyle(.checkbox)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)

            Divider()

            GeometryReader { geometry in
            HStack(spacing: 8) {
                ForEach(Array(columnOrder.enumerated()), id: \.element) { index, column in
                    headerCell(column)
                    if index < columnOrder.count - 1 {
                        columnDivider(left: widthBinding(for: column), leftMin: column.minWidth)
                    }
                }
                columnDivider(left: widthBinding(for: columnOrder.last ?? .modified), leftMin: (columnOrder.last ?? .modified).minWidth)
                Color.clear.frame(width: trailingSpace, height: 1)
            }
            .fixedSize(horizontal: true, vertical: false)
            .frame(width: geometry.size.width, alignment: .leading)
            .clipped()
            }
            .frame(height: 22)
            .padding(.horizontal, 12)
            .padding(.vertical, 4)

            Divider()

            GeometryReader { listGeometry in
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(model.results) { item in
                        ResultRow(item: item, columnOrder: columnOrder,
                                  widths: widths,
                                  trailingSpace: trailingSpace)
                            .equatable()
                            .padding(.horizontal, 12)
                            .padding(.vertical, 2)
                            .frame(width: listGeometry.size.width, alignment: .leading)
                            .clipped()
                            .background(selection.contains(item.id)
                                        ? Color.accentColor.opacity(0.25) : Color.clear)
                            .contentShape(Rectangle())
                            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: {
                                rowFrameStore.frames[item.id] = $0
                            }
                            .onDisappear {
                                // A scrolled-away row must not keep its
                                // old frame: hit-testing would match the
                                // stale position instead of the visible row.
                                rowFrameStore.frames[item.id] = nil
                            }
                            .contextMenu {
                                let items = selection.contains(item.id) ? selectedItems : [item]
                                Button(L10n.t("開く", "Open")) { items.forEach(open) }
                                Button(L10n.t("Finderに表示", "Reveal in Finder")) { reveal(items) }
                                Button(L10n.t("パスをコピー", "Copy Path")) { copyPaths(items) }
                                Divider()
                                Button(L10n.t("削除", "Delete"), role: .destructive) {
                                    pendingDeleteItems = items
                                    showDeleteConfirmation = true
                                }
                            }
                    }
                }
            }
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { listFrame = $0 }
            .focusable()
            .focusEffectDisabled()
            .onKeyPress(.upArrow) { moveSelection(by: -1); return .handled }
            .onKeyPress(.downArrow) { moveSelection(by: 1); return .handled }
            .onKeyPress(.return) {
                if let item = selectedItems.first { open(item) }
                return .handled
            }
            }

            Divider()

            HStack(spacing: 12) {
                Text(model.statusText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if !selection.isEmpty {
                    Text(L10n.t("\(selection.count)件選択中", "\(selection.count) selected"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button(L10n.t("開く", "Open")) { selected.forEach(open) }
                    .disabled(selected.isEmpty)
                Button(L10n.t("Finderに表示", "Reveal in Finder")) { reveal(selected) }
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(selected.isEmpty)
                Button(L10n.t("パスをコピー", "Copy Path")) { copyPaths(selected) }
                    .disabled(selected.isEmpty)
                Button(role: .destructive) {
                    pendingDeleteItems = selected
                    showDeleteConfirmation = true
                } label: {
                    Text(L10n.t("削除", "Delete"))
                }
                .keyboardShortcut(.delete, modifiers: .command)
                .disabled(selected.isEmpty)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }
        .frame(minWidth: 760, minHeight: 480)
        .confirmationDialog(
            L10n.t("\(pendingDeleteItems.count)件をゴミ箱へ移しますか？", "Move \(pendingDeleteItems.count) items to Trash?"),
            isPresented: $showDeleteConfirmation,
            titleVisibility: .visible
        ) {
            Button(L10n.t("ゴミ箱へ移す", "Move to Trash"), role: .destructive) {
                let items = pendingDeleteItems
                pendingDeleteItems = []
                selection.subtract(items.map(\.id))
                _ = model.trashItems(items)
            }
            Button(L10n.t("キャンセル", "Cancel"), role: .cancel) {}
        } message: {
            Text(L10n.t("ネットワークボリューム上のファイルは、ゴミ箱を経由せず即座に削除される場合があります。", "Files on network volumes may be deleted immediately, bypassing the Trash."))
        }
        .onAppear {
            installDragMonitor()
            model.sortOrder = sortOrder
            model.sortAscending = sortAscending
            refreshVolumes()
            searchFocused = true
        }
        .onChange(of: query) {
            rowFrameStore.frames = [:]
            scheduleSearch(save: false)
        }
        .onChange(of: extensionQuery) { scheduleSearch(save: false) }
        .onChange(of: options.nameMatchMode) { scheduleSearch() }
        .onChange(of: volumes) { scheduleSearch() }
        .onChange(of: includeNetwork) { scheduleSearch() }
        .onChange(of: options.includeHidden) { scheduleSearch() }
        .onChange(of: options.matchPath) { scheduleSearch() }
        .onChange(of: sortOrder) {
            sortAscending = sortOrder.defaultAscending
            model.sortOrder = sortOrder
            model.sortAscending = sortAscending
            saveSettings()
            if !model.isSearching { model.sortResults() }
        }
        .onChange(of: sortAscending) {
            model.sortAscending = sortAscending
            saveSettings()
            if !model.isSearching { model.sortResults() }
        }
    }


    @ViewBuilder
    private func headerCell(_ column: SortOrder) -> some View {
        Group {
            columnHeader(column, alignment: .center,
                         width: widthBinding(for: column).wrappedValue)
        }
        .opacity(draggingColumn == column ? 0.4 : 1)
        .simultaneousGesture(
            DragGesture(minimumDistance: 6, coordinateSpace: .global)
                .onChanged { value in
                    if dragStartOrder == nil {
                        dragStartOrder = columnOrder
                        draggingColumn = column
                    }
                    guard let startOrder = dragStartOrder,
                          let from = startOrder.firstIndex(of: column) else { return }
                    // Column pitch: width + divider(6) + spacing(8+8)
                    var remaining = value.translation.width
                    var to = from
                    if remaining > 0 {
                        while to < startOrder.count - 1 {
                            let pitch = widthBinding(for: startOrder[to + 1]).wrappedValue + 22
                            if remaining < pitch / 2 { break }
                            remaining -= pitch
                            to += 1
                        }
                    } else {
                        while to > 0 {
                            let pitch = widthBinding(for: startOrder[to - 1]).wrappedValue + 22
                            if -remaining < pitch / 2 { break }
                            remaining += pitch
                            to -= 1
                        }
                    }
                    var newOrder = startOrder
                    newOrder.move(fromOffsets: IndexSet(integer: from),
                                  toOffset: to > from ? to + 1 : to)
                    if newOrder != columnOrder {
                        withAnimation(.easeInOut(duration: 0.15)) {
                            columnOrder = newOrder
                        }
                    }
                }
                .onEnded { _ in
                    draggingColumn = nil
                    dragStartOrder = nil
                    saveSettings()
                }
        )
    }

    private func widthBinding(for column: SortOrder) -> Binding<Double> {
        switch column {
        case .name: return $nameWidth
        case .volume: return $volumeWidth
        case .size: return $sizeWidth
        case .modified: return $dateWidth
        case .kind: return $kindWidth
        }
    }

    private func columnDivider(left: Binding<Double>, leftMin: Double) -> some View {
        ColumnDivider(leftWidth: left, leftMin: leftMin) {
            saveSettings()
        }
    }

    private func columnHeader(_ order: SortOrder, alignment: Alignment, width: Double) -> some View {
        Button {
            if sortOrder == order {
                sortAscending.toggle()
            } else {
                sortOrder = order
            }
        } label: {
            HStack(spacing: 2) {
                Text(order.displayName)
                    .lineLimit(1)
                    .truncationMode(.tail)
                if sortOrder == order {
                    Image(systemName: sortAscending ? "chevron.up" : "chevron.down")
                        .font(.caption2)
                        .fixedSize()
                }
            }
            .font(.caption)
            .foregroundStyle(sortOrder == order ? .primary : .secondary)
            .frame(width: width, alignment: alignment)
            .clipped()
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func refreshVolumes() {
        let previous = Dictionary(uniqueKeysWithValues: volumes.map { ($0.id, $0.included) })
        volumes = mountedVolumes().map { volume in
            var v = volume
            if let included = previous[volume.id] ?? savedVolumeIncluded[volume.id] {
                v.included = included
            }
            return v
        }
    }

    private func saveSettings() {
        var volumeIncluded = savedVolumeIncluded
        for volume in volumes { volumeIncluded[volume.id] = volume.included }
        savedVolumeIncluded = volumeIncluded
        SettingsStore.save(AppSettings(
            includeNetwork: includeNetwork,
            includeHidden: options.includeHidden,
            matchPath: options.matchPath,
            sortOrderRaw: sortOrder.rawValue,
            sortAscending: sortAscending,
            volumeIncluded: volumeIncluded,
            nameMatchModeRaw: options.nameMatchMode.rawValue,
            nameWidth: nameWidth,
            volumeWidth: volumeWidth,
            sizeWidth: sizeWidth,
            dateWidth: dateWidth,
            trailingSpace: trailingSpace,
            kindWidth: kindWidth,
            columnOrderRaw: columnOrder.map(\.rawValue)
        ))
    }

    private func scheduleSearch(save: Bool = true) {
        if save { saveSettings() }
        debounceTask?.cancel()
        debounceTask = Task {
            try? await Task.sleep(nanoseconds: 250_000_000)
            if Task.isCancelled { return }
            selection = []
            rowFrameStore.frames = [:]
            var searchOptions = options
            searchOptions.extensionFilter = extensionQuery
            model.start(query: query, roots: roots, options: searchOptions)
        }
    }

    private func openSelectedOrFirst() {
        if let item = selectedItems.first ?? model.results.first { open(item) }
    }

    private func open(_ item: SearchItem) {
        NSWorkspace.shared.open(item.url)
    }

    private func reveal(_ items: [SearchItem]) {
        NSWorkspace.shared.activateFileViewerSelecting(items.map(\.url))
    }

    private func copyPaths(_ items: [SearchItem]) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(items.map(\.url.path).joined(separator: "\n"),
                                       forType: .string)
    }
}

@main
struct NameSearchApp: App {
    var body: some Scene {
        WindowGroup("NameSearch") {
            ContentView()
        }
    }
}

// MARK: - Settings persistence

struct AppSettings: Codable {
    var includeNetwork: Bool
    var includeHidden: Bool
    var matchPath: Bool
    var sortOrderRaw: String
    var sortAscending: Bool
    var volumeIncluded: [String: Bool]
    var nameMatchModeRaw: String
    var nameWidth: Double
    var volumeWidth: Double
    var sizeWidth: Double
    var dateWidth: Double
    var trailingSpace: Double
    var kindWidth: Double
    var columnOrderRaw: [String]

    init(
        includeNetwork: Bool = true,
        includeHidden: Bool = false,
        matchPath: Bool = false,
        sortOrderRaw: String = "更新日",
        sortAscending: Bool = false,
        volumeIncluded: [String: Bool] = [:],
        nameMatchModeRaw: String = "を含む",
        nameWidth: Double = 420,
        volumeWidth: Double = 110,
        sizeWidth: Double = 80,
        dateWidth: Double = 150,
        trailingSpace: Double = 0,
        kindWidth: Double = 140,
        columnOrderRaw: [String] = ["ファイル名", "パス", "サイズ", "更新日", "種類"]
    ) {
        self.includeNetwork = includeNetwork
        self.includeHidden = includeHidden
        self.matchPath = matchPath
        self.sortOrderRaw = sortOrderRaw
        self.sortAscending = sortAscending
        self.volumeIncluded = volumeIncluded
        self.nameMatchModeRaw = nameMatchModeRaw
        self.nameWidth = nameWidth
        self.volumeWidth = volumeWidth
        self.sizeWidth = sizeWidth
        self.dateWidth = dateWidth
        self.trailingSpace = trailingSpace
        self.kindWidth = kindWidth
        self.columnOrderRaw = columnOrderRaw
    }

    // Older saved settings may lack newer keys; fall back per-key.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        includeNetwork = try container.decodeIfPresent(Bool.self, forKey: .includeNetwork) ?? true
        includeHidden = try container.decodeIfPresent(Bool.self, forKey: .includeHidden) ?? false
        matchPath = try container.decodeIfPresent(Bool.self, forKey: .matchPath) ?? false
        sortOrderRaw = try container.decodeIfPresent(String.self, forKey: .sortOrderRaw) ?? "更新日"
        sortAscending = try container.decodeIfPresent(Bool.self, forKey: .sortAscending) ?? false
        volumeIncluded = try container.decodeIfPresent([String: Bool].self, forKey: .volumeIncluded) ?? [:]
        nameMatchModeRaw = try container.decodeIfPresent(String.self, forKey: .nameMatchModeRaw) ?? "を含む"
        nameWidth = try container.decodeIfPresent(Double.self, forKey: .nameWidth) ?? 420
        volumeWidth = try container.decodeIfPresent(Double.self, forKey: .volumeWidth) ?? 110
        sizeWidth = try container.decodeIfPresent(Double.self, forKey: .sizeWidth) ?? 80
        dateWidth = try container.decodeIfPresent(Double.self, forKey: .dateWidth) ?? 150
        trailingSpace = try container.decodeIfPresent(Double.self, forKey: .trailingSpace) ?? 0
        kindWidth = try container.decodeIfPresent(Double.self, forKey: .kindWidth) ?? 140
        columnOrderRaw = try container.decodeIfPresent([String].self, forKey: .columnOrderRaw)
            ?? ["ファイル名", "パス", "サイズ", "更新日", "種類"]
    }
}

enum SettingsStore {
    static let key = "NameSearchSettings"

    // 保存済みJSONを読み込む。失敗時は既定値を返す
    static func load() -> AppSettings {
        guard let data = UserDefaults.standard.data(forKey: key) else {
            return AppSettings()
        }
        return (try? JSONDecoder().decode(AppSettings.self, from: data)) ?? AppSettings()
    }

    // JSON化して保存。エンコード失敗は無視する
    static func save(_ settings: AppSettings) {
        guard let data = try? JSONEncoder().encode(settings) else { return }
        UserDefaults.standard.set(data, forKey: key)
    }
}

// MARK: - Resizable column divider
//
// Dragging a divider changes only the width of the column immediately
// to its left. Columns to the right keep their widths and shift with
// the divider; the total width grows or shrinks. Translation is
// measured in global coordinates; in the divider's own coordinate
// space the origin moves as the width changes, which would feed back
// into the translation.

struct ColumnDivider: View {
    @Binding var leftWidth: Double
    let leftMin: Double
    let onEnded: () -> Void
    @State private var startLeft: Double?

    var body: some View {
        Rectangle()
            .fill(Color.secondary.opacity(0.35))
            .frame(width: 1, height: 14)
            .frame(width: 6)
            .contentShape(Rectangle())
            .onHover { hovering in
                if hovering {
                    NSCursor.resizeLeftRight.push()
                } else {
                    NSCursor.pop()
                }
            }
            .gesture(
                DragGesture(minimumDistance: 1, coordinateSpace: .global)
                    .onChanged { value in
                        if startLeft == nil { startLeft = leftWidth }
                        let startL = startLeft ?? leftWidth
                        leftWidth = max(leftMin, startL + value.translation.width)
                    }
                    .onEnded { _ in
                        startLeft = nil
                        onEnded()
                    }
            )
    }
}

// MARK: - Date format (fixed yyyy/MM/dd HH:mm)

private let finderDateFormatter: DateFormatter = {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "ja_JP")
    formatter.dateFormat = "yyyy/MM/dd HH:mm"
    return formatter
}()

func finderDateString(_ date: Date) -> String {
    finderDateFormatter.string(from: date)
}

private let byteCountFormatter: ByteCountFormatter = {
    let formatter = ByteCountFormatter()
    formatter.countStyle = .file
    return formatter
}()

func fileSizeString(_ bytes: Int64) -> String {
    byteCountFormatter.string(fromByteCount: bytes)
}

// MARK: - Icon cache

enum IconCache {
    private static var cache: [String: NSImage] = [:]
    private static let lock = NSLock()

    static func icon(for item: SearchItem) -> NSImage {
        // Apps and packages have individual icons; everything else
        // shares one icon per extension (folders share one too).
        let ext = item.url.pathExtension.lowercased()
        let key = (ext == "app" || ext == "photoslibrary")
            ? item.id
            : (item.isDirectory ? "<folder>" : ext)
        lock.lock()
        defer { lock.unlock() }
        if let cached = cache[key] { return cached }
        let icon = NSWorkspace.shared.icon(forFile: item.url.path)
        cache[key] = icon
        return icon
    }
}

// MARK: - Result row (Equatable so selection changes do not redraw every row)

struct ResultRow: View, Equatable {
    let item: SearchItem
    let columnOrder: [SortOrder]
    let widths: [Double]
    let trailingSpace: Double

    var body: some View {
        HStack(spacing: 8) {
            ForEach(Array(columnOrder.enumerated()), id: \.element) { index, column in
                cell(column, width: widths[index])
                Color.clear.frame(width: 6, height: 1)
            }
            Color.clear.frame(width: trailingSpace, height: 1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .clipped()
    }

    @ViewBuilder
    private func cell(_ column: SortOrder, width: Double) -> some View {
        switch column {
        case .name:
            HStack(spacing: 8) {
                Image(nsImage: IconCache.icon(for: item))
                    .resizable()
                    .frame(width: 20, height: 20)
                Text(item.name)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .frame(width: width, alignment: .leading)
            .clipped()
            .help(item.name)
        case .volume:
            caption(item.parentPath, width: width, alignment: .leading)
                .help(item.parentPath)
        case .size:
            caption(item.isDirectory || item.size == nil ? "—" : fileSizeString(item.size!),
                    width: width, alignment: .trailing)
        case .modified:
            caption(item.modified.map(finderDateString) ?? "—",
                    width: width, alignment: .trailing)
        case .kind:
            caption(item.kind, width: width, alignment: .leading)
        }
    }

    private func caption(_ text: String, width: Double, alignment: Alignment) -> some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .truncationMode(.tail)
            .frame(width: width, alignment: alignment)
    }
}

// MARK: - Dragged file payload

/// AppKit drag source so Finder applies its usual semantics:
/// move within a volume, copy across volumes, Option forces copy,
/// Command forces move, and the copy badge is shown by the system.
/// Pasteboard items are plain file URLs, so receivers that only need
/// the URL never have to materialize file contents.
final class FileDragSource: NSObject, ObservableObject, NSDraggingSource {
    var onMoveEnded: ((Set<String>) -> Void)?
    private var draggedIDs: Set<String> = []

    func begin(items: [SearchItem], event: NSEvent, in view: NSView) {
        draggedIDs = Set(items.map(\.id))
        let location = view.convert(event.locationInWindow, from: nil)
        let draggingItems = items.enumerated().map { index, item -> NSDraggingItem in
            let draggingItem = NSDraggingItem(pasteboardWriter: item.url as NSURL)
            let icon = NSWorkspace.shared.icon(forFile: item.url.path)
            icon.size = NSSize(width: 32, height: 32)
            let offset = CGFloat(min(index, 4)) * 4
            draggingItem.setDraggingFrame(
                NSRect(x: location.x - 16 + offset, y: location.y - 16 - offset,
                       width: 32, height: 32),
                contents: icon)
            return draggingItem
        }
        view.beginDraggingSession(with: draggingItems, event: event, source: self)
    }

    func draggingSession(_ session: NSDraggingSession,
                         sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        [.copy, .move]
    }

    func draggingSession(_ session: NSDraggingSession,
                         endedAt screenPoint: NSPoint,
                         operation: NSDragOperation) {
        if operation == .move {
            onMoveEnded?(draggedIDs)
        }
        draggedIDs = []
    }
}
