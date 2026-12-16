import XCTest
@testable import EffiCore

final class StorageTests: XCTestCase {
    private let manager = FileManager.default
    private var home: URL!
    private var downloads: URL { home.appendingPathComponent("Downloads") }
    private var apps: URL { home.appendingPathComponent("Applications") }
    private var bin: URL { home.appendingPathComponent("TestTrash") }
    private var chrome: URL { home.appendingPathComponent("Library/Caches/Google/Chrome/Default/Cache/Cache_Data") }
    private var firefox: URL { home.appendingPathComponent("Library/Caches/Firefox/Profiles/abc.default-release/cache2/entries") }
    private let future = Date().addingTimeInterval(30 * 86_400)

    override func setUpWithError() throws {
        let path = manager.temporaryDirectory.path
        home = URL(fileURLWithPath: path.hasPrefix("/var/") ? "/private" + path : path)
            .appendingPathComponent("StorageTests-\(UUID().uuidString)")
        let contents = apps.appendingPathComponent("Sample App.app/Contents")
        let macOS = contents.appendingPathComponent("MacOS")
        for folder in [downloads, macOS, bin, chrome, firefox] {
            try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        let metadata = ["CFBundlePackageType": "APPL", "CFBundleExecutable": "Sample"]
        let info = try PropertyListSerialization.data(fromPropertyList: metadata, format: .xml, options: 0)
        try info.write(to: contents.appendingPathComponent("Info.plist"))
        let sample = try write("Sample", in: macOS)
        try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: sample.path)
    }

    override func tearDownWithError() throws {
        try manager.removeItem(at: home)
    }

    private func cleaner(images: [URL]? = [], running: Set<String> = [],
                         busy: Bool = false, refuseTrash: Bool = false) -> StorageCleaner {
        let trash = bin
        let now = future
        return StorageCleaner(home: home, appFolders: [apps], clock: { now }, mountedImages: { images },
                              runningBundles: { running }, busy: { _ in busy }, sendToTrash: { url in
            if refuseTrash { throw CocoaError(.fileWriteNoPermission) }
            try FileManager.default.moveItem(at: url, to: trash.appendingPathComponent(url.lastPathComponent))
        })
    }

    @discardableResult
    private func write(_ name: String, in folder: URL) throws -> URL {
        let url = folder.appendingPathComponent(name)
        try Data("test".utf8).write(to: url)
        return url
    }

    private func scan(_ service: StorageCleaner) throws -> [StorageItem] {
        try service.installers(root: downloads, minimumDays: 7, now: future)
    }

    func testInstallEvidenceAndManualTrashOnly() throws {
        let known = try write("Sample-App-v3.4.1-arm64.dmg", in: downloads)
        let unknown = try write("SampleApp-Backup.dmg", in: downloads)
        let document = try write("Sample App.docx", in: downloads)
        try write(".Sample App.pkg", in: downloads)
        let nested = downloads.appendingPathComponent("child")
        try manager.createDirectory(at: nested, withIntermediateDirectories: true)
        try write("SampleApp.pkg", in: nested)
        let actions = cleaner()
        let items = try scan(actions)
        XCTAssertEqual(items.count, 2)
        XCTAssertEqual(items.filter(\.canTrash).map(\.url), [known])
        XCTAssertEqual(items.filter { !$0.canTrash }.map(\.url), [unknown])
        XCTAssertTrue(manager.fileExists(atPath: known.path))
        let moved = actions.trash(items)
        XCTAssertEqual(moved.filter(\.success).map(\.url), [known])
        XCTAssertTrue(manager.fileExists(atPath: bin.appendingPathComponent(known.lastPathComponent).path))
        XCTAssertTrue(manager.fileExists(atPath: unknown.path))
        XCTAssertTrue(manager.fileExists(atPath: document.path))
    }

    func testRecentDownloadsAreProtectedEvenWhenMtimeIsOld() throws {
        let file = try write("SampleApp.pkg", in: downloads)
        try manager.setAttributes([.modificationDate: Date(timeIntervalSince1970: 0)], ofItemAtPath: file.path)
        XCTAssertTrue(try cleaner().installers(root: downloads, minimumDays: 0).isEmpty)
        XCTAssertTrue(try cleaner().installers(root: downloads, minimumDays: 31, now: future).isEmpty)
        XCTAssertEqual(try scan(cleaner()).count, 1)
    }

    func testAnAppFolderWithoutItsExecutableIsInsufficientEvidence() throws {
        let url = try write("SampleApp.dmg", in: downloads)
        let items = try scan(cleaner())
        try manager.removeItem(at: apps.appendingPathComponent("Sample App.app/Contents/MacOS/Sample"))
        XCTAssertEqual(try scan(cleaner()).first?.canTrash, false)
        XCTAssertEqual(cleaner().trash(items).first?.success, false)
        XCTAssertTrue(manager.fileExists(atPath: url.path))
    }

