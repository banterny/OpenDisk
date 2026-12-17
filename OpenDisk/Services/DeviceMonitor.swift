import AppKit
import Observation

/// Enumerates the devices offered in the sidebar: the boot volume group
/// plus mounted external volumes.
@MainActor
@Observable
final class DeviceMonitor {

    private(set) var devices: [DeviceInfo] = []
    @ObservationIgnored private var volumeObservers: [NSObjectProtocol] = []

    init() {
        Task { await refresh() }
        observeVolumeChanges()
    }

    /// Re-reads the list whenever a volume is mounted, unmounted or
    /// renamed, so a drive plugged in after launch appears without a
    /// restart. These are ordinary in-process notifications from
    /// NSWorkspace; they need no permission and observe nothing beyond
    /// volume events. (Ported from upstream a5bd938.)
    ///
    /// Also whenever OpenDisk itself comes to the front, so the sidebar's
    /// free-space figures catch up with whatever was done in other apps.
    /// Upstream fb76404 instead re-reads every 3 seconds and on *any*
    /// app's activation (`NSWorkspace.didActivateApplicationNotification`,
    /// which tells this app what else the user switches to). Neither is
    /// taken: this app's own activation is enough for the purpose.
    private func observeVolumeChanges() {
        let center = NSWorkspace.shared.notificationCenter
        let names = [
            NSWorkspace.didMountNotification,
            NSWorkspace.didUnmountNotification,
            NSWorkspace.didRenameVolumeNotification,
        ]
        volumeObservers = names.map { name in
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    Task { await self.refresh() }
                }
            }
        }
        volumeObservers.append(NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                Task { await self.refresh() }
            }
        })
    }

    /// Saved sidebar folders that were checked and found gone. A folder
    /// whose check timed out (its network volume not answering) is *not*
    /// in here: it stays listed rather than vanishing and reappearing.
    private(set) var missingFolders: Set<String> = []
    @ObservationIgnored private var watchedFolders: [String] = []

    /// The website build's saved folders. Their existence used to be
    /// tested with `fileExists` while the sidebar was drawn, on the main
    /// thread, which a folder on an unresponsive network volume blocks
    /// indefinitely. They are checked here instead, through `VolumeProbe`.
    func watchFolders(_ paths: [String]) {
        guard paths != watchedFolders else { return }
        watchedFolders = paths
        Task { await refresh() }
    }

    /// Rebuilds the device list from the currently mounted volumes.
    ///
    /// Only an actual change is published: an unchanged list re-rendering
    /// the sidebar on every refresh would reset hover and redraw for
    /// nothing. (Ported from upstream fb76404.)
    ///
    /// Every call that can block on a volume goes through `VolumeProbe`,
    /// with a timeout: listing the mounts, inspecting each volume, and
    /// checking each saved folder. A volume that stops answering is shown
    /// as not responding instead of freezing the sidebar. (Ported from
    /// upstream 28bf69e and 14f710e.)
    func refresh() async {
        let probe = VolumeProbe.shared
        let previous = devices
        let folders = watchedFolders
        async let current = Self.currentDevices(previous: previous, probe: probe)
        async let missing = Self.missingFolders(among: folders, probe: probe)
        let (newDevices, newMissing) = await (current, missing)
        if newDevices != devices { devices = newDevices }
        if newMissing != missingFolders { missingFolders = newMissing }
    }

    // MARK: - Enumeration (off the main actor)

    /// The parameters after `probe` exist for the tests, which stand in a
    /// volume that never answers.
    nonisolated static func currentDevices(
        previous: [DeviceInfo],
        probe: VolumeProbe,
        timeout: Duration = VolumeProbe.timeout,
        mountedVolumes: @escaping @Sendable () -> [URL] = { DeviceMonitor.mountedVolumes() },
        inspect: @escaping @Sendable (URL, dev_t?) -> DeviceInfo? = { DeviceMonitor.inspectVolume($0, bootDevice: $1) },
        browsableMountPoints: @Sendable () -> Set<String> = { VolumeAttributes.browsableMountPointsWithoutWaiting() }
    ) async -> [DeviceInfo] {
        var devices: [DeviceInfo] = []

        if let capacity = volumeCapacity(ofPath: "/") {
            devices.append(DeviceInfo(
                name: "Computer",
                icon: "desktopcomputer",
                path: "/",
                totalBytes: capacity.total,
                availableBytes: capacity.available
            ))
        }

        // Listing the mounts can itself block behind a dead network mount;
        // if it does, keep showing what was there.
        guard let volumeURLs = await probe.run(
            "mounted-volumes", timeout: timeout, mountedVolumes
        ) else {
            return previous.isEmpty ? devices : previous
        }

        let bootDevice = VolumeAttributes.deviceID(ofPath: "/")
        let results = await withTaskGroup(of: (Int, DeviceInfo??).self) { group in
            for (index, url) in volumeURLs.enumerated() {
                group.addTask {
                    let info = await probe.run("volume:" + url.path, timeout: timeout) {
                        inspect(url, bootDevice)
                    }
                    return (index, info)
                }
            }
            var results = [DeviceInfo??](repeating: nil, count: volumeURLs.count)
            for await (index, info) in group { results[index] = info }
            return results
        }

        // Outer nil: the inspection timed out. Inner nil: it answered, and
        // the volume is not one to list.
        var browsable: Set<String>?
        for (url, result) in zip(volumeURLs, results) {
            switch result {
            case .some(.some(let device)):
                devices.append(device)
            case .some(.none):
                continue
            case .none:
                let path = url.path
                if let known = previous.first(where: { $0.path == path }) {
                    devices.append(known.notResponding())
                } else {
                    // Never seen answering, so its browsability is
                    // unknown; ask the kernel's mount table, which
                    // `MNT_NOWAIT` reads without touching the volume.
                    if browsable == nil { browsable = browsableMountPoints() }
                    guard browsable?.contains(path) == true else { continue }
                    devices.append(DeviceInfo(
                        name: url.lastPathComponent, icon: "externaldrive", path: path,
                        totalBytes: 0, availableBytes: 0, isResponding: false
                    ))
                }
            }
        }

        return devices
    }

    nonisolated static func missingFolders(
        among paths: [String],
        probe: VolumeProbe,
        timeout: Duration = VolumeProbe.timeout,
        exists: @escaping @Sendable (String) -> Bool = { DeviceMonitor.folderExists($0) }
    ) async -> Set<String> {
        await withTaskGroup(of: String?.self) { group in
            for path in paths {
                group.addTask {
                    let found = await probe.run("folder:" + path, timeout: timeout) { exists(path) }
                    return found == false ? path : nil
                }
            }
            var missing = Set<String>()
            for await path in group { if let path { missing.insert(path) } }
            return missing
        }
    }

    private nonisolated static let volumeKeys: [URLResourceKey] = [
        .volumeIsBrowsableKey, .volumeIsLocalKey, .volumeNameKey,
        .volumeTotalCapacityKey, .volumeAvailableCapacityKey,
    ]

    /// `mountedVolumeURLs` with `.skipHiddenVolumes` already excludes the
    /// system-managed APFS volumes in the boot container (Recovery,
    /// Preboot, VM, Update), which report the whole container's capacity
    /// and are not separately scannable devices. Nothing is prefetched
    /// here: each volume's values are read in `inspectVolume`, under its
    /// own timeout.
    nonisolated static func mountedVolumes() -> [URL] {
        (FileManager.default.mountedVolumeURLs(
            includingResourceValuesForKeys: [],
            options: [.skipHiddenVolumes]
        ) ?? []).sorted { $0.path < $1.path }
    }

    nonisolated static func inspectVolume(_ url: URL, bootDevice: dev_t?) -> DeviceInfo? {
        let path = url.path
        let values = try? url.resourceValues(forKeys: Set(volumeKeys))
        // Belt-and-suspenders: only user-browsable volumes, never the
        // boot volume (matched by device ID rather than by name).
        guard values?.volumeIsBrowsable == true,
              VolumeAttributes.deviceID(ofPath: path) != bootDevice,
              // A network share can report itself unreadable to
              // access(2) yet still be browsable, so
              // the readability test applies to local volumes only.
              values?.volumeIsLocal == false || FileManager.default.isReadableFile(atPath: path),
              let capacity = volumeCapacity(ofPath: path) else {
            return nil
        }
        return DeviceInfo(
            name: values?.volumeName ?? url.lastPathComponent,
            icon: "externaldrive",
            path: path,
            totalBytes: capacity.total,
            availableBytes: capacity.available
        )
    }

    nonisolated static func folderExists(_ path: String) -> Bool {
        FileManager.default.fileExists(atPath: path)
    }

    /// Live capacity of the volume containing `path`, or nil when the
    /// system cannot report it. Cheap (one `statfs`), safe off the main
    /// actor. (Widened from private for the analysis status bar;
    /// upstream d628684.)
    nonisolated static func volumeCapacity(ofPath path: String) -> VolumeCapacity? {
        let url = URL(fileURLWithPath: path)
        if let values = try? url.resourceValues(forKeys: [
            .volumeTotalCapacityKey, .volumeAvailableCapacityKey,
            .volumeAvailableCapacityForImportantUsageKey,
        ]), let total = values.volumeTotalCapacity {
            return VolumeCapacity(
                total: Int64(total),
                free: Int64(values.volumeAvailableCapacity ?? 0),
                availableForImportantUsage: values.volumeAvailableCapacityForImportantUsage
            )
        }

        // Fallback for volumes where resource values fail.
        if let attributes = try? FileManager.default.attributesOfFileSystem(forPath: path),
           let total = attributes[.systemSize] as? Int64,
           let free = attributes[.systemFreeSize] as? Int64 {
            return VolumeCapacity(total: total, free: free)
        }
        return nil
    }
}
