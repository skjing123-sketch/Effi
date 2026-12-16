import AppKit
import CoreServices
import EffiCore
import SwiftUI

struct Preferences: Codable, Equatable {
    var autoSave = false
    var autoClose = false
    var autoSort = false
    var paused = false
    var saveMinutes = 1440
    var idleMinutes = 1440
    var installerDays = 30
    var cacheDays = 30
    var root: URL?
    var rootIdentity: String?
    var downloads: URL?
    var connected = Set<String>()
    var quitAllowed = Set<String>()

    var policy: AutomationPolicy {
        AutomationPolicy(autoSave: autoSave && !paused, autoClose: autoClose && !paused,
                         saveAfter: Double(saveMinutes) * 60, idleAfter: Double(idleMinutes) * 60)
    }
}

struct AppRecord: Identifiable {
    let app: NSRunningApplication
    let id: String
    let bundle: String
    let name: String
    let pid: pid_t

    init?(_ running: NSRunningApplication) {
        guard running.activationPolicy == .regular, running.isFinishedLaunching,
              !running.isTerminated, running != NSRunningApplication.current,
              let bid = running.bundleIdentifier, running.processIdentifier > 0,
              !["com.apple.finder", "com.apple.loginwindow", "com.apple.dock",
                "com.apple.systempreferences", "com.apple.installer", "kr.effi.mac"].contains(bid.lowercased())
        else { return nil }
        app = running
        bundle = bid
        name = running.localizedName ?? bid
        pid = running.processIdentifier
        id = "\(bid)#\(pid)#\(running.launchDate?.timeIntervalSince1970 ?? 0)"
    }

    var supported: Bool { DocumentAdapter.supported.contains { $0.id == bundle } }
    var utility: Bool { ["com.apple.calculator", "com.apple.Dictionary"].contains(bundle) }
    var canAutomateQuit: Bool { supported || utility }
    var isCurrent: Bool {
        guard !app.isTerminated, let current = NSRunningApplication(processIdentifier: pid) else { return false }
        return current == app && current.bundleIdentifier == bundle && current.isFinishedLaunching
    }
    var active: Bool { app.isActive || NSWorkspace.shared.frontmostApplication == app }
}

struct RareApp: Identifiable {
    let id: URL
    let lastUsed: Date

    static func candidates(running: Set<String>, days: Int, now: Date = Date()) -> [RareApp] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let roots = [URL(fileURLWithPath: "/Applications"), home.appendingPathComponent("Applications")]
        let cutoff = now.addingTimeInterval(-Double(max(days, 90)) * 86400)
        var results = [RareApp]()
        for root in roots {
            let files = (try? FileManager.default.contentsOfDirectory(at: root,
                    includingPropertiesForKeys: [.isSymbolicLinkKey], options: [.skipsHiddenFiles])) ?? []
            for url in files where url.pathExtension == "app" {
                guard (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == false,
                      let id = Bundle(url: url)?.bundleIdentifier, !id.hasPrefix("com.apple."),
                      !running.contains(id), let meta = MDItemCreateWithURL(nil, url as CFURL),
                      let last = MDItemCopyAttribute(meta, kMDItemLastUsedDate) as? Date,
                      last > Date(timeIntervalSince1970: 0), last < cutoff else { continue }
                results.append(RareApp(id: url, lastUsed: last))
            }
        }
        return results.sorted { $0.lastUsed < $1.lastUsed }
    }
}

struct Event: Identifiable, Codable {
    var id = UUID()
    var date = Date()
    var title: String
    var detail: String
    var warning = false
}

struct UndoBatch: Codable {
    let root: URL
    let date: Date
    let moves: [MoveResult]
}

enum Screen: String, CaseIterable, Identifiable {
    case home = "개요", apps = "앱과 문서", sort = "파일 분류", space = "저장 공간", history = "활동 기록", settings = "설정"
    var id: String { rawValue }
    var icon: String {
        switch self {
        case .home: "square.grid.2x2.fill"
        case .apps: "macwindow.on.rectangle"
        case .sort: "folder.fill"
        case .space: "internaldrive.fill"
        case .history: "clock.arrow.circlepath"
        case .settings: "gearshape.fill"
        }
    }
}

struct UserMessage: Identifiable {
    let id = UUID()
    let title: String
    let text: String
}

extension UserDefaults {
    func read<T: Decodable>(_ key: String, fallback: T) -> T {
        guard let data = data(forKey: key), let value = try? JSONDecoder().decode(T.self, from: data)
        else { return fallback }
        return value
    }

    func write<T: Encodable>(_ value: T, to key: String) {
        guard let data = try? JSONEncoder().encode(value) else { return }
        set(data, forKey: key)
    }
}

func bytes(_ count: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: count, countStyle: .file)
}

func duration(_ minutes: Int) -> String {
    if minutes == 0 { return "1분 미만" }
    if minutes.isMultiple(of: 1440) { return "\(minutes / 1440)일" }
    if minutes < 60 { return "\(minutes)분" }
    return "\(minutes / 60)시간" + (minutes % 60 == 0 ? "" : " \(minutes % 60)분")
}

func displayPath(_ url: URL) -> String {
    (url.path as NSString).abbreviatingWithTildeInPath
}

