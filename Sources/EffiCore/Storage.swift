import AppKit
import Darwin
import Foundation

public struct StorageItem: Identifiable, Sendable {
    public var id: URL { url }
    public let url: URL
    public let bytes: Int64
    public let modified: Date
    public let detail: String
    public var canTrash: Bool { reason.isEmpty }
    public let reason: String

    // Only a scan can issue an item. A path alone is never a deletion request.
    fileprivate let snapshot: FileSnapshot
    fileprivate let kind: StorageKind
    fileprivate let days: Int
}

public struct TrashResult: Sendable {
    public let url: URL
    public let success: Bool
    public let message: String
}

fileprivate enum StorageKind: Sendable {
    case installer(app: URL?)
    case cache(browser: Browser)
}

private struct FileSnapshot: Equatable, Sendable {
    let device: dev_t
    let inode: ino_t
    let size: Int64
    let modified: Date
    let newest: Date
    let changeSeconds: Int
    let changeNanoseconds: Int

    init?(_ info: stat) {
        guard info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
              info.st_uid == geteuid(), info.st_size > 0, allowedFlags(info) else { return nil }
        device = info.st_dev
        inode = info.st_ino
        size = info.st_size
        modified = timestamp(info.st_mtimespec)
        changeSeconds = info.st_ctimespec.tv_sec
        changeNanoseconds = info.st_ctimespec.tv_nsec
        // A downloaded file may have an old modification date. Keep newly arrived
        // files and recently used cache entries even if their contents are older.
        newest = max(modified, timestamp(info.st_birthtimespec), timestamp(info.st_ctimespec),
                     timestamp(info.st_atimespec))
    }
}

private func timestamp(_ time: timespec) -> Date {
    Date(timeIntervalSince1970: Double(time.tv_sec) + Double(time.tv_nsec) / 1e9)
}

private func allowedFlags(_ info: stat) -> Bool {
    let excluded = SF_DATALESS | UF_HIDDEN | SF_IMMUTABLE | UF_IMMUTABLE | SF_APPEND | UF_APPEND
        | SF_RESTRICTED | SF_NOUNLINK | UF_DATAVAULT
    return info.st_flags & UInt32(excluded) == 0
}

// Reject symbolic links in *every* path component, including a replaced parent.
private func metadata(_ url: URL) -> stat? {
    var info = stat()
    guard url.isFileURL, !url.path.utf8.contains(0),
          fstatat(AT_FDCWD, url.path, &info, AT_SYMLINK_NOFOLLOW_ANY) == 0 else { return nil }
    return info
}

private func directory(_ url: URL) -> Bool {
    guard let info = metadata(url) else { return false }
    // /Applications itself can have SF_NOUNLINK. Only enumerate directories,
    // never move them or treat their protection flags as file eligibility.
    let excluded = UInt32(SF_DATALESS | UF_HIDDEN | UF_DATAVAULT)
    return info.st_mode & S_IFMT == S_IFDIR && info.st_flags & excluded == 0
}

private enum StorageFailure: LocalizedError {
    case unsafeRoot, unreadable, changed, busy

    var errorDescription: String? {
        switch self {
        case .unsafeRoot: return "홈 폴더 안의 일반 폴더를 선택하세요. 라이브러리, 응용 프로그램, 링크, 외장 경로는 제외됩니다."
        case .unreadable: return "폴더를 열 수 없습니다. 접근 권한과 경로를 확인하세요."
        case .changed: return "파일 또는 보호 조건이 변경되었습니다. 다시 검사하세요."
        case .busy: return "사용 중이거나 사용 여부를 확인할 수 없습니다."
        }
    }
}

