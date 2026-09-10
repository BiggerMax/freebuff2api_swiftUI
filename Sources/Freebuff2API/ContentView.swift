import SwiftUI
import FreebuffCore

struct ContentView: View {
    @Environment(AppModel.self) private var model
    @State private var noticeVisible = false
    @State private var noticeDismissTask: Task<Void, Never>?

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
                case .egress: EgressView()
                case .settings: SettingsView()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(LiquidBackground())
        }
        .background(AppPalette.page)
        .overlay(alignment: .top) {
            if noticeVisible, !model.notice.isEmpty {
                HStack(spacing: 10) {
                    Image(systemName: noticeIcon)
                        .foregroundStyle(noticeColor)
                    Text(model.notice)
                        .font(.caption)
                        .textSelection(.enabled)
                        .lineLimit(3)
                    Spacer()
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(noticeColor.opacity(0.3), lineWidth: 1)
                }
                .padding(.horizontal, 24)
                .padding(.top, 12)
                .shadow(color: noticeColor.opacity(0.15), radius: 12, y: 4)
                .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(.spring(duration: 0.3), value: noticeVisible)
        .onChange(of: model.noticeVersion) { _, _ in
            guard !model.notice.isEmpty else { return }
            noticeDismissTask?.cancel()
            withAnimation { noticeVisible = true }
            // 失败提示多停留 2 秒，给用户留出阅读时间。
            let duration: Duration = model.noticeTone == .error ? .seconds(6) : .seconds(4)
            noticeDismissTask = Task {
                try? await Task.sleep(for: duration)
                guard !Task.isCancelled else { return }
                await MainActor.run { withAnimation { noticeVisible = false } }
            }
        }
        // 主窗口可见期间持有共享轮询（与菜单栏按引用计数协作，见 AppModel）。
        .onAppear { model.startPolling() }
        .onDisappear { model.stopPolling() }
    }

    /// 横幅图标按提示语义切换：成功对勾 / 失败三角 / 信息感叹。
    private var noticeIcon: String {
        switch model.noticeTone {
        case .success: "checkmark.circle.fill"
        case .error: "exclamationmark.triangle.fill"
        case .info: "info.circle.fill"
        }
    }

    /// 横幅配色：成功薄荷绿 / 失败红色 / 信息紫色。
    private var noticeColor: Color {
        switch model.noticeTone {
        case .success: AppPalette.mint
        case .error: .red
        case .info: AppPalette.violet
        }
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

            SidebarServiceView()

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
                    Label("出口自检", systemImage: "network.badge.shield.half.filled")
                        .tag(AppModel.Route.egress)
                    Label("设置", systemImage: "slider.horizontal.3")
                        .tag(AppModel.Route.settings)
                }
                .listStyle(.sidebar)
                .scrollContentBackground(.hidden)            }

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
        .background(LiquidBackground())
    }
}

/// 侧边栏服务卡片：运行状态、连接信息（Base URL / API Key / 模型）与
/// 启停按钮合并在一张卡里，每项连接信息可单独复制。
private struct SidebarServiceView: View {
    @Environment(AppModel.self) private var model

    private var baseURL: String { "http://127.0.0.1:8877/v1" }
    private var apiKey: String { model.apiKey.isEmpty ? "freebuff-default-key" : model.apiKey }

    var body: some View {
        @Bindable var model = model
        return VStack(alignment: .leading, spacing: 13) {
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

            VStack(alignment: .leading, spacing: 10) {
                SidebarInfoRow(label: "Base URL", value: baseURL)
                SidebarInfoRow(label: "API Key", value: apiKey, masked: true)
                Divider().opacity(0.45)
                HStack(spacing: 8) {
                    Text("模型")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Picker("模型", selection: $model.selectedModel) {
                        ForEach(ModelCatalog.sortedByGroup()) { item in
                            Text(item.pickerLabel).tag(item.id)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .frame(maxWidth: .infinity)
                    // 手动同步 freebuff CLI 的 Unlimited / Premium 模型分组。
                    Button {
                        model.refreshModelCatalog()
                    } label: {
                        if case .refreshing = model.modelCatalogState {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Image(systemName: "arrow.triangle.2.circlepath")
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(model.modelCatalogState == .refreshing)
                    .help("同步 freebuff CLI 的 Unlimited / Premium 模型分组")
                }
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

/// 侧边栏连接信息单行：标签在上、值在下（窄列排版），值可选中并单独复制。
private struct SidebarInfoRow: View {
    let label: String
    let value: String
    var masked = false

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(label)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Spacer()
                CopyButton(value: value, title: "复制 \(label)")
            }
            Text(masked ? String(repeating: "•", count: min(value.count, 14)) : value)
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
        }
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
        .background(LiquidBackground())
        // 弹层可见期间持有共享轮询；启动瞬间轮询 Task 会先刷一轮账号数据。
        .onAppear { model.startPolling() }
        .onDisappear { model.stopPolling() }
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
