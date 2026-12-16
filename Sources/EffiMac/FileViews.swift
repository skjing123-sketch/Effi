import SwiftUI
import EffiCore

struct FolderControl: View {
    @EnvironmentObject var model: EffiModel
    let sort: Bool
    private var url: URL? { sort ? model.preferences.root : model.preferences.downloads }
    var body: some View {
        HStack(spacing: 12) {
            Symbol(icon: "folder.fill")
            VStack(alignment: .leading, spacing: 4) {
                Text(sort ? "분류할 폴더" : "설치 파일 검사 폴더").fontWeight(.semibold)
                Text(url.map(displayPath) ?? (sort ? "바탕화면 또는 원하는 폴더를 선택하세요." : "다운로드 폴더 등을 선택하세요."))
                    .font(.callout).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    .help(url?.path ?? "")
            }
            Spacer()
            if let url {
                Reveal(url: url)
                Button("해제") {
                    if sort {
                        model.preferences.autoSort = false
                        model.preferences.root = nil
                        model.preferences.rootIdentity = nil
                        model.files = []
                        model.filesChecked = nil
                        model.protectedCount = 0
                    } else {
                        model.preferences.downloads = nil
                        model.installers = []
                        model.installersChecked = nil
                    }
                }
            }
            Button(url == nil ? "폴더 선택…" : "변경…") { model.chooseFolder(forSorting: sort) }
                .buttonStyle(.borderedProminent)
        }
    }
}

struct SortView: View {
    @EnvironmentObject var model: EffiModel
    @State private var picked: Set<URL> = []
    @State private var enable = false
    @State private var confirmUndo = false
    @State private var confirmMove = false
    private var selected: [OrganizationItem] { model.files.filter { picked.contains($0.id) } }

    var body: some View {
        Panel {
            FolderControl(sort: true)
            Divider()
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text("5분마다 자동 분류").fontWeight(.semibold)
                    Note(text: "연속 두 번 확인한 파일을 한 번에 최대 25개까지 같은 폴더 안에서 이동합니다.")
                }
                Spacer()
                Toggle("자동 분류", isOn: Binding(get: { model.preferences.autoSort }, set: { on in
                    if on { enable = true } else { model.preferences.autoSort = false }
                })).labelsHidden().toggleStyle(.switch).controlSize(.small).disabled(model.filesChecked == nil)
            }
            .alert("자동 분류를 켤까요?", isPresented: $enable) {
                Button("취소", role: .cancel) {}
                Button("자동 분류 켜기") { model.preferences.autoSort = true }
            } message: {
                Text("미리보기 선택과 관계없이 이 폴더의 모든 분류 가능 파일과 새 파일을 이동합니다. 다른 앱의 최근 파일 경로나 연결이 달라질 수 있습니다.")
            }
        }
        if let batch = model.lastUndo {
            Panel(inset: 15) {
                HStack {
                    Symbol(icon: "arrow.uturn.backward", color: .aquaGreen)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("최근 이동 \(batch.moves.count)개").fontWeight(.semibold)
                        Note(text: "\(displayPath(batch.root)) · " + batch.date.formatted(date: .abbreviated, time: .shortened))
                    }
                    Spacer()
                    Button("이동 취소") { confirmUndo = true }
                }
            }
            .alert("최근 이동을 취소할까요?", isPresented: $confirmUndo) {
                Button("돌아가기", role: .cancel) {}
                Button("원래 위치로 이동") { model.undo() }
            } message: { Text("이동 후 변경된 파일은 건너뛰며 자동 분류가 꺼집니다.") }
        }
        Panel {
            HStack {
                Head(title: "이동 미리보기")
                Badge(title: "\(model.files.count)개")
                Spacer()
                if !model.files.isEmpty {
                    Button(picked.isEmpty ? "최대 100개 선택" : "선택 해제") {
                        picked = picked.isEmpty ? Set(model.files.prefix(100).map(\.id)) : []
                    }
                    Button("선택한 \(selected.count)개 이동") { confirmMove = true }
                        .disabled(selected.isEmpty).buttonStyle(.borderedProminent)
                }
            }
            Note(text: "최상위 파일만 종류별로 분류합니다. 최근 5분 이내에 수정된 파일, 링크, 숨김 파일과 이름이 충돌하는 파일은 제외합니다.")
            if model.protectedCount > 0 {
                Badge(title: "열려 있을 수 있는 파일 \(model.protectedCount)개 보호", color: .orange)
                Note(text: "열린 문서와 실행 중인 편집기에서 상태를 확인할 수 없는 형식을 제외했습니다. 편집기를 연결하거나 종료하고 새로고침하세요.")
            }
            if model.files.isEmpty {
                Empty(icon: "folder.badge.gearshape", title: model.filesChecked == nil ? "폴더를 선택하면 이동 경로를 보여드립니다" : "현재 분류할 파일이 없습니다",
                      hint: "스크린샷, Word 문서, PowerPoint, 한글 문서, 설치 파일 등을 지원합니다.")
            } else {
                LazyVStack(alignment: .leading, spacing: 9) {
                    ForEach(model.files) { item in
                        Divider()
                        HStack(spacing: 10) {
                            Toggle(item.source.lastPathComponent, isOn: Binding(get: { picked.contains(item.id) }, set: { checked in
                                if checked { picked.insert(item.id) } else { picked.remove(item.id) }
                            })).labelsHidden().disabled(picked.count >= 100 && !picked.contains(item.id))
                            Text(item.source.lastPathComponent).lineLimit(1).truncationMode(.middle)
                            Spacer()
                            Text(bytes(item.bytes)).font(.caption).foregroundStyle(.secondary)
                            Image(systemName: "arrow.right").foregroundStyle(.tertiary)
                            Badge(title: item.category).frame(width: 114, alignment: .leading)
                            Reveal(url: item.source)
                        }.help(item.destination.path)
                    }
                }
            }
        }
        .onChange(of: model.files) { _, _ in picked.removeAll() }
        .alert("선택한 파일을 이동할까요?", isPresented: $confirmMove) {
            Button("취소", role: .cancel) {}
            Button("이동") {
                let batch = selected
                picked.removeAll()
                model.run("파일 분류 중") { await model.moveFiles(batch, automatic: false) }
            }
        } message: { Text("\(selected.count)개 파일을 미리보기에 표시한 하위 폴더로 이동합니다. 이동한 파일의 기존 경로가 바뀝니다.") }
    }
}

