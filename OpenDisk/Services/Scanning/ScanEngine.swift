import Darwin
import Foundation
import Synchronization

/// Thread-safe cancellation signal shared between the async world and the
/// blocking scan workers. An atomic, not a lock: workers poll it once per
/// directory, and relaxed ordering suffices for a monotonic latch whose
/// only effect is an early return.
final class CancellationFlag: Sendable {
    private let state = Atomic(false)

    var isCancelled: Bool { state.load(ordering: .relaxed) }
    func cancel() { state.store(true, ordering: .relaxed) }
}

/// Assembles displayable snapshots of a scan in flight.
///
/// Scanner components register thread-safe partial-tree providers under
/// stable keys as they start, and the scan plan installs a composer that
/// combines those snapshots exactly the way the final result is composed —
/// so a partial snapshot is always a smaller version of the eventual
/// result, never a differently shaped one.
private final class PartialResultAssembler: Sendable {

    private struct State {
        var providers: [String: PartialTreeProvider] = [:]
        var compose: (@Sendable ([String: FileTree]) -> FileTree)?
    }

    private let state = Mutex(State())

    func register(_ key: String, provider: @escaping PartialTreeProvider) {
        state.withLock { $0.providers[key] = provider }
    }

    func setComposer(_ compose: @escaping @Sendable ([String: FileTree]) -> FileTree) {
        state.withLock { $0.compose = compose }
    }

    /// Snapshots every registered component and composes them, or nil until
    /// a composer and at least one provider are installed. Blocking (tree
    /// copies plus an O(n) size roll-up): call from a background queue.
    func assemble() -> FileTree? {
        let (providers, compose) = state.withLock { ($0.providers, $0.compose) }
        guard let compose, !providers.isEmpty else { return nil }
        return compose(providers.mapValues { $0() })
    }
}

/// The production scanner: parallel `getattrlistbulk` traversal, composed
/// across volumes.
///
/// Strategy selection:
/// - Scanning `/` composes several volumes: a single traversal of "/"
///   covers the volume group through the live firmlink namespace, and every
///   other volume mounted under `/System/Volumes` (Preboot, VM, Update, ...)
///   is grafted in — matching what "used space on this Mac" actually means
///   on a volume-group system.
/// - Every other scan (external drives, subtree rescans, all fallbacks)
///   uses the traversal scanner.
///
/// (The `searchfs` catalog path for HFS+ is gone: it was slower than
/// traversal on every filesystem that matters, and any concurrent volume
/// mutation aborted it with EBUSY. Removed with upstream ddc3646, with the
/// dead `CatalogScanner`/`searchfs` sources deleted rather than left
/// excluded from the build.)
///
/// While the scan runs, the engine streams `.partial` snapshots — the
/// same composition applied to whatever each scanner has discovered so
/// far — so the UI can show live, monotonically growing results.
///
/// All blocking work runs on dedicated dispatch queues, never on the Swift
/// concurrency cooperative pool.
final class ScanEngine: DiskScanning {

    /// Cadence of lightweight `.progress` events.
    private static let progressInterval: Duration = .milliseconds(33)
    /// Cadence of `.partial` tree snapshots while the tree is small. Each
    /// snapshot costs an O(n) copy and roll-up of everything scanned so
    /// far (and the next tree mutation pays a copy-on-write duplication),
    /// so as the tree grows the cadence backs off — see the multiplier
    /// below — keeping snapshot overhead a bounded fraction of scan time.
    private static let minPartialSnapshotInterval: Duration = .milliseconds(500)
    /// High ceiling by design: on multi-million-node scans one snapshot
    /// can cost seconds, and a low cap would defeat the overhead bound —
    /// snapshots simply become sparse late in a huge scan, when the
    /// top-level picture has already stabilized anyway.
    private static let maxPartialSnapshotInterval: Duration = .seconds(15)
    /// The next snapshot waits at least this many times the cost of the
    /// last one, bounding worst-case overhead to roughly 1/multiplier of
    /// the scan (assembly time is the best available proxy for the
    /// copy-on-write stall the snapshot also inflicts on scan workers).
    private static let snapshotBackoffMultiplier = 8

