import Darwin
import Foundation

public struct OrganizationItem: Sendable, Identifiable, Equatable {
    public var id: URL { source }
    public let source: URL
    public let destination: URL
    public let category: String
    public let bytes: Int64
    fileprivate let record: OrganizationRecord
}

public struct MoveResult: Sendable, Identifiable, Codable {
    public let id: UUID
    public let source: URL
    public let destination: URL
    public let success: Bool
    public let message: String
    fileprivate let record: OrganizationRecord?
}

// A path alone cannot distinguish an original file from a new one with the same name.
private struct NodeID: Sendable, Equatable, Codable {
    let device: dev_t
    let inode: ino_t
    let birth: Int
    let birthNS: Int

    init(_ info: stat) {
        device = info.st_dev
        inode = info.st_ino
        birth = info.st_birthtimespec.tv_sec
        birthNS = info.st_birthtimespec.tv_nsec
    }
}

private struct FileVersion: Sendable, Equatable, Codable {
    let node: NodeID
    let bytes: Int64
    let modified: Int
    let modifiedNS: Int
    let changed: Int
    let changedNS: Int

    init(_ info: stat) {
        node = NodeID(info)
        bytes = info.st_size
        modified = info.st_mtimespec.tv_sec
        modifiedNS = info.st_mtimespec.tv_nsec
        changed = info.st_ctimespec.tv_sec
        changedNS = info.st_ctimespec.tv_nsec
    }
}

private struct OrganizationRecord: Sendable, Codable, Equatable {
    let root: NodeID
    let folder: NodeID?
    let file: FileVersion
}

private enum OrganizationError: LocalizedError {
    case unsafeFolder, unavailable, changed, collision, inUse, failed

    var errorDescription: String? {
        switch self {
        case .unsafeFolder: return "개인 폴더를 선택하세요. 시스템 폴더, 앱 내부, 숨김 폴더와 링크는 제외됩니다."
        case .unavailable: return "폴더를 읽을 수 없습니다. 접근 권한과 경로를 확인하세요."
        case .changed: return "파일 또는 폴더가 변경되어 건너뛰었습니다."
        case .collision: return "대상에 같은 이름이 있어 건너뛰었습니다."
        case .inUse: return "사용 중이거나 잠긴 파일은 이동하지 않습니다."
        case .failed: return "안전하게 이동할 수 없어 건너뛰었습니다."
        }
    }
}

public struct Organizer: Sendable {
    public init() {}

    /// Only top-level local regular files that have been unmodified for at least five minutes.
    public func preview(root: URL, now: Date = Date()) throws -> [OrganizationItem] {
        let base = try OrganizationDirectory(root: root)
        let names: [String]
        do {
            names = try FileManager.default.contentsOfDirectory(atPath: root.path)
        } catch {
            throw OrganizationError.unavailable
        }
        return names.compactMap { name in
            let source = root.appendingPathComponent(name, isDirectory: false)
            guard let category = Self.category(for: name),
                  let (lock, info) = try? base.lock(source, now: now, checkOpen: false) else { return nil }
            defer { close(lock) }
            do {
                let folder = try base.subfolder(category, create: false)
                try folder?.requireVacancy(name)
                let destination = root.appendingPathComponent(category, isDirectory: true)
                    .appendingPathComponent(name, isDirectory: false)
                return OrganizationItem(source: source, destination: destination, category: category,
                                        bytes: info.bytes, record: .init(root: base.id, folder: folder?.id, file: info))
            } catch {
                // An existing unsafe category folder disqualifies only its own items.
                return nil
            }
        }.sorted {
            $0.source.lastPathComponent.localizedStandardCompare($1.source.lastPathComponent) == .orderedAscending
        }
    }

    public func move(_ items: [OrganizationItem], root: URL) -> [MoveResult] {
        items.map { transfer(root: root, original: $0.source, sorted: $0.destination, record: $0.record, undo: false) }
    }

    /// A successful undo is intentionally terminal. A new move requires another preview.
    public func undo(_ moves: [MoveResult], root: URL) -> [MoveResult] {
        moves.map {
            transfer(root: root, original: $0.source, sorted: $0.destination,
                     record: $0.success ? $0.record : nil, undo: true)
        }
    }

