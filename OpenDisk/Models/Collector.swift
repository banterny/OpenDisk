import AppKit
import Foundation
import Observation

/// Holds the files/folders the user has gathered for deletion (the
/// DaisyDisk-style "collector"), reports the running total, and performs the
/// actual removal off the main actor.
@MainActor
@Observable
final class Collector {
    private(set) var items: [CollectedFile] = []
    /// A transient message shown when a macOS-protected path was refused;
    /// the Collector bar surfaces it briefly, then it clears itself.
    private(set) var blockedNotice: String?
    private var noticeTask: Task<Void, Never>?
    /// While a macOS-protected item is being dragged, the reason it can't be
    /// collected. The drop zone reads this to refuse the drop and say "no"
    /// *before* the release, rather than explaining afterwards. Set via
    /// `flagDraggedProtected(_:)` when the drag starts.
    private(set) var draggedProtectedReason: String?
    private var dragNoticeTask: Task<Void, Never>?

    /// Live progress while `deleteAll()` runs, so the tray can show what's
    /// being removed and how much has been freed so far (nil when idle).
    private(set) var deletionProgress: DeletionProgress?

    /// Items currently being dragged *out* of the Collector (nil when no
    /// such drag is in flight). Dragging out only ever un-collects: these
    /// drags carry no file URL, so nothing on disk can be moved, copied or
    /// removed by one. (Ported from upstream e9a1158.)
    private(set) var draggingOut: [CollectedFile]?
    /// The Collector's own on-screen frames, in the `.collectorDrop` space:
    /// a drag-out released inside one of these means "never mind, keep it".
    /// Not observed — it changes on every layout pass and drives no view.
    @ObservationIgnored var keepZones: [String: CGRect] = [:]
    private var dragOutTask: Task<Void, Never>?

    struct DeletionProgress: Equatable {
        /// Name of the item currently being removed.
        var currentName: String
        /// Items finished so far, out of the total being deleted.
        var completed: Int
        var total: Int
        /// Bytes reclaimed so far.
        var freedBytes: Int64
    }

    /// Snapshots of `items` before each change, so ⌘Z can pull the last
    /// collected item(s) back out. Capped, and cleared once files are actually
    /// deleted (a real deletion can't be undone).
    private var undoStack: [[CollectedFile]] = []
    private static let maxUndo = 50

    var canUndo: Bool { !undoStack.isEmpty }

    var isEmpty: Bool { items.isEmpty }
    var count: Int { items.count }
    var totalBytes: Int64 { items.reduce(0) { $0 + $1.size } }
    var formattedTotal: String { ByteFormatter.formatFileSize(totalBytes) }

    // MARK: - Building the collection

    func add(_ files: [CollectedFile]) { recordingUndo { files.forEach(appendOne) } }

    func add(_ file: CollectedFile) { recordingUndo { appendOne(file) } }

    /// Adds one real on-disk entry. Rejects synthetic ("::") rows and
    /// missing paths, de-duplicates, and keeps the set disjoint: an entry
    /// already inside a collected folder is skipped, and collecting a folder
    /// drops any of its now-redundant descendants (so the total never
    /// double-counts, and deletion can't fail on an already-removed child).
    private func appendOne(_ file: CollectedFile) {
        // `attributesOfItem`, not `fileExists`: the latter follows
        // symlinks, so a dangling link was silently dropped from a
        // multi-selection. Removing a link never touches its target.
        guard !file.path.hasPrefix("::"),
              (try? FileManager.default.attributesOfItem(atPath: file.path)) != nil,
              !items.contains(where: { $0.path == file.path }) else { return }
        // Never let a macOS-critical location (system folder, home, volume
        // root, …) be collected for deletion.
        if let reason = ProtectedPaths.reason(for: file.path) {
            flagBlocked("“\(file.name)” \(reason)")
            return
        }
        if items.contains(where: { $0.isDirectory && file.path.hasPrefix($0.path + "/") }) { return }
        if file.isDirectory {
            items.removeAll { $0.path.hasPrefix(file.path + "/") }
        }
        items.append(file)
    }