fileprivate struct Browser: Sendable {
    let name: String
    let bundleID: String
    let profileRoot: String
    var isFirefox: Bool { bundleID == "org.mozilla.firefox" }

    static let supported = [
        Browser(name: "Chrome", bundleID: "com.google.Chrome", profileRoot: "Google/Chrome"),
        Browser(name: "Edge", bundleID: "com.microsoft.edgemac", profileRoot: "Microsoft Edge"),
        Browser(name: "Brave", bundleID: "com.brave.Browser", profileRoot: "BraveSoftware/Brave-Browser"),
        Browser(name: "Vivaldi", bundleID: "com.vivaldi.Vivaldi", profileRoot: "Vivaldi"),
        Browser(name: "Firefox", bundleID: "org.mozilla.firefox", profileRoot: "Firefox/Profiles")
    ]

    func running(in bundleIDs: Set<String>) -> Bool {
        bundleIDs.contains { $0.lowercased().hasPrefix(bundleID.lowercased()) }
    }

    func acceptsProfile(_ name: String) -> Bool {
        if isFirefox { return !name.hasPrefix(".") && name.contains(".") }
        return name == "Default" || name.range(of: #"^Profile [0-9]+$"#, options: .regularExpression) != nil
    }

    func acceptsEntry(_ name: String) -> Bool {
        // Leave databases, indexes, locks, code caches and arbitrary files untouched.
        let bytes = name.utf8
        if isFirefox { return bytes.count == 40 && name.allSatisfy(\.isHexDigit) }
        return bytes.count == 18 && name.hasSuffix("_0") && name.prefix(16).allSatisfy(\.isHexDigit)
    }

    func standalone(_ url: URL) -> Bool {
        guard !isFirefox else { return true }
        // A Chromium entry can include separate stream and sparse files. Never
        // remove just the header of a multipart entry.
        let prefix = String(url.path.dropLast())
        var info = stat()
        return ["1", "s"].allSatisfy { suffix in
            fstatat(AT_FDCWD, prefix + suffix, &info, AT_SYMLINK_NOFOLLOW_ANY) < 0 && errno == ENOENT
        }
    }
}

public struct StorageCleaner: Sendable {
    private let home: URL
    private let appFolders: [URL]
    private let clock: @Sendable () -> Date
    private let mountedImages: @Sendable () -> [URL]?
    private let runningBundles: @Sendable () -> Set<String>
    private let busy: @Sendable (URL) -> Bool
    private let busyCacheFiles: @Sendable ([URL]) -> Set<URL>
    private let sendToTrash: @Sendable (URL) throws -> Void

    public init() {
        let home = FileManager.default.homeDirectoryForCurrentUser
        self.init(home: home,
                  appFolders: [URL(fileURLWithPath: "/Applications"), home.appendingPathComponent("Applications")],
                  clock: { Date() },
                  mountedImages: { Self.attachedImages() },
                  runningBundles: {
                      Set(NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier))
                  },
                  busy: { Self.inUse($0) },
                  busyCacheFiles: { Self.inUseCacheFiles($0) },
                  sendToTrash: { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) })
    }

    // Tests use a private home, a clock and an isolated substitute for Finder Trash.
    init(home: URL, appFolders: [URL], clock: @escaping @Sendable () -> Date,
         mountedImages: @escaping @Sendable () -> [URL]?,
         runningBundles: @escaping @Sendable () -> Set<String>,
         busy: @escaping @Sendable (URL) -> Bool,
         busyCacheFiles: (@Sendable ([URL]) -> Set<URL>)? = nil,
         sendToTrash: @escaping @Sendable (URL) throws -> Void) {
        self.home = home
        self.appFolders = appFolders
        self.clock = clock
        self.mountedImages = mountedImages
        self.runningBundles = runningBundles
        self.busy = busy
        self.busyCacheFiles = busyCacheFiles ?? { Set($0.filter(busy)) }
        self.sendToTrash = sendToTrash
    }

    public func installers(root: URL, minimumDays: Int, now: Date = Date()) throws -> [StorageItem] {
        guard safeRoot(root) else { throw StorageFailure.unsafeRoot }
        let days = max(1, minimumDays)
        let cutoff = now.addingTimeInterval(-Double(days) * 86_400)
        let candidates = try children(root, limit: 5_000).compactMap { url -> (URL, FileSnapshot)? in
            guard ["dmg", "pkg", "mpkg"].contains(url.pathExtension.lowercased()),
                  let file = metadata(url).flatMap(FileSnapshot.init), file.newest <= cutoff,
                  let values = try? url.resourceValues(forKeys: [.isAliasFileKey, .isUbiquitousItemKey]),
                  values.isAliasFile == false, values.isUbiquitousItem != true else { return nil }
            return (url, file)
        }
        guard !candidates.isEmpty else { return [] }
        let apps = appFolders.flatMap { (try? children($0, limit: 2_000)) ?? [] }
            .filter { $0.pathExtension.lowercased() == "app" && directory($0) }
        let mounts = candidates.contains { $0.0.pathExtension.lowercased() == "dmg" } ? mountedImages() : []
        let running = runningBundles()
        return candidates.map { url, file in
            let app = matchingApp(url, apps: apps)
            let reason = installerProtection(url, app: app, cutoff: cutoff, mounts: mounts, running: running)
            let detail = app.map { "\($0.lastPathComponent) 이름과 일치 · 설치 여부 직접 확인" }
                ?? "이름이 일치하는 앱을 찾지 못함"
            return makeItem(url, file, detail, reason, .installer(app: app), days)
        }.sorted { $0.bytes > $1.bytes }
    }

    public func caches(minimumDays: Int, now: Date = Date()) throws -> [StorageItem] {
        let root = home.appendingPathComponent("Library/Caches")
        guard directory(root) else { throw StorageFailure.unreadable }
        let days = max(7, minimumDays)
        let cutoff = now.addingTimeInterval(-Double(days) * 86_400)
        let running = runningBundles()
        var results = [StorageItem]()
        for browser in Browser.supported where !browser.running(in: running) {
            let profileRoot = root.appendingPathComponent(browser.profileRoot)
            guard directory(profileRoot) else { continue }
            var remaining = 10_000
            for profile in try children(profileRoot, limit: 100) {
                guard remaining > 0, browser.acceptsProfile(profile.lastPathComponent) else { continue }
                let entries = profile.appendingPathComponent(browser.isFirefox ? "cache2/entries" : "Cache/Cache_Data")
                guard directory(entries) else { continue }
                let files = try children(entries, limit: remaining)
                remaining -= files.count
                let label = "\(browser.name) · \(profile.lastPathComponent) · HTTP 캐시"
                for url in files where browser.acceptsEntry(url.lastPathComponent) {
                    guard let file = metadata(url).flatMap(FileSnapshot.init),
                          file.newest <= cutoff, browser.standalone(url) else { continue }
                    results.append(makeItem(url, file, label, "", .cache(browser: browser), days))
                }
            }
        }
        // Bound expensive process checks and the number of individual Trash requests.
        let largest = results.sorted { $0.bytes > $1.bytes }.prefix(100)
        let used = busyCacheFiles(largest.map(\.url))
        return largest.filter { !used.contains($0.url) }
    }

    public func trash(_ items: [StorageItem]) -> [TrashResult] {
        var ready = Set<URL>()
        return items.enumerated().map { index, item in
            if index.isMultiple(of: 20) {
                let urls = items[index...].prefix(20).compactMap { candidate -> URL? in
                    guard case .cache = candidate.kind, candidate.canTrash,
                          metadata(candidate.url).flatMap(FileSnapshot.init) == candidate.snapshot else { return nil }
                    return candidate.url
                }
                ready = Set(urls).subtracting(busyCacheFiles(urls))
            }
            do {
                if case .cache = item.kind, !ready.contains(item.url) { throw StorageFailure.busy }
                try moveToTrash(item)
                return TrashResult(url: item.url, success: true, message: "휴지통으로 이동했습니다.")
            } catch {
                return TrashResult(url: item.url, success: false, message: error.localizedDescription)
            }
        }
    }

    private func moveToTrash(_ item: StorageItem) throws {
        let url = item.url
        let cutoff = clock().addingTimeInterval(-Double(item.days) * 86_400)
        guard item.canTrash, item.snapshot.newest <= cutoff,
              metadata(url).flatMap(FileSnapshot.init) == item.snapshot else { throw StorageFailure.changed }
        switch item.kind {
        case .installer(let app):
            guard safeRoot(url.deletingLastPathComponent()) else { throw StorageFailure.unsafeRoot }
            let mounts = url.pathExtension.lowercased() == "dmg" ? mountedImages() : []
            guard installerProtection(url, app: app, cutoff: cutoff, mounts: mounts,
                                      running: runningBundles()).isEmpty else { throw StorageFailure.changed }
        case .cache(let browser):
            guard !browser.running(in: runningBundles()), browser.standalone(url) else { throw StorageFailure.busy }
        }
        // Hold a nonblocking advisory lock and recheck the file identity immediately
        // before the OS operation. Never fall back to permanent removal on failure.
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW_ANY | O_CLOEXEC | O_NONBLOCK | O_EXLOCK)
        guard fd >= 0 else { throw StorageFailure.busy }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, FileSnapshot(info) == item.snapshot,
              metadata(url).flatMap(FileSnapshot.init) == item.snapshot else { throw StorageFailure.changed }
        try sendToTrash(url)
    }

    private func makeItem(_ url: URL, _ file: FileSnapshot, _ detail: String, _ reason: String,
                          _ kind: StorageKind, _ days: Int) -> StorageItem {
        StorageItem(url: url, bytes: file.size, modified: file.modified, detail: detail, reason: reason,
                    snapshot: file, kind: kind, days: days)
    }

    private func safeRoot(_ root: URL) -> Bool {
        let components = root.pathComponents
        let prefix = home.pathComponents
        guard root.host(percentEncoded: false)?.isEmpty != false,
              components.starts(with: prefix), components.count > prefix.count,
              !["library", "applications"].contains(components[prefix.count].lowercased()),
              directory(root), let info = metadata(root), info.st_uid == geteuid(),
              info.st_mode & S_IWOTH == 0, info.st_dev == metadata(home)?.st_dev else { return false }
        var cursor = home
        for part in components.dropFirst(prefix.count) {
            cursor.appendPathComponent(part)
            guard !part.hasPrefix("."), let values = try? cursor.resourceValues(forKeys: [.isPackageKey, .isUbiquitousItemKey]),
                  values.isPackage == false, values.isUbiquitousItem != true else { return false }
        }
        return true
    }

    private func children(_ root: URL, limit: Int) throws -> [URL] {
        guard directory(root), FileManager.default.isReadableFile(atPath: root.path),
              let files = FileManager.default.enumerator(
            at: root, includingPropertiesForKeys: [],
            options: [.skipsHiddenFiles, .skipsSubdirectoryDescendants]
        ) else { throw StorageFailure.unreadable }
        var result = [URL]()
        while result.count < limit, let url = files.nextObject() as? URL { result.append(url) }
        return result
    }

    private func matchingApp(_ file: URL, apps: [URL]) -> URL? {
        func key(_ url: URL) -> String {
            url.deletingPathExtension().lastPathComponent.lowercased().filter { $0.isLetter || $0.isNumber }
        }
        let installer = key(file)
        let matches = apps.filter { app in
            let base = key(app)
            guard base.count >= 3, installer.hasPrefix(base) else { return false }
            let extra = String(installer.dropFirst(base.count))
            return extra.isEmpty || extra.range(
                of: #"^(?:v?[0-9]|arm64|x64|intel|universal|macos|darwin|mac|installer|setup)+$"#,
                options: .regularExpression
            ) != nil
        }
        return matches.max { key($0).count < key($1).count }
    }

    private func hasAppExecutable(_ app: URL) -> Bool {
        // A directory named *.app alone is not enough evidence. Inspect only
        // package metadata. No code from the app or installer is ever launched.
        let plist = app.appendingPathComponent("Contents/Info.plist")
        guard let file = metadata(plist), file.st_mode & S_IFMT == S_IFREG,
              file.st_size > 0, file.st_size < 2_000_000, file.st_flags & UInt32(SF_DATALESS) == 0,
              let data = try? Data(contentsOf: plist),
              let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              info["CFBundlePackageType"] as? String == "APPL",
              let executable = info["CFBundleExecutable"] as? String,
              !executable.isEmpty, !executable.contains("/"), !executable.hasPrefix(".") else { return false }
        let binary = app.appendingPathComponent("Contents/MacOS").appendingPathComponent(executable)
        guard let details = metadata(binary), details.st_mode & S_IFMT == S_IFREG else { return false }
        return FileManager.default.isExecutableFile(atPath: binary.path)
    }

    private func installerProtection(_ file: URL, app: URL?, cutoff: Date,
                                     mounts: [URL]?, running: Set<String>) -> String {
        guard let app, directory(app), hasAppExecutable(app), let info = metadata(app) else {
            return "설치 근거가 부족해 보호합니다."
        }
        guard max(timestamp(info.st_birthtimespec), timestamp(info.st_ctimespec)) <= cutoff else {
            return "앱을 설치하거나 변경한 지 얼마 되지 않았습니다."
        }
        if file.pathExtension.lowercased() == "dmg" {
            guard let mounts else { return "디스크 이미지 연결 상태를 확인하지 못했습니다." }
            if mounts.contains(where: { image in
                if image.path.caseInsensitiveCompare(file.path) == .orderedSame { return true }
                guard let mounted = metadata(image.resolvingSymlinksInPath()), let target = metadata(file)
                else { return false }
                return mounted.st_dev == target.st_dev && mounted.st_ino == target.st_ino
            }) {
                return "현재 연결된 디스크 이미지입니다."
            }
        }
        guard !running.contains(where: { $0.lowercased().hasPrefix("com.apple.installer") }), !busy(file)
        else { return StorageFailure.busy.localizedDescription }
        return ""
    }

    static func inUse(_ url: URL) -> Bool {
        var pid = pid_t()
        return proc_listpidspath(UInt32(PROC_ALL_PIDS), 0, url.path, UInt32(PROC_LISTPIDSPATH_EXCLUDE_EVTONLY),
                                 &pid, Int32(MemoryLayout<pid_t>.size)) != 0
    }

    // A per-file process scan can take seconds for a browser cache. Query only
    // the bounded list of candidate paths. Hold a known directory open to verify
    // the tool actually returned live descriptor data before trusting its result.
    static func inUseCacheFiles(_ urls: [URL]) -> Set<URL> {
        guard let folder = urls.first?.deletingLastPathComponent() else { return [] }
        let fd = open(folder.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard fd >= 0 else { return Set(urls) }
        defer { close(fd) }
        var marker = stat()
        guard fstat(fd, &marker) == 0,
              let data = output("/usr/sbin/lsof", ["-nP", "-Fi", "--", folder.path] + urls.map(\.path),
                                accepting: [0, 1]),
              let records = String(data: data, encoding: .utf8) else { return Set(urls) }
        let openInodes = Set(records.split(separator: "\n").compactMap { line in
            line.first == "i" ? ino_t(line.dropFirst()) : nil
        })
        guard openInodes.contains(marker.st_ino) else { return Set(urls) }
        return Set(urls.filter { url in
            guard let info = metadata(url), info.st_dev == marker.st_dev else { return true }
            return openInodes.contains(info.st_ino)
        })
    }

    private static func output(_ binary: String, _ arguments: [String],
                               accepting codes: Set<Int32> = [0]) -> Data? {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: binary)
        task.arguments = arguments
        let output = Pipe()
        task.standardOutput = output
        task.standardError = FileHandle.nullDevice
        do { try task.run() } catch { return nil }
        DispatchQueue.global().asyncAfter(deadline: .now() + 5) {
            if task.isRunning { task.terminate() }
        }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        guard task.terminationReason == .exit, codes.contains(task.terminationStatus) else { return nil }
        return data
    }

    private static func attachedImages() -> [URL]? {
        guard let data = output("/usr/bin/hdiutil", ["info", "-plist"]),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let images = plist["images"] as? [[String: Any]] else { return nil }
        var paths = [URL]()
        for image in images {
            guard let path = image["image-path"] as? String, path.hasPrefix("/") else { return nil }
            paths.append(URL(fileURLWithPath: path).standardizedFileURL)
        }
        return paths
    }
}
