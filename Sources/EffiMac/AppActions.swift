import AppKit
import EffiCore

extension EffiModel {
    func readApps() async {
        let current = NSWorkspace.shared.runningApplications.compactMap(AppRecord.init)
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        var nextDocs = [DocumentSnapshot]()
        var status = [String: String]()
        var verified = Set<String>()
        let adapter = self.adapter

        for app in current where app.supported && preferences.connected.contains(app.bundle) {
            do {
                let result = try await Task.detached(priority: .utility) { () -> [DocumentSnapshot] in
                    switch adapter.permission(for: app.pid, ask: false) {
                    case .allowed: return try adapter.scan(appID: app.bundle, pid: app.pid)
                    case .notDetermined: throw ConnectionError.notRequested
                    case .denied: throw ConnectionError.denied
                    case .unavailable: throw ConnectionError.unavailable
                    }
                }.value
                guard app.isCurrent else { continue }
                verified.insert(app.id)
                status[app.bundle] = "연결됨 · 문서 \(result.count)개"
                nextDocs += result
            } catch {
                status[app.bundle] = error.localizedDescription
                if connections[app.bundle] != error.localizedDescription {
                    record("\(app.name) 문서 확인 보류", error.localizedDescription, warning: true)
                }
            }
        }
        nextDocs = documentGuard.check(nextDocs)
        var observations = [Observation]()
        for app in current where app.isCurrent {
            let children = nextDocs.filter { $0.pid == app.pid }
            var signatures = [String]()
            for doc in children {
                let state = "\(doc.modified):\(doc.fileModificationDate?.timeIntervalSince1970 ?? 0)"
                signatures.append(doc.id + state)
                observations.append(Observation(doc.id, state: state, active: app.active))
            }
            let scope = verified.contains(app.id) ? "verified" : "unknown"
            observations.append(Observation(app.id, state: scope + signatures.sorted().joined(separator: "|"),
                                            active: app.active))
        }
        tracker.observe(observations, now: now)
        lastAttempt = lastAttempt.filter { tracker[$0.key] != nil && now - $0.value < 3600 }
        monitored = verified
        connections = status
        docs = nextDocs
        apps = current.filter(\.isCurrent)
        checkedAt = Date()
    }

    func connect(_ app: AppRecord) {
        guard app.supported, app.isCurrent else { return }
        run("자동화 권한 확인 중") {
            let adapter = self.adapter
            let permission = await Task.detached {
                adapter.permission(for: app.pid, ask: true)
            }.value
            switch permission {
            case .allowed:
                self.preferences.connected.insert(app.bundle)
                self.record("\(app.name) 연결", "열린 문서 상태를 확인합니다.")
            case .denied: self.issue("자동화 권한 필요", ConnectionError.denied.localizedDescription)
            case .notDetermined, .unavailable: self.issue("연결 보류", ConnectionError.unavailable.localizedDescription)
            }
            await self.readApps()
        }
    }

    func disconnect(_ id: String) {
        preferences.connected.remove(id)
        preferences.quitAllowed.remove(id)
        docs.removeAll { $0.appID == id }
        refresh()
    }

    func canQuit(_ app: AppRecord) -> Bool {
        guard app.isCurrent, !app.active, !docs.contains(where: { $0.pid == app.pid }) else { return false }
        return !app.supported || monitored.contains(app.id)
    }

    func performRules() async {
        guard preferences.autoSave || preferences.autoClose else { return }
        let current = docs
        var changed = false
        for doc in current {
            guard !suspended, !preferences.paused else { break }
            guard let app = apps.first(where: { $0.pid == doc.pid }), app.isCurrent,
                  let action = policy.document(activity: tracker[doc.id], now: now, active: app.active,
                                               modified: doc.modified, canSave: doc.canSave, canClose: doc.canClose,
                                               optedIn: monitored.contains(app.id) && preferences.connected.contains(app.bundle)),
                  now - (lastAttempt[doc.id] ?? -3600) >= 900 else { continue }
            await documentAction(doc, save: action == .save, automatic: true)
            changed = true
        }
        // Keep the pre-action document list until the next pass so that closing
        // the last document never triggers an immediate application quit.
        for app in apps {
            guard !suspended, !preferences.paused else { break }
            guard app.canAutomateQuit, canQuit(app),
                  policy.application(activity: tracker[app.id], now: now, active: app.active,
                                     optedIn: preferences.quitAllowed.contains(app.bundle),
                                     verifiedEmpty: app.utility || monitored.contains(app.id)) == .quit,
                  lastAttempt[app.id] == nil else { continue }
            await quit(app, automatic: true)
        }
        if changed { await readApps() }
    }

