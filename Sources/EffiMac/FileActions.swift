import AppKit
import EffiCore

extension EffiModel {
    func chooseFolder(forSorting: Bool) {
        let panel = NSOpenPanel()
        panel.title = forSorting ? "분류할 폴더 선택" : "설치 파일을 찾을 폴더 선택"
        panel.prompt = "이 폴더 선택"
        panel.message = forSorting ? "이 폴더 바로 아래의 파일만 분류합니다. 처음에는 미리보기만 표시합니다."
            : "홈 폴더 안에서 다운로드한 설치 파일을 보관하는 폴더를 선택하세요."
        panel.directoryURL = forSorting ? preferences.root ?? FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first
            : preferences.downloads ?? FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.resolvesAliases = false
        guard panel.runModal() == .OK, let url = panel.url, busy == nil else { return }
        if forSorting {
            preferences.autoSort = false
            preferences.root = url
            preferences.rootIdentity = identity(url)
            files = []
            filesChecked = nil
        } else {
            preferences.downloads = url
            installers = []
            installersChecked = nil
        }
        refresh()
    }

    func identity(_ root: URL) -> String? {
        var s = stat()
        guard lstat(root.path, &s) == 0, s.st_mode & S_IFMT == S_IFDIR else { return nil }
        return "\(s.st_dev).\(s.st_ino).\(s.st_birthtimespec.tv_sec).\(s.st_birthtimespec.tv_nsec)"
    }

    private func fileAllowed(_ url: URL) -> Bool {
        if docs.contains(where: { $0.url?.standardizedFileURL.path.caseInsensitiveCompare(url.path) == .orderedSame ||
            ($0.url == nil && $0.name.caseInsensitiveCompare(url.lastPathComponent) == .orderedSame) }) { return false }
        // If an editor is running but can't be inspected, leave its document formats in place.
        let formats: [String: Set<String>] = [
            "com.apple.TextEdit": ["txt", "rtf", "doc", "docx", "odt"],
            "com.microsoft.Word": ["doc", "docx", "docm", "dotx", "rtf", "odt"],
            "com.microsoft.Excel": ["xls", "xlsx", "xlsb", "xlsm", "csv"],
            "com.microsoft.Powerpoint": ["ppt", "pptx", "pptm", "ppsx"],
            "com.apple.Pages": ["pages", "doc", "docx", "rtf", "txt"],
            "com.apple.Keynote": ["key", "ppt", "pptx"],
            "com.apple.Numbers": ["numbers", "xls", "xlsx", "csv"],
            "org.libreoffice.script": ["doc", "docx", "odt", "ppt", "pptx", "xls", "xlsx", "csv"],
            "com.apple.Preview": ["pdf", "png", "jpg", "jpeg", "heic", "tiff"]
        ]
        let ext = url.pathExtension.lowercased()
        for app in apps where !monitored.contains(app.id) {
            if formats[app.bundle]?.contains(ext) == true { return false }
            if app.bundle.lowercased().contains("hancom") && ["hwp", "hwpx"].contains(ext) { return false }
        }
        return true
    }

    func readFiles(automatic: Bool = false) async {
        guard let root = preferences.root else { return }
        lastFileCheck = now
        let previous = Dictionary(files.map { ($0.source, $0) }, uniquingKeysWith: { a, _ in a })
        guard let expected = preferences.rootIdentity, identity(root) == expected else {
            files = []
            filesChecked = nil
            preferences.autoSort = false
            issue("분류 중지", "폴더가 변경되었거나 접근할 수 없습니다. 경로를 다시 선택하세요.", automatic: automatic)
            return
        }
        do {
            let results = try await Task.detached(priority: .utility) { try Organizer().preview(root: root) }.value
            guard root == preferences.root else { return }
            files = results.filter { fileAllowed($0.source) }
            protectedCount = results.count - files.count
            filesChecked = Date()
            if automatic, preferences.autoSort, !preferences.paused, !suspended {
                let ready = files.filter { previous[$0.source] == $0 }.prefix(25)
                if !ready.isEmpty { await moveFiles(Array(ready), automatic: true) }
            }
        } catch {
            files = []
            filesChecked = nil
            preferences.autoSort = false
            issue("분류 미리보기 실패", error.localizedDescription, automatic: automatic)
        }
    }

