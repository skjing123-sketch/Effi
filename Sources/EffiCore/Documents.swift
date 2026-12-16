import AppKit
import CoreServices
import Darwin

/// Codes come from the applications' scripting dictionaries. No scripts or keystrokes
/// are generated, so document names are always data, never executable source.
public struct DocumentApp: Identifiable, Sendable {
    public let id: String
    public let name: String
    fileprivate let kind: OSType
    fileprivate let path: OSType
    fileprivate let state: OSType
    fileprivate let readOnly: OSType?
    fileprivate let password: OSType?
    fileprivate let formats: Set<String>

    fileprivate init(_ id: String, _ name: String, _ formats: Set<String>,
                     kind: String = "docu", path: String, state: String = "imod",
                     readOnly: String? = nil, password: String? = nil) {
        self.id = id
        self.name = name
        self.formats = formats
        self.kind = code(kind)
        self.path = code(path)
        self.state = code(state)
        self.readOnly = readOnly.map(code)
        self.password = password.map(code)
    }
}

private func code(_ value: String) -> OSType {
    value.utf8.reduce(0) { $0 << 8 | OSType($1) }
}

public enum AutomationPermission: Sendable, Equatable {
    case allowed, denied, notDetermined, unavailable
}

public struct DocumentSnapshot: Identifiable, Sendable {
    public let id: String
    public let appID: String
    public let pid: Int32
    public let name: String
    public let url: URL?
    public let modified: Bool
    public let reason: String?
    public var fileModificationDate: Date? { stamp?.modified }
    public var canSave: Bool { reason == nil && modified && stamp != nil }
    public var canClose: Bool { reason == nil && !modified && stamp != nil }
    fileprivate let launched: Date
    fileprivate let stamp: DocumentStamp?
}

/// Preserve cross-scan conflicts until the editor reports that the file is clean.
/// An outside write must not become an implicit new baseline for a dirty document.
public struct DocumentGuard: Sendable {
    private var versions = [String: DocumentStamp]()
    private var conflicts = Set<String>()
    public init() {}

    public mutating func check(_ documents: [DocumentSnapshot]) -> [DocumentSnapshot] {
        var next = [String: DocumentStamp]()
        var blocked = Set<String>()
        let result = documents.map { doc in
            if let stamp = doc.stamp { next[doc.id] = stamp }
            guard doc.modified else { return doc }
            let changed = versions[doc.id].map { $0 != doc.stamp } ?? false
            guard conflicts.contains(doc.id) || changed else { return doc }
            blocked.insert(doc.id)
            return DocumentSnapshot(id: doc.id, appID: doc.appID, pid: doc.pid, name: doc.name,
                                    url: doc.url, modified: true,
                                    reason: "디스크의 파일이 변경되었습니다. 원래 앱에서 직접 확인하고 저장하세요.",
                                    launched: doc.launched, stamp: doc.stamp)
        }
        versions = next
        conflicts = blocked
        return result
    }
}

/// A fresh stat before mutation detects files moved/replaced while the list was visible.
private struct DocumentStamp: Sendable, Equatable {
    let volume: dev_t
    let inode: ino_t
    let size: off_t
    let modified: Date
    let changed: Date

    init?(_ url: URL, home: URL) {
        let path = url.path
        guard path.hasPrefix(home.path + "/"),
              !url.pathComponents.dropFirst(home.pathComponents.count).contains(where: {
                  $0.hasPrefix(".") || ["Library", "Dropbox", "OneDrive", "Google Drive"].contains($0)
              }), url.resolvingSymlinksInPath().path == path else { return nil }
        var info = stat()
        guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_nlink == 1, info.st_uid == geteuid(),
              info.st_flags & UInt32(SF_DATALESS | SF_IMMUTABLE | UF_IMMUTABLE |
                  SF_APPEND | UF_APPEND | UF_HIDDEN | SF_RESTRICTED) == 0,
              access(path, R_OK | W_OK) == 0,
              let values = try? url.resourceValues(forKeys: [.isUbiquitousItemKey, .isHiddenKey,
                  .isAliasFileKey, .volumeIsLocalKey, .isUserImmutableKey, .isSystemImmutableKey]),
              values.volumeIsLocal == true, values.isUbiquitousItem != true,
              values.isHidden != true, values.isAliasFile != true,
              values.isUserImmutable != true, values.isSystemImmutable != true else { return nil }
        volume = info.st_dev
        inode = info.st_ino
        size = info.st_size
        modified = Self.date(info.st_mtimespec)
        changed = Self.date(info.st_ctimespec)
    }