    private func transfer(root: URL, original: URL, sorted: URL, record: OrganizationRecord?, undo: Bool) -> MoveResult {
        let source = undo ? sorted : original
        let destination = undo ? original : sorted
        do {
            let name = original.lastPathComponent
            // Reconstruct the only legal path pair, including for a decoded undo record.
            guard let record, let category = Self.category(for: name),
                  original.isFileURL, sorted.isFileURL,
                  original.path == root.appendingPathComponent(name, isDirectory: false).path,
                  sorted.path == root.appendingPathComponent(category, isDirectory: true)
                    .appendingPathComponent(name, isDirectory: false).path else { throw OrganizationError.changed }
            let base = try OrganizationDirectory(root: root)
            guard base.id == record.root else { throw OrganizationError.changed }
            let current = try base.subfolder(category, create: false)
            if let expected = record.folder, expected != current?.id { throw OrganizationError.changed }
            let from: OrganizationDirectory
            if undo {
                guard let current, record.folder != nil else { throw OrganizationError.changed }
                from = current
            } else {
                from = base
            }
            let (lock, before) = try from.lock(source, now: Date(), checkOpen: true)
            defer { close(lock) }
            guard before == record.file else { throw OrganizationError.changed }
            guard let categoryDir = try current ?? base.subfolder(category, create: true) else {
                throw OrganizationError.failed
            }
            let to = undo ? base : categoryDir
            try to.requireVacancy(name)
            guard try OrganizationDirectory(root: root).id == base.id,
                  try base.subfolder(category, create: false)?.id == categoryDir.id,
                  try from.candidate(name, now: Date()) == record.file else { throw OrganizationError.changed }

            // Both paths are single components relative to pinned directory descriptors.
            // RENAME_EXCL also prevents clobbering a file created after the vacancy check.
            guard renameatx_np(from.fd, name, to.fd, name, UInt32(RENAME_EXCL | RENAME_NOFOLLOW_ANY)) == 0 else {
                throw errno == EEXIST ? OrganizationError.collision : OrganizationError.failed
            }
            // Renaming changes ctime. Record the new value from the still-open original inode.
            var info = stat()
            let canUndo = !undo && fstat(lock, &info) == 0 && NodeID(info) == record.file.node
            let after = canUndo ? OrganizationRecord(root: base.id, folder: categoryDir.id, file: FileVersion(info)) : nil
            let message = undo ? "원래 위치로 복원했습니다." :
                (canUndo ? "이동했습니다." : "이동했지만 복원 정보를 확인하지 못했습니다.")
            return MoveResult(id: UUID(), source: source, destination: destination, success: true,
                              message: message, record: after)
        } catch {
            return MoveResult(id: UUID(), source: source, destination: destination, success: false,
                              message: error.localizedDescription, record: nil)
        }
    }

    private static func category(for name: String) -> String? {
        let lower = name.lowercased()
        guard !name.hasPrefix("."), !name.hasPrefix("~"), !name.contains("/"),
              !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
        switch (lower as NSString).pathExtension {
        case "png", "jpg", "jpeg", "heic", "heif", "tif", "tiff", "gif", "webp", "bmp":
            let prefixes = ["스크린샷", "스크린 샷", "화면 캡처", "화면 캡쳐", "screenshot", "screen shot", "cleanshot"]
            return prefixes.contains(where: lower.hasPrefix) ? "스크린샷" : "이미지"
        case "doc", "docx", "docm", "dotx": return "Word 문서"
        case "ppt", "pptx", "pptm", "ppsx": return "PowerPoint"
        case "xls", "xlsx", "xlsm", "xlsb", "csv": return "스프레드시트"
        case "hwp", "hwpx": return "한글 문서"
        case "pages", "key", "numbers": return "iWork"
        case "pdf": return "PDF"
        case "rtf", "txt", "odt": return "문서"
        case "dmg", "pkg", "mpkg", "msi", "exe": return "설치 파일"
        case "zip", "7z", "rar", "tar", "gz", "bz2", "xz": return "압축 파일"
        case "mp4", "mov", "avi", "mkv", "webm", "m4v": return "동영상"
        case "wav", "mp3", "flac", "m4a", "aac", "aiff": return "오디오"
        default: return nil
        }
    }
}

private final class OrganizationDirectory {
    let fd: Int32
    let id: NodeID
    private static let openFlags = O_DIRECTORY | O_RDONLY | O_NOFOLLOW_ANY | O_CLOEXEC
    private static let excluded = UInt32(SF_DATALESS | SF_IMMUTABLE | SF_APPEND | SF_RESTRICTED | SF_NOUNLINK |
                                         UF_HIDDEN | UF_IMMUTABLE | UF_APPEND | UF_DATAVAULT)