struct SpaceView: View {
    @EnvironmentObject var model: EffiModel
    @State private var removing: StorageItem?
    var body: some View {
        Picker("검사 대상", selection: $model.storagePage) {
            Text("설치 파일").tag(0)
            Text("브라우저 캐시").tag(1)
            Text("장기 미사용 앱").tag(2)
        }.labelsHidden().pickerStyle(.segmented)
        switch model.storagePage {
        case 0: installers
        case 1: caches
        default: rare
        }
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "shield.lefthalf.filled").foregroundStyle(Color.aquaGreen)
            Note(text: "파일은 휴지통으로만 이동합니다. 실제 저장 공간은 사용자가 휴지통을 비운 후 확보됩니다. Effi는 휴지통을 비우지 않습니다.")
        }
    }

    private var installers: some View {
        Group {
            Panel {
                FolderControl(sort: false)
                Divider()
                HStack {
                    Text("보관 기간").fontWeight(.medium)
                    Picker("보관 기간", selection: $model.preferences.installerDays) {
                        ForEach([1, 7, 14, 30, 60, 90, 180], id: \.self) { Text("\($0)일 이상").tag($0) }
                    }.labelsHidden().frame(width: 121)
                    Spacer()
                    Button("다시 검사") { model.refresh() }.disabled(model.preferences.downloads == nil)
                }
                Note(text: "선택한 폴더와 그 안의 ‘설치 파일’ 폴더에서 30분마다 DMG, PKG, MPKG를 찾습니다. 앱 이름과 설치 시점은 추정 근거이므로 실제 설치 여부를 확인하세요.")
            }.onChange(of: model.preferences.installerDays) { _, _ in
                model.installers = []
                model.installersChecked = nil
                model.refresh()
            }
            Panel {
                HStack {
                    Head(title: "오래된 설치 파일")
                    Badge(title: "\(model.installers.count)개")
                }
                if model.installers.isEmpty {
                    Empty(icon: "shippingbox", title: model.installersChecked == nil ? "검사할 폴더를 선택하세요" : "기준에 맞는 설치 파일이 없습니다",
                          hint: "설치 근거가 부족하거나 사용 중인 파일은 삭제를 제한합니다.")
                } else {
                    LazyVStack(spacing: 12) {
                        ForEach(model.installers) { item in
                            Divider()
                            HStack(spacing: 11) {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(item.url.lastPathComponent).lineLimit(1).truncationMode(.middle).help(item.url.path)
                                    Note(text: item.detail + " · " + bytes(item.bytes))
                                    if !item.canTrash { Note(text: item.reason) }
                                }
                                Spacer()
                                Reveal(url: item.url)
                                if item.canTrash {
                                    Button("휴지통 이동…") { removing = item }
                                } else { Badge(title: "보호", color: .secondary) }
                            }
                        }
                    }
                }
            }.alert(item: $removing) { item in
                Alert(title: Text("설치 완료를 확인하셨나요?"),
                      message: Text("\(displayPath(item.url))\n\(bytes(item.bytes)) · 설치 파일만 휴지통으로 이동합니다."),
                      primaryButton: .destructive(Text("휴지통으로 이동")) { model.trash([item], cache: false) },
                      secondaryButton: .cancel(Text("취소")))
            }
        }
    }

    private var caches: some View {
        Group {
            Panel {
                HStack(spacing: 13) {
                    Symbol(icon: "internaldrive", color: .aquaGreen)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("정리 가능한 캐시").font(.callout).foregroundStyle(.secondary)
                        Text(model.cacheChecked == nil ? "검사 전" : bytes(model.cacheBytes))
                            .font(.system(size: 24, weight: .semibold, design: .rounded))
                    }
                    Spacer()
                    Picker("보관 기간", selection: $model.preferences.cacheDays) {
                        ForEach([7, 14, 30, 60, 90], id: \.self) { Text("\($0)일 이상").tag($0) }
                    }.labelsHidden().frame(width: 120)
                    Button(model.cacheChecked == nil ? "캐시 검사" : "다시 검사") { model.refresh() }
                    Button("모두 휴지통 이동") { model.trash(model.safeCaches, cache: true) }
                        .buttonStyle(.borderedProminent).disabled(model.safeCaches.isEmpty)
                }
                Note(text: "종료된 Chrome, Edge, Brave, Vivaldi, Firefox의 오래된 HTTP 캐시를 한 번에 최대 100개까지 정리합니다. 로그인 정보, 방문 기록, 시스템 캐시와 실행 중인 브라우저는 제외합니다.")
            }.onChange(of: model.preferences.cacheDays) { _, _ in
                model.caches = []
                model.cacheChecked = nil
            }
            Panel {
                HStack {
                    Head(title: "휴지통 이동 대상")
                    Badge(title: "\(model.safeCaches.count)개")
                }
                if model.safeCaches.isEmpty {
                    Empty(icon: "externaldrive", title: model.cacheChecked == nil ? "캐시 검사를 실행하세요" : "현재 목록에 정리할 캐시가 없습니다",
                          hint: "사용 중인 브라우저를 종료한 뒤 다시 검사할 수 있습니다.")
                } else {
                    LazyVStack(spacing: 10) {
                        ForEach(model.safeCaches) { item in
                            Divider()
                            HStack {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(item.detail)
                                    Note(text: item.url.lastPathComponent + " · " + item.modified.formatted(date: .abbreviated, time: .omitted))
                                }
                                Spacer()
                                Text(bytes(item.bytes)).monospacedDigit()
                                Reveal(url: item.url)
                            }
                        }
                    }
                }
            }
        }
    }

    private var rare: some View {
        Panel {
            HStack {
                Head(title: "\(max(90, model.preferences.installerDays))일 이상 사용 기록이 없는 앱")
                Spacer()
                Button("다시 검사") { model.refresh() }
            }
            Note(text: "Spotlight의 마지막 사용 날짜를 참고합니다. 누락되거나 부정확할 수 있어 Finder에서 확인만 지원합니다. 실행 중인 앱과 Apple 앱, 사용 기록이 없는 앱은 제외합니다.")
            if model.rareApps.isEmpty {
                Empty(icon: "macwindow", title: model.appsChecked == nil ? "검사를 기다리고 있습니다" : "표시할 앱이 없습니다",
                      hint: "응용 프로그램 폴더의 앱을 확인합니다.")
            } else {
                ForEach(model.rareApps) { app in
                    Divider()
                    HStack {
                        Text(app.id.lastPathComponent).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Text(app.lastUsed, style: .date).foregroundStyle(.secondary)
                        Reveal(url: app.id)
                    }
                }
            }
        }
    }
}
