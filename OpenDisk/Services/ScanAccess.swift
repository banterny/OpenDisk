import AppKit
import Foundation
import Security
import Observation

/// Bridges the two distribution builds' file-access models:
///   • Website (non-sandboxed): Full Disk Access — scan any path directly.
///   • App Store (sandboxed): scan only folders/volumes the user grants through
///     an open panel, remembered across launches via security-scoped bookmarks.
///
/// Everything sandbox-specific is gated on `isSandboxed` (a runtime check), so
/// the identical code ships in both targets — the website build simply never
/// enters the grant path (`beginAccess` is a no-op that always succeeds).
@MainActor
@Observable
final class ScanAccess {

    /// True when running inside the App Sandbox — i.e. the Mac App Store build.
    ///
    /// Read from our own code signature rather than from
    /// `APP_SANDBOX_CONTAINER_ID`, which is an environment variable and so is
    /// controlled by whoever launches the process. Spoofing it does not breach
    /// the sandbox (the kernel enforces that regardless), but it does steer
    /// this app down the wrong access path: forced on, the direct build demands
    /// grants it does not need; forced off, the sandboxed build's `beginAccess`
    /// returns true unconditionally and every scan silently fails.
    /// See SECURITY-REVIEW.md, finding M5.
    /// Three signals, most trustworthy first. Any that answers definitively
    /// wins; the environment variable is consulted only when neither of the
    /// others can speak.
    nonisolated static let isSandboxed: Bool = {
        if let signed = sandboxEntitlementOfRunningCode() { return signed }
        if isRunningInSandboxContainer() { return true }
        return ProcessInfo.processInfo.environment["APP_SANDBOX_CONTAINER_ID"] != nil
    }()

    /// The `com.apple.security.app-sandbox` entitlement from our own code
    /// signature — the authoritative answer. Nil when the signature carries no
    /// entitlements at all (an unsigned or ad-hoc local build), which is not
    /// the same as "not sandboxed".
    private nonisolated static func sandboxEntitlementOfRunningCode() -> Bool? {
        var code: SecCode?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code else { return nil }
        var information: CFDictionary?
        guard SecCodeCopySigningInformation(
            unsafeBitCast(code, to: SecStaticCode.self),
            SecCSFlags(rawValue: kSecCSRequirementInformation),
            &information
        ) == errSecSuccess,
            let dictionary = information as? [String: Any],
            let entitlements =
                dictionary[kSecCodeInfoEntitlementsDict as String] as? [String: Any]
        else { return nil }
        return entitlements["com.apple.security.app-sandbox"] as? Bool ?? false
    }

    /// A sandboxed process has its home redirected into its container, so
    /// `NSHomeDirectory()` and the passwd database disagree. Unlike the
    /// environment variable this reflects what the kernel actually did to the
    /// process, not what its launcher claimed.
    private nonisolated static func isRunningInSandboxContainer() -> Bool {
        let home = NSHomeDirectory()
        return home != UserHome.path && home.contains("/Library/Containers/")
    }

    /// A location the user has granted, re-openable without re-granting.
    struct Grant: Identifiable, Hashable {
        let path: String
        let name: String
        var id: String { path }
    }

    private(set) var grants: [Grant] = []

    private let defaultsKey = "granted_scan_bookmarks"
    /// Granted root path → its security-scoped bookmark.
    private var bookmarks: [String: Data] = [:]
    /// Granted roots we've begun accessing, so `stopAccessing` stays balanced.
    private var accessing: [String: URL] = [:]

    init() {
        guard Self.isSandboxed else { return }
        if let stored = UserDefaults.standard.dictionary(forKey: defaultsKey) as? [String: Data] {
            bookmarks = stored
            grants = stored.keys
                .map { Grant(path: $0, name: Self.displayName(for: $0)) }
                .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        }
    }

    // MARK: - Granting

    /// Asks the user to choose a folder or volume, stores a security-scoped
    /// bookmark for it, and returns the grant. Nil if the user cancels.
    /// True when we already hold a bookmark for exactly this path, so it can be
    /// re-scanned with no panel — the one-click case for a disk shortcut.
    func isGranted(_ path: String) -> Bool { bookmarks[path] != nil }

