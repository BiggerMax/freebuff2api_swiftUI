import SwiftUI
import FreebuffCore

struct ContentView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        NavigationSplitView {
            SidebarView()
                .navigationSplitViewColumnWidth(min: 238, ideal: 258, max: 290)
        } detail: {
            Group {
                switch model.route {
                case .usage: AccountUsageView()
                case .guide: APIGuideView()
                case .models: ModelsView()
                case .accounts: AccountsView()
                case .settings: SettingsView()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(AppPalette.page)
        }
        .background(AppPalette.page)
    }
}

private struct SidebarView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 12) {
                IconBadge(systemName: "sparkles", tint: AppPalette.violet, size: 42)
                VStack(alignment: .leading, spacing: 2) {
                    Text("freebuff2api")
                        .font(.headline.weight(.bold))
                    Text("Native macOS client")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 4)
            .padding(.top, 6)

            ServerStatusView()

            VStack(alignment: .leading, spacing: 8) {
                Text("工作区")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .textCase(.uppercase)
                    .padding(.horizontal, 10)

                List(selection: Binding(
                    get: { model.route },
                    set: { model.route = $0 }
                )) {
                    Label("用量查询", systemImage: "chart.bar.fill")
                        .tag(AppModel.Route.usage)
                    Label("API 接入", systemImage: "link")
                        .tag(AppModel.Route.guide)
                    Label("模型", systemImage: "square.stack.3d.up.fill")
                        .tag(AppModel.Route.models)
                    Label("账号", systemImage: "person.2.fill")
                        .tag(AppModel.Route.accounts)
                    Label("设置", systemImage: "slider.horizontal.3")
                        .tag(AppModel.Route.settings)
                }
                .listStyle(.sidebar)
                .scrollContentBackground(.hidden)
            }

            Spacer(minLength: 0)

            HStack(spacing: 8) {
                Image(systemName: "cpu")
                    .foregroundStyle(AppPalette.violet)
                Text("SwiftUI · macOS 26+")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 10)
            .padding(.bottom, 4)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(.regularMaterial)
    }
}

private struct ServerStatusView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            HStack {
                HStack(spacing: 8) {
                    Circle()
                        .fill(model.isServerRunning ? AppPalette.mint : Color.secondary)
                        .frame(width: 9, height: 9)
                        .shadow(color: model.isServerRunning ? AppPalette.mint.opacity(0.6) : .clear, radius: 5)
                    Text(model.isServerRunning ? "本地服务运行中" : model.serverState.title)
                        .font(.subheadline.weight(.semibold))
                }
                Spacer()
                StatusPill(
                    title: model.isServerRunning ? "ONLINE" : "OFFLINE",
                    color: model.isServerRunning ? AppPalette.mint : .secondary,
                    icon: model.isServerRunning ? "checkmark" : "minus"
                )
            }

            HStack(spacing: 7) {
                Image(systemName: "network")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text("127.0.0.1:8877")
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
            }

            Button {
                model.isServerRunning ? model.stopServer() : model.startServer()
            } label: {
                Label(model.isServerRunning ? "停止服务" : "启动服务", systemImage: model.isServerRunning ? "stop.fill" : "play.fill")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .tint(model.isServerRunning ? .secondary : AppPalette.violet)
            .controlSize(.small)
        }
        .softCard(padding: 14)
    }
}

/// The status-bar popover (left-click on the menu-bar icon): live per-account
/// usage plus service controls, refreshed every few seconds while open.
struct MenuBarUsageView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow

    private var todayRequests: Int64 {
        model.accountUsage.reduce(0) { $0 + $1.requestCount }
    }

    private var todayBytes: Int64 {
        model.accountUsage.reduce(0) { $0 + $1.totalBytes }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Image(systemName: "bolt.horizontal.circle.fill")
                    .font(.system(size: 20))
                    .foregroundStyle(model.isServerRunning ? AppPalette.mint : .secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text("freebuff2api")
                        .font(.subheadline.weight(.bold))
                    Text(model.isServerRunning ? "本地服务运行中 · 127.0.0.1:8877" : "本地服务已停止")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    model.isServerRunning ? model.stopServer() : model.startServer()
                } label: {
                    Label(model.isServerRunning ? "停止" : "启动", systemImage: model.isServerRunning ? "stop.fill" : "play.fill")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }

            Divider()

            HStack(spacing: 10) {
                MenuMetric(value: "\(model.accountStatus.total)", title: "账号")
                MenuMetric(value: "\(model.accountStatus.available)", title: "可用")
                MenuMetric(value: "\(model.accountStatus.coolingDown)", title: "冷却")
                MenuMetric(value: "\(todayRequests)", title: "今日请求")
                MenuMetric(value: AccountUsageView.formattedBytes(todayBytes), title: "今日流量")
            }

            Divider()

            if model.accountUsage.isEmpty {
                Text(model.tokens.isEmpty ? "尚未配置账号" : "今日暂无请求")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 6)
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(model.accountUsage) { entry in
                        HStack(spacing: 8) {
                            Text(entry.maskedToken)
                                .font(.caption.monospaced())
                            if let sessionModel = entry.model {
                                Text(sessionModel)
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer()
                            Text("\(entry.requestCount) 次 · \(AccountUsageView.formattedBytes(entry.totalBytes))")
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                            if entry.isCooling {
                                Image(systemName: "hourglass")
                                    .font(.caption2)
                                    .foregroundStyle(AppPalette.warm)
                            }
                        }
                    }
                }
            }

            Divider()

            HStack {
                Button("打开主窗口") {
                    // Close the menu-bar extra panel first, otherwise it keeps
                    // floating above the main window. The panel sits above
                    // .normal level (statusBar/popUpMenu), so close every
                    // visible window above .normal.
                    for window in NSApp.windows where window.isVisible && window.level > .normal {
                        window.orderOut(nil)
                    }
                    // openWindow re-creates a closed window and brings an
                    // existing one to the front; activate makes the app itself
                    // the active application so the window ends up on top.
                    openWindow(id: "main")
                    NSApp.activate(ignoringOtherApps: true)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                Spacer()
                Button("退出") { NSApp.terminate(nil) }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
        }
        .padding(16)
        .frame(width: 390)
        .task {
            await model.refreshAccountsNow()
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(3))
                await model.refreshAccountsNow()
            }
        }
    }
}

private struct MenuMetric: View {
    let value: String
    let title: String

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(value)
                .font(.subheadline.monospaced().weight(.semibold))
            Text(title)
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
