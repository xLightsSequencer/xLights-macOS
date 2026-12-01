//
//  xlAppleUtils.swift
//  xLights-Apple-core
//
//  Core-safe Apple platform utilities.  No AppKit UI types (NSApp, NSScreen, etc.)
//  Shared by macOS and iOS.  UI-specific utilities live in xlMacUtilsUI.swift.
//

import Foundation
#if canImport(CoreAudio)
import CoreAudio
#endif
import CoreServices
import Security

// MARK: - Global Variables

@globalActor
actor xLightsUtilsActor {
    static let shared = xLightsUtilsActor()
};

@xLightsUtilsActor
class xLightsUtilsState {
    static let shared = xLightsUtilsState()

    func addAccessibleURL(path: String, data: String) -> Void {
        let cv = config.string(forKey: path);
        if (cv == nil) {
            config.set(data, forKey: path);
        }
    }

    let config = UserDefaults(suiteName: "xLights-Bookmarks") ?? UserDefaults.standard

    // Application from app store or not?
    var osxStatus = -1
    var optionFlags: ProcessInfo.ActivityOptions = []
};

// MARK: - Utility Functions

/// Returns true if the path is inside the app container's temporary directory.
/// Bookmarks for such paths are unnecessary (the sandbox already grants access)
/// and waste space in UserDefaults.
private func isInTemporaryDirectory(_ path: String) -> Bool {
    let tmpDir = NSTemporaryDirectory()
    return path.hasPrefix(tmpDir)
}

/// Removes all stored bookmarks whose keys point into the container tmp directory.
/// Called once at startup to reclaim space from previously-stored tmp bookmarks.
@xLightsUtilsActor
private func purgeTemporaryBookmarks() {
    let tmpDir = NSTemporaryDirectory()
    let dict = xLightsUtilsState.shared.config.dictionaryRepresentation()
    for key in dict.keys {
        if key.hasPrefix(tmpDir) {
            xLightsUtilsState.shared.config.removeObject(forKey: key)
        }
    }
}

/// Returns true if any ancestor directory of `path` already has a stored
/// bookmark. When it does, the ancestor's security scope already covers this
/// path, so we don't need a separate bookmark — saving one would just waste
/// space in the (size-limited) UserDefaults plist.
@xLightsUtilsActor
private func findAncestorBookmark(_ path: String) -> String? {
    let config = xLightsUtilsState.shared.config
    var parent = (path as NSString).deletingLastPathComponent
    while !parent.isEmpty && parent != "/" {
        if config.string(forKey: parent) != nil {
            return parent
        }
        let next = (parent as NSString).deletingLastPathComponent
        if next == parent { break }
        parent = next
    }
    return nil
}

/// Removes any stored bookmark whose path is already covered by an ancestor
/// directory bookmark. Called once at startup to reclaim space from previous
/// versions that bookmarked every file inside the show/media folders.
@xLightsUtilsActor
private func purgeRedundantBookmarks() {
    let config = xLightsUtilsState.shared.config
    let dict = config.dictionaryRepresentation()
    // Sort shortest-first so ancestors are decided before their descendants.
    let keys = dict.keys.sorted { $0.count < $1.count }
    var keep = Set<String>()
    for key in keys {
        var covered = false
        var parent = (key as NSString).deletingLastPathComponent
        while !parent.isEmpty && parent != "/" {
            if keep.contains(parent) {
                covered = true
                break
            }
            let next = (parent as NSString).deletingLastPathComponent
            if next == parent { break }
            parent = next
        }
        if covered {
            config.removeObject(forKey: key)
        } else {
            keep.insert(key)
        }
    }
}

@xLightsUtilsActor
private func isDirAccessible(_ path: String, enforceWritable: Bool) -> Bool {
    guard enforceWritable else {
        return true
    }
    var isDir: ObjCBool = false
    guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir) else {
        return true
    }
    // Only a directory gets the trailing slash: access(2) on a regular file
    // with one fails with ENOTDIR, so appending it unconditionally reported
    // every writable file as read-only and dropped its bookmark.
    let pathToCheck = (isDir.boolValue && !path.hasSuffix("/")) ? path + "/" : path
    if !FileManager.default.isWritableFile(atPath: pathToCheck) {
        // Not writable, need to remove the tokens
        xLightsUtilsState.shared.config.removeObject(forKey: path)
        return false
    }
    return true
}

