import AppKit
import QuickLook
import QuickLookUI
import SwiftUI

/// Analysis of one location (the detail column beside the sidebar): scans
/// it, streams results live, and hosts breadcrumb navigation through them —
/// a split view with the folder list on the left and the rings chart on
/// the right, both updating as the scan runs.
///
/// Leaving a location is a click on another in the sidebar; the Unmount
/// button that used to lead back to a disk picker went with the picker.
/// (Upstream 3a6951d.) Refresh lives in the toolbar, and the breadcrumb
/// path bar sits in the content layer with no custom background.
struct DiskAnalysisView: View {
    let rootPath: String
    let rootName: String
    /// Called when a scan ends with something to show (not an empty or
    /// Full-Disk-Access-blocked result); the window collapses the sidebar.
    /// (Ported from upstream d2958b7.)
    let onScanFinished: () -> Void

    @Environment(ScanAccess.self) private var scanAccess
    @State private var analyzer = DiskAnalyzer()
    @State private var collector = Collector()
    @State private var isCollectorTargeted = false
    @State private var currentPath: String
    /// Back goes up one level; this holds only what Forward can re-enter.
    /// (Ported from upstream 01f7a8e, replacing the breadcrumb history.)
    @State private var history = NavigationHistory()
    /// The row to select once `currentPath` changes — the folder just
    /// left, so going up keeps your place in the list as Finder does.
    @State private var pendingFocus: String?
    @State private var hasInitiallyScanned = false
    @State private var searchText = ""
    @State private var searchPresented = false
    /// Multi-selection (shift-click ranges, ⌘-click toggles) across the
    /// visible list, keyed by path like everything else. A drag from any
    /// selected row carries the whole selection to the Collector.
    @State private var selectedPaths = Set<String>()
    /// The last plainly clicked row — the fixed end of a shift-click range.
    @State private var selectionAnchor: String?
    /// The item shown in the Quick Look panel (spacebar, like Finder);
    /// nil while the panel is closed. (Ported from upstream 8854e7d.)
    @State private var quickLookURL: URL?
    /// Local key-down monitor behind every list shortcut (arrows, Quick
    /// Look, add to Collector…). See `handleKey`.
    @State private var keyMonitor: Any?
    /// Local monitor for mouse side buttons and trackpad swipes (Back and
    /// Forward). Like `keyMonitor` it sees only events already addressed to
    /// this app — nothing is registered system-wide. See
    /// `handleNavigationEvent`.
    @State private var navigationMonitor: Any?
    /// This screen's window, so gestures in other windows (Settings, the
    /// Quick Look panel) are left alone.
    @State private var windowNumber: Int?
    /// The user's shortcut assignments (Settings ▸ Keyboard Shortcuts).
    @State private var keyBindings = KeyBindingStore.shared
    /// Column sort for the directory list (search keeps its own relevance
    /// order). Defaults to largest-first, matching the scan's own ordering.
    @State private var sort: SortField = .size
    @State private var sortAscending = false
    private let totalUsedDiskSpace: Int64
    /// Live capacity of the volume under `rootPath`, for the chart's
    /// free-space wedge; re-read when a scan ends so deletions and the like
    /// show up. (Ported from upstream d628684. It also fed a capacity
    /// readout in the status bar, which the redesign removed.)
    @State private var volumeCapacity: VolumeCapacity?
    @AppStorage(FreeSpaceInfo.defaultsKey) private var showFreeSpace = true
    /// Whether the inspector (chart and Collector) is shown; remembered.
    /// (Ported from upstream 3a6951d.)
    @AppStorage("inspector_visible") private var showInspector = true
    /// Whether `rootPath` is a volume's root rather than a folder on one;
    /// only then is the volume's free space part of the picture.
    /// (Ported from upstream 3a6951d.)
    @State private var isVolumeRoot = false
    /// The list's text size, shared with the View menu's commands.
    /// (Ported from upstream 3a6951d.)
    @AppStorage(ListScale.defaultsKey) private var listScaleLevel = ListScale.defaultLevel
    /// Whether the list is wide enough for the Kind column.
    @State private var listIsWide = true

    init(
        rootPath: String,
        rootName: String = "Computer",
        totalUsedSpace: Int64 = 0,
        onScanFinished: @escaping () -> Void = {}
    ) {
        self.rootPath = rootPath
        self.rootName = rootName
        self.onScanFinished = onScanFinished
        self.totalUsedDiskSpace = totalUsedSpace
        self._currentPath = State(initialValue: rootPath)
    }