    /// Process-wide tuning, applied once: favor scan I/O and raise the
    /// file-descriptor ceiling for the worker pool.
    private static let processTuning: Void = {
        setiopolicy_np(IOPOL_TYPE_DISK, IOPOL_SCOPE_PROCESS, IOPOL_IMPORTANT)
        var limits = rlimit()
        if getrlimit(RLIMIT_NOFILE, &limits) == 0 {
            limits.rlim_cur = min(65_536, limits.rlim_max)
            setrlimit(RLIMIT_NOFILE, &limits)
        }
    }()

    private static let dataVolumeMountPoint = "/System/Volumes/Data"
    private static let systemVolumesDirectory = "/System/Volumes"

    /// No timeout on a local disk file system: there the call can be held
    /// up by a macOS permission prompt (removable volumes, protected
    /// folders), which must be waited out, not reported as "not
    /// responding". (Ported from upstream 14f710e.)
    func availability(of path: String) async -> VolumeAvailability {
        let timeout = VolumeAttributes.isOnDiskFileSystemWithoutWaiting(path) ? nil : VolumeProbe.timeout
        return await VolumeProbe.shared.availability(ofPath: path, timeout: timeout)
    }

    func scan(
        path: String,
        onEvent: @escaping @Sendable (ScanEvent) -> Void
    ) async -> ScanResult {
        _ = Self.processTuning

        let metrics = ScanMetrics()
        let cancellation = CancellationFlag()
        let assembler = PartialResultAssembler()

        let progressTask = Task {
            var lastEmitted: ScanProgress?
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.progressInterval)
                let snapshot = metrics.snapshot()
                // Quiet stretches (e.g. one worker stuck in a huge
                // directory) emit nothing new; skip the no-op event.
                guard snapshot != lastEmitted else { continue }
                lastEmitted = snapshot
                onEvent(.progress(snapshot))
            }
        }

        // Snapshot assembly is real CPU work; run it on its own queue so it
        // never blocks the cooperative pool, and serially so a slow
        // assembly skips ticks instead of piling up.
        let snapshotQueue = DispatchQueue(
            label: "OpenDisk.ScanEngine.partials", qos: .userInitiated
        )
        let partialTask = Task {
            var sequence = 0
            var interval = Self.minPartialSnapshotInterval
            let clock = ContinuousClock()
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                guard !Task.isCancelled else { break }
                let assembleStart = clock.now
                let tree: FileTree? = await withCheckedContinuation { continuation in
                    snapshotQueue.async { continuation.resume(returning: assembler.assemble()) }
                }
                interval = min(
                    Self.maxPartialSnapshotInterval,
                    max(
                        Self.minPartialSnapshotInterval,
                        (clock.now - assembleStart) * Self.snapshotBackoffMultiplier
                    )
                )
                guard let tree, !Task.isCancelled else { continue }
                sequence += 1
                onEvent(.partial(PartialScanResult(sequence: sequence, tree: tree)))
            }
        }

        defer {
            progressTask.cancel()
            partialTask.cancel()
            onEvent(.progress(metrics.snapshot()))
        }

        let tree = await withTaskCancellationHandler {
            await Self.performScan(
                path: path, metrics: metrics,
                cancellation: cancellation, assembler: assembler
            )
        } onCancel: {
            cancellation.cancel()
        }

        return ScanResult(
            rootPath: path, tree: tree,
            unreadableDirectories: metrics.unreadableDirectories
        )
    }

    // MARK: - Blocking scan pipeline

    /// Dedicated queue for the blocking scan steps. A custom concurrent
    /// queue, NOT `DispatchQueue.global(qos:)`: a global queue runs each
    /// block at the QoS propagated from its submitter, so a submission
    /// from an unspecified-QoS context executes at base priority 0 — and
    /// that thread goes on to seed the traversal pool's semaphore and wait
    /// on its DispatchGroup, a priority inversion against the
    /// `.userInitiated` workers (flagged by the Thread Performance
    /// Checker). A custom queue's own QoS is a floor no block runs below.
    /// (Ported from upstream 3ac9188.)
    private static let offloadQueue = DispatchQueue(
        label: "OpenDisk.ScanEngine.offload",
        qos: .userInitiated,
        attributes: .concurrent
    )

    /// Runs one heavy, synchronous/blocking scan step on a dedicated
    /// background thread — never the Swift concurrency cooperative pool
    /// (mirrors the dispatch the old top-level scan entry used).
    private static func offload<T: Sendable>(
        _ work: @escaping @Sendable () -> T
    ) async -> T {
        await withCheckedContinuation { continuation in
            offloadQueue.async {
                continuation.resume(returning: work())
            }
        }
    }

    private static func performScan(
        path: String,
        metrics: ScanMetrics,
        cancellation: CancellationFlag,
        assembler: PartialResultAssembler
    ) async -> FileTree {
        let isCancelled: @Sendable () -> Bool = { cancellation.isCancelled }

        if path == "/" {
            return await scanBootVolumeGroup(
                metrics: metrics, isCancelled: isCancelled, assembler: assembler
            )
        }

        let scanPath = resolveDataVolumeAlias(path)
        let subtreeKey = "subtree"
        assembler.setComposer { trees in
            var tree = trees[subtreeKey] ?? FileTree(rootName: path)
            tree.rollUpDirectorySizes()
            return tree
        }

        let scanned = await scanRootTreeUsingCache(
            path: scanPath, rootName: path,
            allowedDevices: subtreeAllowedDevices(forScanRoot: scanPath),
            metrics: metrics, isCancelled: isCancelled,
            registerPartial: { assembler.register(subtreeKey, provider: $0) }
        )
        // Rolling up a multi-million-node tree is heavy: keep it off the pool.
        return await offload {
            var tree = scanned
            tree.rollUpDirectorySizes()
            return tree
        }
    }

    /// Some entries shown at "/" exist only in the Data volume's
    /// namespace; translate so rescanning them works, while presenting
    /// results under the requested path.
    private static func resolveDataVolumeAlias(_ path: String) -> String {
        guard !FileManager.default.fileExists(atPath: path) else { return path }
        let dataPath = dataVolumeMountPoint + path
        return FileManager.default.fileExists(atPath: dataPath) ? dataPath : path
    }

    // MARK: - Scan cache

    /// Scans `path` through the on-disk cache when possible: a cached
    /// tree plus an FSEvents journal replay turns a repeat scan into a
    /// splice of only the directories that changed since — the cached
    /// tree also appears in full as the very first partial snapshot.
    /// Falls back to (and refreshes the cache from) a full scan whenever
    /// the cache or journal cannot answer reliably.
    private static func scanRootTreeUsingCache(
        path: String,
        rootName: String,
        allowedDevices: Set<dev_t>,
        metrics: ScanMetrics,
        isCancelled: @escaping @Sendable () -> Bool,
        registerPartial: @escaping @Sendable (@escaping PartialTreeProvider) -> Void
    ) async -> FileTree {
        // Captured before any reading so changes made during this scan
        // replay into the next one.
        let startEventID = FSEventsChangeJournal.currentEventID
        // Taken *after* the event ID, so anything born later than this date
        // is certain to have its creation in the journal replayed next time
        // — the property `IncrementalUpdater`'s hard-link rule depends on.
        // (Ported from upstream d987b27.)
        let startedAt = Date()

        // Once the cached tree is on screen, the full traversal below must
        // not replace it with its own partial snapshots: those start near
        // empty and grow, so the window would shrink to nothing and refill.
        // The cached tree stays up until the finished scan replaces it.
        // (Ported from upstream 78f5f92.)
        var showsCachedTree = false

        if let (header, fileBytes) = ScanCache.peek(forRoot: path) {
            let cacheAge = startedAt.timeIntervalSince(header.capturedAt)
            if cacheAge > maxReplayAge {
                // Too old to replay: the journal would take longer to stream
                // than a fresh traversal, so skip straight to one, showing the
                // old tree meanwhile. The load is not awaited, so traversal
                // starts at once; the read itself still runs on the offload
                // queue — upstream does it in `Task.detached`, which would put
                // a large blocking file read on the cooperative pool. If the
                // load fails, this scan simply shows no partial results.
                showsCachedTree = true
                Task {
                    let cached = await offload { ScanCache.load(forRoot: path) }
                    guard let cached,
                          cached.tree.name(of: FileTree.rootID) == rootName,
                          !isCancelled()
                    else { return }
                    let snapshot = cached.tree
                    registerPartial { snapshot }
                }
            } else {
                // The replay needs only the header's event ID, so it starts
                // immediately — concurrent with the (much heavier) tree
                // decode — instead of after it. Between them they are the
                // pre-scan stretch where nothing is being counted; the phase
                // marker lets the status bar say so instead of showing a dead
                // "Scanning…". (Ported from upstream 999fae2.)
                metrics.setPhase(.checkingChanges)
                // Pure async suspension — no thread is blocked while the
                // journal streams HistoryDone, bails, or times out.
                async let pendingChanges = FSEventsChangeJournal.changes(
                    since: header.eventID, under: path,
                    timeout: replayTimeBudget(
                        // The measured duration when there is one; otherwise
                        // the old estimate from the cache file's size (~50
                        // serialized bytes per node, traversal reads ~200k
                        // nodes/s ⇒ ~10 MB of cache per scan-second).
                        expectedFullScanSeconds: header.fullScanSeconds > 0
                            ? header.fullScanSeconds
                            : Double(fileBytes) / 10_000_000
                    )
                )
                // Deserializing a saved tree is heavy: off the cooperative pool.
                let cached = await offload { ScanCache.load(forRoot: path) }
                if let cached, cached.tree.name(of: FileTree.rootID) == rootName {
                    // Show the previous scan instantly as the first partial
                    // snapshot, *before* the journal replay finishes — so a
                    // re-scan isn't a blank 0% while the journal streams.
                    let live = Mutex(cached.tree)
                    registerPartial { live.withLock { $0 } }
                    showsCachedTree = true
                    let changes = await pendingChanges
                    metrics.setPhase(changes == nil ? .scanning : .applyingChanges)
                    if let changes {
                        // Splicing up to 40k changed directories is heavy work.
                        let applied = await offload {
                            IncrementalUpdater.apply(
                                changes, to: live, rootPath: path,
                                allowedDevices: allowedDevices,
                                newInodesSince: cached.header.capturedAt,
                                metrics: metrics, isCancelled: isCancelled
                            )
                        }
                        if applied {
                            let tree = live.withLock { $0 }
                            // The status bar's final figure: the whole updated
                            // tree, not just the folders re-read.
                            // (Ported from upstream d13954d.)
                            metrics.reset(
                                bytes: tree.size(of: FileTree.rootID), items: tree.nodeCount
                            )
                            metrics.setPhase(.scanning)
                            // An incremental update says nothing new about how
                            // long a full traversal takes: carry the last
                            // measurement forward rather than overwrite it with
                            // this (much shorter) run.
                            saveCacheInBackground(tree: tree, rootPath: path, header: ScanCache.Header(
                                eventID: startEventID, capturedAt: startedAt,
                                fullScanSeconds: header.fullScanSeconds
                            ))
                            return tree
                        }
                        // The update gave up part-way, leaving `live` half
                        // spliced. Put the untouched cached tree back up for
                        // the full scan, so what is on screen is one
                        // consistent snapshot. (The fork's addition.)
                        let pristine = cached.tree
                        registerPartial { pristine }
                    }
                } else {
                    // Header parsed but the tree didn't (truncated file, format
                    // drift): drain the replay and full-scan.
                    _ = await pendingChanges
                    metrics.setPhase(.scanning)
                }
            }
        }

        // A full traversal starts its count from zero: an incremental update
        // that gave up part-way has already counted the folders it re-read.
        // (Ported from upstream d13954d.)
        metrics.reset()
        metrics.setPhase(.scanning)

        // Full scan/traversal is the multi-second bulk: off the cooperative pool.
        let clock = ContinuousClock()
        let traversalStart = clock.now
        let traversalPartials: @Sendable (@escaping PartialTreeProvider) -> Void
        if showsCachedTree {
            traversalPartials = { _ in }
        } else {
            traversalPartials = registerPartial
        }
        let tree = await offload {
            traverse(
                path: path, rootName: rootName, allowedDevices: allowedDevices,
                metrics: metrics, isCancelled: isCancelled,
                registerPartial: traversalPartials
            )
        }
        if !isCancelled() {
            saveCacheInBackground(tree: tree, rootPath: path, header: ScanCache.Header(
                eventID: startEventID, capturedAt: startedAt,
                fullScanSeconds: (clock.now - traversalStart) / .seconds(1)
            ))
        }
        return tree
    }

    /// A cache older than this is not replayed: shown while a full scan
    /// runs instead. Six hours is upstream's figure (78f5f92); past it the
    /// journal backlog tends to cost more to stream than it saves.
    private static let maxReplayAge: TimeInterval = 6 * 60 * 60

    /// How long the journal replay may run before the engine gives up and
    /// full-scans: half of what the full scan itself is expected to cost,
    /// between 2 and 30 seconds.
    ///
    /// This was a fifth of an *estimated* scan time, capped at 4s (upstream
    /// 999fae2). Upstream then raised it ("update to increase cache usage"):
    /// with so short a cap the replay could time out on a large root before
    /// the journal finished streaming its history, and the engine fell back
    /// to a full scan costing many times more than the wait it had saved.
    /// Waiting up to half a full scan still cannot lose much when the
    /// journal turns out useless. The trade-off is upstream's judgement and
    /// has not been re-benchmarked in this fork. (Ported from upstream
    /// d987b27.)
    private static func replayTimeBudget(expectedFullScanSeconds: TimeInterval) -> TimeInterval {
        min(30, max(2, expectedFullScanSeconds * 0.5))
    }

    /// Serializing a multi-million-node tree takes hundreds of
    /// milliseconds; keep it off the scan's critical path.
    private static func saveCacheInBackground(
        tree: FileTree, rootPath: String, header: ScanCache.Header
    ) {
        DispatchQueue.global(qos: .utility).async {
            ScanCache.save(tree: tree, forRoot: rootPath, header: header)
        }
    }

    /// Devices a subtree scan may descend into: the root's own device,
    /// plus the Data volume when the root sits on the System volume — a
    /// System-side subtree (like /usr with its firmlinked /usr/local) must
    /// compose across the volume group exactly as the live namespace does.
    private static func subtreeAllowedDevices(forScanRoot path: String) -> Set<dev_t> {
        guard let rootDevice = VolumeAttributes.deviceID(ofPath: path) else { return [] }
        var devices: Set<dev_t> = [rootDevice]
        if let systemDevice = VolumeAttributes.deviceID(ofPath: "/"),
           rootDevice == systemDevice,
           let dataDevice = VolumeAttributes.deviceID(ofPath: dataVolumeMountPoint) {
            devices.insert(dataDevice)
        }
        return devices
    }

    /// Traverses one volume or subtree with parallel `getattrlistbulk`
    /// workers: 8-ish for a whole volume, 4–5 for a subtree (APFS
    /// serializes directory reads, so throughput drops off past that).
    /// (Catalog-scan dispatch removed with upstream ddc3646.)
    ///
    /// `registerPartial` receives the running scanner's partial-tree
    /// provider.
    private static func traverse(
        path: String,
        rootName: String,
        allowedDevices: Set<dev_t>? = nil,
        metrics: ScanMetrics,
        isCancelled: @escaping @Sendable () -> Bool,
        registerPartial: @escaping @Sendable (@escaping PartialTreeProvider) -> Void = { _ in }
    ) -> FileTree {
        TraversalScanner.scan(
            path: path, rootName: rootName, allowedDevices: allowedDevices,
            workerCount: VolumeAttributes.isVolumeRoot(path)
                ? TraversalScanner.volumeWorkerCount
                : TraversalScanner.subtreeWorkerCount,
            metrics: metrics, isCancelled: isCancelled,
            onPartialTreeAvailable: registerPartial
        )
    }

    // MARK: - Boot volume group

    private static let rootTreeKey = "root"
    private static func siblingTreeKey(_ name: String) -> String { "sibling:" + name }

    /// Composes the boot volume group into one tree rooted at "/".
    private static func scanBootVolumeGroup(
        metrics: ScanMetrics,
        isCancelled: @escaping @Sendable () -> Bool,
        assembler: PartialResultAssembler
    ) async -> FileTree {
        let siblingNames = siblingVolumeNames()
        assembler.setComposer { trees in
            composeBootVolumeGroup(trees, siblingNames: siblingNames)
        }

        let results = Mutex<[String: FileTree]>([:])

        // One traversal of "/" covers the whole volume group: firmlinks
        // compose the System and Data volumes into the live namespace
        // exactly as the user sees it, and per-entry mount-status cutoffs
        // keep every other volume out — including the booted volume's
        // /Volumes alias and Time Machine local-snapshot mounts, which can
        // share the boot volume's device ID (so a device allowlist alone
        // would count the disk several times over, and scanning the Data
        // volume separately and merging would double-count it the same
        // way). The allowlist still matters on systems where firmlink
        // targets carry the Data volume's distinct device ID.
        // Known omission: housekeeping directories at the Data volume's
        // own root (.Spotlight-V100, .fseventsd, ...) are not firmlinked
        // into "/" and are skipped, matching what the live namespace
        // shows.
        let rootTree = await scanRootTreeUsingCache(
            path: "/", rootName: "/",
            allowedDevices: subtreeAllowedDevices(forScanRoot: "/"),
            metrics: metrics, isCancelled: isCancelled,
            registerPartial: { assembler.register(rootTreeKey, provider: $0) }
        )
        results.withLock { $0[rootTreeKey] = rootTree }

        // Helper volumes of the group (Preboot, VM, Update, ...): real used
        // space, shown where they live under /System/Volumes. They are
        // small (well under a second combined) and run after the main
        // volume so reader concurrency never exceeds one worker pool —
        // concurrent pools on one APFS container blow past the kernel-lock
        // contention cliff and slow every scan down.
        for name in siblingNames {
            if isCancelled() { break }
            let mountPoint = systemVolumesDirectory + "/" + name
            // Off the cooperative pool; the `await` still runs siblings
            // strictly one after another (the APFS single-worker-pool rule).
            let tree = await offload {
                traverse(
                    path: mountPoint, rootName: mountPoint,
                    metrics: metrics, isCancelled: isCancelled,
                    registerPartial: { assembler.register(siblingTreeKey(name), provider: $0) }
                )
            }
            results.withLock { $0[siblingTreeKey(name)] = tree }
        }

        // Final roll-up of the whole tree is heavy: off the cooperative pool.
        return await offload {
            composeBootVolumeGroup(
                results.withLock { $0 }, siblingNames: siblingNames
            )
        }
    }

    /// Merges per-volume trees into one rolled-up tree rooted at "/".
    /// Used for both the final result and every partial snapshot, so live
    /// results always have the same shape the finished scan will have.
    /// Volumes without a tree yet (a snapshot taken before every scanner
    /// registered) are simply absent from that snapshot.
    private static func composeBootVolumeGroup(
        _ trees: [String: FileTree], siblingNames: [String]
    ) -> FileTree {
        var trees = trees
        var merged = trees.removeValue(forKey: rootTreeKey) ?? FileTree(rootName: "/")
        for name in siblingNames {
            guard let siblingTree = trees.removeValue(forKey: siblingTreeKey(name)) else {
                continue
            }
            let components = ["System", "Volumes", name].map { Substring($0) }
            if let target = merged.nodeID(atComponents: components),
               merged.isDirectory(target) {
                merged.merge(siblingTree, into: target)
            }
        }

        // External volumes are separate devices in the sidebar; hide the
        // mount-point stubs from the "/" results.
        merged.removeChild(named: "Volumes", of: FileTree.rootID)

        merged.rollUpDirectorySizes()
        return merged
    }

    /// Names of volumes mounted under /System/Volumes, minus Data (which is
    /// merged into "/" instead of shown in place).
    private static func siblingVolumeNames() -> [String] {
        guard let entries = try? FileManager.default.contentsOfDirectory(
            atPath: systemVolumesDirectory
        ) else {
            return []
        }
        return entries.filter { name in
            name != "Data"
                && !name.hasPrefix(".")
                && VolumeAttributes.isVolumeRoot(systemVolumesDirectory + "/" + name)
        }
    }
}