@xLightsUtilsActor
private func obtainAccessToURLInternal(_ path: String, enforceWritable: Bool) -> Bool {
    if path.isEmpty {
        return true
    }
    // If an ancestor directory already has a stored bookmark, its security
    // scope covers this path. Resolve+activate the ancestor (so its scope is
    // started in this process) and skip creating a redundant bookmark for the
    // child — UserDefaults is size-limited and bookmarking every file inside
    // a bookmarked folder blew past that limit.
    if let ancestor = findAncestorBookmark(path) {
        let ancestorOK = obtainAccessToURLInternal(ancestor, enforceWritable: enforceWritable)
        if xLightsUtilsState.shared.config.string(forKey: path) != nil {
            xLightsUtilsState.shared.config.removeObject(forKey: path)
        }
        if !ancestorOK {
            return false
        }
        return isDirAccessible(path, enforceWritable: enforceWritable)
    }
    let val = xLightsUtilsState.shared.config.string(forKey: path);
    if val != nil {
        let bookmarkData = Data(base64Encoded: val!)
        var isStale = false
        do {
#if os(iOS)
             let resolvedURL = try URL(resolvingBookmarkData: bookmarkData!,
                                     options: [],
                                     relativeTo: nil,
                                     bookmarkDataIsStale: &isStale)
#else
             let resolvedURL = try URL(resolvingBookmarkData: bookmarkData!,
                                     options: [.withoutUI, .withSecurityScope],
                                     relativeTo: nil,
                                     bookmarkDataIsStale: &isStale)
#endif

             if !resolvedURL.startAccessingSecurityScopedResource() {
                 xLightsUtilsState.shared.config.removeObject(forKey: path);
                 return false;
             }
         } catch {
             xLightsUtilsState.shared.config.removeObject(forKey: path);
             return false
         }

        return isDirAccessible(path, enforceWritable: enforceWritable)
    }

    if !FileManager.default.fileExists(atPath: path) {
        return false
    }

    let url = URL(fileURLWithPath: path)
    // Create new bookmark
    do {
#if os(iOS)
        let bookmarkData = try url.bookmarkData(options: [],
                                              includingResourceValuesForKeys: nil,
                                              relativeTo: nil)
#else
        let bookmarkData = try url.bookmarkData(options: .withSecurityScope,
                                              includingResourceValuesForKeys: nil,
                                              relativeTo: nil)
#endif
        let base64String = bookmarkData.base64EncodedString()

        var shouldSave = !isInTemporaryDirectory(path)
        if shouldSave && url.hasDirectoryPath {
            let pathToCheck = path.hasSuffix("/") ? path : path + "/"
            shouldSave = FileManager.default.isWritableFile(atPath: pathToCheck)
        }

        if shouldSave && !base64String.isEmpty {
            xLightsUtilsState.shared.config.set(base64String, forKey: path)
        }

        return isDirAccessible(path, enforceWritable: enforceWritable)
    } catch {
        return false
    }
}


class AsyncBoolResult: @unchecked Sendable {
    var result: Bool = false


}

// MARK: - Public Functions
public func purgeTemporaryBookmarksSync() {
    let semaphore = DispatchSemaphore(value: 0)
    Task {
        defer { semaphore.signal() }
        await purgeTemporaryBookmarks()
    }
    semaphore.wait()
}

public func purgeRedundantBookmarksSync() {
    let semaphore = DispatchSemaphore(value: 0)
    Task {
        defer { semaphore.signal() }
        await purgeRedundantBookmarks()
    }
    semaphore.wait()
}