    var body: some View {
        // The list column, and the inspector (chart plus Collector) beside
        // it, which ⌥⌘I hides. (Ported from upstream 3a6951d; the path bar
        // moved into the list's header in 3a09ac2.)
        HSplitView {
            mainColumn
                .frame(minWidth: 340, idealWidth: 600, maxWidth: .infinity, maxHeight: .infinity)
            if showInspector {
                inspectorPane
                    .frame(minWidth: 280, idealWidth: 400, maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        // The window's own frame (set on the split view) does the sizing.
        .frame(minHeight: 480, maxHeight: .infinity)
        // Native window title + subtitle: the folder currently shown, its
        // size and item count, updating as you navigate (like Finder). The
        // path bar above the list is the interactive trail.
        .navigationTitle(windowTitle)
        .navigationSubtitle(windowSubtitle)
        .toolbar {
            // Browser-style Back and Forward. Back always goes up one level
            // (it replaced the separate Enclosing Folder button); Forward
            // re-enters what Back just left. (Ported from upstream 01f7a8e.)
            ToolbarItem(placement: .navigation) {
                ControlGroup {
                    Button("Back", systemImage: "chevron.left", action: goBack)
                        .keyboardShortcut("[", modifiers: .command)
                        .disabled(parentPath == nil)
                        .help("Go up one level (⌘[ or ⌘↑)")
                    Button("Forward", systemImage: "chevron.right", action: goForward)
                        .keyboardShortcut("]", modifiers: .command)
                        .disabled(!history.canGoForward)
                        .help("Go back into the folder you just left (⌘])")
                }
                .controlGroupStyle(.navigation)
            }
            ToolbarItem(placement: .primaryAction) {
                Button("Refresh", systemImage: "arrow.clockwise", action: rescanFromTop)
                .keyboardShortcut("r", modifiers: .command)
                .help("Rescan from the top level")
            }
            // Shows or hides the chart and Collector. Only a layout switch:
            // hiding it removes the drop target with it, and collecting
            // anything (⌘⌫, the row menu) brings it back — see the
            // `collector.count` handler below. (Ported from upstream 3a6951d.)
            ToolbarItem(placement: .primaryAction) {
                Button("Inspector", systemImage: "sidebar.right") {
                    showInspector.toggle()
                }
                .keyboardShortcut("i", modifiers: [.command, .option])
                .help(showInspector ? "Hide Inspector (⌥⌘I)" : "Show Inspector (⌥⌘I)")
            }
        }
        .onAppear {
            // List shortcuts, Finder-style. A local monitor rather than
            // .onKeyPress: the list is a plain ScrollView with no focus
            // management, so there is no focused view to receive key
            // presses. (Quick Look ported from upstream 8854e7d, the
            // configurable set from f7551cf.)
            if keyMonitor == nil {
                keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
                    handleKey(event)
                }
            }
            if navigationMonitor == nil {
                navigationMonitor = NSEvent.addLocalMonitorForEvents(
                    matching: [.otherMouseUp, .swipe, .scrollWheel]
                ) { event in
                    handleNavigationEvent(event)
                }
            }
            guard !hasInitiallyScanned else { return }
            hasInitiallyScanned = true
            // Sandboxed (App Store) build: `scan` takes security-scoped
            // access to the granted root, held for as long as this screen —
            // and its scans — is up. A no-op in the non-sandboxed website
            // build.
            Task { await scan(rootPath) }
        }
        // Volume capacity for the free-space wedge. Polled, not read once: free
        // space moves while the window just sits there (macOS reclaiming
        // purgeable space, other apps writing), and a figure that only
        // refreshed when a scan ended drifted visibly from Finder's
        // (upstream issue #9). The read is two resource values off the main
        // thread, and the state is only written when the figure changes, so
        // an idle window re-renders nothing. (Ported from upstream d628684
        // and 628c2e5.)
        .task(id: rootPath) {
            await refreshIsVolumeRoot()
            while !Task.isCancelled {
                await refreshVolumeCapacity()
                try? await Task.sleep(for: .seconds(2))
            }
        }
        .task(id: analyzer.unavailability) {
            await rescanWhenResponding()
        }
        .onChange(of: analyzer.isScanning) { _, isScanning in
            guard !isScanning else { return }
            Task { await refreshVolumeCapacity() }
            if !analyzer.rootItems.isEmpty, !analyzer.needsFullDiskAccess {
                onScanFinished()
            }
        }
        .onDisappear {
            if let keyMonitor {
                NSEvent.removeMonitor(keyMonitor)
                self.keyMonitor = nil
            }
            if let navigationMonitor {
                NSEvent.removeMonitor(navigationMonitor)
                self.navigationMonitor = nil
            }
            quickLookURL = nil
            analyzer.cancelCurrentScan()
            scanAccess.endAccess(toPath: rootPath)
        }
        // Returning from System Settings after enabling Full Disk Access:
        // re-check and retry the scan (works once the app has FDA; if it still
        // fails, a relaunch is needed — the empty state says so).
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            if analyzer.needsFullDiskAccess {
                Task { await scan(rootPath) }
            }
        }
        .onChange(of: searchText) {
            analyzer.updateSearch(query: searchText, scope: .all)
            // The visible list is about to change wholesale; a selection
            // spanning the old rows would silently ride into group drags.
            selectedPaths.removeAll()
            selectionAnchor = nil
        }
        .onChange(of: currentPath) {
            selectedPaths.removeAll()
            selectionAnchor = nil
            if let focus = pendingFocus {
                pendingFocus = nil
                // A synthetic "::" row anchors keyboard focus but is never
                // selected, so it can't ride into a drag.
                if !focus.hasPrefix("::") { selectedPaths = [focus] }
                selectionAnchor = focus
            }
        }
        // The analyzer owns the viewed path and can reset it to the scan
        // root when a fresh tree no longer contains the viewed folder
        // (deleted, then ⌘R). Keep the history in step so the title and
        // path bar never show a folder the list has left.
        .onChange(of: analyzer.currentPath) { _, newPath in
            guard !newPath.isEmpty, newPath != currentPath else { return }
            history.didNavigate(to: newPath)
            currentPath = newPath
        }
        // The Collector must be on screen whenever it holds something: an
        // item collected by keyboard or menu with the inspector hidden
        // would otherwise vanish from the list into a tray the user cannot
        // see (or empty). (The fork's addition.)
        .onChange(of: collector.count) { old, new in
            if new > old, !showInspector { showInspector = true }
        }
        .background(WindowNumberReader { windowNumber = $0 })
        // Make the Collector reachable from the row context menus in the list.
        .environment(collector)
        // ⌘Z pulls the last collected item back out of the Collector. Gated
        // off while the search field is up so it doesn't shadow text undo.
        .background {
            Button("Undo Collect") { collector.undo() }
                .keyboardShortcut("z", modifiers: .command)
                .disabled(!collector.canUndo || searchPresented)
                .opacity(0)
                .accessibilityHidden(true)
            // ⌘= as well as the menu's ⌘+, since + needs Shift on most
            // layouts. (Ported from upstream 3a6951d.)
            Button("Make Text Bigger") {
                listScaleLevel = ListScale(level: listScaleLevel + 1).level
            }
                .keyboardShortcut("=", modifiers: .command)
                .opacity(0)
                .accessibilityHidden(true)
            // ⌘↑ keeps working as "up one level" now that the Enclosing
            // Folder toolbar button has folded into Back.
            Button("Enclosing Folder", action: goBack)
                .keyboardShortcut(.upArrow, modifiers: .command)
                .disabled(parentPath == nil)
                .opacity(0)
                .accessibilityHidden(true)
            // ⌘-letter shortcuts go to macOS as key equivalents, which
            // resolve them for the active keyboard layout; the key monitor
            // leaves them alone (`includingSystemHandled`) except in the
            // Quick Look panel, which these buttons don't reach. Disabled
            // while searching, so ⌘A still selects the search text, and
            // `performShortcut` ignores them while a sheet is up.
            ForEach(KeyAction.allCases) { action in
                if let combo = keyBindings.combo(for: action), let shortcut = combo.systemShortcut {
                    Button(action.title) { performShortcut(action) }
                        .keyboardShortcut(shortcut)
                        .disabled(searchPresented)
                        .opacity(0)
                        .accessibilityHidden(true)
                        .id(combo)
                }
            }
        }
    }

    // MARK: - List column

    /// The list (or search results) over the status bar, or a placeholder
    /// before the first rows arrive.
    @ViewBuilder
    private var mainColumn: some View {
        // Read here, not inside the geometry closure, which runs off the
        // main actor. (Upstream dc6e1c8.)
        let detailMinWidth = listScale.scaled(FileColumns.detailMinWidth)
        VStack(spacing: 0) {
            if !analyzer.rootItems.isEmpty {
                listPane
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .onGeometryChange(for: Bool.self) {
                        $0.size.width >= detailMinWidth
                    } action: { listIsWide = $0 }
                    // HIG (macOS): search lives at the trailing side of the
                    // toolbar. Search starts immediately on typing — the
                    // index answers in milliseconds, so there is no
                    // debounce. Offered once there is something to search.
                    .searchable(
                        text: $searchText,
                        isPresented: $searchPresented,
                        placement: .toolbar,
                        prompt: "Search"
                    )
                ScanStatusBar(
                    isScanning: analyzer.isScanning,
                    phase: analyzer.scanPhase,
                    stepsCompleted: analyzer.scanStepsCompleted,
                    stepsTotal: analyzer.scanStepsTotal,
                    progressFraction: progressFraction,
                    scannedBytes: analyzer.totalDiskScannedBytes,
                    itemsScanned: analyzer.itemsScanned,
                    scanStartDate: analyzer.scanStartDate,
                    scanDuration: analyzer.scanDuration
                )
            } else if analyzer.isScanning || analyzer.isCheckingAvailability {
                // Only visible for the moments before the skeleton lands, or
                // while the location is asked whether it answers.
                ProgressView("Preparing scan…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                emptyStateView
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    // MARK: - List pane

    /// True once the typed query is non-blank; the results list then
    /// replaces the directory list (the chart keeps showing the current
    /// folder for orientation).
    private var isSearchActive: Bool {
        !searchText.trimmingCharacters(in: .whitespaces).isEmpty
    }

    /// The rows currently on screen (browsing or search results), with
    /// collected items dropped — the one array selection ranges, group
    /// drags and the lists all agree on. The synthetic "Purgeable Space"
    /// row has no real path of its own — it's collected via its cache
    /// folders — so it hides once those are all in.
    ///
    /// O(rows) per call: collected membership goes through one Set built
    /// up front (not a linear scan per row), and the purgeable-files
    /// catalog walk runs at most once, outside the filter closure. Callers
    /// in `body` compute this once per evaluation and pass the array down.
    private var visibleItems: [FolderItem] {
        let collected = collector.pathSet
        if isSearchActive {
            return analyzer.searchResults.filter { !collected.contains($0.path) }
        }
        let filtered = analyzer.rootItems.filter { item in
            if item.path == HiddenSpaceInfo.sentinelPath {
                let purgeable = analyzer.collectablePurgeableFiles()
                return !purgeable.allSatisfy { collected.contains($0.path) }
            }
            return !collected.contains(item.path)
        }
        return sortedForDisplay(filtered)
    }

    private enum SortField { case name, size }

    /// Applies the current column sort. "Purgeable Space" sorts by size like
    /// any other row (no longer pinned to the top). Names compare as Finder
    /// does, numbers by value ("file2" before "file10"). (Ported from
    /// upstream 3a6951d.)
    private func sortedForDisplay(_ items: [FolderItem]) -> [FolderItem] {
        switch sort {
        case .name:
            return items.sorted {
                let result = $0.name.localizedStandardCompare($1.name)
                return sortAscending ? result == .orderedAscending : result == .orderedDescending
            }
        case .size:
            return items.sorted { sortAscending ? $0.size < $1.size : $0.size > $1.size }
        }
    }

    /// The selection as collector payloads, in display order. Stale paths
    /// (rows no longer visible) drop out naturally.
    private func selectionFiles(in items: [FolderItem]) -> [CollectedFile] {
        items.filter { selectedPaths.contains($0.path) }.map(CollectedFile.init)
    }

    @ViewBuilder
    private var listPane: some View {
        // One materialization of the row array per evaluation — the lists
        // and the selection payload share it instead of re-filtering and
        // re-sorting per use.
        let items = visibleItems
        let kindWidth = FileColumns.kindWidth(for: items, scale: listScale)
        Group {
            if isSearchActive {
                VStack(spacing: 0) {
                    pathBar
                    Divider()
                    SearchResultsView(
                        items: items,
                        resultsVersion: analyzer.searchResultsVersion,
                        totalMatches: analyzer.searchTotalMatches,
                        isRunning: analyzer.isSearchRunning,
                        resultsArePartial: analyzer.searchResultsArePartial,
                        query: searchText,
                        selectedPaths: selectedPaths,
                        focusedPath: selectionAnchor,
                        showsDetailColumns: showsDetailColumns,
                        kindWidth: kindWidth,
                        selectionFiles: selectionFiles(in: items),
                        onQuickLook: quickLook,
                        onSelect: selectRow,
                        onOpen: openRow
                    )
                }
            } else {
                ScanResultsView(
                    items: items,
                    displayVersion: analyzer.displayVersion,
                    selectedPaths: selectedPaths,
                    focusedPath: selectionAnchor,
                    showsDetailColumns: showsDetailColumns,
                    kindWidth: kindWidth,
                    selectionFiles: selectionFiles(in: items),
                    onQuickLook: quickLook,
                    onSelect: selectRow,
                    onOpen: openRow
                ) {
                    VStack(spacing: 0) {
                        pathBar
                        columnHeader(kindWidth: kindWidth)
                    }
                }
                // A fresh list per folder, so it opens scrolled to the
                // focused row rather than wherever the last folder was.
                // (Ported from upstream 59d87ab.)
                .id(currentPath)
            }
        }
        .environment(\.listScale, listScale)
        // Quick Look panel (spacebar by default, see handleKey). Passing the
        // visible rows lets the panel's arrow keys walk the list in display
        // order, like Finder. Synthetic rows have no on-disk file to show.
        // (Ported from upstream 8854e7d, context-menu entry from 999fae2.)
        .quickLookPreview(
            $quickLookURL,
            in: items.compactMap {
                $0.path.hasPrefix("::") ? nil : URL(fileURLWithPath: $0.path)
            }
        )
    }

    // MARK: - Keyboard shortcuts

    /// Routes a key press to the action it is bound to, or passes it on
    /// untouched. Returning nil consumes the event.
    ///
    /// A local monitor sees every key press in the *app*, not just this
    /// window, so the guards below are what keep the shortcuts from firing
    /// where they don't belong:
    /// - a key repeat only drives the two "move" actions (holding ↓ should
    ///   run down the list; holding ⌘⌫ should not collect row after row);
    /// - nothing is taken from active text editing (the search field — its
    ///   field editor is an NSTextView first responder);
    /// - nothing is taken from a sheet or alert. This guard is the fork's:
    ///   the delete confirmation is presented as a sheet, and its keys must
    ///   reach it whatever the user has bound them to here;
    /// - while the Quick Look panel is key, only the Quick Look shortcut is
    ///   honoured, so the panel keeps its own arrow-key behaviour.
    ///
    /// No shortcut deletes anything. The furthest one goes is
    /// `addToCollector`, which runs the same `collect` as a drop — through
    /// the same `ProtectedPaths` filter — and leaves the items waiting on
    /// the Collector's own confirmation.
    private func handleKey(_ event: NSEvent) -> NSEvent? {
        guard !event.isARepeat || isRepeatable(event) else { return event }
        if event.window?.sheetParent != nil { return event }
        if event.window?.firstResponder is NSTextView { return event }
        let inPreviewPanel = event.window is QLPreviewPanel
        if inPreviewPanel, !keyMatchesQuickLook(event) { return event }
        guard let match = keyBindings.match(event, includingSystemHandled: inPreviewPanel) else {
            return event
        }
        perform(match)
        return nil
    }

    private func performShortcut(_ action: KeyAction) {
        // The key monitor leaves sheets their keys; so do these buttons,
        // whether the event comes from a sheet or a window with one up.
        if let window = NSApp.currentEvent?.window,
           window.sheetParent != nil || window.attachedSheet != nil { return }
        let isRepeat = NSApp.currentEvent?.type == .keyDown && NSApp.currentEvent?.isARepeat == true
        guard !isRepeat || action == .moveDown || action == .moveUp else { return }
        perform(KeyBindingStore.Match(action: action, extendsSelection: false))
    }

    private func isRepeatable(_ event: NSEvent) -> Bool {
        guard let match = keyBindings.match(event) else { return false }
        return match.action == .moveDown || match.action == .moveUp
    }

    private func keyMatchesQuickLook(_ event: NSEvent) -> Bool {
        keyBindings.match(event)?.action == .quickLook
    }

    private func perform(_ match: KeyBindingStore.Match) {
        switch match.action {
        case .moveDown:
            moveFocus(by: 1, extending: match.extendsSelection)
        case .moveUp:
            moveFocus(by: -1, extending: match.extendsSelection)
        case .openSelected:
            openFocusedItem()
        case .enclosingFolder:
            goBack()
        case .addToCollector:
            collectSelection()
        case .quickLook:
            toggleQuickLook()
        case .showInFinder:
            showSelectionInFinder()
        case .selectAll:
            selectAllItems()
        }
    }

    private var focusedItem: FolderItem? {
        let items = visibleItems
        if let anchor = selectionAnchor, let item = items.first(where: { $0.path == anchor }) {
            return item
        }
        return items.first { selectedPaths.contains($0.path) }
    }

    private func moveFocus(by offset: Int, extending: Bool) {
        let items = visibleItems
        guard !items.isEmpty else { return }
        let currentIndex = focusedItem.flatMap { item in items.firstIndex { $0.path == item.path } }
        let nextIndex: Int
        if let currentIndex {
            nextIndex = min(max(currentIndex + offset, 0), items.count - 1)
        } else {
            nextIndex = offset > 0 ? 0 : items.count - 1
        }
        let next = items[nextIndex]
        let selectable = !next.path.hasPrefix("::")
        if extending, selectable {
            selectedPaths.insert(next.path)
            if let current = focusedItem, !current.path.hasPrefix("::") {
                selectedPaths.insert(current.path)
            }
        } else {
            selectedPaths = selectable ? [next.path] : []
        }
        selectionAnchor = next.path
        if quickLookURL != nil, selectable {
            quickLookURL = URL(fileURLWithPath: next.path)
        }
    }

    private func openFocusedItem() {
        guard let item = focusedItem else { return }
        if isSearchActive {
            openSearchResult(item)
        } else if item.isDirectory {
            navigateToFolder(item)
        } else {
            quickLook(item)
        }
    }

    private func collectSelection() {
        let items = visibleItems
        var files = items.filter { selectedPaths.contains($0.path) }.map(CollectedFile.init)
        if files.isEmpty, let item = focusedItem {
            files = [CollectedFile(item)]
        }
        guard !files.isEmpty else { return }
        let nextAnchor = nextFocus(after: files.map(\.path), in: items)
        guard collect(files) else { return }
        selectionAnchor = nextAnchor
        if let nextAnchor, !nextAnchor.hasPrefix("::") {
            selectedPaths = [nextAnchor]
        }
    }

    private func nextFocus(after removed: [String], in items: [FolderItem]) -> String? {
        let removedSet = Set(removed)
        guard let lastIndex = items.lastIndex(where: { removedSet.contains($0.path) }) else {
            return nil
        }
        if let after = items[lastIndex...].first(where: { !removedSet.contains($0.path) }) {
            return after.path
        }
        return items[..<lastIndex].last { !removedSet.contains($0.path) }?.path
    }

    private func toggleQuickLook() {
        if quickLookURL != nil {
            quickLookURL = nil
            return
        }
        guard let target = quickLookTarget else { return }
        quickLookURL = target
        centerQuickLookPanel()
    }

    private func showSelectionInFinder() {
        var paths = visibleItems.filter { selectedPaths.contains($0.path) }.map(\.path)
        if paths.isEmpty, let item = focusedItem, !item.path.hasPrefix("::") {
            paths = [item.path]
        }
        guard !paths.isEmpty else { return }
        NSWorkspace.shared.activateFileViewerSelecting(paths.map { URL(fileURLWithPath: $0) })
    }

    private func selectAllItems() {
        selectedPaths = Set(visibleItems.map(\.path).filter { !$0.hasPrefix("::") })
    }

    /// Context-menu entry point: select the row (so the highlight marks
    /// what's being previewed) and open Quick Look on it.
    private func quickLook(_ item: FolderItem) {
        guard !item.path.hasPrefix("::") else { return }
        selectedPaths = [item.path]
        selectionAnchor = item.path
        quickLookURL = URL(fileURLWithPath: item.path)
        centerQuickLookPanel()
    }

    /// Centers the shared Quick Look panel over the app window instead of
    /// the middle of the screen — the preview belongs to the window it was
    /// invoked from. The SwiftUI modifier creates and shows the panel
    /// asynchronously, so this retries over a few runloop turns until the
    /// panel exists, then nudges it into place (clamped to the screen).
    private func centerQuickLookPanel(attempts: Int = 10) {
        guard quickLookURL != nil else { return }
        guard QLPreviewPanel.sharedPreviewPanelExists(),
              let panel = QLPreviewPanel.shared(), panel.isVisible,
              let window = NSApp.mainWindow else {
            if attempts > 0 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) {
                    centerQuickLookPanel(attempts: attempts - 1)
                }
            }
            return
        }
        var frame = panel.frame
        frame.origin = NSPoint(
            x: window.frame.midX - frame.width / 2,
            y: window.frame.midY - frame.height / 2
        )
        if let screen = (window.screen ?? NSScreen.main)?.visibleFrame {
            frame.origin.x = min(
                max(frame.origin.x, screen.minX),
                max(screen.minX, screen.maxX - frame.width)
            )
            frame.origin.y = min(
                max(frame.origin.y, screen.minY),
                max(screen.minY, screen.maxY - frame.height)
            )
        }
        panel.setFrame(frame, display: true)
    }

    /// What spacebar previews: the first selected row in display order,
    /// falling back to the last plainly clicked row. Synthetic rows have
    /// nothing on disk to preview.
    private var quickLookTarget: URL? {
        let items = visibleItems
        if let selected = items.first(where: {
            selectedPaths.contains($0.path) && !$0.path.hasPrefix("::")
        }) {
            return URL(fileURLWithPath: selected.path)
        }
        if let anchor = selectionAnchor, !anchor.hasPrefix("::"),
           items.contains(where: { $0.path == anchor }) {
            return URL(fileURLWithPath: anchor)
        }
        return nil
    }

    // MARK: - Sortable column header

    private var listScale: ListScale { ListScale(level: listScaleLevel) }

    private var showsDetailColumns: Bool { listIsWide }

    /// The breadcrumb trail, at the top of the list and of search results.
    /// Any segment leaves search. (Ported from upstream 3a09ac2.)
    private var pathBar: some View {
        BreadcrumbBar(
            currentPath: currentPath,
            rootPath: rootPath,
            rootName: rootName,
            sizeOfPath: analyzer.size(ofPath:),
            onNavigate: { navigateLeavingSearch(to: $0) }
        )
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Column titles laid out on the rows' own grid (`FileColumns`), so
    /// they line up at every text size. The size bar's column has no
    /// title, as in Finder. (Ported from upstream 3a6951d and 4574ad8.)
    private func columnHeader(kindWidth: CGFloat) -> some View {
        HStack(spacing: FileColumns.spacing) {
            Color.clear
                .frame(width: listScale.icon, height: 1)
            sortHeaderButton(.name, "Name")
                .frame(maxWidth: .infinity, alignment: .leading)
            sortHeaderButton(.size, "Size")
                .frame(width: listScale.scaled(FileColumns.size), alignment: .trailing)
            Color.clear
                .frame(width: listScale.scaled(FileColumns.bar), height: 1)
            if showsDetailColumns {
                Text("Kind")
                    .frame(width: kindWidth, alignment: .leading)
            }
        }
        .font(.system(size: listScale.headerFontSize, weight: .medium))
        .foregroundStyle(.secondary)
        .lineLimit(1)
        .padding(.horizontal, FileColumns.inset * 2)
        .padding(.vertical, 5)
    }

    private func sortHeaderButton(_ field: SortField, _ label: String) -> some View {
        Button {
            if sort == field {
                sortAscending.toggle()
            } else {
                sort = field
                sortAscending = (field == .name)   // A→Z for name, largest-first for size
            }
        } label: {
            HStack(spacing: 3) {
                Text(label)
                Image(systemName: sortAscending ? "chevron.up" : "chevron.down")
                    .font(.system(size: 8, weight: .bold))
                    .opacity(sort == field ? 1 : 0)   // reserve space so labels don't shift
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // MARK: - Selection

    /// Routes a row click by its keyboard modifiers: shift extends a range
    /// from the anchor, ⌘ toggles membership, and a plain click selects the
    /// row alone. Opening is a double click (`openRow`), as in Finder;
    /// before the redesign a plain click on a folder opened it. The
    /// synthetic "Purgeable Space" row never joins a multi-selection — it
    /// has no real path, and drops already expand it separately — but it
    /// still takes the focus. (Ported from upstream 3a6951d.)
    private func selectRow(_ item: FolderItem) {
        let modifiers = NSApp.currentEvent?.modifierFlags ?? []
        let selectable = !item.path.hasPrefix("::")

        if selectable && modifiers.contains(.shift) {
            let items = visibleItems
            if let anchor = selectionAnchor,
               let anchorIndex = items.firstIndex(where: { $0.path == anchor }),
               let clickedIndex = items.firstIndex(where: { $0.path == item.path }) {
                let range = min(anchorIndex, clickedIndex)...max(anchorIndex, clickedIndex)
                selectedPaths = Set(
                    items[range].map(\.path).filter { !$0.hasPrefix("::") }
                )
            } else {
                selectedPaths = [item.path]
                selectionAnchor = item.path
            }
            return
        }
        if selectable && modifiers.contains(.command) {
            if selectedPaths.contains(item.path) {
                selectedPaths.remove(item.path)
            } else {
                selectedPaths.insert(item.path)
            }
            selectionAnchor = item.path
            return
        }

        selectedPaths = selectable ? [item.path] : []
        selectionAnchor = item.path
    }

    /// A double click (or the row menu's first item, or VoiceOver's
    /// default action): a search hit opens in the list, a folder opens, a
    /// file opens in Quick Look.
    private func openRow(_ item: FolderItem) {
        selectionAnchor = item.path
        if isSearchActive {
            selectedPaths.removeAll()
            openSearchResult(item)
        } else if item.isDirectory {
            selectedPaths.removeAll()
            navigateToFolder(item)
        } else {
            quickLook(item)
        }
    }

    /// Opening a result jumps to it in the normal browsing UI: a folder
    /// opens itself, a file reveals its containing folder. Search
    /// dismisses so the destination is immediately browsable.
    private func openSearchResult(_ item: FolderItem) {
        let destination = item.isDirectory
            ? item.path
            : (item.path as NSString).deletingLastPathComponent
        searchPresented = false
        searchText = ""
        navigateToPath(destination)
    }

    // MARK: - Inspector (chart and Collector)

    @ViewBuilder
    private var inspectorPane: some View {
        VStack(spacing: 0) {
            Group {
                if let chartRoot = analyzer.chartRoot {
                    RingsChartView(
                        root: chartRoot,
                        freeBytes: chartFreeBytes,
                        onSelectDirectory: { navigateLeavingSearch(to: $0) },
                        onSelectCenter: {
                            exitSearch()
                            goBack()
                        }
                    )
                } else if analyzer.isScanning || !analyzer.rootItems.isEmpty {
                    // The chart needs hierarchy; during the skeleton phase
                    // (before the first scan snapshot) there is none yet.
                    ProgressView()
                        .controlSize(.small)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    // Empty or unreadable location: the list column says why.
                    Color.clear
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(8)
            // Room for the Collector footer, which floats over the bottom
            // of the pane rather than taking a row of its own, so the
            // chart keeps its size as the footer changes height.
            // (Ported from upstream fb76404.)
            .padding(.bottom, Self.collectorReservedHeight)
        }
        // The collector's expanded file list floats up over the graph (see
        // CollectorBar).
        .overlay(alignment: .bottom) {
            CollectorBar(collector: collector, isTargeted: isCollectorTargeted) { _ in
                // Files were removed — rescan the root and return to the top
                // so the freed space is reflected immediately.
                history.reset()
                currentPath = rootPath
                Task { await scan(rootPath) }
            }
        }
        // Dropping anywhere on the chart side collects the file; the collector
        // bar lights up while a drag hovers. The named space lets the
        // Collector tell a drop back onto itself (keep) from a drop elsewhere
        // in this pane (remove) when one of its own items is dragged out.
        .coordinateSpace(.collectorDrop)
        // `InAppFileDropTarget` refuses anything that did not start inside
        // this app, and never reads the pasteboard. (H4)
        .overlay {
            InAppFileDropTarget(
                onTargetChange: { isCollectorTargeted = $0 },
                perform: handleCollectorDrop
            )
        }
    }

    private static let collectorReservedHeight: CGFloat = 64

    /// Free space to draw on the chart, or nil for no wedge. Only at the
    /// scan root, and only when that root is a volume: deeper down — or in
    /// a scanned folder — the ring shows one folder, and "free space on the
    /// disk" is not a part of a folder. Uses `available` (free plus
    /// purgeable), so the wedge agrees with the sidebar and with Finder.
    private var chartFreeBytes: Int64? {
        guard showFreeSpace, isVolumeRoot, currentPath == rootPath,
              let capacity = volumeCapacity, capacity.available > 0
        else { return nil }
        return capacity.available
    }

    /// Handles a drop on the chart pane. `files` comes from the in-process
    /// drag source, never from the pasteboard (see `InAppFileDropTarget`).
    /// (Ported from upstream e9a1158/43e4967.)
    private func handleCollectorDrop(_ files: [CollectedFile], at location: CGPoint) -> Bool {
        // One of the Collector's own items coming back: this is a "take it
        // out of the Collector" gesture, not a new collection.
        if collector.draggingOut != nil {
            collector.resolveDragOut(droppedAt: location)
            return true
        }
        return collect(files)
    }

    /// Adds `files` to the Collector, minus anything macOS-protected. The
    /// one entry point for both a drop and the keyboard shortcut, so the two
    /// cannot drift apart in what they let through. Returns false when
    /// nothing was collectable.
    @discardableResult
    private func collect(_ files: [CollectedFile]) -> Bool {
        // The "Purgeable Space" row expands to its real, deletable cache
        // folders (its size is the sum of those, so the collected total
        // matches).
        let expanded = files.flatMap { file in
            file.path == HiddenSpaceInfo.sentinelPath
                ? analyzer.collectablePurgeableFiles()
                : [file]
        }
        // The drag ended here — clear the "can't delete" flag right away.
        collector.flagDraggedProtected(nil)
        // Refuse macOS-protected items outright: the drop bounces back
        // (the Collector already showed why while it was hovering).
        let allowed = expanded.filter { ProtectedPaths.reason(for: $0.path) == nil }
        guard !allowed.isEmpty else { return false }
        collector.add(allowed)
        // Collected rows leave the list; don't leave ghost selections.
        selectedPaths.subtract(allowed.map(\.path))
        return true
    }

    /// Refresh rescans the whole scan root and returns to the top, rather
    /// than rescanning only the folder on screen. `scanDirectory` replaces
    /// the analyzer's tree with one rooted at whatever path it is given, so
    /// refreshing a subfolder used to discard the rest of the disk: every
    /// folder above it then needed a fresh scan to show again. The scan
    /// cache keeps a whole-root rescan quick. (Ported from upstream c59457a.)
    private func rescanFromTop() {
        history.reset()
        currentPath = rootPath
        Task { await scan(rootPath) }
    }

    /// Fraction of the device's used space scanned so far, or nil (an
    /// indeterminate bar) when the device's usage is unknown.
    private var progressFraction: Double? {
        guard totalUsedDiskSpace > 0 else { return nil }
        return min(1.0, Double(analyzer.totalDiskScannedBytes) / Double(totalUsedDiskSpace))
    }

    private func refreshVolumeCapacity() async {
        let path = rootPath
        guard let capacity = await VolumeProbe.shared.run(
            "capacity:" + path, timeout: VolumeProbe.timeout,
            { DeviceMonitor.volumeCapacity(ofPath: path) }
        ) else { return }
        if capacity != volumeCapacity { volumeCapacity = capacity }
    }

    /// Every scan from this view starts here. The App Store build's
    /// bookmark is resolved through `VolumeProbe`, because resolving one
    /// for a volume that has stopped answering blocks; it used to run
    /// synchronously on the main actor. (Ported from upstream 14f710e.)
    private func scan(_ path: String) async {
        await scanAccess.beginAccessWithoutBlocking(toPath: rootPath)
        await analyzer.scanDirectory(path)
    }

    /// While the location is "not responding", re-asks it every 2 seconds
    /// and rescans once it answers. Runs only in that state: the task is
    /// keyed on `analyzer.unavailability`, so it is cancelled as soon as
    /// that changes or the view goes away.
    private func rescanWhenResponding() async {
        guard analyzer.unavailability == .notResponding else { return }
        let path = rootPath
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            let availability = await VolumeProbe.shared.availability(ofPath: path)
            guard !Task.isCancelled else { return }
            if availability != .notResponding {
                Task { await scan(path) }
                return
            }
        }
    }

    /// `isVolumeKey` reads the volume, so it goes through `VolumeProbe`:
    /// read inline on the main actor, as before, it could block there on a
    /// volume that has stopped answering.
    private func refreshIsVolumeRoot() async {
        let path = rootPath
        let isVolume = await VolumeProbe.shared.run(
            "is-volume:" + path, timeout: VolumeProbe.timeout
        ) {
            (try? URL(fileURLWithPath: path).resourceValues(forKeys: [.isVolumeKey]))?.isVolume ?? false
        }
        if let isVolume { isVolumeRoot = isVolume }
    }

    // MARK: - Window title

    /// The folder currently shown — the device name at the scan root, the
    /// last path component when browsing deeper, or the synthetic name for
    /// "::" locations. Updates as you navigate, like Finder's window title.
    private var windowTitle: String {
        if currentPath == rootPath { return rootName }
        if currentPath.hasPrefix("::") { return String(currentPath.dropFirst(2)) }
        return (currentPath as NSString).lastPathComponent
    }

    /// The size and item count of what's on screen, beside the title once
    /// known (they used to sit in the status bar). (Ported from upstream
    /// 3a6951d.)
    private var windowSubtitle: String {
        guard analyzer.displayedTotalBytes > 0 else {
            return analyzer.isScanning ? "Scanning…" : ""
        }
        let count = analyzer.rootItems.count
        return "\(ByteFormatter.formatFileSize(analyzer.displayedTotalBytes)) · \(count.formatted()) \(count == 1 ? "item" : "items")"
    }

    // MARK: - Empty state

    @ViewBuilder
    private var emptyStateView: some View {
        if let unavailability = analyzer.unavailability {
            ContentUnavailableView {
                if unavailability == .notResponding {
                    Label("Location Not Responding", systemImage: "externaldrive.badge.exclamationmark")
                } else {
                    Label("Location Not Available", systemImage: "externaldrive.badge.xmark")
                }
            } description: {
                if unavailability == .notResponding {
                    Text("\(rootName) isn't responding. If it's a network volume, make sure the server or device is on and connected, then try again. You can also choose another location in the sidebar.")
                } else {
                    Text("OpenDisk can't open \(rootName). It may have been disconnected or ejected. Reconnect it and try again, or choose another location in the sidebar.")
                }
            } actions: {
                Button("Try Again") {
                    Task { await scan(rootPath) }
                }
                .buttonStyle(.borderedProminent)
            }
        } else if analyzer.needsFullDiskAccess {
            ContentUnavailableView {
                Label("Full Disk Access Required", systemImage: "exclamationmark.shield")
            } description: {
                Text("OpenDisk needs Full Disk Access to analyze your entire system. Turn it on in System Settings, then **quit and reopen OpenDisk** — macOS only applies the change to a freshly launched app.")
            } actions: {
                Button("Open System Settings") {
                    FullDiskAccess.openSystemSettings()
                }
                .buttonStyle(.borderedProminent)
                Button("Quit & Reopen") {
                    FullDiskAccess.relaunch()
                }
            }
        } else if analyzer.unreadableDirectories > 0 {
            // The scan ran but couldn't open what it was pointed at — a
            // revoked folder grant, permissions, or a volume that went
            // away. Without this, a denied scan looks like an empty disk.
            ContentUnavailableView {
                Label("Couldn't Read This Location", systemImage: "lock.slash")
            } description: {
                Text("macOS denied access to this location. Check its permissions — or remove and re-grant it — then rescan.")
            } actions: {
                Button("Rescan") {
                    Task { await scan(rootPath) }
                }
                .buttonStyle(.borderedProminent)
            }
        } else {
            ContentUnavailableView(
                "Nothing to Show",
                systemImage: "folder",
                description: Text("This folder is empty, or nothing in it was large enough to scan.")
            )
        }
    }

    // MARK: - Navigation

    private func navigateToFolder(_ item: FolderItem) {
        guard item.isDirectory else { return }
        navigateToPath(item.path)
    }

    /// The folder enclosing the one on screen, or nil at the scan root.
    /// Never leaves the scan root — see `NavigationHistory.parent`.
    /// (Ported from upstream 59a83ec; moved into the model by 01f7a8e.)
    private var parentPath: String? {
        NavigationHistory.parent(of: currentPath, root: rootPath)
    }

    /// Back: up one level, highlighting the folder we came from. (Before
    /// upstream 01f7a8e, Back retraced the breadcrumb history and a
    /// separate Enclosing Folder button went up; after a jump via search
    /// or a chart ring those led to different places.)
    private func goBack() {
        guard let parentPath else { return }
        guard showContents(of: parentPath) else { return }
        history.didGoBack(from: currentPath)
        pendingFocus = NavigationHistory.childLeading(to: currentPath, from: parentPath)
            ?? (currentPath.hasPrefix("::") ? currentPath : nil)
        currentPath = parentPath
    }

    /// Forward: re-enters the folder Back just left.
    private func goForward() {
        guard let target = history.forwardTarget, target != currentPath else { return }
        guard showContents(of: target) else { return }
        _ = history.goForward()
        currentPath = target
    }

    /// Closes search, if it is up. A no-op otherwise, so callers need not
    /// check.
    private func exitSearch() {
        guard isSearchActive || searchPresented else { return }
        searchPresented = false
        searchText = ""
    }

    /// Navigation from the path bar or the chart: those stay visible over
    /// search results, and using them means "take me there", so search
    /// closes first. (Ported from upstream 3a6951d.)
    private func navigateLeavingSearch(to path: String) {
        exitSearch()
        navigateToPath(path)
    }

    private func navigateToPath(_ path: String) {
        guard path != currentPath else { return }
        guard showContents(of: path) else { return }
        history.didNavigate(to: path)
        // Jumping up via a breadcrumb highlights the branch we came from.
        pendingFocus = NavigationHistory.childLeading(to: currentPath, from: path)
        currentPath = path
    }

    /// Mouse side buttons and trackpad swipes: the same gestures Finder and
    /// Safari use for Back and Forward. Returning nil swallows the event;
    /// anything not ours is passed on untouched. Only this screen's window
    /// is handled, and never while search results replace the list.
    private func handleNavigationEvent(_ event: NSEvent) -> NSEvent? {
        guard event.windowNumber == windowNumber, !isSearchActive else { return event }
        switch event.type {
        case .otherMouseUp:
            switch event.buttonNumber {
            case 3: goBack()
            case 4: goForward()
            default: return event
            }
            return nil
        case .swipe:
            if event.deltaX > 0 {
                goBack()
            } else if event.deltaX < 0 {
                goForward()
            } else {
                return event
            }
            return nil
        case .scrollWheel:
            return trackTwoFingerSwipe(event) ? nil : event
        default:
            return event
        }
    }

    /// A horizontal two-finger trackpad swipe, honoured only when the user
    /// has "Swipe between pages" on (`isSwipeTrackingFromScrollEventsEnabled`)
    /// and only when there is somewhere to go, so ordinary horizontal
    /// scrolling is never stolen.
    private func trackTwoFingerSwipe(_ event: NSEvent) -> Bool {
        guard NSEvent.isSwipeTrackingFromScrollEventsEnabled,
              event.phase == .began, event.hasPreciseScrollingDeltas,
              abs(event.scrollingDeltaX) > abs(event.scrollingDeltaY)
        else { return false }
        let canGoBack = parentPath != nil
        let canGoForward = history.canGoForward
        // Swiping right (positive amount) goes back, swiping left forward.
        if event.scrollingDeltaX > 0 ? !canGoBack : !canGoForward { return false }
        var handled = false
        event.trackSwipeEvent(
            options: [.lockDirection, .clampGestureAmount],
            dampenAmountThresholdMin: canGoForward ? -1 : 0,
            max: canGoBack ? 1 : 0
        ) { amount, phase, isComplete, _ in
            guard phase == .ended, !handled else { return }
            handled = true
            MainActor.assumeIsolated {
                if amount > 0 { goBack() } else if amount < 0 { goForward() }
            }
        }
        return true
    }

    /// Serves the path from the scanned tree when possible. A path missing
    /// from the tree gets a fresh scan — unless a scan is already running,
    /// in which case that path simply has not been discovered yet and the
    /// navigation is refused (returns false) rather than restarting the
    /// scan.
    private func showContents(of path: String) -> Bool {
        if analyzer.navigateToPath(path) { return true }
        // Synthetic paths ("::"-prefixed) resolve in the analyzer or not
        // at all — they must never fall through to a filesystem scan.
        guard !analyzer.isScanning, !path.hasPrefix("::") else { return false }
        Task { await scan(path) }
        return true
    }
}

/// Reports the number of the window this view lands in, so the navigation
/// monitor can ignore events addressed to any other window.
private struct WindowNumberReader: NSViewRepresentable {
    let onChange: (Int?) -> Void

    func makeNSView(context: Context) -> ReaderView {
        let view = ReaderView()
        view.onChange = onChange
        return view
    }

    func updateNSView(_ nsView: ReaderView, context: Context) {
        nsView.onChange = onChange
    }

    final class ReaderView: NSView {
        var onChange: ((Int?) -> Void)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            let number = window?.windowNumber
            // Deferred: writing SwiftUI state during a view update is
            // undefined behaviour.
            DispatchQueue.main.async { [weak self] in
                self?.onChange?(number)
            }
        }
    }
}

#Preview {
    NavigationSplitView {
        EmptyView()
    } detail: {
        DiskAnalysisView(rootPath: "/", totalUsedSpace: 500_000_000_000)
    }
}

private extension KeyCombo {
    var systemShortcut: KeyboardShortcut? {
        guard let key = systemKey else { return nil }
        var flags: EventModifiers = []
        if modifiers.contains(.command) { flags.insert(.command) }
        if modifiers.contains(.shift) { flags.insert(.shift) }
        if modifiers.contains(.option) { flags.insert(.option) }
        if modifiers.contains(.control) { flags.insert(.control) }
        return KeyboardShortcut(KeyEquivalent(key), modifiers: flags)
    }
}