    private static func date(_ t: timespec) -> Date {
        Date(timeIntervalSince1970: Double(t.tv_sec) + Double(t.tv_nsec) / 1e9)
    }
}

private enum DocumentError: LocalizedError {
    case unavailable, consent, invalidResponse, changed, blocked, unconfirmed, event(Int)
    case unnamedCollection(Int)
    var errorDescription: String? {
        switch self {
        case .unavailable: return "지원 앱이 종료되었거나 다시 실행되었습니다."
        case .consent: return "앱의 자동화 권한을 확인하세요."
        case .invalidResponse: return "앱에서 문서 상태를 확인할 수 없습니다."
        case .unnamedCollection(let count): return "열린 문서 \(count)개의 이름을 확인할 수 없어 해당 문서 처리와 앱 종료를 보류합니다."
        case .changed: return "문서나 앱 상태가 바뀌어 작업을 중단했습니다."
        case .blocked: return "안전하게 처리할 수 없는 문서입니다."
        case .unconfirmed: return "작업 결과를 확인하지 못했습니다. 해당 앱에서 확인하세요."
        case .event(let status): return "앱에 요청을 전달하지 못했습니다 (\(status))."
        }
    }
}

protocol DocumentConnection: Sendable {
    func launchDate(_ pid: Int32, appID: String) -> Date?
    func permission(_ pid: Int32, ask: Bool) -> AutomationPermission
    func send(_ event: NSAppleEventDescriptor, pid: Int32, appID: String, launched: Date) throws -> NSAppleEventDescriptor?
}

private typealias Descriptor = NSAppleEventDescriptor

private struct MacDocumentConnection: DocumentConnection {
    func launchDate(_ pid: Int32, appID: String) -> Date? {
        guard let app = NSRunningApplication(processIdentifier: pid), !app.isTerminated,
              app.isFinishedLaunching, app.bundleIdentifier == appID else { return nil }
        return app.launchDate
    }

    func permission(_ pid: Int32, ask: Bool) -> AutomationPermission {
        guard !Thread.isMainThread,
              let id = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier,
              DocumentAdapter.supported.contains(where: { $0.id == id }),
              launchDate(pid, appID: id) != nil else { return .unavailable }
        let address = Descriptor(processIdentifier: pid)
        return withExtendedLifetime(address) {
            guard let target = address.aeDesc else { return .unavailable }
            switch AEDeterminePermissionToAutomateTarget(target, AEEventClass(typeWildCard),
                                                         AEEventID(typeWildCard), ask) {
            case noErr: return .allowed
            case OSStatus(errAEEventWouldRequireUserConsent): return .notDetermined
            case OSStatus(errAEEventNotPermitted): return .denied
            default: return .unavailable
            }
        }
    }

    func send(_ event: Descriptor, pid: Int32, appID: String, launched: Date) throws -> Descriptor? {
        let changesDocument = event.eventID == kAEClose || event.eventID == kAESave
        guard launchDate(pid, appID: appID) == launched else { throw DocumentError.unavailable }
        if changesDocument, NSRunningApplication(processIdentifier: pid)?.isActive != false {
            throw DocumentError.changed
        }
        // Allow the target's normal "Save changes?" UI if an edit races the close.
        // TCC prompts are only requested through an explicit permission(ask: true).
        let options: Descriptor.SendOptions = [.waitForReply, .dontRecord,
            changesDocument ? .canInteract : .neverInteract,
            .init(rawValue: UInt(kAEDoNotPromptForUserConsent))]
        let reply: Descriptor
        do {
            reply = try event.sendEvent(options: options, timeout: changesDocument ? 10 : 3)
        } catch {
            throw changesDocument ? DocumentError.unconfirmed : DocumentError.event((error as NSError).code)
        }
        if let status = reply.paramDescriptor(forKeyword: AEKeyword(keyErrorNumber)), status.int32Value != 0 {
            throw DocumentError.event(Int(status.int32Value))
        }
        return reply.paramDescriptor(forKeyword: AEKeyword(keyDirectObject))
    }
}