public func obtainAccessToURL(_ path: String, enforceWritable: Bool)  -> Bool {
    let semaphore = DispatchSemaphore(value: 0)
    let result: AsyncBoolResult = .init()
    Task {
        defer {
            semaphore.signal()
        }
        result.result = await obtainAccessToURLInternal(path, enforceWritable: enforceWritable);
    }
    semaphore.wait()
    return result.result;
}
public func addAccessibleURL(path: String, data: String) -> Void {
    Task {
        await xLightsUtilsState.shared.addAccessibleURL(path: path, data: data);
    }
}

// A paused or offline cloud provider must not stall opening a folder of online-only files, but a download the provider
// is actually doing must not be cut short either: providers put the file in place all at once when it finishes, so a
// healthy download shows no progress until then. Stop early only when the provider never starts the download.
private let cloudDownloadPollInterval: TimeInterval = 0.01
private let cloudDownloadStartTimeout: TimeInterval = 10
private let cloudDownloadMaxWait: TimeInterval = 60
// An error left over from an earlier attempt can still be set right after startDownloadingUbiquitousItem.
private let cloudDownloadErrorGrace: TimeInterval = 1
private let cloudDownloadStallCoolDown: TimeInterval = 300

private func monotonicNow() -> TimeInterval {
    return ProcessInfo.processInfo.systemUptime
}

// The provider root a file lives under, so a stalled provider only stops the waits for its own files.
private func cloudRootKey(_ path: String) -> String {
    let comps = (path as NSString).pathComponents
    for i in 1..<max(comps.count - 1, 1) {
        if comps[i - 1] == "Library" && (comps[i] == "CloudStorage" || comps[i] == "Mobile Documents") {
            return NSString.path(withComponents: Array(comps[0...(i + 1)]))
        }
        if comps[i] == "File Provider Storage" {
            return NSString.path(withComponents: Array(comps[0...i]))
        }
    }
    return (path as NSString).deletingLastPathComponent
}

private final class CloudDownloadStallBreaker: @unchecked Sendable {
    static let shared = CloudDownloadStallBreaker()

    private let lock = NSLock()
    private var trippedAt: [String: TimeInterval] = [:]

    func isTripped(_ root: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let t = trippedAt[root] else {
            return false
        }
        if monotonicNow() - t >= cloudDownloadStallCoolDown {
            trippedAt[root] = nil
            return false
        }
        return true
    }

    // Returns true only for the call that newly trips the breaker, so the stall is reported once.
    func trip(_ root: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let now = monotonicNow()
        if let t = trippedAt[root], now - t < cloudDownloadStallCoolDown {
            return false
        }
        trippedAt[root] = now
        return true
    }

    func reset(_ root: String) {
        lock.lock()
        trippedAt[root] = nil
        lock.unlock()
    }
}

private struct CloudDownloadState {
    var status: URLUbiquitousItemDownloadingStatus?
    var isDownloading: Bool
    var hasError: Bool

    init(path: String) {
        // A fresh URL each poll: NSURL caches resource values per instance.
        let url = URL(fileURLWithPath: path)
        let values = try? url.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey,
                                                       .ubiquitousItemIsDownloadingKey,
                                                       .ubiquitousItemDownloadingErrorKey])
        status = values?.ubiquitousItemDownloadingStatus
        isDownloading = values?.ubiquitousItemIsDownloading == true
        hasError = values?.ubiquitousItemDownloadingError != nil
    }
}

private enum CloudDownloadWait {
    case downloaded, stalled, gaveUp
}

private func waitForCloudDownload(_ path: String, root: String) -> CloudDownloadWait {
    let start = monotonicNow()
    var everDownloading = false

    while true {
        let state = CloudDownloadState(path: path)
        if state.status == .current {
            return .downloaded
        }
        everDownloading = everDownloading || state.isDownloading
        let elapsed = monotonicNow() - start
        if !state.isDownloading {
            if state.hasError && elapsed >= cloudDownloadErrorGrace {
                return .gaveUp
            }
            if !everDownloading && elapsed >= cloudDownloadStartTimeout {
                return .stalled
            }
            // Another thread found this provider stalled. Downloads in progress keep going; this one hasn't started.
            if CloudDownloadStallBreaker.shared.isTripped(root) {
                return .gaveUp
            }
        }
        // Past the cap, treat the provider as stalled even if it claims to be downloading, so one that never
        // delivers costs one capped wait per cool-down instead of one per file.
        if elapsed >= cloudDownloadMaxWait {
            return .stalled
        }
        Thread.sleep(forTimeInterval: cloudDownloadPollInterval)
    }
}