    convenience init(root: URL) throws {
        let path = root.path
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let temporary = FileManager.default.temporaryDirectory.path
        let parts = root.pathComponents
        guard root.isFileURL, root.host(percentEncoded: false)?.isEmpty != false, !path.contains("\0"),
              (path.hasPrefix(home + "/") || path.hasPrefix(temporary + "/") ||
               path.hasPrefix("/private" + temporary + "/") || path.hasPrefix("/tmp/") ||
               path.hasPrefix("/private/tmp/") || (path.hasPrefix("/Volumes/") && parts.count >= 4)),
              !parts.contains(where: { component in
                  let protected = ["library", "system", "applications", "backups.backupdb"]
                  let bundles = ["app", "bundle", "framework", "photoslibrary", "xcodeproj", "pkg",
                                 "pages", "numbers", "key", "rtfd", "download", "sparsebundle"]
                  return component.hasPrefix(".") || protected.contains(component.lowercased()) ||
                      bundles.contains((component as NSString).pathExtension.lowercased())
              }) else { throw OrganizationError.unsafeFolder }
        // /var and /tmp are system symlinks. Expand those two aliases without following user links.
        let absolute = (path.hasPrefix("/var/") || path.hasPrefix("/tmp/")) ? "/private" + path : path
        try self.init(descriptor: open(absolute, Self.openFlags))
        // Include third-party document bundles registered with Launch Services.
        var parent = root
        while parent.pathComponents.count > 1 {
            if !parent.pathExtension.isEmpty,
               try parent.resourceValues(forKeys: [.isPackageKey]).isPackage != false {
                throw OrganizationError.unsafeFolder
            }
            parent.deleteLastPathComponent()
        }
    }

    private init(descriptor: Int32) throws {
        guard descriptor >= 0 else { throw OrganizationError.unavailable }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_uid == getuid(),
              info.st_mode & S_IWOTH == 0, info.st_flags & Self.excluded == 0 else {
            close(descriptor)
            throw OrganizationError.unsafeFolder
        }
        fd = descriptor
        id = NodeID(info)
    }

    deinit { close(fd) }

    func subfolder(_ name: String, create: Bool) throws -> OrganizationDirectory? {
        var info = stat()
        if fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) != 0 {
            guard errno == ENOENT else { throw OrganizationError.unavailable }
            if !create { return nil }
            guard mkdirat(fd, name, 0o700) == 0 else { throw OrganizationError.failed }
        } else if info.st_mode & S_IFMT != S_IFDIR || info.st_flags & Self.excluded != 0 {
            throw OrganizationError.unsafeFolder
        }
        let folder = try OrganizationDirectory(descriptor: openat(fd, name, Self.openFlags))
        guard folder.id.device == id.device else { throw OrganizationError.unsafeFolder }
        return folder
    }

    func requireVacancy(_ name: String) throws {
        var info = stat()
        guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == -1, errno == ENOENT else {
            throw OrganizationError.collision
        }
    }

    func candidate(_ name: String, now: Date) throws -> FileVersion {
        var info = stat()
        guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0,
              info.st_mode & S_IFMT == S_IFREG, info.st_flags & Self.excluded == 0,
              info.st_dev == id.device, info.st_uid == getuid(), info.st_nlink == 1, info.st_size > 0,
              now.timeIntervalSince1970 - Double(info.st_mtimespec.tv_sec)
                - Double(info.st_mtimespec.tv_nsec) / 1_000_000_000 >= 300 else {
            throw OrganizationError.changed
        }
        for marker in ["~$" + name, ".~lock." + name + "#", name + ".part", name + ".crdownload"] {
            var markerInfo = stat()
            guard fstatat(fd, marker, &markerInfo, AT_SYMLINK_NOFOLLOW) == -1, errno == ENOENT else {
                throw OrganizationError.inUse
            }
        }
        return FileVersion(info)
    }

    func lock(_ source: URL, now: Date, checkOpen: Bool) throws -> (Int32, FileVersion) {
        let name = source.lastPathComponent
        let expected = try candidate(name, now: now)
        // Finder aliases can be regular files, distinct from POSIX symlinks.
        let fresh = URL(fileURLWithPath: source.path, isDirectory: false)
        let flags = try fresh.resourceValues(forKeys: [.isAliasFileKey, .isHiddenKey])
        guard flags.isAliasFile == false, flags.isHidden == false else { throw OrganizationError.changed }
        if checkOpen, StorageCleaner.inUse(source) { throw OrganizationError.inUse }
        let file = openat(fd, name, O_RDONLY | O_EXLOCK | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard file >= 0 else { throw OrganizationError.inUse }
        var info = stat()
        guard fstat(file, &info) == 0, FileVersion(info) == expected else {
            close(file)
            throw OrganizationError.changed
        }
        return (file, expected)
    }
}