    /// Asks the user to choose a folder or volume, stores a security-scoped
    /// bookmark, and returns the grant. Nil if the user cancels.
    ///
    /// `startURL` pre-navigates the panel (used when the user taps a disk
    /// shortcut, so the disk is right there); `suggestedName` tailors the
    /// instruction to it.
    func requestGrant(startingAt startURL: URL? = nil, suggestedName: String? = nil) -> Grant? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Scan"
        if let suggestedName {
            panel.message = "Select “\(suggestedName)” to let OpenDisk scan it, then click Scan. "
                + "OpenDisk remembers your choice, so next time it's one click."
        } else {
            panel.message = "Choose what to scan. To analyze your whole Mac, pick your startup disk "
                + "(e.g. “Macintosh HD”) from the sidebar. You can also choose any folder or volume — "
                + "OpenDisk remembers your choice."
        }
        // Open next to the target (or at the disk root) rather than deep in home.
        panel.directoryURL = startURL ?? URL(fileURLWithPath: "/")
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        return store(url)
    }

    func removeGrant(_ grant: Grant) {
        endAccess(toPath: grant.path)
        bookmarks[grant.path] = nil
        grants.removeAll { $0.path == grant.path }
        save()
    }

    @discardableResult
    private func store(_ url: URL) -> Grant? {
        guard let data = try? url.bookmarkData(
            options: .withSecurityScope,
            includingResourceValuesForKeys: nil, relativeTo: nil
        ) else { return nil }

        let path = url.path
        bookmarks[path] = data
        save()

        let grant = Grant(path: path, name: Self.displayName(for: path))
        grants.removeAll { $0.path == path }
        grants.insert(grant, at: 0)
        return grant
    }

    // MARK: - Access lifetime

    /// Starts security-scoped access to the granted root containing `path`, so
    /// a scan can read it and its subtree. Returns true when access is
    /// available — always true outside the sandbox.
    @discardableResult
    func beginAccess(toPath path: String) -> Bool {
        guard Self.isSandboxed else { return true }
        guard let root = grantRoot(containing: path) else { return false }
        if accessing[root] != nil { return true }
        guard let data = bookmarks[root] else { return false }

        let resolved = Self.resolve(data)
        guard let url = resolved.url, url.startAccessingSecurityScopedResource() else { return false }

        accessing[root] = url
        if resolved.isStale { store(url) }   // refresh a bookmark macOS marked stale
        return true
    }

    /// `beginAccess`, with the bookmark resolved through `VolumeProbe`:
    /// resolving one for a volume that has stopped answering blocks, and
    /// this used to happen on the main actor. Both checks are repeated
    /// after the wait, so a grant removed meanwhile is not opened and an
    /// access begun meanwhile is not begun twice. (Ported from upstream
    /// 14f710e.)
    @discardableResult
    func beginAccessWithoutBlocking(toPath path: String) async -> Bool {
        guard Self.isSandboxed else { return true }
        guard let root = grantRoot(containing: path) else { return false }
        if accessing[root] != nil { return true }
        guard let data = bookmarks[root] else { return false }

        let resolved = await VolumeProbe.shared.run(
            "bookmark:" + root, timeout: VolumeProbe.timeout
        ) { Self.resolve(data) }
        if accessing[root] != nil { return true }
        guard bookmarks[root] != nil, let url = resolved?.url,
              url.startAccessingSecurityScopedResource() else { return false }

        accessing[root] = url
        if resolved?.isStale == true { store(url) }
        return true
    }

    private struct ResolvedBookmark: Sendable {
        var url: URL?
        var isStale = false
    }

    private nonisolated static func resolve(_ data: Data) -> ResolvedBookmark {
        var stale = false
        let url = try? URL(
            resolvingBookmarkData: data, options: .withSecurityScope,
            relativeTo: nil, bookmarkDataIsStale: &stale
        )
        return ResolvedBookmark(url: url, isStale: stale)
    }

    func endAccess(toPath path: String) {
        // Resolve against the roots we actually began (not the grant set,
        // which may have changed since), so begin/end always pair on the
        // same root and `stopAccessing` never goes unbalanced.
        guard let root = Self.longestRoot(containing: path, in: accessing.keys),
              let url = accessing[root] else { return }
        url.stopAccessingSecurityScopedResource()
        accessing[root] = nil
    }

    // MARK: - Helpers

    /// The granted root whose subtree contains `path` (or equals it). With
    /// nested grants (e.g. "/Volumes/X" and "/Volumes/X/Projects") the
    /// longest match wins — deterministic, unlike first-match over the
    /// unordered dictionary, which could pair begin and end on different
    /// roots and leak the security-scoped resource.
    private func grantRoot(containing path: String) -> String? {
        Self.longestRoot(containing: path, in: bookmarks.keys)
    }

    private static func longestRoot(
        containing path: String, in roots: some Sequence<String>
    ) -> String? {
        roots
            .filter { root in
                path == root || path.hasPrefix(root.hasSuffix("/") ? root : root + "/")
            }
            .max { $0.count < $1.count }
    }

    private static func displayName(for path: String) -> String {
        let last = (path as NSString).lastPathComponent
        return last.isEmpty ? path : last
    }

    private func save() {
        UserDefaults.standard.set(bookmarks, forKey: defaultsKey)
    }
}