public enum FileExistsResult {
    case missing
    case exists
    // The cloud download stalled and this call tripped the stall breaker for its provider: log it once.
    case existsDownloadStalled
    case missingDownloadStalled
}

public func fileExistsStallCoolDownSeconds() -> Double {
    return cloudDownloadStallCoolDown
}

public func fileExistsCheckingDownload(_ path: String, waitForDownload: Bool) -> FileExistsResult {
    if path.isEmpty {
        return .missing
    }

    let fileManager = FileManager.default
    let url = URL(fileURLWithPath: path)

    var exists = fileManager.fileExists(atPath: path)
    if (exists && fileManager.isUbiquitousItem(at: url)) {
        var status: AnyObject?
        try? (url as NSURL).getResourceValue(&status, forKey: .ubiquitousItemDownloadingStatusKey)
        if (status as? URLUbiquitousItemDownloadingStatus) != URLUbiquitousItemDownloadingStatus.current {
            exists = false;
        }
    }

    var stalled = false
    if !exists {
        do {
            var isUbiquitous: AnyObject?
            try (url as NSURL).getResourceValue(&isUbiquitous, forKey: .ubiquitousItemDownloadingStatusKey)

            if isUbiquitous != nil {
                exists = true
                try fileManager.startDownloadingUbiquitousItem(at: url)
                if waitForDownload {
                    let breaker = CloudDownloadStallBreaker.shared
                    let root = cloudRootKey(path)
                    if breaker.isTripped(root) {
                        if CloudDownloadState(path: path).status == .current {
                            breaker.reset(root)
                        }
                    } else {
                        switch waitForCloudDownload(path, root: root) {
                        case .downloaded:
                            breaker.reset(root)
                        case .stalled:
                            stalled = breaker.trip(root)
                        case .gaveUp:
                            break
                        }
                    }
                    exists = fileManager.fileExists(atPath: path)
                }
            }
        } catch {
            // Handle error if needed
        }
    }

    if !exists {
        return stalled ? .missingDownloadStalled : .missing
    }
    return stalled ? .existsDownloadStalled : .exists
}

// False only for a cloud item whose contents are not on this device. Reading such a file blocks until the provider
// delivers it, for as long as the provider is paused or offline.
public func fileIsLocal(_ path: String) -> Bool {
    if path.isEmpty {
        return true
    }
    // A fresh URL: NSURL caches resource values per instance.
    let values = try? URL(fileURLWithPath: path).resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey])
    guard let status = values?.ubiquitousItemDownloadingStatus else {
        return true
    }
    return status == .current || status == .downloaded
}

public func markNewFileRevision(_ path: String, retainMax: Int) {
    if path.isEmpty { return }

#if !os(iOS)
    autoreleasepool {
        let url = URL(fileURLWithPath: path)
        do {
            let version = try NSFileVersion.addOfItem(at: url, withContentsOf: url, options: [])
            version.isDiscardable = true

            let versions = NSFileVersion.otherVersionsOfItem(at: url)
            let versionsToRemove = max(0, (versions?.count ?? 10) - retainMax)

            for i in 0..<versionsToRemove {
                try versions?[i].remove()
            }
        } catch {
            // Handle error if needed
        }
    }
#endif
}

