import SwiftUI
import EffiCore

struct AppsView: View {
    @EnvironmentObject var model: EffiModel
    private var docs: [DocumentSnapshot] { model.showingIdleOnly ? model.idleDocs : model.docs }
    private var apps: [AppRecord] { model.showingIdleOnly ? model.idleApps : model.apps }
    private var connectable: [AppRecord] { model.apps.filter(\.supported) }

    var body: some View {
        HStack {
            Picker("필터", selection: $model.showingIdleOnly) {
                Text("전체").tag(false)
                Text("유휴 항목").tag(true)
            }.labelsHidden().pickerStyle(.segmented).frame(width: 190)
            Spacer()
            Text("유휴 기준 · \(duration(model.preferences.idleMinutes))").foregroundStyle(.secondary)
            Button("기준 변경") { model.screen = .settings }
        }
        Panel {
            HStack {
                Head(title: "열린 문서")
                Badge(title: "\(docs.count)개")
                Spacer()
                Button("연결 관리") { model.screen = .settings }
            }
            if docs.isEmpty {
                Empty(icon: "doc.on.doc", title: model.showingIdleOnly ? "유휴 상태인 문서가 없습니다" : "확인한 문서가 없습니다",
                      hint: "텍스트 편집기, Word, Excel, PowerPoint, Pages, Keynote를 실행하고 연결하세요.")
            } else {
                ForEach(docs) { doc in
                    HStack(spacing: 11) {
                        Symbol(icon: "doc.text")
                        VStack(alignment: .leading, spacing: 4) {
                            Text(doc.name).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                                .help(doc.url?.path ?? doc.name)
                            Note(text: "\(appName(doc)) · 관찰 \(model.ageLabel(doc.id)) · 유휴 \(model.idleLabel(doc.id))")
                            if let reason = doc.reason { Note(text: reason) }
                        }
                        Spacer()
                        if doc.reason != nil { Badge(title: "보호", color: .secondary) }
                        else if doc.modified { Badge(title: "수정됨", color: .orange) }
                        else { Badge(title: "저장됨", color: .aquaGreen) }
                        Button("저장") { model.requestDocument(doc, save: true) }.disabled(!doc.canSave)
                        Button("닫기") { model.requestDocument(doc, save: false) }.disabled(!doc.canClose)
                    }
                    if doc.id != docs.last?.id { Divider() }
                }
            }
            ForEach(connectable) { app in
                Divider()
                HStack {
                    Text(app.name).fontWeight(.medium)
                    Note(text: model.connections[app.bundle] ?? "연결 안 됨")
                    Spacer()
                    if model.preferences.connected.contains(app.bundle) {
                        Button("연결 해제") { model.disconnect(app.bundle) }
                    } else {
                        Button("연결") { model.connect(app) }.buttonStyle(.borderedProminent)
                    }
                }
            }
        }
        Panel {
            HStack {
                Head(title: "실행 중인 앱")
                Badge(title: "\(apps.count)개")
                Spacer()
                Badge(title: model.preferences.autoClose ? "자동 종료 켬" : "수동 종료", color: .aquaGreen)
            }
            Note(text: "앱을 전환하면 해당 앱의 모든 문서가 사용된 것으로 봅니다. 종료 버튼은 앱에 정상 종료를 요청하며, 앱이 저장 여부를 물을 수 있습니다.")
            if apps.isEmpty {
                Empty(icon: "moon", title: "표시할 앱이 없습니다", hint: "Effi를 실행한 시점부터 사용 시간을 측정합니다.")
            }
            LazyVStack(spacing: 10) {
                ForEach(apps) { app in
                    HStack(spacing: 11) {
                        appIcon(app)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(app.name).lineLimit(1).fontWeight(.medium)
                            if app.supported && !model.monitored.contains(app.id) {
                                Note(text: "종료 전 문서 연결 필요")
                            } else if model.docs.contains(where: { $0.pid == app.pid }) {
                                Note(text: "문서를 모두 닫은 후 종료 가능")
                            } else if model.preferences.quitAllowed.contains(app.bundle) && model.preferences.autoClose {
                                Note(text: "자동 종료 허용")
                            }
                        }
                        Spacer()
                        if app.active { Badge(title: "사용 중", color: .aquaGreen) }
                        else if model.idle(app.id) { Badge(title: "유휴", color: .orange) }
                        Text(model.idleLabel(app.id)).foregroundStyle(.secondary).monospacedDigit()
                        Button("종료") { model.requestQuit(app) }.disabled(!model.canQuit(app))
                    }
                    if app.id != apps.last?.id { Divider() }
                }
            }
        }
    }

    private func appName(_ doc: DocumentSnapshot) -> String {
        model.apps.first(where: { $0.pid == doc.pid })?.name ?? doc.appID
    }
}

