import Darwin
import Foundation
import XCTest
@testable import EffiCore

final class OrganizationTests: XCTestCase {
    private let organizer = Organizer()
    private let files = FileManager.default
    private var root: URL!

    override func setUpWithError() throws {
        root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: root, withIntermediateDirectories: false)
    }

    override func tearDownWithError() throws {
        try files.removeItem(at: root)
    }

    @discardableResult
    private func make(_ name: String, age: TimeInterval = 1000, content: String = "hello") throws -> URL {
        let file = root.appendingPathComponent(name)
        try Data(content.utf8).write(to: file, options: .withoutOverwriting)
        try files.setAttributes([.modificationDate: Date().addingTimeInterval(-age)], ofItemAtPath: file.path)
        return file
    }

    private func folder(_ name: String) throws -> URL {
        let folder = root.appendingPathComponent(name, isDirectory: true)
        try files.createDirectory(at: folder, withIntermediateDirectories: false)
        return folder
    }

    func testPreviewDoesNotMoveOrCreateFoldersAndUndoSurvivesRoundTrip() throws {
        let examples = ["스크린샷 2026-11-01.png": "스크린샷", "ScreeN Shot 1.PNG": "스크린샷",
                        "photo.png": "이미지", "보고서.docx": "Word 문서", "Slides.PPTX": "PowerPoint",
                        "installer.dmg": "설치 파일", "Agent.pkg": "설치 파일", "a #1.pdf": "PDF"]
        for name in examples.keys { try make(name) }
        let items = try organizer.preview(root: root)
        XCTAssertEqual(items.count, examples.count)
        XCTAssertEqual(try files.contentsOfDirectory(atPath: root.path).count, examples.count)
        for item in items {
            XCTAssertEqual(item.category, examples[item.source.lastPathComponent])
            XCTAssertEqual(item.destination.deletingLastPathComponent().lastPathComponent, item.category)
            XCTAssertEqual(item.bytes, 5)
        }
        let moved = organizer.move(items, root: root)
        for result in moved {
            XCTAssertTrue(result.success, result.message)
            XCTAssertFalse(files.fileExists(atPath: result.source.path))
            XCTAssertEqual(try String(contentsOf: result.destination, encoding: .utf8), "hello")
        }
        XCTAssertTrue(try organizer.preview(root: root).isEmpty)
        let saved = try JSONEncoder().encode(moved)
        let restored = try JSONDecoder().decode([MoveResult].self, from: saved)
        for result in organizer.undo(restored, root: root) {
            XCTAssertTrue(result.success, result.message)
            XCTAssertFalse(files.fileExists(atPath: result.source.path))
            XCTAssertEqual(try String(contentsOf: result.destination, encoding: .utf8), "hello")
        }
        XCTAssertTrue(organizer.undo(restored, root: root).allSatisfy { !$0.success })
    }

    func testExcludesLinksUnknownHiddenRecentInProgressAndInUse() throws {
        let original = try make("original.pdf")
        try files.linkItem(at: original, to: root.appendingPathComponent("linked.pdf"))
        try files.createSymbolicLink(at: root.appendingPathComponent("alias.pdf"), withDestinationURL: original)
        let finderAlias = try make("finder-alias.pdf")
        var finderInfo = [UInt8](repeating: 0, count: 32)
        finderInfo[8] = 0x80 // Finder kIsAlias bit
        XCTAssertEqual(setxattr(finderAlias.path, XATTR_FINDERINFO_NAME, &finderInfo, finderInfo.count, 0, 0), 0)
        try make(".hidden.docx")
        try make("unknown.foo")
        try make("just-downloaded.dmg", age: 100)
        try make("reading.pdf")
        try make("reading.pdf.part")
        try make("report.docx")
        try make("~$report.docx")
        try make("empty.pdf", content: "")
        let locked = try make("locked.pdf")
        let fd = open(locked.path, O_RDONLY | O_SHLOCK | O_NONBLOCK)
        XCTAssertGreaterThanOrEqual(fd, 0)
        defer { close(fd) }
        _ = try folder("package.pages")
        try make("package.pages/not-a-target.pdf")
        XCTAssertTrue(try organizer.preview(root: root).isEmpty)
    }

    func testMoveRejectsReplacementCollisionAndDifferentRoot() throws {
        let source = try make("item.pdf")
        var plan = try organizer.preview(root: root)
        XCTAssertEqual(plan.count, 1)
        XCTAssertEqual(plan, try organizer.preview(root: root))
        let other = try folder("other")
        XCTAssertFalse(try XCTUnwrap(organizer.move(plan, root: other).first).success)
        try files.removeItem(at: source)
        try make("item.pdf", content: "world")
        XCTAssertNotEqual(plan, try organizer.preview(root: root))
        XCTAssertFalse(try XCTUnwrap(organizer.move(plan, root: root).first).success)
        plan = try organizer.preview(root: root)
        _ = try folder("PDF")
        let existing = try make("PDF/item.pdf", content: "original")
        XCTAssertFalse(try XCTUnwrap(organizer.move(plan, root: root).first).success)
        XCTAssertEqual(try String(contentsOf: existing, encoding: .utf8), "original")
        XCTAssertEqual(try String(contentsOf: source, encoding: .utf8), "world")
        XCTAssertTrue(try organizer.preview(root: root).isEmpty)
    }

    func testNonLockingOpenFileBlocksBothMoveAndUndo() throws {
        let source = try make("open.pdf")
        let plan = try organizer.preview(root: root)
        do {
            let handle = try FileHandle(forReadingFrom: source)
            defer { try? handle.close() }
            XCTAssertFalse(try XCTUnwrap(organizer.move(plan, root: root).first).success)
            XCTAssertTrue(files.fileExists(atPath: source.path))
        }
        let result = try XCTUnwrap(organizer.move(plan, root: root).first)
        XCTAssertTrue(result.success, result.message)
        let handle = try FileHandle(forReadingFrom: result.destination)
        defer { try? handle.close() }
        XCTAssertFalse(try XCTUnwrap(organizer.undo([result], root: root).first).success)
        XCTAssertTrue(files.fileExists(atPath: result.destination.path))
    }

    func testUndoRejectsChangedFileAndNewOriginal() throws {
        try make("a.pdf")
        try make("b.pdf")
        let moved = try organizer.move(organizer.preview(root: root), root: root)
        XCTAssertEqual(moved.count, 2)
        let original = try make("a.pdf", content: "new")
        let sorted = root.appendingPathComponent("PDF/b.pdf")
        try Data("edited".utf8).write(to: sorted)
        try files.setAttributes([.modificationDate: Date().addingTimeInterval(-900)], ofItemAtPath: sorted.path)
        XCTAssertTrue(organizer.undo(moved, root: root).allSatisfy { !$0.success })
        XCTAssertEqual(try String(contentsOf: original, encoding: .utf8), "new")
        XCTAssertEqual(try String(contentsOf: sorted, encoding: .utf8), "edited")
    }

    func testDestinationAndSourceSymlinkSwapsAreRejected() throws {
        let file = try make("item.pdf")
        let plan = try organizer.preview(root: root)
        let other = try folder("outside")
        let category = root.appendingPathComponent("PDF")
        try files.createSymbolicLink(at: category, withDestinationURL: other)
        XCTAssertFalse(try XCTUnwrap(organizer.move(plan, root: root).first).success)
        XCTAssertTrue(try organizer.preview(root: root).isEmpty)
        XCTAssertTrue(try files.contentsOfDirectory(atPath: other.path).isEmpty)
        try files.removeItem(at: category)
        try files.removeItem(at: file)
        let victim = try make("outside/victim.pdf")
        try files.createSymbolicLink(at: file, withDestinationURL: victim)
        XCTAssertFalse(try XCTUnwrap(organizer.move(plan, root: root).first).success)
        XCTAssertEqual(try String(contentsOf: victim, encoding: .utf8), "hello")
    }

    func testRejectsUnsafeRoots() throws {
        let nested = try folder("nested")
        let alias = root.appendingPathComponent("alias")
        try files.createSymbolicLink(at: alias, withDestinationURL: nested)
        let throughLink = alias.appendingPathComponent("child")
        _ = try folder("nested/child")
        let package = try folder("Product.app")
        for unsafe in [URL(fileURLWithPath: "/"), URL(fileURLWithPath: "/Applications"), alias, throughLink, package] {
            XCTAssertThrowsError(try organizer.preview(root: unsafe))
        }
    }
}