public func getFileRevisions(_ path: String) -> [String] {
    var revisions: [String] = []

    if !path.isEmpty {
        autoreleasepool {
            let url = URL(fileURLWithPath: path)

            // nil, not an empty array, on any volume that does not support
            // versioning - an external/exFAT drive or a network share.
            guard let versions = NSFileVersion.otherVersionsOfItem(at: url) else {
                return
            }
            let dateFormatter = DateFormatter()
            dateFormatter.dateStyle = .short
            dateFormatter.timeStyle = .long

            for version in versions {
                guard let modified = version.modificationDate else {
                    continue
                }
                let dateString = dateFormatter.string(from: modified);
                revisions.insert(String(data: dateString.data(using: .utf8)!,  encoding: .utf8)!, at: 0)
            }
        }
    }

    return revisions
}

public func getURLForRevision(_ path: String, revision: String) -> String {
    if !path.isEmpty {
        let url = URL(fileURLWithPath: path)
        do {
            guard let versions = NSFileVersion.otherVersionsOfItem(at: url) else {
                return path
            }
            let dateFormatter = DateFormatter()
            dateFormatter.dateStyle = .short
            dateFormatter.timeStyle = .long

            for version in versions {
                guard let modified = version.modificationDate else {
                    continue
                }
                let dateString = dateFormatter.string(from: modified)
                if dateString == revision {
                    let tempPath = path + "_REV_" + String(Int.random(in: 0...Int.max))
                    do {
                        try FileManager.default.copyItem(at: version.url, to: URL(fileURLWithPath: tempPath))
                    } catch {
                        // handle error
                    }
                    return tempPath
                }
            }
        }
    }

    return path
}

// MARK: - App Nap Management
@xLightsUtilsActor
private class AppNapSuspender {
    static let shared = AppNapSuspender()
    private var activityId: NSObjectProtocol?
    private var isSuspended = false

    func suspend() async {
        if !isSuspended {
            let optionFlags = xLightsUtilsState.shared.optionFlags;
            activityId = ProcessInfo.processInfo.beginActivity(options: optionFlags, reason: "Outputting to lights")
            isSuspended = true
        }
    }

    func resume() async {
        if isSuspended, let activity = activityId {
            ProcessInfo.processInfo.endActivity(activity)
            activityId = nil
            isSuspended = false
        }
    }
}


public func enableSleepModes() {
    Task {
        await AppNapSuspender.shared.resume()
    }
}

public func disableSleepModes() {
    Task {
        await AppNapSuspender.shared.suspend()
    }
}


#if !os(iOS)
@xLightsUtilsActor private func isFromAppStoreInternal() -> Bool {
    if xLightsUtilsState.shared.osxStatus == -1 {
        xLightsUtilsState.shared.osxStatus = 0

        let bundleURL = Bundle.main.bundleURL;

        var staticCode: SecStaticCode?
        var status = SecStaticCodeCreateWithPath(bundleURL as CFURL, SecCSFlags(), &staticCode)

        guard status == errSecSuccess, let code = staticCode else { return false }

        var info: CFDictionary?
        status = SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info)

        guard status == errSecSuccess, let signingInfo = info else { return false }

        let ccTmp = (signingInfo as NSDictionary)[kSecCodeInfoCertificates];
        if (ccTmp == nil) {
            return false;
        }
        let certChain = ccTmp as! [SecCertificate];
        let cert = certChain.first

        var commonName: CFString?
        status = SecCertificateCopyCommonName(cert!, &commonName)

        guard status == errSecSuccess, let cn = commonName as String? else { return false }

        if !cn.hasPrefix("Apple Mac OS") && !cn.hasPrefix("TestFlight") {
            return false
        }

        xLightsUtilsState.shared.optionFlags = [.latencyCritical, .userInitiated]
        xLightsUtilsState.shared.osxStatus = 1
    }

    return xLightsUtilsState.shared.osxStatus == 1
}
#endif
public func isFromAppStore() -> Bool {
#if os(iOS)
    // iOS apps are always from the AppStore
    return true
#else
    let semaphore = DispatchSemaphore(value: 0)
    let result: AsyncBoolResult = .init();
    Task {
        defer {
            semaphore.signal()
        }
        result.result = await isFromAppStoreInternal();
    }
    semaphore.wait()
    return result.result;
#endif
}