@MainActor @ViewBuilder
func appIcon(_ record: AppRecord) -> some View {
    if let icon = record.app.icon {
        Image(nsImage: icon).resizable().scaledToFit().frame(width: 32, height: 32)
    } else { Symbol(icon: "macwindow") }
}

struct SettingsView: View {
    @EnvironmentObject var model: EffiModel
    private let intervals = [15, 30, 60, 120, 240, 480, 720, 1440, 2880, 4320, 10080, 20160, 43200]

    var body: some View {
        Panel {
            Head(title: "문서와 앱 자동화")
            Note(text: "Effi가 실행 중일 때 1분마다 확인합니다. 관찰 시간은 연결하거나 Effi를 다시 실행하면 처음부터 측정합니다.")
            Divider()
            rule(title: "오래 열린 문서 자동 저장", icon: "square.and.arrow.down",
                 text: "연결한 앱의 수정된 로컬 문서만 원래 파일에 저장합니다. 사용을 멈춘 뒤 최소 1분을 기다립니다.",
                 toggle: $model.preferences.autoSave, interval: $model.preferences.saveMinutes)
            Divider()
            rule(title: "유휴 문서 및 앱 자동 종료", icon: "moon",
                 text: "연결한 앱의 변경 사항이 없는 문서를 닫습니다. 아래에서 따로 허용한 앱은 열린 문서가 없을 때 종료를 요청합니다.",
                 toggle: $model.preferences.autoClose, interval: $model.preferences.idleMinutes)
        }

        Panel {
            Head(title: "문서 앱 연결")
            Note(text: "앱을 실행한 뒤 연결을 누르면 macOS가 자동화 권한을 요청할 수 있습니다. 이름 없는 문서, 지원하지 않는 형식과 클라우드 경로는 보호합니다.")
            ForEach(DocumentAdapter.supported) { item in
                let app = model.apps.first { $0.bundle == item.id }
                let connected = model.preferences.connected.contains(item.id)
                HStack(spacing: 11) {
                    if let app { appIcon(app) }
                    else { Symbol(icon: "doc", color: .secondary) }
                    Text(item.name).frame(width: 110, alignment: .leading)
                    Note(text: model.connections[item.id] ?? (app == nil ? (connected ? "연결 설정됨 · 실행 대기" : "실행 대기") : "연결 안 됨"))
                    Spacer()
                    if connected {
                        Button("연결 해제") { model.disconnect(item.id) }
                    } else {
                        Button("연결") { if let app { model.connect(app) } }.disabled(app == nil)
                    }
                }
            }
        }
        Panel {
            Head(title: "앱 자동 종료 허용 목록")
            Note(text: "계산기와 사전, 연결한 문서 앱만 허용할 수 있습니다. 브라우저와 작업 중인 개발 도구 등은 수동으로 종료할 수 있습니다.")
            ForEach(quitOptions, id: \.id) { option in
                Toggle(option.name, isOn: Binding(get: {
                    model.preferences.quitAllowed.contains(option.id)
                }, set: { on in
                    if on { model.preferences.quitAllowed.insert(option.id) }
                    else { model.preferences.quitAllowed.remove(option.id) }
                }))
            }
        }
        Panel {
            Head(title: "로컬 데이터")
            Note(text: "설정, 최근 활동 120건과 마지막 분류 20회의 경로 및 복원 정보를 이 Mac에 보관합니다. 문서 본문은 수집하지 않습니다.")
            Note(text: "Effi 0.1.1 · macOS 개발 버전")
        }
    }

    private struct QuitOption { let id: String; let name: String }
    private var quitOptions: [QuitOption] {
        [QuitOption(id: "com.apple.calculator", name: "계산기"), QuitOption(id: "com.apple.Dictionary", name: "사전")] +
            DocumentAdapter.supported.filter { model.preferences.connected.contains($0.id) }
            .map { QuitOption(id: $0.id, name: $0.name) }
    }

    private func rule(title: String, icon: String, text: String, toggle: Binding<Bool>,
                      interval: Binding<Int>) -> some View {
        HStack(spacing: 12) {
            Symbol(icon: icon)
            VStack(alignment: .leading, spacing: 5) {
                Text(title).fontWeight(.semibold)
                Note(text: text)
            }
            Spacer()
            Picker(title + " 기준", selection: interval) {
                ForEach(intervals, id: \.self) { value in Text(duration(value)).tag(value) }
            }.labelsHidden().frame(width: 113)
            Toggle(title, isOn: toggle).labelsHidden().toggleStyle(.switch).controlSize(.small)
        }
    }
}
