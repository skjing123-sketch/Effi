import AppKit
import CoreServices
import XCTest
@testable import EffiCore

private typealias Event = NSAppleEventDescriptor
private func fourCC(_ text: String) -> OSType { text.utf8.reduce(0) { $0 << 8 | OSType($1) } }

/// Synchronous, test-local fake. It decodes descriptors but never sends Apple events.
private final class Fixture: DocumentConnection, @unchecked Sendable {
    let pid: Int32 = 456
    var app = "com.apple.TextEdit"
    var kind = "docu"
    var state = "imod"
    var path = "ppth"
    var file: URL
    var names: [String]
    var launch = Date()
    var allowed: AutomationPermission = .allowed
    var prompts = [Bool]()
    var saveRequests = 0
    var closeRequests = 0
    var listRequests = 0
    var countRequests = 0
    var countReply: Event?
    var onReadCount: ((Int) -> Void)?
    var existenceBefore: Event?
    var existenceAfter: Event?
    var existenceAtCloseCounts = [Int]()
    var companionFile: URL?
    var failCount = false
    var omitNames = false
    var unsaved = true
    var readOnly = false
    var password = false
    var location: Event?
    var overrideState: Event?
    var overrideNames: Event?
    var ignoreRequest = false
    var onReadList: ((Int) -> Void)?

    init(_ url: URL) {
        file = url
        names = [url.lastPathComponent]
    }

    func launchDate(_ pid: Int32, appID: String) -> Date? {
        appID == app && pid == self.pid ? launch : nil
    }

    func permission(_ pid: Int32, ask: Bool) -> AutomationPermission {
        prompts.append(ask)
        return allowed
    }

    func send(_ event: Event, pid: Int32, appID: String, launched: Date) throws -> Event? {
        XCTAssertEqual(launched, launch)
        XCTAssertEqual(appID, app)
        XCTAssertEqual(pid, self.pid)
        XCTAssertEqual(event.eventClass, AEEventClass(kAECoreSuite))
        XCTAssertEqual(event.attributeDescriptor(forKeyword: AEKeyword(keyAddressAttr))?.data,
                       Event(processIdentifier: self.pid).data)
        let object = try XCTUnwrap(event.paramDescriptor(forKeyword: AEKeyword(keyDirectObject)))
        if event.eventID == kAECountElements {
            countRequests += 1
            onReadCount?(countRequests)
            XCTAssertEqual(object.descriptorType, typeNull)
            let target = try XCTUnwrap(event.paramDescriptor(forKeyword: AEKeyword(keyAEObjectClass)))
            XCTAssertEqual(target.descriptorType, typeType)
            XCTAssertEqual(target.typeCodeValue, fourCC(kind))
            if failCount { throw CocoaError(.fileReadUnknown) }
            return countReply
        }
        let selector: Event
        let property: OSType?
        if event.eventID == kAEGetData {
            selector = try XCTUnwrap(object.forKeyword(AEKeyword(keyAEContainer)))
            property = try XCTUnwrap(object.forKeyword(AEKeyword(keyAEKeyData))?.typeCodeValue)
        } else {
            selector = object
            property = nil
        }
        XCTAssertEqual(selector.forKeyword(AEKeyword(keyAEDesiredClass))?.typeCodeValue, fourCC(kind))
        let form = try XCTUnwrap(selector.forKeyword(AEKeyword(keyAEKeyForm))?.enumCodeValue)
        let argument = try XCTUnwrap(selector.forKeyword(AEKeyword(keyAEKeyData)))
        if form == formAbsolutePosition {
            XCTAssertEqual(argument.descriptorType, typeAbsoluteOrdinal)
            XCTAssertEqual(argument.data, Event(enumCode: OSType(kAEAll)).data)
            XCTAssertEqual(property, OSType(pName))
            listRequests += 1
            onReadList?(listRequests)
            if omitNames { return nil }
            if let overrideNames { return overrideNames }
            let list = Event.list()
            for (i, name) in names.enumerated() { list.insert(Event(string: name), at: i + 1) }
            return list
        }
        XCTAssertEqual(form, OSType(formName))
        let name = try XCTUnwrap(argument.stringValue)
        if event.eventID == kAEDoObjectsExist {
            XCTAssertEqual(appID, "com.microsoft.Word")
            XCTAssertEqual(name, file.lastPathComponent)
            existenceAtCloseCounts.append(closeRequests)
            return closeRequests == 0 ? existenceBefore : existenceAfter
        }
        XCTAssertTrue(names.contains(name))
        let source = name == companionFile?.lastPathComponent ? try XCTUnwrap(companionFile) : file
        switch event.eventID {
        case AEEventID(kAESave):
            XCTAssertEqual(name, file.lastPathComponent)
            saveRequests += 1
            XCTAssertNil(event.paramDescriptor(forKeyword: AEKeyword(keyAEFile)))
            if !ignoreRequest { unsaved = false }
        case AEEventID(kAEClose):
            XCTAssertEqual(name, file.lastPathComponent)
            closeRequests += 1
            XCTAssertEqual(event.paramDescriptor(forKeyword: AEKeyword(keyAESaveOptions))?.enumCodeValue,
                           OSType(kAEAsk))
            if !ignoreRequest { names.removeAll { $0 == name } }
        case AEEventID(kAEGetData):
            switch property {
            case OSType(pName): return Event(string: name)
            case fourCC(state):
                return overrideState ?? Event(boolean: state == "imod" ? unsaved : !unsaved)
            case fourCC(path): return location ?? (path == "file" ? Event(fileURL: source) : Event(string: source.path))
            case fourCC("1556"), fourCC("1830"), fourCC("ptRO"): return Event(boolean: readOnly)
            case fourCC("1365"), fourCC("1814"), fourCC("pwpt"): return Event(boolean: password)
            default: XCTFail("Unexpected property")
            }
        default: XCTFail("Unexpected operation")
        }
        return nil
    }
}