/// Call on a serial background queue. Apple event replies are synchronous, and the
/// system permission prompt must never be awaited from the main thread.
public struct DocumentAdapter: Sendable {
    public static let supported: [DocumentApp] = [
        DocumentApp("com.apple.TextEdit", "텍스트 편집기", ["txt", "rtf"], path: "ppth"),
        DocumentApp("com.microsoft.Word", "Word", ["docx"], path: "1500", state: "1303",
                    readOnly: "1556", password: "1365"),
        DocumentApp("com.microsoft.Excel", "Excel", ["xlsx"], kind: "X141", path: "1773",
                    state: "1842", readOnly: "1830", password: "1814"),
        DocumentApp("com.microsoft.Powerpoint", "PowerPoint", ["pptx"], kind: "pptP",
                    path: "fNam", state: "save", readOnly: "ptRO"),
        DocumentApp("com.apple.Pages", "Pages", ["pages"], path: "file", password: "pwpt"),
        DocumentApp("com.apple.Keynote", "Keynote", ["key"], path: "file", password: "pwpt")
    ]

    private let connection: any DocumentConnection
    private let home: URL
    public init() {
        self.init(connection: MacDocumentConnection(), home: FileManager.default.homeDirectoryForCurrentUser)
    }

    init(connection: any DocumentConnection, home: URL) {
        self.connection = connection
        self.home = home.resolvingSymlinksInPath()
    }

    public func permission(for pid: Int32, ask: Bool) -> AutomationPermission {
        connection.permission(pid, ask: ask)
    }

    private func session(_ appID: String, _ pid: Int32) throws -> Session {
        guard let app = Self.supported.first(where: { $0.id == appID }),
              let launched = connection.launchDate(pid, appID: appID) else { throw DocumentError.unavailable }
        guard permission(for: pid, ask: false) == .allowed else { throw DocumentError.consent }
        return Session(app: app, pid: pid, launched: launched, connection: connection, home: home)
    }

    public func scan(appID: String, pid: Int32) throws -> [DocumentSnapshot] {
        let target = try session(appID, pid)
        let names = try target.names()
        let documents = try names.enumerated().map { try target.inspect($0.offset, in: names) }
        // An exception, a missing result or a partial scan must never mean "safe to quit".
        guard Set(documents.map(\.id)).count == names.count,
              try target.names() == names else { throw DocumentError.changed }
        return documents
    }

    public func save(_ doc: DocumentSnapshot) throws { try perform(doc, saving: true) }
    public func close(_ doc: DocumentSnapshot) throws { try perform(doc, saving: false) }

    private func perform(_ doc: DocumentSnapshot, saving: Bool) throws {
        guard saving ? doc.canSave : doc.canClose else { throw DocumentError.blocked }
        let target = try session(doc.appID, doc.pid)
        guard target.launched == doc.launched else { throw DocumentError.unavailable }
        let names = try target.names()
        guard let index = names.firstIndex(of: doc.name) else { throw DocumentError.changed }
        let latest = try target.inspect(index, in: names)
        guard latest.id == doc.id, latest.stamp == doc.stamp,
              saving ? latest.canSave : latest.canClose else { throw DocumentError.changed }
        let object = try target.named(doc.name)
        let checkWordClose = !saving && doc.appID == "com.microsoft.Word"
        if checkWordClose {
            guard try target.exists(object) else { throw DocumentError.changed }
        }
        let event = target.event(saving ? AEEventID(kAESave) : AEEventID(kAEClose), object)
        if !saving {
            event.setParam(Descriptor(enumCode: OSType(kAEAsk)), forKeyword: AEKeyword(keyAESaveOptions))
        }
        _ = try target.send(event)
        do {
            let after: [String]
            do {
                after = try target.names(verifyingWordClose: checkWordClose)
            } catch DocumentError.unnamedCollection(let remaining) where checkWordClose {
                // A background Word window can still count as open while Word
                // omits all names. Confirm only the exact document we closed.
                // The separate scan for application quit must still fail closed.
                guard remaining == names.count - 1, try !target.exists(object),
                      try target.documentCount() == remaining else { throw DocumentError.unconfirmed }
                return
            }
            if saving {
                guard let i = after.firstIndex(of: doc.name) else { throw DocumentError.unconfirmed }
                let saved = try target.inspect(i, in: after)
                guard saved.id == doc.id, saved.canClose else { throw DocumentError.unconfirmed }
            } else if after.contains(doc.name) || (checkWordClose && after.count != names.count - 1) {
                throw DocumentError.unconfirmed
            }
        } catch {
            throw DocumentError.unconfirmed
        }
    }
}