    /// Surfaces a "can't delete this" message for a few seconds.
    private func flagBlocked(_ message: String) {
        blockedNotice = message
        noticeTask?.cancel()
        noticeTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(3.5))
            guard !Task.isCancelled else { return }
            self?.blockedNotice = nil
        }
    }

    /// Records why the item now being dragged can't be collected, so the tray
    /// can refuse it *before* the drop. Self-clears after a few seconds as a
    /// safety net: SwiftUI doesn't reliably report when a drag preview
    /// disappears, so without this the red "can't delete" banner could get
    /// stuck after the drag ended. Pass `nil` to clear it immediately.
    func flagDraggedProtected(_ reason: String?) {
        dragNoticeTask?.cancel()
        draggedProtectedReason = reason
        guard reason != nil else { return }
        dragNoticeTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled else { return }
            self?.draggedProtectedReason = nil
        }
    }

    // MARK: - Dragging items back out

    func beginDragOut(_ files: [CollectedFile]) {
        dragOutTask?.cancel()
        draggingOut = files.filter { contains(path: $0.path) }
    }

    /// The drag session ended. An empty operation means nothing accepted the
    /// drop — it was released over empty space or another app — which is the
    /// "drag it out to discard" gesture, so the items leave the Collector.
    ///
    /// A non-empty operation means a drop target took it, and inside this app
    /// that target is the chart pane, which calls `resolveDragOut(droppedAt:)`
    /// itself. AppKit does not promise which of the two callbacks arrives
    /// first, so rather than resolve here the state is left for the drop
    /// handler, with a short timeout that clears it if none ever claims it.
    func endDragOut(operation: NSDragOperation) {
        guard draggingOut != nil else { return }
        guard operation.isEmpty else {
            let pending = draggingOut
            dragOutTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(2))
                guard !Task.isCancelled, let self, self.draggingOut == pending else { return }
                self.draggingOut = nil
            }
            return
        }
        resolveDragOut(droppedAt: nil)
    }

    /// Settles a drag-out: released back over the Collector keeps the items,
    /// anywhere else removes them from the Collector (undoably). Never
    /// touches the files themselves.
    func resolveDragOut(droppedAt location: CGPoint?) {
        dragOutTask?.cancel()
        guard let files = draggingOut else { return }
        draggingOut = nil
        if let location, keepZones.values.contains(where: { $0.contains(location) }) { return }
        let paths = Set(files.map(\.path))
        recordingUndo { items.removeAll { paths.contains($0.path) } }
    }

    func remove(_ file: CollectedFile) { recordingUndo { items.removeAll { $0.path == file.path } } }
    func clear() { recordingUndo { items.removeAll() } }

    /// Runs a change, recording the prior collection for undo — but only if
    /// the change actually altered it, so a no-op add (a duplicate or a
    /// protected item) doesn't leave a phantom ⌘Z step.
    private func recordingUndo(_ change: () -> Void) {
        let before = items
        change()
        guard items != before else { return }
        undoStack.append(before)
        if undoStack.count > Self.maxUndo { undoStack.removeFirst() }
    }

    /// ⌘Z: restores the collection to just before the last change — pulls the
    /// last collected item(s) back out.
    func undo() {
        guard let previous = undoStack.popLast() else { return }
        items = previous
    }

    /// Whether a path is collected (so the results list can hide it).
    func contains(path: String) -> Bool { items.contains { $0.path == path } }

    /// The collected paths as a set — build once per render pass, then
    /// filter row arrays with O(1) membership instead of paying
    /// `contains(path:)`'s linear scan per row.
    var pathSet: Set<String> { Set(items.lazy.map(\.path)) }

    // MARK: - Deletion

    struct Failure: Sendable { let path: String; let error: String }
    struct Result: Sendable {
        /// Bytes the scan attributed to the removed items. When `mode` is
        /// `.trash` these bytes are *not* reclaimed until the Trash is
        /// emptied, so the UI must not present this as space freed.
        let freedBytes: Int64
        let deletedCount: Int
        let failures: [Failure]
        /// How the items were removed, so callers can word the outcome
        /// truthfully.
        var mode: DeletionMode = .permanent
    }

    /// How collected items are removed.
    enum DeletionMode: String, Sendable {
        /// `trashItem` — recoverable from Finder. Space is not reclaimed
        /// until the Trash is emptied.
        case trash
        /// `removeItem` — an unlink. Reclaims space immediately; no undo.
        case permanent
    }

    /// Removes every collected item. Runs off the main actor; successfully
    /// removed items are pruned from the list.
    ///
    /// The default is `.permanent` so this method's behaviour matches its
    /// name and its long-standing contract. The *user-facing* default is
    /// `.trash` — `CollectorBar` reads the preference and passes it in — so a
    /// mis-drag stays recoverable. See SECURITY-REVIEW.md, finding H1.
    func deleteAll(using mode: DeletionMode = .permanent) async -> Result {
        let targets = items
        let total = targets.count
        var freed: Int64 = 0
        var deleted = 0
        var failures: [Failure] = []

        for (index, file) in targets.enumerated() {
            // Announce what's about to be removed, then do the removal off the
            // main actor. The collection is small (a handful of folders), so
            // hopping back per item to publish progress is negligible.
            deletionProgress = DeletionProgress(
                currentName: file.name, completed: index, total: total, freedBytes: freed
            )
            // Re-check immediately before removal, not only when the item was
            // collected. The collection can sit for minutes while the user
            // decides, and a path can become protected in between (a volume
            // mounts at that point, a symlink is repointed). The check is
            // microseconds against an irreversible operation.
            if let reason = ProtectedPaths.reason(for: file.path) {
                failures.append(Failure(path: file.path, error: "“\(file.name)” \(reason)"))
                continue
            }
            let failure = await Task.detached(priority: .userInitiated) { () -> String? in
                do {
                    switch mode {
                    case .trash:
                        try FileManager.default.trashItem(
                            at: URL(fileURLWithPath: file.path), resultingItemURL: nil
                        )
                    case .permanent:
                        try FileManager.default.removeItem(atPath: file.path)
                    }
                    return nil
                } catch { return error.localizedDescription }
            }.value
            if let failure {
                failures.append(Failure(path: file.path, error: failure))
            } else {
                freed += file.size
                deleted += 1
            }
        }

        let failed = Set(failures.map(\.path))
        items.removeAll { !failed.contains($0.path) }
        deletionProgress = nil
        // Removed files are gone from their old location — there's nothing
        // left to undo back into. (Trashed items are recoverable from Finder,
        // not from here.)
        undoStack.removeAll()
        return Result(
            freedBytes: freed, deletedCount: deleted, failures: failures, mode: mode
        )
    }
}