final class DocumentTests: XCTestCase {
    private var root: URL!
    private var fixture: Fixture!
    private var adapter: DocumentAdapter!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        try configure("문서 \"이름\"\n2026.txt")
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: root)
    }

    private func configure(_ name: String) throws {
        let file = root.appendingPathComponent(name)
        try Data("original".utf8).write(to: file)
        fixture = Fixture(file)
        adapter = DocumentAdapter(connection: fixture, home: root)
    }

    private func scan() throws -> [DocumentSnapshot] {
        try adapter.scan(appID: fixture.app, pid: fixture.pid)
    }

    private func document() throws -> DocumentSnapshot { try XCTUnwrap(scan().first) }

    func testSaveOnlyModifiedCloseOnlyCleanWithAskAndNoFileWrite() throws {
        let modified = try document()
        XCTAssertTrue(modified.canSave)
        XCTAssertFalse(modified.canClose)
        XCTAssertThrowsError(try adapter.close(modified))
        try adapter.save(modified)
        XCTAssertEqual(fixture.saveRequests, 1)
        XCTAssertThrowsError(try adapter.save(modified))
        let clean = try document()
        XCTAssertEqual(clean.id, modified.id)
        XCTAssertTrue(clean.canClose)
        XCTAssertFalse(clean.canSave)
        XCTAssertThrowsError(try adapter.save(clean))
        try adapter.close(clean)
        XCTAssertEqual(fixture.closeRequests, 1)
        XCTAssertEqual(try String(contentsOf: fixture.file, encoding: .utf8), "original")
        XCTAssertTrue(try scan().isEmpty)
    }

    func testOfficeAndIWorkScriptingDictionaries() throws {
        for (app, kind, state, path, ext) in [
            ("com.microsoft.Word", "docu", "1303", "1500", "docx"),
            ("com.microsoft.Excel", "X141", "1842", "1773", "xlsx"),
            ("com.microsoft.Powerpoint", "pptP", "save", "fNam", "pptx"),
            ("com.apple.Pages", "docu", "imod", "file", "pages"),
            ("com.apple.Keynote", "docu", "imod", "file", "key")
        ] {
            try configure("샘플." + ext)
            fixture.app = app
            fixture.kind = kind
            fixture.state = state
            fixture.path = path
            XCTAssertTrue(try document().canSave, app)
            fixture.unsaved = false
            XCTAssertTrue(try document().canClose, app)
            fixture.readOnly = true
            fixture.password = true
            XCTAssertFalse(try document().canClose, app)
        }
    }

    func testExternalChangeWhileDirtyStaysBlockedUntilClean() throws {
        var guardState = DocumentGuard()
        XCTAssertTrue(try XCTUnwrap(guardState.check(scan()).first).canSave)
        try Data("edited elsewhere".utf8).write(to: fixture.file, options: .atomic)
        let conflicted = try XCTUnwrap(guardState.check(scan()).first)
        XCTAssertFalse(conflicted.canSave)
        XCTAssertThrowsError(try adapter.save(conflicted))
        XCTAssertFalse(try XCTUnwrap(guardState.check(scan()).first).canSave)
        fixture.unsaved = false
        XCTAssertTrue(try XCTUnwrap(guardState.check(scan()).first).canClose)
        fixture.unsaved = true
        XCTAssertTrue(try XCTUnwrap(guardState.check(scan()).first).canSave)
        XCTAssertEqual(fixture.saveRequests, 0)
    }

    func testUnauthorizedOrUnrecognizedTargetsNeverScanned() throws {
        XCTAssertThrowsError(try adapter.scan(appID: "other", pid: fixture.pid))
        XCTAssertThrowsError(try adapter.scan(appID: fixture.app, pid: fixture.pid + 1))
        fixture.allowed = .notDetermined
        XCTAssertThrowsError(try scan())
        XCTAssertEqual(fixture.prompts, [false])
        XCTAssertEqual(adapter.permission(for: fixture.pid, ask: true), .notDetermined)
        XCTAssertEqual(fixture.prompts, [false, true])
        XCTAssertEqual(fixture.listRequests, 0)
    }

    func testRejectMismatchedNamesAndCloudLocations() throws {
        fixture.names = ["unrelated.txt"]
        XCTAssertFalse(try document().canSave)
        let library = root.appendingPathComponent("Library/CloudStorage")
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
        let file = library.appendingPathComponent("remote.txt")
        try Data().write(to: file)
        fixture.file = file
        fixture.names = [file.lastPathComponent]
        XCTAssertFalse(try document().canSave)
        fixture.unsaved = false
        XCTAssertFalse(try document().canClose)
    }

    func testHFSPathOnlyResolvesForStartupVolume() throws {
        try configure("table.xlsx")
        fixture.app = "com.microsoft.Excel"
        fixture.kind = "X141"
        fixture.path = "1773"
        fixture.state = "1842"
        let volume = try XCTUnwrap(URL(fileURLWithPath: "/").resourceValues(forKeys: [.volumeNameKey]).volumeName)
        let path = fixture.file.path.replacingOccurrences(of: "/", with: ":")
        fixture.location = Event(string: volume + path)
        XCTAssertTrue(try document().canSave)
        fixture.location = Event(string: UUID().uuidString + path)
        XCTAssertFalse(try document().canSave)
    }

    func testMalformedOrChangingScanNeverMeansSafeToQuit() throws {
        fixture.overrideNames = .null()
        XCTAssertThrowsError(try scan())
        fixture.overrideNames = nil
        fixture.overrideState = Event(string: "false")
        XCTAssertThrowsError(try scan())
        fixture.overrideState = nil
        fixture.names = []
        fixture.listRequests = 0
        fixture.onReadList = { [weak self] count in
            if count == 2 { self?.fixture.names = ["new"] }
        }
        XCTAssertThrowsError(try scan())
    }

    func testOfficeMissingNamesRequiresConfirmedZeroOnBothReads() throws {
        for (app, kind) in [("com.microsoft.Word", "docu"), ("com.microsoft.Excel", "X141")] {
            try configure("empty-" + kind)
            fixture.app = app
            fixture.kind = kind
            fixture.overrideNames = Event(typeCode: fourCC("msng"))
            fixture.countReply = Event(int32: 0)
            XCTAssertTrue(try scan().isEmpty)
            XCTAssertEqual(fixture.countRequests, 2)
            fixture.onReadList = { [weak self] index in
                if index == 4 { self?.fixture.countReply = Event(int32: 1) }
            }
            XCTAssertThrowsError(try scan())
            XCTAssertEqual(fixture.countRequests, 4)
        }
    }

    func testOfficeMissingNamesRejectsNonzeroMissingMalformedAndFailedCounts() throws {
        fixture.app = "com.microsoft.Word"
        fixture.overrideNames = Event(typeCode: fourCC("msng"))
        let short = try XCTUnwrap(Event(descriptorType: DescType(typeSInt32), data: Data([0, 0])))
        let invalid: [Event?] = [Event(int32: 1), Event(int32: -1), nil, .null(), short,
                                 Event(string: "0"), Event(boolean: false)]
        for reply in invalid {
            fixture.countReply = reply
            XCTAssertThrowsError(try scan())
        }
        fixture.failCount = true
        XCTAssertThrowsError(try scan())
        XCTAssertEqual(fixture.countRequests, invalid.count + 1)
        XCTAssertEqual(fixture.saveRequests + fixture.closeRequests, 0)
    }

    func testOnlyExplicitWordAndExcelMissingValuesTriggerCount() throws {
        fixture.countReply = Event(int32: 0)
        fixture.overrideNames = Event(typeCode: fourCC("msng"))
        XCTAssertThrowsError(try scan()) // TextEdit
        fixture.app = "com.microsoft.Powerpoint"
        fixture.kind = "pptP"
        XCTAssertThrowsError(try scan())
        fixture.app = "com.microsoft.Excel"
        fixture.kind = "X141"
        fixture.overrideNames = Event(enumCode: fourCC("msng"))
        XCTAssertThrowsError(try scan())
        fixture.overrideNames = Event(typeCode: fourCC("null"))
        XCTAssertThrowsError(try scan())
        fixture.omitNames = true
        XCTAssertThrowsError(try scan())
        XCTAssertEqual(fixture.countRequests, 0)
    }

    // The target is deliberately second. Word may stop returning a list of
    // names after it closes, even though the unrelated first file stays open.
    private func cleanWordPair(missingAfterClose: Bool = true) throws -> DocumentSnapshot {
        try configure("닫을 문서.docx")
        fixture.app = "com.microsoft.Word"
        fixture.state = "1303"
        fixture.path = "1500"
        fixture.unsaved = false
        let companion = root.appendingPathComponent("유지할 문서.docx")
        try Data("untouched".utf8).write(to: companion)
        fixture.companionFile = companion
        fixture.names.insert(companion.lastPathComponent, at: 0)
        fixture.existenceBefore = Event(boolean: true)
        fixture.existenceAfter = Event(boolean: false)
        fixture.countReply = Event(int32: 1)
        if missingAfterClose {
            fixture.onReadList = { [weak fixture] _ in
                guard let fixture, fixture.closeRequests > 0 else { return }
                fixture.overrideNames = Event(typeCode: fourCC("msng"))
            }
        }
        return try XCTUnwrap(scan().first { $0.url == fixture.file })
    }

    func testWordCloseConfirmsMissingNamesWithStableCountAndExistenceTransition() throws {
        let target = try cleanWordPair()
        try adapter.close(target)
        XCTAssertEqual(fixture.closeRequests, 1)
        XCTAssertEqual(fixture.saveRequests, 0)
        XCTAssertEqual(fixture.existenceAtCloseCounts, [0, 1])
        XCTAssertEqual(fixture.countRequests, 2)
        XCTAssertEqual(fixture.names, ["유지할 문서.docx"])
        XCTAssertThrowsError(try scan()) // A confirmed close cannot imply an empty app.

        let last = try cleanWordPair()
        fixture.names.removeFirst() // Only the test document is open at the pre-close check.
        fixture.countReply = Event(int32: 0)
        try adapter.close(last)
        XCTAssertEqual(fixture.existenceAtCloseCounts, [0, 1])
        XCTAssertEqual(fixture.countRequests, 2)
        XCTAssertTrue(fixture.names.isEmpty)
    }

    func testWordCloseHandlesPaddedLongAndRejectsUnrelatedBytes() throws {
        let target = try cleanWordPair()
        fixture.countReply = Event(descriptorType: typeSInt32, data: Data([1, 0, 0, 0, 0, 0, 0, 0]))
        try adapter.close(target)
        XCTAssertEqual(fixture.countRequests, 2)
        XCTAssertThrowsError(try scan())
        let bad = try cleanWordPair()
        fixture.countReply = Event(descriptorType: typeSInt32, data: Data([1, 0, 0, 0, 1, 0, 0, 0]))
        XCTAssertThrowsError(try adapter.close(bad))
        fixture.overrideNames = Event(typeCode: fourCC("msng"))
        fixture.app = "com.microsoft.Excel"
        fixture.kind = "X141"
        fixture.countReply = Event(descriptorType: typeSInt32, data: Data(repeating: 0, count: 8))
        XCTAssertThrowsError(try scan())
    }

    func testWordClosePreservesOrdinaryNameEnumeration() throws {
        let target = try cleanWordPair(missingAfterClose: false)
        fixture.existenceAfter = nil
        try adapter.close(target)
        XCTAssertEqual(fixture.existenceAtCloseCounts, [0])
        XCTAssertEqual(fixture.countRequests, 0)
        XCTAssertEqual(try scan().map(\.name), ["유지할 문서.docx"])

        let other = try cleanWordPair(missingAfterClose: false)
        fixture.onReadList = { [weak fixture] _ in
            guard let fixture, fixture.closeRequests > 0 else { return }
            fixture.overrideNames = Event.list() // A second name unexpectedly disappeared.
        }
        XCTAssertThrowsError(try adapter.close(other))
        XCTAssertEqual(fixture.closeRequests, 1)
    }

    func testWordCloseRequiresExplicitExistenceBeforeSending() throws {
        let malformed = try XCTUnwrap(Event(descriptorType: typeBoolean, data: Data([2])))
        let invalid: [Event?] = [nil, Event(boolean: false), Event(string: "true"), Event(int32: 1), malformed]
        for reply in invalid {
            let target = try cleanWordPair()
            fixture.existenceBefore = reply
            XCTAssertThrowsError(try adapter.close(target))
            XCTAssertEqual(fixture.existenceAtCloseCounts, [0])
            XCTAssertEqual(fixture.closeRequests, 0)
            XCTAssertEqual(fixture.names.count, 2)
        }
    }

    func testWordCloseRejectsUnconfirmedAbsenceAfterMissingNames() throws {
        let malformed = try XCTUnwrap(Event(descriptorType: typeBoolean, data: Data([0, 0])))
        let invalid: [Event?] = [nil, .null(), Event(boolean: true), Event(string: "false"), Event(int32: 0), malformed]
        for reply in invalid {
            let target = try cleanWordPair()
            fixture.existenceAfter = reply
            XCTAssertThrowsError(try adapter.close(target))
            XCTAssertEqual(fixture.existenceAtCloseCounts, [0, 1])
            XCTAssertEqual(fixture.closeRequests, 1)
            XCTAssertEqual(fixture.names, ["유지할 문서.docx"])
        }
    }

    func testWordCloseRejectsUnexpectedRemainingCountAfterMissingNames() throws {
        let invalid: [Event?] = [nil, Event(int32: 0), Event(int32: 2), Event(int32: 3), Event(string: "1")]
        for reply in invalid {
            let target = try cleanWordPair()
            fixture.countReply = reply
            XCTAssertThrowsError(try adapter.close(target), "Invalid remaining count: \(String(describing: reply))")
            XCTAssertEqual(fixture.closeRequests, 1)
            XCTAssertEqual(fixture.names, ["유지할 문서.docx"])
        }
    }

    func testWordCloseRejectsCountChangingDuringExistenceCheck() throws {
        let target = try cleanWordPair()
        fixture.onReadCount = { [weak fixture] request in
            if request == 2 { fixture?.countReply = Event(int32: 2) }
        }
        XCTAssertThrowsError(try adapter.close(target))
        XCTAssertEqual(fixture.existenceAtCloseCounts, [0, 1])
        XCTAssertEqual(fixture.countRequests, 2)
        XCTAssertEqual(fixture.closeRequests, 1)
    }

    func testUntitledDuplicateRemoteAndUnknownFormatsBlocked() throws {
        fixture.location = Event(typeCode: fourCC("msng"))
        XCTAssertFalse(try document().canSave)
        fixture.location = Event(string: "https://example.com/doc.txt")
        XCTAssertNil(try document().url)
        fixture.location = nil
        fixture.names.append(fixture.names[0].uppercased())
        let duplicates = try scan()
        XCTAssertEqual(Set(duplicates.map(\.id)).count, 2)
        XCTAssertTrue(duplicates.allSatisfy { !$0.canClose && !$0.canSave && $0.reason != nil })
        try configure("data.csv")
        XCTAssertFalse(try document().canSave)
    }

    func testRecheckPidStatusAndOnDiskIdentityBeforeMutation() throws {
        fixture.unsaved = false
        let clean = try document()
        fixture.unsaved = true
        XCTAssertThrowsError(try adapter.close(clean))
        let dirty = try document()
        let originalLaunch = fixture.launch
        fixture.launch = originalLaunch.addingTimeInterval(1)
        XCTAssertThrowsError(try adapter.save(dirty))
        fixture.launch = originalLaunch
        try Data("replaced".utf8).write(to: fixture.file, options: .atomic)
        XCTAssertThrowsError(try adapter.save(dirty))
        let original = fixture.file
        let link = root.appendingPathComponent("link.txt")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: original)
        fixture.file = link
        fixture.names = ["link.txt"]
        XCTAssertFalse(try document().canSave)
        XCTAssertEqual(fixture.saveRequests + fixture.closeRequests, 0)
    }

    func testUnconfirmedCommandsAreNotReportedAsSuccess() throws {
        fixture.ignoreRequest = true
        XCTAssertThrowsError(try adapter.save(document()))
        fixture.unsaved = false
        XCTAssertThrowsError(try adapter.close(document()))
        XCTAssertEqual(fixture.saveRequests, 1)
        XCTAssertEqual(fixture.closeRequests, 1)
    }
}
