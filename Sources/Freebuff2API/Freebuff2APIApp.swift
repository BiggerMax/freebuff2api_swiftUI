import SwiftUI
import AppKit

final class AppDelegate: NSObject, NSApplicationDelegate {
    weak var model: AppModel?

    private var cleanupTask: Task<Void, Never>?

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // The local server owns the account sessions; without it there is nothing to release.
        guard let model, model.isServerRunning else { return .terminateNow }
        cleanupTask = Task { @MainActor in
            // Release sessions, but never wait longer than 4 seconds so a slow or
            // unreachable upstream cannot block quitting for the full request timeout.
            await withTaskGroup(of: Void.self) { group in
                group.addTask { await model.releaseSessionsOnExit() }
                group.addTask { try? await Task.sleep(for: .seconds(4)) }
                await group.next()
                group.cancelAll()
            }
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}

@main
struct Freebuff2APIApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var model: AppModel

    init() {
        let model = AppModel()
        _model = State(initialValue: model)
        appDelegate.model = model
    }

    var body: some Scene {
        WindowGroup("Freebuff2API", id: "main") {
            ContentView()
                .environment(model)
                .frame(minWidth: 980, minHeight: 640)
                .task { model.startServer() }
        }
        .defaultSize(width: 1080, height: 720)
        .windowResizability(.contentMinSize)
        .commands {
            CommandGroup(after: .appInfo) {
                Button("启动本地服务") { model.startServer() }
                    .keyboardShortcut("r", modifiers: [.command, .option])
                Button("停止本地服务") { model.stopServer() }
                    .disabled(!model.isServerRunning)
            }
        }

        MenuBarExtra {
            MenuBarUsageView()
                .environment(model)
        } label: {
            // 菜单栏标签：当前模型名 + 实时速度（不显示图标）。
            Text(model.menuBarStatusText)
                .font(.system(size: 11, weight: .medium, design: .rounded))
                .monospacedDigit()
        }
        .menuBarExtraStyle(.window)
    }
}
