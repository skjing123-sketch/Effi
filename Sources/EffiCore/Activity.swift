import Foundation

/// Times are measured on a monotonic clock. Never infer usage from a process's launch date.
public struct Activity: Sendable, Equatable {
    public let opened: TimeInterval
    public private(set) var lastUse: TimeInterval
    private var state: String

    init(at now: TimeInterval, state: String) {
        opened = now
        lastUse = now
        self.state = state
    }

    mutating func update(at now: TimeInterval, state: String, active: Bool) {
        if active || self.state != state { touch(at: now) }
        self.state = state
    }

    mutating func touch(at now: TimeInterval) { lastUse = max(lastUse, now) }
    public func idle(at now: TimeInterval) -> TimeInterval { max(0, now - lastUse) }
    public func age(at now: TimeInterval) -> TimeInterval { max(0, now - opened) }
}

public struct Observation: Sendable {
    public let id: String
    public let state: String
    public let active: Bool

    public init(_ id: String, state: String = "", active: Bool = false) {
        self.id = id
        self.state = state
        self.active = active
    }
}

public struct ActivityTracker: Sendable {
    private var history = [String: Activity]()
    public init() {}

    public subscript(id: String) -> Activity? { history[id] }

    /// Disappearing items lose their previous age, including after a permission or scan failure.
    public mutating func observe(_ observations: [Observation], now: TimeInterval) {
        var next = [String: Activity]()
        for item in observations {
            var entry = history[item.id] ?? Activity(at: now, state: item.state)
            entry.update(at: now, state: item.state, active: item.active)
            next[item.id] = entry
        }
        history = next
    }

    public mutating func touch(_ id: String, now: TimeInterval) {
        history[id]?.touch(at: now)
    }

    public mutating func resetIdle(now: TimeInterval) {
        for id in history.keys { touch(id, now: now) }
    }
}

public struct AutomationPolicy: Sendable {
    public enum Action: Equatable, Sendable { case save, close, quit }

    public let autoSave: Bool
    public let autoClose: Bool
    public let saveAfter: TimeInterval
    public let idleAfter: TimeInterval

    public init(autoSave: Bool, autoClose: Bool, saveAfter: TimeInterval, idleAfter: TimeInterval) {
        self.autoSave = autoSave
        self.autoClose = autoClose
        self.saveAfter = max(900, saveAfter)
        self.idleAfter = max(900, idleAfter)
    }

    public func document(activity: Activity?, now: TimeInterval, active: Bool, modified: Bool,
                         canSave: Bool, canClose: Bool, optedIn: Bool) -> Action? {
        guard optedIn, !active, let activity else { return nil }
        if modified {
            // A successful save starts a new idle interval. Never save and close in one pass.
            guard autoSave, canSave, activity.age(at: now) >= saveAfter,
                  activity.idle(at: now) >= 60 else { return nil }
            return .save
        }
        guard autoClose, canClose, activity.idle(at: now) >= idleAfter else { return nil }
        return .close
    }

    public func application(activity: Activity?, now: TimeInterval, active: Bool, optedIn: Bool,
                            verifiedEmpty: Bool) -> Action? {
        guard autoClose, optedIn, verifiedEmpty, !active, let activity,
              activity.idle(at: now) >= idleAfter else { return nil }
        return .quit
    }
}