    func moveFiles(_ items: [OrganizationItem], automatic: Bool) async {
        guard let root = preferences.root, !items.isEmpty,
              let rootID = preferences.rootIdentity, identity(root) == rootID else { return }
        if !automatic { await readApps() }
        let selected = items.filter { fileAllowed($0.source) }
        let previousBatches = undoBatches
        let batchDate = Date()
        var results = [MoveResult]()
        for item in selected {
            guard !suspended, preferences.root == root, identity(root) == rootID else { break }
            if automatic && (preferences.paused || !preferences.autoSort) { break }
            guard fileAllowed(item.source) else { continue }
            let outcome = await Task.detached(priority: .utility) { Organizer().move([item], root: root) }.value
            results += outcome
            if outcome.first?.success == true {
                let batch = UndoBatch(root: root, date: batchDate, moves: results.filter(\.success))
                undoBatches = Array((previousBatches + [batch]).suffix(20))
            }
        }
        let done = results.filter(\.success)
        showResults(automatic ? "자동 분류" : "파일 분류", success: done.count, total: items.count,
                    error: results.first(where: { !$0.success })?.message, automatic: automatic)
        await readFiles(automatic: false)
    }

    func undo() {
        guard let batch = lastUndo else { return }
        run("원래 위치로 복원 중") {
            await self.readApps()
            let eligible = batch.moves.filter { self.fileAllowed($0.destination) }
            let result = await Task.detached(priority: .utility) {
                Organizer().undo(eligible, root: batch.root)
            }.value
            let restored = Set(result.filter(\.success).map(\.source))
            let left = batch.moves.filter { !restored.contains($0.destination) }
            var batches = self.undoBatches
            batches.removeLast()
            if !left.isEmpty { batches.append(UndoBatch(root: batch.root, date: batch.date, moves: left)) }
            self.undoBatches = batches
            self.preferences.autoSort = false
            self.showResults("분류 취소", success: restored.count, total: batch.moves.count,
                             error: result.first(where: { !$0.success })?.message, automatic: false)
            await self.readFiles()
        }
    }

    private func showResults(_ title: String, success: Int, total: Int, error: String?, automatic: Bool) {
        let detail = "\(success)개 완료 · \(total - success)개 건너뜀"
        if total > success {
            issue(title, detail + " · " + (error ?? "사용 중일 수 있어 보호했습니다."), automatic: automatic)
        } else {
            record(title, detail)
        }
    }

    func readInstallers(automatic: Bool = false) async {
        guard let root = preferences.downloads else { return }
        let days = preferences.installerDays
        do {
            let result = try await Task.detached(priority: .utility) {
                let service = StorageCleaner()
                var items = try service.installers(root: root, minimumDays: days)
                let folder = root.appendingPathComponent("설치 파일", isDirectory: true)
                if FileManager.default.fileExists(atPath: folder.path),
                   let sorted = try? service.installers(root: folder, minimumDays: days) {
                    items += sorted
                }
                return items
            }.value
            guard root == preferences.downloads, days == preferences.installerDays else { return }
            installers = result
            installersChecked = Date()
        } catch {
            installers = []
            installersChecked = nil
            issue("설치 파일 검사 실패", error.localizedDescription, automatic: automatic)
        }
    }

    func readCaches() async {
        let days = preferences.cacheDays
        do {
            let result = try await Task.detached(priority: .utility) {
                try StorageCleaner().caches(minimumDays: days)
            }.value
            guard days == preferences.cacheDays else { return }
            caches = result
            cacheChecked = Date()
        } catch {
            caches = []
            cacheChecked = nil
            issue("캐시 검사 실패", error.localizedDescription)
        }
    }

    func readRareApps() async {
        let running = Set(NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier))
        let days = preferences.installerDays
        rareApps = await Task.detached(priority: .utility) { RareApp.candidates(running: running, days: days) }.value
        appsChecked = Date()
    }

    func trash(_ items: [StorageItem], cache: Bool) {
        guard !items.isEmpty else { return }
        run("휴지통으로 이동 중") {
            let result = await Task.detached(priority: .utility) { StorageCleaner().trash(items) }.value
            let done = Set(result.filter(\.success).map(\.url))
            let count = items.filter { done.contains($0.url) }.reduce(Int64(0)) { $0 + $1.bytes }
            self.showResults((cache ? "캐시" : "설치 파일") + " 휴지통 이동 · " + bytes(count),
                             success: done.count, total: items.count,
                             error: result.first(where: { !$0.success })?.message, automatic: false)
            if cache { self.caches.removeAll { done.contains($0.url) } }
            else { self.installers.removeAll { done.contains($0.url) } }
        }
    }
}