@MainActor
final class EffiModel: ObservableObject {
    @Published var screen: Screen = .home
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        preferences = defaults.read("preferences.v1", fallback: Preferences())
        events = defaults.read("events.v1", fallback: [Event]())
        undoBatches = defaults.read("undo.v1", fallback: [UndoBatch]())
    }

    @Published var preferences: Preferences {
        didSet {
            defaults.write(preferences, to: "preferences.v1")
            if oldValue.paused != preferences.paused {
                tracker.resetIdle(now: now)
                record(preferences.paused ? "자동 작업 일시 정지" : "자동 작업 재개", "유휴 시간을 다시 측정합니다.")
            }
        }
    }
    @Published var events: [Event] {
        didSet { defaults.write(events, to: "events.v1") }
    }
    @Published var undoBatches: [UndoBatch] {
        didSet { defaults.write(undoBatches, to: "undo.v1") }
    }
    @Published var apps: [AppRecord] = []
    @Published var docs: [DocumentSnapshot] = []
    @Published var connections: [String: String] = [:]
    @Published var files: [OrganizationItem] = []
    @Published var protectedCount = 0
    @Published var installers: [StorageItem] = []
    @Published var caches: [StorageItem] = []
    @Published var rareApps: [RareApp] = []
    @Published var checkedAt: Date?
    @Published var filesChecked: Date?
    @Published var installersChecked: Date?
    @Published var cacheChecked: Date?
    @Published var appsChecked: Date?
    @Published var busy: String?
    @Published var notice: UserMessage?
    @Published var feedback: Event?
    @Published var tracker = ActivityTracker()
    @Published var showingIdleOnly = false
    @Published var storagePage = 0
    var monitored = Set<String>()
    var now: TimeInterval { ProcessInfo.processInfo.systemUptime }
    var lastFileCheck: TimeInterval?
    var lastStorageCheck: TimeInterval?
    var lastAttempt = [String: TimeInterval]()
    var sleeping = false
    var inactiveSession = false
    var suspended: Bool { sleeping || inactiveSession }
    private var timer: Timer?
    private var observers = [NSObjectProtocol]()
    private var started = false
    var documentGuard = DocumentGuard()
    let adapter = DocumentAdapter()
    var policy: AutomationPolicy { preferences.policy }
    var idleApps: [AppRecord] { apps.filter { !$0.active && idle($0.id) } }
    var idleDocs: [DocumentSnapshot] { docs.filter { idle($0.id) } }
    var lastUndo: UndoBatch? { undoBatches.last }
    var safeCaches: [StorageItem] { caches.filter(\.canTrash) }
    var cacheBytes: Int64 { safeCaches.reduce(0) { $0 + $1.bytes } }

    func idle(_ id: String) -> Bool { (tracker[id]?.idle(at: now) ?? 0) >= policy.idleAfter }
    func idleLabel(_ id: String) -> String { duration(Int((tracker[id]?.idle(at: now) ?? 0) / 60)) }
    func ageLabel(_ id: String) -> String { duration(Int((tracker[id]?.age(at: now) ?? 0) / 60)) }

    func record(_ title: String, _ detail: String, warning: Bool = false) {
        let event = Event(title: title, detail: detail, warning: warning)
        events = [event] + events.prefix(119)
        feedback = event
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(5))
            if self?.feedback?.id == event.id { self?.feedback = nil }
        }
    }

    func issue(_ title: String, _ text: String, automatic: Bool = false) {
        if events.first?.detail != text || events.first?.title != title {
            record(title, text, warning: true)
        }
        if !automatic { notice = UserMessage(title: title, text: text) }
    }

    func run(_ title: String, _ work: @escaping @MainActor () async -> Void) {
        guard busy == nil else { return }
        busy = title
        Task {
            defer { busy = nil }
            await work()
        }
    }

    func start() {
        guard !started else { return }
        started = true
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didActivateApplicationNotification, NSWorkspace.didDeactivateApplicationNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                guard let running = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
                MainActor.assumeIsolated { self?.used(running) }
            })
        }
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.didWakeNotification,
                     NSWorkspace.sessionDidResignActiveNotification, NSWorkspace.sessionDidBecomeActiveNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    switch name {
                    case NSWorkspace.willSleepNotification: self.sleeping = true
                    case NSWorkspace.didWakeNotification: self.sleeping = false
                    case NSWorkspace.sessionDidResignActiveNotification: self.inactiveSession = true
                    default: self.inactiveSession = false
                    }
                    self.tracker.resetIdle(now: self.now)
                }
            })
        }
        timer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.cycle() }
        }
        timer?.tolerance = 5
        cycle()
    }

    func used(_ app: NSRunningApplication) {
        guard let record = AppRecord(app) else { return }
        tracker.touch(record.id, now: now)
        for doc in docs where doc.pid == record.pid { tracker.touch(doc.id, now: now) }
    }

    func cycle() {
        guard !suspended else { return }
        run("상태 확인 중") {
            await self.readApps()
            guard !self.preferences.paused, !self.suspended else { return }
            await self.performRules()
            if self.preferences.root != nil, self.now - (self.lastFileCheck ?? -1000) >= 300 {
                await self.readFiles(automatic: true)
            }
            if self.now - (self.lastStorageCheck ?? -3000) >= 1800 {
                if self.preferences.downloads != nil { await self.readInstallers(automatic: true) }
                await self.readRareApps()
                self.lastStorageCheck = self.now
            }
        }
    }

    func refresh() {
        run("새로고침 중") {
            await self.readApps()
            switch self.screen {
            case .sort: await self.readFiles()
            case .space:
                switch self.storagePage {
                case 0: await self.readInstallers()
                case 1: await self.readCaches()
                default: await self.readRareApps()
                }
            case .home:
                if self.preferences.root != nil { await self.readFiles() }
                if self.preferences.downloads != nil { await self.readInstallers() }
            default: break
            }
        }
    }
}