private struct Session {
    let app: DocumentApp
    let pid: Int32
    let launched: Date
    let connection: any DocumentConnection
    let home: URL

    func event(_ command: AEEventID, _ object: Descriptor) -> Descriptor {
        let result = Descriptor(eventClass: AEEventClass(kAECoreSuite), eventID: command,
            targetDescriptor: Descriptor(processIdentifier: pid), returnID: AEReturnID(kAutoGenerateReturnID),
            transactionID: AETransactionID(kAnyTransactionID))
        result.setParam(object, forKeyword: AEKeyword(keyDirectObject))
        return result
    }

    func send(_ event: Descriptor) throws -> Descriptor? {
        try connection.send(event, pid: pid, appID: app.id, launched: launched)
    }

    private func specifier(_ kind: OSType, _ form: OSType, _ data: Descriptor,
                           in container: Descriptor = .null()) throws -> Descriptor {
        let record = Descriptor.record()
        record.setDescriptor(Descriptor(typeCode: kind), forKeyword: AEKeyword(keyAEDesiredClass))
        record.setDescriptor(Descriptor(enumCode: form), forKeyword: AEKeyword(keyAEKeyForm))
        record.setDescriptor(data, forKeyword: AEKeyword(keyAEKeyData))
        record.setDescriptor(container, forKeyword: AEKeyword(keyAEContainer))
        guard let value = record.coerce(toDescriptorType: DescType(typeObjectSpecifier)) else {
            throw DocumentError.invalidResponse
        }
        return value
    }

    func named(_ name: String) throws -> Descriptor {
        try specifier(app.kind, OSType(formName), Descriptor(string: name))
    }

    func exists(_ object: Descriptor) throws -> Bool {
        guard let result = try send(event(AEEventID(kAEDoObjectsExist), object)),
              result.descriptorType == typeBoolean, result.data.count == 1,
              result.data.first == 0 || result.data.first == 1 else {
            throw DocumentError.invalidResponse
        }
        return result.booleanValue
    }

    func documentCount() throws -> Int {
        let request = event(AEEventID(kAECountElements), .null())
        request.setParam(Descriptor(typeCode: app.kind), forKeyword: AEKeyword(keyAEObjectClass))
        guard let count = try send(request), count.descriptorType == typeSInt32 else {
            throw DocumentError.invalidResponse
        }
        // Word 16.115.1 on Apple Silicon sends 'long' padded to eight
        // bytes. Do not truncate a second value or accept nonzero padding.
        let payload = count.data
        let paddedWordCount = app.id == "com.microsoft.Word" && payload.count == 8 &&
            payload.suffix(4).allSatisfy { $0 == 0 }
        guard payload.count == 4 || paddedWordCount, count.int32Value >= 0 else {
            throw DocumentError.invalidResponse
        }
        return Int(count.int32Value)
    }

    private func get(_ key: OSType, of object: Descriptor) throws -> Descriptor {
        let property = try specifier(OSType(cProperty), OSType(formPropertyID), Descriptor(typeCode: key), in: object)
        guard let reply = try send(event(AEEventID(kAEGetData), property)) else {
            throw DocumentError.invalidResponse
        }
        return reply
    }

    func names(verifyingWordClose: Bool = false) throws -> [String] {
        guard let ordinal = Descriptor(descriptorType: DescType(typeAbsoluteOrdinal),
                                       data: Descriptor(enumCode: OSType(kAEAll)).data) else {
            throw DocumentError.invalidResponse
        }
        let all = try specifier(app.kind, OSType(formAbsolutePosition), ordinal)
        let reply = try get(OSType(pName), of: all)
        // Word and Excel can return 'msng' even with a document open.
        // Accept an empty collection only after a separate, typed zero count.
        if (app.id == "com.microsoft.Word" || app.id == "com.microsoft.Excel"),
           reply.descriptorType == typeType, reply.data.count == 4, reply.typeCodeValue == code("msng") {
            let count = try documentCount()
            guard count == 0, !verifyingWordClose else { throw DocumentError.unnamedCollection(count) }
            return []
        }
        guard reply.descriptorType == typeAEList, reply.numberOfItems <= 100 else {
            throw DocumentError.invalidResponse
        }
        return try (0..<reply.numberOfItems).map { index in
            guard let name = reply.atIndex(index + 1)?.stringValue, !name.isEmpty, !name.contains("\0") else {
                throw DocumentError.invalidResponse
            }
            return name
        }
    }