    func requestDocument(_ doc: DocumentSnapshot, save: Bool) {
        run(save ? "저장 중" : "문서 닫는 중") {
            await self.documentAction(doc, save: save, automatic: false)
            await self.readApps()
        }
    }

    private func documentAction(_ doc: DocumentSnapshot, save: Bool, automatic: Bool) async {
        guard let app = apps.first(where: { $0.pid == doc.pid && $0.bundle == doc.appID }),
              preferences.connected.contains(doc.appID), monitored.contains(app.id),
              app.isCurrent, !app.active, save ? doc.canSave : (doc.canClose && !doc.modified) else {
            if !automatic { issue("작업 보류", "사용 중이거나 문서 상태가 변경되었습니다. 새로고침 후 확인하세요.") }
            return
        }
        let adapter = self.adapter
        lastAttempt[doc.id] = now
        let title = save ? "문서 저장" : "문서 닫기"
        do {
            try await Task.detached(priority: .utility) {
                guard !app.app.isActive, !app.app.isTerminated else { throw ConnectionError.busy }
                if save { try adapter.save(doc) } else { try adapter.close(doc) }
            }.value
            record((automatic ? "자동 " : "") + title, "\(app.name) · \(doc.name)")
        } catch {
            issue(title + " 보류", "\(doc.name) · \(error.localizedDescription)", automatic: automatic)
        }
        tracker.touch(doc.id, now: now)
        tracker.touch(app.id, now: now)
    }

    func requestQuit(_ app: AppRecord) {
        run("종료 요청 중") {
            await self.quit(app, automatic: false)
            try? await Task.sleep(for: .milliseconds(400))
            await self.readApps()
        }
    }

    private func quit(_ app: AppRecord, automatic: Bool) async {
        guard canQuit(app) else {
            if !automatic { issue("종료 보류", "실행 중인 앱과 문서 상태를 확인하세요.") }
            return
        }
        lastAttempt[app.id] = now
        if app.supported {
            let adapter = self.adapter
            let empty = await Task.detached(priority: .utility) {
                (try? adapter.scan(appID: app.bundle, pid: app.pid).isEmpty) == true
            }.value
            guard empty else {
                issue("종료 보류", "\(app.name) · 열린 문서가 있거나 확인할 수 없습니다.", automatic: automatic)
                return
            }
        }
        guard canQuit(app), !suspended,
              !automatic || (preferences.autoClose && !preferences.paused &&
                             preferences.quitAllowed.contains(app.bundle) && idle(app.id)) else { return }
        if app.app.terminate() {
            record(automatic ? "자동 종료 요청" : "종료 요청", "\(app.name) · 앱에서 추가 확인을 요청할 수 있습니다.")
        } else {
            issue("종료 요청 실패", "\(app.name)에서 직접 확인하세요.", automatic: automatic)
        }
        tracker.touch(app.id, now: now)
    }
}

private enum ConnectionError: LocalizedError {
    case notRequested, denied, unavailable, busy
    var errorDescription: String? {
        switch self {
        case .notRequested: "다시 연결해 자동화 권한을 허용하세요."
        case .denied: "시스템 설정 → 개인정보 보호 및 보안 → 자동화에서 Effi의 접근을 허용하세요."
        case .unavailable: "대상 앱을 열고 다시 시도하세요."
        case .busy: "앱을 사용 중이거나 종료했습니다."
        }
    }
}
