import SwiftUI
import AppKit
import EffiCore

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApplication.shared.setActivationPolicy(.regular)
        NSApplication.shared.activate(ignoringOtherApps: true)
    }
}

@main
struct EffiApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    @StateObject private var model = EffiModel()

    var body: some Scene {
        Window("Effi", id: "dashboard") {
            Dashboard()
                .environmentObject(model)
                .frame(minWidth: 925, minHeight: 630)
                .onAppear { model.start() }
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1050, height: 728)
        .commands {
            CommandGroup(replacing: .appSettings) {
                Button("Effi 설정…") { model.screen = .settings }
                    .keyboardShortcut(",", modifiers: .command)
            }
            CommandGroup(after: .toolbar) {
                Button("새로고침", action: model.refresh).keyboardShortcut("r").disabled(model.busy != nil)
            }
        }
        MenuBarExtra("Effi", systemImage: "square.stack.3d.up.fill") {
            MenuContent().environmentObject(model)
        }
    }
}

struct MenuContent: View {
    @EnvironmentObject var model: EffiModel
    @Environment(\.openWindow) var openWindow
    var body: some View {
        Text(model.preferences.paused ? "자동 작업 일시 정지됨" : "유휴 앱 \(model.idleApps.count)개 · 문서 \(model.idleDocs.count)개")
        Button("Effi 열기") {
            openWindow(id: "dashboard")
            NSApp.activate(ignoringOtherApps: true)
        }
        Button(model.preferences.paused ? "자동 작업 재개" : "자동 작업 일시 정지") {
            model.preferences.paused.toggle()
        }
        Button("새로고침", action: model.refresh).disabled(model.busy != nil)
        Divider()
        Button("Effi 종료") { NSApp.terminate(nil) }.keyboardShortcut("q")
    }
}

extension Color {
    static let ocean = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            ? NSColor(srgbRed: 0.39, green: 0.75, blue: 1, alpha: 1)
            : NSColor(srgbRed: 0.09, green: 0.38, blue: 0.84, alpha: 1)
    })
    static let aquaGreen = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            ? NSColor(srgbRed: 0.31, green: 0.88, blue: 0.75, alpha: 1)
            : NSColor(srgbRed: 0.01, green: 0.52, blue: 0.45, alpha: 1)
    })
    static let surface = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            ? NSColor(srgbRed: 0.147, green: 0.154, blue: 0.18, alpha: 1) : .white
    })
    static let canvas = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            ? NSColor(srgbRed: 0.1, green: 0.11, blue: 0.135, alpha: 1)
            : NSColor(srgbRed: 0.967, green: 0.974, blue: 0.985, alpha: 1)
    })
}

struct Dashboard: View {
    @EnvironmentObject var model: EffiModel
    var body: some View {
        HStack(spacing: 0) {
            Sidebar().frame(width: 195)
            Divider()
            VStack(spacing: 0) {
                HStack {
                    Text(model.screen == .home ? "Mac 현황" : model.screen.rawValue)
                        .font(.system(size: 25, weight: .bold))
                    Spacer()
                    if let busy = model.busy {
                        ProgressView().controlSize(.small)
                        Text(busy).foregroundStyle(.secondary)
                    } else if let checked = model.checkedAt {
                        Text("마지막 점검 " + checked.formatted(date: .omitted, time: .shortened))
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    Button(action: model.refresh) { Image(systemName: "arrow.clockwise") }
                        .buttonStyle(.bordered).disabled(model.busy != nil)
                        .help("새로고침 (⌘R)").accessibilityLabel("새로고침")
                }
                .padding(.horizontal, 29).padding(.top, 16).padding(.bottom, 19)
                if model.preferences.paused {
                    HStack {
                        Image(systemName: "pause.circle.fill")
                        Text("자동 작업이 일시 정지되었습니다. 수동 작업은 계속 사용할 수 있습니다.")
                        Spacer()
                        Button("재개") { model.preferences.paused = false }
                    }
                    .font(.callout).padding(12).background(.orange.opacity(0.11), in: RoundedRectangle(cornerRadius: 10))
                    .padding(.horizontal, 29).padding(.bottom, 15)
                }
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        switch model.screen {
                        case .home: HomeView()
                        case .apps: AppsView()
                        case .sort: SortView()
                        case .space: SpaceView()
                        case .history: HistoryView()
                        case .settings: SettingsView()
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 29).padding(.top, 1).padding(.bottom, 30)
                    .disabled(model.busy != nil)
                }.id(model.screen)
                if let event = model.feedback, model.screen != .history && model.screen != .home {
                    HStack(spacing: 10) {
                        Image(systemName: event.warning ? "exclamationmark.triangle" : "checkmark.circle")
                            .foregroundStyle(event.warning ? Color.orange : Color.aquaGreen)
                        Text(event.title).fontWeight(.medium)
                        Text(event.detail).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                        Spacer()
                        Button("기록 보기") { model.screen = .history }.buttonStyle(.borderless)
                    }
                    .font(.callout).padding(.horizontal, 29).padding(.vertical, 12)
                    .background(.regularMaterial)
                }
            }
            .background(Color.canvas.ignoresSafeArea())
        }
        .tint(.ocean)
        .alert(item: $model.notice) { notice in
            Alert(title: Text(notice.title), message: Text(notice.text), dismissButton: .default(Text("확인")))
        }
    }
}