    private func boolean(_ key: OSType, of object: Descriptor) throws -> Bool {
        let value = try get(key, of: object)
        switch value.descriptorType {
        case typeBoolean where value.data.count == 1: return value.booleanValue
        case typeTrue: return true
        case typeFalse: return false
        default: throw DocumentError.invalidResponse
        }
    }

    func inspect(_ index: Int, in names: [String]) throws -> DocumentSnapshot {
        let name = names[index]
        let prefix = "\(app.id)/\(pid)/\(launched.timeIntervalSinceReferenceDate)/"
        func snapshot(_ url: URL?, _ modified: Bool, stamp: DocumentStamp? = nil,
                      reason: String? = nil) -> DocumentSnapshot {
            let id = prefix + (url?.path ?? "#\(index)/\(name)")
            return DocumentSnapshot(id: id, appID: app.id, pid: pid, name: name, url: url,
                modified: modified, reason: reason, launched: launched, stamp: stamp)
        }
        let ambiguous = names.indices.contains {
            $0 != index && names[$0].compare(name, options: [.caseInsensitive, .diacriticInsensitive,
                                                             .widthInsensitive]) == .orderedSame
        }
        if ambiguous {
            return snapshot(nil, true, reason: "같은 이름의 문서가 있어 상태를 확인할 수 없습니다.")
        }
        let object = try named(name)
        guard try get(OSType(pName), of: object).stringValue == name else { throw DocumentError.changed }
        let url: URL?
        do {
            url = try location(get(app.path, of: object))
        } catch DocumentError.event(let status) where status == errAENoSuchObject {
            // Some untitled documents have no path property. They still count as
            // open; verify the modified flag below and never act on them.
            url = nil
        }
        var reason: String?
        let stamp = url.flatMap { DocumentStamp($0, home: home) }
        if let url {
            if url.lastPathComponent != name && url.deletingPathExtension().lastPathComponent != name {
                reason = "문서 이름과 파일 이름이 달라 제외했습니다."
            } else if stamp == nil {
                reason = "홈 폴더의 쓰기 가능한 로컬 파일만 지원합니다."
            } else if !app.formats.contains(url.pathExtension.lowercased()) {
                reason = "이 파일 형식은 자동 처리하지 않습니다."
            } else if let key = app.readOnly, try boolean(key, of: object) {
                reason = "읽기 전용 문서입니다."
            } else if let key = app.password, try boolean(key, of: object) {
                reason = "암호로 보호된 문서입니다."
            }
        } else {
            reason = "저장 위치가 확인되지 않아 제외했습니다."
        }
        // Read this last. A missing or non-boolean flag must never imply 'clean'.
        let flag = try boolean(app.state, of: object)
        let modified = app.state == pIsModified ? flag : !flag
        return snapshot(url, modified, stamp: stamp, reason: reason)
    }

    private func location(_ descriptor: Descriptor) -> URL? {
        if app.path == code("file") {
            guard descriptor.descriptorType == typeFileURL || descriptor.descriptorType == typeAlias,
                  let url = descriptor.fileURLValue, url.isFileURL,
                  url.host == nil || url.host == "" || url.host == "localhost" else { return nil }
            return url
        }
        guard let text = descriptor.stringValue, !text.isEmpty, !text.contains("\0") else { return nil }
        if text.hasPrefix("/"), !text.hasPrefix("//") { return URL(fileURLWithPath: text, isDirectory: false) }
        // Older Office releases return HFS paths. Only accept the startup volume.
        let parts = text.components(separatedBy: ":")
        guard parts.count > 1, !text.contains("/"), parts.allSatisfy({ !$0.isEmpty }),
              let volume = try? URL(fileURLWithPath: "/").resourceValues(forKeys: [.volumeNameKey]).volumeName,
              parts.first == volume else { return nil }
        return URL(fileURLWithPath: "/" + parts.dropFirst().joined(separator: "/"), isDirectory: false)
    }
}
