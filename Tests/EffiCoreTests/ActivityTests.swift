import XCTest
@testable import EffiCore

final class ActivityTests: XCTestCase {
    let policy = AutomationPolicy(autoSave: true, autoClose: true, saveAfter: 86400, idleAfter: 3600)
    let entry = Activity(at: 0, state: "")

    func testActiveAndChangedItemsResetIdleButKeepAge() {
        var track = ActivityTracker()
        track.observe([Observation("a"), Observation("b"), Observation("c")], now: 1)
        track.observe([Observation("a", active: true), Observation("b", state: "modified"),
                       Observation("c")], now: 500)
        XCTAssertEqual(track["a"]?.idle(at: 502), 2)
        XCTAssertEqual(track["b"]?.idle(at: 502), 2)
        XCTAssertEqual(track["b"]?.age(at: 502), 501)
        XCTAssertEqual(track["c"]?.idle(at: 502), 501)
        track.resetIdle(now: 600)
        XCTAssertEqual(track["c"]?.idle(at: 604), 4)
        track.observe([], now: 700)
        XCTAssertNil(track["b"])
        track.observe([Observation("b")], now: 900)
        XCTAssertEqual(track["b"]?.age(at: 902), 2)
    }

    func testModifiedDocumentNeverClosed() {
        func check(_ t: Double, allowed: Bool = true, active: Bool = false) -> AutomationPolicy.Action? {
            policy.document(activity: entry, now: t, active: active, modified: true,
                            canSave: allowed, canClose: true, optedIn: true)
        }
        XCTAssertNil(check(86399))
        XCTAssertEqual(check(86400), .save)
        XCTAssertNil(check(99999, allowed: false))
        XCTAssertNil(check(99999, active: true))
        var changed = entry
        changed.touch(at: 99999)
        XCTAssertNil(policy.document(activity: changed, now: 100000, active: false, modified: true,
                                     canSave: true, canClose: true, optedIn: true))
    }

    func testOnlyEligibleIdleDocumentCloses() {
        func check(_ t: Double, permitted: Bool = true, enabled: Bool = true) -> AutomationPolicy.Action? {
            policy.document(activity: entry, now: t, active: false, modified: false,
                            canSave: false, canClose: permitted, optedIn: enabled)
        }
        XCTAssertEqual(check(3600), .close)
        XCTAssertNil(check(3599))
        XCTAssertNil(check(4000, permitted: false))
        XCTAssertNil(check(4000, enabled: false))
    }

    func testAutoQuitRequiresExplicitConsentVerifiedEmptyAndIdle() {
        for active in [true, false] {
            for selected in [true, false] {
                for empty in [true, false] {
                    let result = policy.application(activity: entry, now: 3800, active: active,
                                                   optedIn: selected, verifiedEmpty: empty)
                    XCTAssertEqual(result, !active && selected && empty ? .quit : nil)
                }
            }
        }
        XCTAssertNil(policy.application(activity: nil, now: 3800, active: false, optedIn: true, verifiedEmpty: true))
        XCTAssertNil(policy.application(activity: entry, now: 3599, active: false, optedIn: true, verifiedEmpty: true))
    }

    func testDisabledAndMinimumDurations() {
        let off = AutomationPolicy(autoSave: false, autoClose: false, saveAfter: -1, idleAfter: -100)
        XCTAssertEqual(off.idleAfter, 900)
        XCTAssertEqual(off.saveAfter, 900)
        for dirty in [true, false] {
            XCTAssertNil(off.document(activity: entry, now: 99999, active: false, modified: dirty,
                                      canSave: true, canClose: true, optedIn: true))
        }
        XCTAssertNil(off.application(activity: entry, now: 99999, active: false, optedIn: true, verifiedEmpty: true))
    }
}