private struct Sidebar: View {
    @EnvironmentObject var model: EffiModel

    private func link(_ screen: Screen) -> some View {
        let selected = model.screen == screen
        return Button {
            model.screen = screen
        } label: {
            HStack(spacing: 12) {
                Image(systemName: screen.icon).font(.system(size: 15, weight: .medium))
                    .frame(width: 20)
                Text(screen.rawValue).font(.system(size: 14, weight: selected ? .semibold : .regular))
                Spacer()
            }
            .padding(.horizontal, 13).frame(height: 38)
            .foregroundStyle(selected ? Color.ocean : Color.primary.opacity(0.82))
            .background(selected ? Color.ocean.opacity(0.115) : Color.clear, in: RoundedRectangle(cornerRadius: 10))
            .contentShape(Rectangle())
        }.buttonStyle(.plain)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 7) {
                Image(nsImage: NSApplication.shared.applicationIconImage).resizable().frame(width: 39, height: 39)
                Text("Effi").font(.system(size: 25, weight: .bold, design: .rounded))
            }.padding(.leading, 5).padding(.bottom, 24)
            link(.home)
            link(.apps)
            link(.sort)
            link(.space)
            Divider().padding(.vertical, 11).padding(.horizontal, 9)
            link(.history)
            link(.settings)
            Spacer()
            HStack {
                Circle().fill(model.preferences.paused ? .orange : Color.aquaGreen).frame(width: 7, height: 7)
                Text(model.preferences.paused ? "자동 작업 일시 정지" : "상태 확인 중").font(.callout.weight(.medium))
                Spacer()
                Button { model.preferences.paused.toggle() } label: {
                    Image(systemName: model.preferences.paused ? "play.circle" : "pause.circle")
                        .font(.system(size: 18))
                }
                .buttonStyle(.borderless).help(model.preferences.paused ? "자동 작업 재개" : "자동 작업 일시 정지")
            }.padding(.horizontal, 10).padding(.bottom, 7)
            Text("창을 닫아도 메뉴 막대에서\n계속 실행됩니다.")
                .font(.caption).foregroundStyle(.secondary).lineSpacing(3).padding(.horizontal, 10)
        }
        .padding(.horizontal, 14).padding(.top, 19).padding(.bottom, 24)
        .background(.regularMaterial)
    }
}

struct Panel<Content: View>: View {
    var inset: CGFloat = 20
    @ViewBuilder var content: () -> Content
    var body: some View {
        VStack(alignment: .leading, spacing: 14, content: content)
            .padding(inset).frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.surface, in: RoundedRectangle(cornerRadius: 15))
            .overlay(RoundedRectangle(cornerRadius: 15).stroke(Color.primary.opacity(0.075), lineWidth: 1))
    }
}

struct Symbol: View {
    let icon: String
    var color = Color.ocean
    var body: some View {
        Image(systemName: icon).font(.system(size: 15, weight: .semibold)).foregroundStyle(color)
            .frame(width: 34, height: 34).background(color.opacity(0.105), in: RoundedRectangle(cornerRadius: 10))
            .accessibilityHidden(true)
    }
}

struct Head: View {
    let title: String
    var body: some View { Text(title).font(.system(size: 16, weight: .semibold)) }
}

struct Note: View {
    let text: String
    var body: some View {
        Text(text).font(.callout).foregroundStyle(.secondary).lineSpacing(3).fixedSize(horizontal: false, vertical: true)
    }
}

struct Badge: View {
    let title: String
    var color = Color.ocean
    var body: some View {
        Text(title).font(.caption.weight(.medium)).foregroundStyle(color).padding(.horizontal, 8)
            .padding(.vertical, 4).background(color.opacity(0.10), in: Capsule()).fixedSize()
    }
}

struct Empty: View {
    let icon: String
    let title: String
    let hint: String

    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: icon).font(.system(size: 24, weight: .light)).foregroundStyle(.secondary)
                .padding(.bottom, 3)
            Text(title).fontWeight(.medium)
            Note(text: hint).multilineTextAlignment(.center)
        }.frame(maxWidth: .infinity).padding(.vertical, 20)
    }
}

struct Reveal: View {
    let url: URL
    var body: some View {
        Button { NSWorkspace.shared.activateFileViewerSelecting([url]) } label: {
            Image(systemName: "magnifyingglass").frame(width: 18, height: 18)
        }.buttonStyle(.borderless).help("Finder에서 보기").accessibilityLabel("Finder에서 보기")
    }
}