    func testMountAndUseChecksRepeatAtExecution() throws {
        let url = try write("SampleApp.dmg", in: downloads)
        let items = try scan(cleaner())
        XCTAssertEqual(items.filter(\.canTrash).count, 1)
        for service in [cleaner(images: [url]), cleaner(images: nil), cleaner(busy: true),
                        cleaner(running: ["com.apple.installer"])] {
            let current = try XCTUnwrap(scan(service).first)
            XCTAssertFalse(current.canTrash)
            XCTAssertFalse(current.reason.isEmpty)
            XCTAssertEqual(service.trash(items).first?.success, false)
        }
        XCTAssertTrue(manager.fileExists(atPath: url.path))
    }

    func testChangedFileAppRemovalAndSystemFailurePreserveFiles() throws {
        let url = try write("SampleApp.pkg", in: downloads)
        let first = try scan(cleaner())
        XCTAssertEqual(cleaner(refuseTrash: true).trash(first).first?.success, false)
        XCTAssertTrue(manager.fileExists(atPath: url.path))
        try Data("different".utf8).write(to: url, options: .atomic)
        XCTAssertEqual(cleaner().trash(first).first?.success, false)
        let second = try scan(cleaner())
        try manager.removeItem(at: apps.appendingPathComponent("Sample App.app"))
        XCTAssertEqual(cleaner().trash(second).first?.success, false)
        XCTAssertEqual(try Data(contentsOf: url), Data("different".utf8))
    }

    func testRejectSymlinksHardlinksAndUnsafeRoots() throws {
        let original = try write("SampleApp.pkg", in: downloads)
        try manager.linkItem(at: original, to: home.appendingPathComponent("copy.pkg"))
        try manager.createSymbolicLink(at: downloads.appendingPathComponent("SampleApp.dmg"), withDestinationURL: original)
        XCTAssertTrue(try scan(cleaner()).isEmpty)
        let link = home.appendingPathComponent("FolderLink")
        try manager.createSymbolicLink(at: link, withDestinationURL: downloads)
        for folder in [home!, apps, chrome, link, home.deletingLastPathComponent()] {
            XCTAssertThrowsError(try cleaner().installers(root: folder, minimumDays: 1, now: future))
        }
    }

    func testCacheWhitelistAndRunningAppGuards() throws {
        let c = try write("0123456789abcdef_0", in: chrome)
        let f = try write(String(repeating: "A", count: 40), in: firefox)
        for name in ["cache.db", "index", "bookmarks", "private.pdf", "1111111111111111_0", "1111111111111111_1"] {
            try write(name, in: chrome)
        }
        try write("0123456789abcdef_0", in: chrome.deletingLastPathComponent())
        let service = cleaner()
        let items = try service.caches(minimumDays: 7, now: future)
        XCTAssertEqual(Set(items.map(\.url)), [c, f])
        XCTAssertTrue(try service.caches(minimumDays: 0, now: Date().addingTimeInterval(4 * 86_400)).isEmpty)
        let active = cleaner(running: ["com.google.Chrome.helper", "org.mozilla.firefox"])
        XCTAssertTrue(try active.caches(minimumDays: 7, now: future).isEmpty)
        XCTAssertTrue(active.trash(items).allSatisfy { !$0.success })
        XCTAssertTrue(cleaner(busy: true).trash(items).allSatisfy { !$0.success })
        XCTAssertEqual(service.trash(items).filter(\.success).count, 2)
        XCTAssertTrue(manager.fileExists(atPath: chrome.appendingPathComponent("cache.db").path))
    }

    func testCacheProtectsMultipartEntriesCreatedAfterScan() throws {
        let file = try write("0123456789abcdef_0", in: chrome)
        let items = try cleaner().caches(minimumDays: 7, now: future)
        try write("0123456789abcdef_s", in: chrome)
        XCTAssertEqual(cleaner().trash(items).first?.success, false)
        XCTAssertTrue(manager.fileExists(atPath: file.path))
    }

    func testCacheRejectsSwappedParentAndLimitsBatchSize() throws {
        for index in 0..<110 {
            try write(String(format: "%016x_0", index), in: chrome)
        }
        let items = try cleaner().caches(minimumDays: 7, now: future)
        XCTAssertEqual(items.count, 100)
        let elsewhere = home.appendingPathComponent("elsewhere")
        try manager.moveItem(at: chrome, to: elsewhere)
        try manager.createSymbolicLink(at: chrome, withDestinationURL: elsewhere)
        XCTAssertTrue(cleaner().trash(items).allSatisfy { !$0.success })
        XCTAssertTrue(try cleaner().caches(minimumDays: 7, now: future).isEmpty)
        XCTAssertEqual(try manager.contentsOfDirectory(atPath: elsewhere.path).count, 110)
    }

    func testBusyDetectionOnTemporaryFile() throws {
        let url = try write("temporary", in: downloads)
        let closed = try write("closed", in: downloads)
        XCTAssertFalse(StorageCleaner.inUse(url))
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        XCTAssertTrue(StorageCleaner.inUse(url))
        XCTAssertEqual(StorageCleaner.inUseCacheFiles([closed, url]), [url])
        XCTAssertTrue(StorageCleaner.inUseCacheFiles([closed]).isEmpty)
    }
}
