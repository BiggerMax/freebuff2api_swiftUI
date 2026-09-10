import SwiftUI
import AppKit
import CoreImage
import CoreImage.CIFilterBuiltins
import FreebuffCore

struct AccountUsageView: View {
    @Environment(AppModel.self) private var model

    private var todayRequests: Int64 {
        model.accountUsage.reduce(0) { $0 + $1.requestCount }
    }

    private var todayBytes: Int64 {
        model.accountUsage.reduce(0) { $0 + $1.totalBytes }
    }

    var body: some View {
        VStack(spacing: 0) {
            PageHeader(icon: "chart.bar.fill", title: "用量查询", subtitle: "各配置账号今日请求量、流量与实时状态", tint: AppPalette.mint) {
                StatusPill(
                    title: model.isServerRunning ? "LOCAL API READY" : "START SERVICE",
                    color: model.isServerRunning ? AppPalette.mint : AppPalette.warm,
                    icon: model.isServerRunning ? "checkmark" : "bolt"
                )
            }
            .padding(.horizontal, 28)
            .padding(.top, 20)
            .padding(.bottom, 8)

            Divider().opacity(0.45)

            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    HStack(spacing: 14) {
                        SummaryTile(title: "账号总数", value: "\(model.accountStatus.total)", icon: "person.2.fill", tint: AppPalette.blue)
                        SummaryTile(title: "可用", value: "\(model.accountStatus.available)", icon: "checkmark.circle.fill", tint: AppPalette.mint)
                        SummaryTile(title: "冷却中", value: "\(model.accountStatus.coolingDown)", icon: "hourglass", tint: AppPalette.warm)
                        SummaryTile(title: "今日请求", value: "\(todayRequests)", icon: "number", tint: AppPalette.violet)
                        SummaryTile(title: "今日流量", value: Self.formattedBytes(todayBytes), icon: "speedometer", tint: AppPalette.blue)
                    }

                    if model.accountUsage.isEmpty {
                        VStack(spacing: 10) {
                            Image(systemName: "chart.bar.xaxis")
                                .font(.system(size: 34))
                                .foregroundStyle(.tertiary)
                            Text("还没有配置账号")
                                .font(.headline)
                            Text("在「设置」页添加 Freebuff authToken 并启动服务后，这里会展示每个账号的用量与状态。")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 60)
                    } else {
                        TimelineView(.periodic(from: .now, by: 5)) { context in
                            VStack(alignment: .leading, spacing: 10) {
                                ForEach(model.accountUsage) { entry in
                                    AccountUsageRow(
                                        entry: entry,
                                        now: context.date,
                                        quota: model.premiumQuotas.first(where: { $0.maskedToken == entry.maskedToken })
                                    )
                                }
                            }
                            .glassContainer()
                        }
                    }
                }
                .padding(28)
                .frame(maxWidth: 860)
                .frame(maxWidth: .infinity, alignment: .center)
            }
        }
        .background(LiquidBackground())
        .task { await model.refreshAccountsNow() }
    }

    static func formattedBytes(_ bytes: Int64) -> String {
        let value = Double(bytes)
        switch value {
        case ..<1024: return "\(Int(value)) B"
        case ..<(1024 * 1024): return String(format: "%.1f KB", value / 1024)
        case ..<(1024 * 1024 * 1024): return String(format: "%.1f MB", value / (1024 * 1024))
        default: return String(format: "%.2f GB", value / (1024 * 1024 * 1024))
        }
    }
}

private struct SummaryTile: View {
    let title: String
    let value: String
    let icon: String
    let tint: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(title, systemImage: icon)
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.system(size: 21, weight: .bold, design: .rounded))
                .contentTransition(.numericText())
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .glassHighlight(corner: 14)
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(.primary.opacity(0.06), lineWidth: 1)
        }
    }
}

private struct AccountUsageRow: View {
    let entry: AccountUsageEntry
    let now: Date
    let quota: FreebuffCore.PremiumQuota?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName: "person.crop.circle.fill")
                    .font(.system(size: 15))
                    .foregroundStyle(AppPalette.blue)
                    .frame(width: 22)
                Text(entry.maskedToken)
                    .font(.caption.monospaced())
                    .textSelection(.enabled)
                Spacer()
                if entry.isCooling {
                    Label(entry.coolsUntil.map { "冷却剩余 \(Self.formattedRemaining($0.timeIntervalSince(now)))" } ?? "冷却中", systemImage: "hourglass")
                        .font(.caption2)
                        .foregroundStyle(AppPalette.warm)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(AppPalette.warm.opacity(0.12), in: Capsule())
                } else {
                    Label("可用", systemImage: "checkmark.circle.fill")
                        .font(.caption2)
                        .foregroundStyle(AppPalette.mint)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(AppPalette.mint.opacity(0.12), in: Capsule())
                }
            }

            // 新计费（2026-09 起）：Freebucks 钱包（余额 / 每日池余量 / 计划）。
            // 未观测到 freebucks（旧服务端或未进入 rollout）时不渲染。
            if entry.freebucksBalance != nil || entry.freebucksDailyRemaining != nil {
                HStack(spacing: 8) {
                    Image(systemName: "dollarsign.circle.fill")
                        .font(.caption2)
                        .foregroundStyle(AppPalette.mint)
                    Text(freebucksText)
                        .font(.caption2.monospaced())
                        .textSelection(.enabled)
                    Spacer()
                    if let planId = entry.planId {
                        Text(planId)
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                }
            }

            HStack(spacing: 18) {
                MetricChip(title: "请求", value: "\(entry.requestCount)", icon: "number")
                MetricChip(title: "上行", value: AccountUsageView.formattedBytes(entry.bytesIn), icon: "arrow.up")
                MetricChip(title: "下行", value: AccountUsageView.formattedBytes(entry.bytesOut), icon: "arrow.down")
                MetricChip(title: "合计", value: AccountUsageView.formattedBytes(entry.totalBytes), icon: "arrow.up.arrow.down")
                Spacer()
                if let model = entry.model {
                    VStack(alignment: .trailing, spacing: 2) {
                        Label(model, systemImage: "bolt.fill")
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                        if let expiresAt = entry.expiresAt {
                            let remaining = expiresAt.timeIntervalSince(now)
                            Text(remaining > 0 ? "剩余 \(Self.formattedRemaining(remaining))" : "已过期")
                                .font(.caption2.monospaced())
                                .foregroundStyle(remaining > 0 ? Color.secondary : AppPalette.warm)
                        }
                    }
                } else {
                    Text("无活跃 session")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }

            if let lastUsed = entry.lastUsedAt {
                Text("最近使用 \(Self.formattedAgo(Date().timeIntervalSince(lastUsed))) 前")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }

            if let quota {
                PremiumQuotaChip(quota: quota)
            }
        }
        .padding(14)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .glassHighlight(corner: 14)
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(.primary.opacity(0.06), lineWidth: 1)
        }
    }

    /// Freebucks 单行文案（余额为“每日池 + 钱包”的合计口径，对齐服务端 balance）。
    private var freebucksText: String {
        var parts: [String] = []
        if let balance = entry.freebucksBalance { parts.append("Freebucks \(trimmedFreebucks(balance))") }
        if let daily = entry.freebucksDailyRemaining { parts.append("今日池 \(trimmedFreebucks(daily))") }
        return parts.joined(separator: " · ")
    }

    private static func formattedRemaining(_ interval: TimeInterval) -> String {
        let seconds = max(0, Int(interval))
        let minutes = seconds / 60
        let hours = minutes / 60
        if hours > 0 { return String(format: "%d:%02d:%02d", hours, minutes % 60, seconds % 60) }
        return String(format: "%02d:%02d", minutes % 60, seconds % 60)
    }

    private static func formattedAgo(_ interval: TimeInterval) -> String {
        let seconds = max(0, Int(interval))
        if seconds < 60 { return "\(seconds)秒" }
        if seconds < 3600 { return "\(seconds / 60)分钟" }
        return "\(seconds / 3600)小时"
    }
}

private struct MetricChip: View {
    let title: String
    let value: String
    let icon: String

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Label(title, systemImage: icon)
                .font(.caption2)
                .foregroundStyle(.tertiary)
            Text(value)
                .font(.subheadline.monospaced().weight(.semibold))
        }
    }
}

/// Premium 额度展示：解析成功显示剩余/已用，未解析时显示原始 JSON 供确认。
private struct PremiumQuotaChip: View {
    let quota: FreebuffCore.PremiumQuota

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "creditcard.fill")
                .font(.caption2)
                .foregroundStyle(AppPalette.violet)
            if quota.premiumRemaining != nil || quota.premiumUsed != nil || quota.premiumLimit != nil {
                Text(quotaText)
                    .font(.caption2.monospaced())
                    .textSelection(.enabled)
            } else if let raw = quota.rawJSON {
                Text("额度字段待确认: \(raw)")
                    .font(.caption2.monospaced())
                    .lineLimit(2)
                    .truncationMode(.tail)
                    .textSelection(.enabled)
                    .foregroundStyle(.tertiary)
            } else {
                Text("额度未知 (HTTP \(quota.statusCode))")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
            Spacer()
            Text("HTTP \(quota.statusCode)")
                .font(.caption2)
                .foregroundStyle(quota.statusCode == 200 ? Color.secondary : AppPalette.warm)
        }
    }

    private var quotaText: String {
        let r = quota.premiumRemaining
        let u = quota.premiumUsed
        let l = quota.premiumLimit
        if let r, let u, let l { return "Premium 剩余 \(r) / \(l)（已用 \(u)）" }
        if let r, let l { return "Premium 剩余 \(r) / \(l)" }
        if let u, let l { return "Premium 已用 \(u) / \(l)" }
        if let r { return "Premium 剩余 \(r)" }
        if let u { return "Premium 已用 \(u)" }
        return "Premium 额度未知"
    }
}

struct APIGuideView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                PageHeader(icon: "link", title: "API 接入指南", subtitle: "连接信息见侧边栏；以下为各客户端一键配置", tint: AppPalette.blue)

                if model.apiKeyWasAutoRotated {
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(AppPalette.warm)
                        Text("检测到旧 Key 与 Freebuff authToken 相同，已自动更换为新的随机 Key。请用侧边栏“复制接入信息”复制新连接信息，并更新所有客户端的 API Key（旧 Key 现在会返回 401）。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                    }
                    .softCard(padding: 13)
                }

                GuideSection(number: "01", title: "一键配置 Claude Code / Codex / Pi", subtitle: "用 Tab 切换工具，每个工具可分别选择主模型与后台快速模型（Pi 仅主模型），自动写入 ~/.claude、~/.codex 与 ~/.pi 配置文件。") {
                    AgentConfigTabs()
                }
            }
            .padding(30)
            .frame(maxWidth: 900)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(LiquidBackground())
    }
}

private struct GuideSection<Content: View>: View {
    let number: String
    let title: String
    let subtitle: String
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 11) {
                Text(number)
                    .font(.caption.monospaced().weight(.bold))
                    .foregroundStyle(AppPalette.violet)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(AppPalette.violet.opacity(0.12), in: Capsule())
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).font(.headline.weight(.semibold))
                    Text(subtitle).font(.caption).foregroundStyle(.secondary)
                }
            }
            content()
        }
        .softCard()
    }
}

/// 一键配置区：用分段 Tab 在 Claude Code / Codex / Pi 之间切换，
/// 避免三个配置卡片同时堆叠展示，每次只聚焦一个工具。
private struct AgentConfigTabs: View {
    @Environment(AppModel.self) private var model

    private enum Agent: String, CaseIterable, Identifiable {
        case claudeCode = "Claude Code"
        case codex = "Codex"
        case pi = "Pi"
        var id: String { rawValue }
    }

    @State private var selected: Agent = .claudeCode

    var body: some View {
        @Bindable var model = model
        return VStack(alignment: .leading, spacing: 16) {
            Picker("Agent", selection: $selected) {
                ForEach(Agent.allCases) { agent in
                    Text(agent.rawValue).tag(agent)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(maxWidth: 360)

            switch selected {
            case .claudeCode:
                ToolConfigCard(
                    icon: "terminal.fill",
                    tint: AppPalette.warm,
                    toolName: "Claude Code",
                    configPath: "~/.claude/settings.json",
                    summary: "主模型写入 ANTHROPIC_MODEL，后台快速模型写入 ANTHROPIC_SMALL_FAST_MODEL（文件摘要、子代理等轻量任务）；重启终端后直接运行 claude。",
                    mainModel: $model.claudeModel,
                    smallFastModel: $model.claudeSmallFastModel,
                    snippet: model.claudeSettingsSnippet,
                    writeTitle: "一键写入",
                    writeAction: { model.configureClaudeCode() }
                )
            case .codex:
                ToolConfigCard(
                    icon: "chevron.left.forwardslash.chevron.right",
                    tint: AppPalette.violet,
                    toolName: "Codex",
                    configPath: "~/.codex/freebuff.config.toml",
                    summary: "写入 codex -p freebuff 叠加配置（含 provider，主配置不动）；base 内旧残留（profile 表/顶层裸键）同步清理。用 codex -p freebuff 启动。",
                    mainModel: $model.codexModel,
                    smallFastModel: $model.codexSmallFastModel,
                    snippet: "\(model.codexProfileSnippet)\n# base 内旧残留同步清理（不动其他配置）",
                    writeTitle: "一键写入",
                    writeAction: { model.configureCodex() }
                )
            case .pi:
                ToolConfigCard(
                    icon: "target",
                    tint: AppPalette.blue,
                    toolName: "Pi",
                    configPath: "~/.pi/agent/models.json · settings.json",
                    summary: "注册 Freebuff provider（OpenAI Chat Completions，API Key 直接写入 models.json），并把默认 provider 与主模型写入 settings.json；重启终端后直接运行 pi。",
                    mainModel: $model.piModel,
                    smallFastModel: nil,
                    snippet: "\(model.piModelsSnippet)\n\n# \(model.piSettingsPath)\n\(model.piSettingsSnippet)",
                    writeTitle: "一键写入",
                    writeAction: { model.configurePi() }
                )
            }
        }
    }
}

private struct CodeBlock: View {
    let title: String
    let code: String
    /// When set, the code area gets this fixed height and scrolls vertically
    /// (used for the generated config text so cards stay a stable size).
    var fixedHeight: CGFloat? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(title)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                CopyButton(value: code, title: "复制代码")
            }
            if let fixedHeight {
                ScrollView {
                    Text(code)
                        .font(.system(size: 13, design: .monospaced))
                        .foregroundStyle(.primary)
                        .lineSpacing(4)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(14)
                }
                .frame(height: fixedHeight)
                .background(codeBlockBackground)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            } else {
                ScrollView(.horizontal, showsIndicators: true) {
                    Text(code)
                        .font(.system(size: 13, design: .monospaced))
                        .foregroundStyle(.primary)
                        .lineSpacing(4)
                        .textSelection(.enabled)
                        .padding(14)
                }
                .background(codeBlockBackground)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
        }
    }

    /// A code-block backdrop that adapts to the current appearance: a soft
    /// glass layer that keeps code crisp over the translucent card.
    private var codeBlockBackground: some View {
        ZStack {
            Color(nsColor: .textBackgroundColor)
            Color(nsColor: .separatorColor).opacity(0.12)
        }
        .overlay {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(.primary.opacity(0.08), lineWidth: 1)
        }
    }
}

struct CopyButton: View {
    let value: String
    let title: String
    @State private var copied = false

    var body: some View {
        Button {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(value, forType: .string)
            copied = true
            Task {
                try? await Task.sleep(for: .seconds(1.4))
                copied = false
            }
        } label: {
            Label(copied ? "已复制" : "复制", systemImage: copied ? "checkmark" : "doc.on.doc")
                .font(.caption)
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .tint(copied ? AppPalette.mint : nil)
        .help(title)
    }
}

private struct ToolConfigCard: View {
    let icon: String
    let tint: Color
    let toolName: String
    let configPath: String
    let summary: String
    @Binding var mainModel: String
    /// 后台快速模型选择器；`nil` 时卡片只显示主模型（如 Pi 这类没有
    /// 独立快速模型概念的客户端）。
    let smallFastModel: Binding<String>?
    let snippet: String
    let writeTitle: String
    let writeAction: () -> String

    @State private var result: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                IconBadge(systemName: icon, tint: tint, size: 34)
                VStack(alignment: .leading, spacing: 2) {
                    Text(toolName)
                        .font(.subheadline.weight(.semibold))
                    Text(configPath)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                }
                Spacer()
                CopyButton(value: snippet, title: "复制配置")
                Button {
                    result = writeAction()
                } label: {
                    Label(writeTitle, systemImage: "wand.and.stars")
                }
                .buttonStyle(.borderedProminent)
                .tint(tint)
            }
            HStack(alignment: .bottom, spacing: 20) {
                ModelPickerField(
                    label: "主模型（交互 / 主任务）",
                    selection: $mainModel,
                    tint: tint
                )
                if let smallFastModel {
                    ModelPickerField(
                        label: "后台快速模型（轻量任务）",
                        selection: smallFastModel,
                        tint: tint
                    )
                }
                Spacer(minLength: 0)
            }
            Text(summary)
                .font(.caption)
                .foregroundStyle(.secondary)
            CodeBlock(title: "生成内容（自动合并原有配置）", code: snippet, fixedHeight: 240)
            if let result {
                Label(result, systemImage: "checkmark.circle.fill")
                    .font(.caption)
                    .foregroundStyle(AppPalette.mint)
                    .textSelection(.enabled)
            }
        }
        .softCard(padding: 13)
    }
}

/// A compact label + model picker pair used by the one-click tool config cards.
private struct ModelPickerField: View {
    let label: String
    @Binding var selection: String
    let tint: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label)
                .font(.caption2)
                .foregroundStyle(.secondary)
            Picker(label, selection: $selection) {
                ForEach(ModelCatalog.sortedByGroup()) { item in
                    Text(item.pickerLabel).tag(item.id)
                }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .frame(maxWidth: 300)
            .tint(tint)
        }
    }
}

struct ModelsView: View {
    @Environment(AppModel.self) private var model

    private var lastRefreshText: String {
        guard case .success(let date) = model.modelCatalogState else { return "—" }
        return Self.timeFormatter.string(from: date)
    }

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm"
        return formatter
    }()

    /// 按权限档位（unlimited / premium）分组，unlimited 在前，组内保持
    /// `sortedByGroup()` 的稳定顺序；空组不展示。
    private static func groupedByPermission() -> [(group: String, models: [ModelDescriptor])] {
        let sorted = ModelCatalog.sortedByGroup()
        return [
            ("unlimited", sorted.filter { $0.group == "unlimited" }),
            ("premium", sorted.filter { $0.group == "premium" }),
        ].filter { !$0.models.isEmpty }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                PageHeader(icon: "square.stack.3d.up.fill", title: "模型中心", subtitle: "选择适合当前任务的 Freebuff 模型", tint: AppPalette.blue) {
                    Button {
                        model.refreshModelCatalog()
                    } label: {
                        if case .refreshing = model.modelCatalogState {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Label("刷新目录", systemImage: "arrow.triangle.2.circlepath")
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(model.modelCatalogState == .refreshing)
                    .help("从 Freebuff 官方源同步 freebuff CLI 的 Unlimited / Premium 模型分组")
                }

                HStack(spacing: 12) {
                    OverviewMetric(icon: "square.stack.3d.up.fill", value: "\(ModelCatalog.local.count)", title: "可用模型", tint: AppPalette.blue)
                    OverviewMetric(
                        icon: "bolt.fill",
                        value: Self.isRefreshed ? "已刷新" : "内置基线",
                        title: "目录来源",
                        tint: Self.isRefreshed ? AppPalette.mint : .secondary
                    )
                    OverviewMetric(icon: "clock.fill", value: lastRefreshText, title: "最近刷新", tint: AppPalette.violet)
                }

                FreebucksAccountsCard()

                PeakAvoidanceCard()

                if case .failed(let message) = model.modelCatalogState {
                    Label("刷新失败：\(message)", systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(AppPalette.warm)
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(AppPalette.warm.opacity(0.10), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                }

                // 模型卡片按 freebuff CLI 的权限分组（Unlimited / Premium）分块展示。
                ForEach(Self.groupedByPermission(), id: \.group) { section in
                    HStack(spacing: 8) {
                        PermissionBadge(
                            label: section.models.first?.groupLabel ?? section.group,
                            isPremium: section.group == "premium"
                        )
                        Text(section.group == "unlimited" ? "无限额度 · 不占用每日 Premium 池" : "占用每日 Premium 池额度")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text("\(section.models.count) 个模型")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                    LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 14) {
                        ForEach(section.models) { item in
                            ModelCard(model: item)
                        }
                    }
                    .glassContainer()
                }
            }
            .padding(30)
            .frame(maxWidth: 1000)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(LiquidBackground())
        .task {
            // 打开页面时若目录过期且退避到期则补一次拉取；持续维持由 AppModel
            // 的共享轮询按 catalogRefreshInterval 节流负责。失败回退内置基线。
            await model.pollModelCatalogIfDue()
        }
    }

    private static var isRefreshed: Bool {
        ModelCatalog.local.contains { $0.displayName != nil }
    }
}

private struct ModelCard: View {
    let model: ModelDescriptor
    @Environment(AppModel.self) private var app

    private var tint: Color {
        model.group == "premium" ? AppPalette.violet : AppPalette.mint
    }

    /// 该模型当前 Freebucks 会话单价（含高峰附加费）；未计价为 nil。
    private var freebucksPrice: Double? { app.freebucksPrice(for: model.id) }

    var body: some View {
        HStack(spacing: 13) {
            IconBadge(systemName: "cpu", tint: tint, size: 40)
            VStack(alignment: .leading, spacing: 5) {
                // 实际模型名称（官方 displayName，如 “DeepSeek V4 Flash 07/31”）
                // 优先展示；无动态名称时回退为模型 ID。
                Text(model.displayName ?? model.id)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                Text(model.displayName != nil ? model.id : model.agent)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                // 新计费：模型当前单价 + 按余额估算的可开次数。
                if let price = freebucksPrice {
                    HStack(spacing: 4) {
                        Image(systemName: "dollarsign.circle.fill")
                        Text("\(trimmedFreebucks(price)) Freebucks/次")
                        if let sessions = app.freebucksAffordableSessions(for: model.id) {
                            Text("· 可开 \(sessions) 次")
                        } else {
                            Text("· 不限")
                        }
                    }
                    .font(.caption2.monospaced())
                    .foregroundStyle(AppPalette.mint)
                    .lineLimit(1)
                } else if app.hasFreebucksData {
                    Text("免 Freebucks")
                        .font(.caption2.monospaced())
                        .foregroundStyle(.tertiary)
                }
            }
            Spacer()
            // 权限档位徽标（对齐 freebuff CLI 的 Unlimited / Premium 分组）。
            PermissionBadge(label: model.groupLabel, isPremium: model.group == "premium")
        }
        .softCard(padding: 13)
    }
}

/// 模型中心的「账户剩余 Freebucks」卡片：逐号列出各账号观测到的余额
/// （“每日池 + 钱包”合计口径，对齐服务端 balance）。未观测到 Freebucks
/// （旧计费 / 未进入灰度）时给出说明，不渲染逐号行。
private struct FreebucksAccountsCard: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Label("账户剩余 Freebucks", systemImage: "dollarsign.circle.fill")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                if app.hasFreebucksData {
                    Text("\(app.freebucksAccounts.count) 个账号")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }

            if app.freebucksAccounts.isEmpty {
                Text("当前账号未观测到 Freebucks（旧计费或未进入灰度），暂无法按会话计价。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(app.freebucksAccounts) { entry in
                    HStack(spacing: 12) {
                        Image(systemName: "person.crop.circle.fill")
                            .font(.caption)
                            .foregroundStyle(AppPalette.blue)
                        Text(entry.maskedToken)
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                        Spacer()
                        Text(Self.balanceText(entry))
                            .font(.caption2.monospaced())
                            .foregroundStyle(AppPalette.mint)
                            .textSelection(.enabled)
                        if let planId = entry.planId {
                            Text(planId)
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                        }
                    }
                }
            }
        }
        .softCard()
    }

    /// 单账号余额文案：“Freebucks 38 · 今日池 8”。
    private static func balanceText(_ entry: AccountUsageEntry) -> String {
        var parts: [String] = []
        if let balance = entry.freebucksBalance { parts.append("Freebucks \(trimmedFreebucks(balance))") }
        if let daily = entry.freebucksDailyRemaining { parts.append("今日池 \(trimmedFreebucks(daily))") }
        return parts.joined(separator: " · ")
    }
}

private struct OverviewMetric: View {
    let icon: String
    let value: String
    let title: String
    let tint: Color

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: icon)
                .foregroundStyle(tint)
            VStack(alignment: .leading, spacing: 2) {
                Text(value).font(.headline.weight(.bold))
                Text(title).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
        }
        .softCard(padding: 13)
    }
}

/// 「避开高峰」可见状态卡（模型中心 / 账号页共用）：
/// - 当前是否处于高峰窗口，何时结束（含倒计时）；
/// - 本次是否因避让更换了缺省模型（对比 effectiveDefault 与原始缺省）；
/// - 服务端权威避让名单（无观测数据时回退 DeepSeek 系）。
struct PeakAvoidanceCard: View {
    @Environment(AppModel.self) private var model

    private static let clockFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm"
        return formatter
    }()

    /// 共享轮询每 3s 刷新 peakStatus；尚未拿到快照时用开关本地构造。
    private var status: PeakStatus {
        model.peakStatus ?? PeakStatus(avoidPeakEnabled: model.avoidPeakModels)
    }

    /// 服务端实际生效的缺省模型（避让命中时会换成第一个非贵价行）。
    private var effectiveDefault: String { ModelCatalog.effectiveDefaultModel(peak: status) }

    /// 本次是否因避让把缺省从原始缺省行换开。
    private var swappedDefault: Bool { effectiveDefault != ModelCatalog.defaultModelID }

    var body: some View {
        @Bindable var model = model
        return TimelineView(.periodic(from: .now, by: 1)) { context in
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 10) {
                    Label("避开高峰贵窗口", systemImage: "sun.max.trianglebadge.exclamationmark")
                        .font(.subheadline.weight(.semibold))
                    Spacer()
                    StatusPill(
                        title: status.active ? "窗口中" : "窗口外",
                        color: status.active ? AppPalette.warm : .secondary,
                        icon: status.active ? "sun.max.fill" : "moon.stars.fill"
                    )
                    Toggle("避开高峰", isOn: $model.avoidPeakModels)
                        .toggleStyle(.switch)
                        .controlSize(.mini)
                        .labelsHidden()
                        .help(status.avoidPeakEnabled ? "避让已开启（设置页可关闭）" : "避让已关闭，点击开启")
                }

                if status.active, let ends = status.endsAt {
                    let remaining = max(0, Int(ends.timeIntervalSince(context.date).rounded(.up)))
                    Text("高峰窗口进行中，\(Self.clockFormatter.string(from: ends)) 结束（剩 \(Self.remainingText(remaining))）· UTC 10:00 收窗，北京周末全天非高峰。")
                        .font(.caption)
                        .foregroundStyle(status.avoidPeakEnabled ? AppPalette.warm : .secondary)
                } else {
                    Text("当前不在高峰窗口。窗口为工作日 00:00–10:00 UTC，期间贵价行按会话加收 peak 附加费。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Divider().opacity(0.45)

                HStack(spacing: 8) {
                    Text("本次缺省模型")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(effectiveDefault)
                        .font(.caption.monospaced().weight(.semibold))
                        .textSelection(.enabled)
                    if swappedDefault {
                        Label("已因避让更换（原 \(ModelCatalog.defaultModelID)）", systemImage: "arrow.triangle.2.circlepath")
                            .font(.caption2)
                            .foregroundStyle(AppPalette.warm)
                    } else {
                        Text(status.avoidPeakEnabled ? "未更换" : "避让已关闭，按原价使用")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                    Spacer()
                }

                Text("避让名单：\(status.observedPeakRows.isEmpty ? "DeepSeek 系（本地窗口回退）" : status.observedPeakRows.joined(separator: "、"))")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
        }
        .softCard()
    }

    private static func remainingText(_ seconds: Int) -> String {
        if seconds >= 3600 { return "\(seconds / 3600)小时\((seconds % 3600) / 60)分" }
        if seconds >= 60 { return "\(seconds / 60)分\(seconds % 60)秒" }
        return "\(seconds)秒"
    }
}

struct AccountsView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                PageHeader(
                    icon: "person.2.fill",
                    title: "账号池",
                    subtitle: "多个 authToken 自动轮换 · 凭据安全存储于 macOS Keychain",
                    tint: AppPalette.mint
                ) {
                    Button { model.refreshAccounts() } label: { Label("刷新状态", systemImage: "arrow.clockwise") }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    Button { model.refreshPremiumQuotas() } label: {
                        Label(model.isRefreshingQuotas ? "查额度中…" : "刷新额度", systemImage: "creditcard.fill")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(model.isRefreshingQuotas || model.tokens.isEmpty)
                    .help("逐号只读查询 premium 额度，不消耗额度")
                }

                HStack(spacing: 14) {
                    OverviewMetric(icon: "person.2.fill", value: "\(model.accountStatus.total)", title: "账号总数", tint: AppPalette.blue)
                    OverviewMetric(icon: "checkmark.circle.fill", value: "\(model.accountStatus.available)", title: "当前可用", tint: AppPalette.mint)
                    OverviewMetric(icon: "clock.fill", value: "\(model.accountStatus.coolingDown)", title: "冷却中", tint: AppPalette.warm)
                }

                PeakAvoidanceCard()

                if model.tokens.isEmpty {
                    VStack(spacing: 14) {
                        IconBadge(systemName: "person.crop.circle.badge.xmark", tint: .secondary, size: 52)
                        Text("尚未配置账号")
                            .font(.headline.weight(.semibold))
                        Text("前往“设置”粘贴 authToken（支持多个），或导入旧版 JSON 凭据。")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                        Button { model.route = .settings } label: { Label("去配置账号", systemImage: "slider.horizontal.3") }
                            .buttonStyle(.borderedProminent)
                            .tint(AppPalette.violet)
                    }
                    .frame(maxWidth: .infinity)
                    .softCard()
                } else {
                    TimelineView(.periodic(from: .now, by: 5)) { context in
                        VStack(alignment: .leading, spacing: 10) {
                            HStack {
                                Label("账号明细", systemImage: "list.bullet.rectangle")
                                    .font(.headline)
                                Spacer()
                                Text("点击 \(Image(systemName: "xmark.circle.fill")) 移除单个账号")
                                    .font(.caption2)
                                    .foregroundStyle(.tertiary)
                            }
                            let detailsByMasked = Dictionary(uniqueKeysWithValues: model.accountDetails.map { ($0.maskedID, $0) })
                            let quotasByMasked = Dictionary(uniqueKeysWithValues: model.premiumQuotas.map { ($0.maskedToken, $0) })
                            ForEach(Array(model.tokens.enumerated()), id: \.offset) { index, token in
                                let masked = AccountPool.maskedID(for: token)
                                AccountPoolRow(
                                    detail: detailsByMasked[masked],
                                    quota: quotasByMasked[masked],
                                    now: context.date,
                                    onRemove: { model.removeToken(at: index) }
                                )
                            }
                        }
                    }
                    .softCard()
                }

                VStack(alignment: .leading, spacing: 10) {
                    Label("账号池策略", systemImage: "arrow.triangle.2.circlepath")
                        .font(.headline)
                    Text("优先复用仍有效的 session；轮换按“最久未使用”排序，避免单个账号被反复选中；遇到 401 / 403 / 429 或 session 创建失败时自动冷却当前账号并切换到下一个。")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .softCard()
            }
            .padding(30)
            .frame(maxWidth: 900)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(LiquidBackground())
    }
}

private struct AccountPoolRow: View {
    let detail: AccountDetail?
    let quota: FreebuffCore.PremiumQuota?
    let now: Date
    let onRemove: () -> Void

    private var isCooling: Bool { detail?.isCooling == true }
    private var failures: Int { detail?.consecutiveFailures ?? 0 }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                IconBadge(
                    systemName: isCooling ? "clock.fill" : "person.crop.circle.fill",
                    tint: isCooling ? AppPalette.warm : AppPalette.mint,
                    size: 36
                )
                VStack(alignment: .leading, spacing: 3) {
                    Text(detail?.maskedID ?? "••••••")
                        .font(.subheadline.monospaced().weight(.medium))
                        .textSelection(.enabled)
                    if isCooling, let until = detail?.coolsUntil {
                        Text("冷却中 · \(Self.formattedRemaining(until.timeIntervalSince(now))) 后自动恢复")
                            .font(.caption)
                            .foregroundStyle(AppPalette.warm)
                    } else if failures > 0 {
                        Text("连续失败 \(failures) 次，等待轮换（不展示完整 token）")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else if let lastUsed = detail?.lastUsed {
                        Text("可用 · 上次使用 \(Self.relativeTime(lastUsed, now: now))")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        Text("可用 · 尚未使用")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                StatusPill(
                    title: isCooling ? "COOLING" : "READY",
                    color: isCooling ? AppPalette.warm : AppPalette.mint,
                    icon: isCooling ? "clock" : "checkmark"
                )
                Button(role: .destructive, action: onRemove) {
                    Image(systemName: "xmark.circle.fill")
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .help("移除该账号")
            }
            if let quota {
                Divider()
                PremiumQuotaChip(quota: quota)
            } else {
                Text("Premium 额度未知 — 点右上“刷新额度”查询")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.vertical, 6)
        .padding(.horizontal, 12)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .glassHighlight(corner: 12)
    }

    private static func formattedRemaining(_ interval: TimeInterval) -> String {
        let seconds = max(0, Int(interval.rounded(.up)))
        if seconds >= 60 { return "\(seconds / 60) 分 \(seconds % 60) 秒" }
        return "\(seconds) 秒"
    }

    private static func relativeTime(_ date: Date, now: Date) -> String {
        let interval = now.timeIntervalSince(date)
        if interval < 60 { return "刚刚" }
        if interval < 3600 { return "\(Int(interval / 60)) 分钟前" }
        if interval < 86400 { return "\(Int(interval / 3600)) 小时前" }
        return "\(Int(interval / 86400)) 天前"
    }
}

struct EgressView: View {
    @State private var snapshot: EgressSnapshot?
    @State private var findings: [EgressFinding] = []
    @State private var isChecking = false
    @State private var errorMessage: String?
    @State private var checkedAt: Date?
    @State private var tzMode: TimezoneMode = ClientIdentity.timezoneMode
    @State private var customTimezone = ClientIdentity.reportedTimezoneOverride ?? ""
    @State private var overrideNotice: String?

    /// 参与一致性比对的上报时区（覆写生效时即覆写值）。
    private var localTimezone: String { ClientIdentity.effectiveTimezone() }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                PageHeader(
                    icon: "network.badge.shield.half.filled",
                    title: "出口自检",
                    subtitle: "当前出口 IP 地理 · ASN 类型 · 代理特征 · 时区一致性",
                    tint: AppPalette.blue
                ) {
                    Button { Task { await runCheck() } } label: {
                        Label(isChecking ? "检测中…" : "重新检测", systemImage: "arrow.clockwise")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(isChecking)
                }

                HStack(spacing: 14) {
                    OverviewMetric(icon: "globe", value: snapshot?.countryCode ?? "—", title: "出口国家", tint: AppPalette.blue)
                    OverviewMetric(icon: "server.rack", value: asnVerdict, title: "ASN", tint: asnTint)
                    OverviewMetric(icon: "clock.fill", value: tzVerdict, title: "时区一致", tint: tzTint)
                }

                if let errorMessage {
                    HStack(spacing: 10) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(AppPalette.warm)
                        Text(errorMessage)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .softCard()
                }

                if !findings.isEmpty {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Label("检测结论", systemImage: "list.bullet.rectangle")
                                .font(.headline)
                            Spacer()
                            if let checkedAt {
                                Text("检测于 \(checkedAt.formatted(date: .omitted, time: .shortened)) · 本机时区 \(localTimezone)\(snapshot.map { " · 数据源 \($0.source)" } ?? "")")
                                    .font(.caption2)
                                    .foregroundStyle(.tertiary)
                            }
                        }
                        ForEach(findings) { finding in
                            HStack(alignment: .top, spacing: 12) {
                                IconBadge(
                                    systemName: finding.verdict == .clean ? "checkmark.circle.fill"
                                        : finding.verdict == .warning ? "exclamationmark.circle.fill" : "xmark.circle.fill",
                                    tint: finding.verdict == .clean ? AppPalette.mint
                                        : finding.verdict == .warning ? AppPalette.warm : .red,
                                    size: 34
                                )
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(finding.title)
                                        .font(.subheadline.weight(.semibold))
                                    Text(finding.detail)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .textSelection(.enabled)
                                }
                                Spacer()
                            }
                            .padding(.vertical, 6)
                            .padding(.horizontal, 12)
                            .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                            .glassHighlight(corner: 12)
                        }
                    }
                    .softCard()
                } else if !isChecking && errorMessage == nil {
                    Text("点击右上“重新检测”开始（走系统代理，所见即上游所见）。")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .softCard()
                }

                timezoneOverrideCard

                VStack(alignment: .leading, spacing: 10) {
                    Label("说明", systemImage: "info.circle")
                        .font(.headline)
                    Text("数据源优先 ipinfo.io（全字段）；其免费配额被共享出口烧完时会报 429，此时自动降级到 Cloudflare trace（仅 IP+国家）。“机房/代理”结论是 org/hostname 关键词启发式，只做提醒。权威 privacy 标记需付费 API 才能确认。账号安全要点：固定单一干净出口、上报时区与出口一致（系统改不了就用上方覆写）、单 IP 少号、遵守冷却。")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .softCard()
            }
            .padding(30)
            .frame(maxWidth: 900)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(LiquidBackground())
        .task { await runCheck() }
    }

    private var asnVerdict: String {
        guard let snapshot else { return "—" }
        return EgressCheck.hostingHits(org: snapshot.org, hostname: snapshot.hostname).isEmpty ? "住宅/未知" : "疑似机房"
    }

    private var asnTint: Color {
        guard snapshot != nil else { return .secondary }
        return asnVerdict == "疑似机房" ? .red : AppPalette.mint
    }

    private var tzVerdict: String {
        guard let snapshot else { return "—" }
        switch EgressCheck.timezoneConsistent(ipTimezone: snapshot.ipTimezone, localTimezone: localTimezone) {
        case .some(true): return "一致"
        case .some(false): return "不一致"
        case .none: return "未知"
        }
    }

    private var tzTint: Color {
        tzVerdict == "一致" ? AppPalette.mint : (tzVerdict == "未知" ? .secondary : AppPalette.warm)
    }

    private func runCheck() async {
        isChecking = true
        errorMessage = nil
        defer { isChecking = false }
        do {
            let snap = try await EgressCheck.fetchSnapshot()
            snapshot = snap
            // 自动模式：每次检测后同步为出口 IP 时区（VPN 换国家后重测即切换）。
            if tzMode == .auto, ClientIdentity.noteAutoTimezone(snap.ipTimezone) {
                overrideNotice = "已同步出口时区 \(snap.ipTimezone ?? "")，后续上游请求即生效。"
            }
            findings = EgressCheck.evaluate(snap, localTimezone: localTimezone)
            checkedAt = Date()
        } catch {
            errorMessage = EgressCheck.friendlyMessage(for: error)
        }
    }

    private var timezoneOverrideCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("上报时区", systemImage: "clock.badge.checkmark")
                    .font(.headline)
                Spacer()
                StatusPill(
                    title: ClientIdentity.effectiveTimezone(),
                    color: AppPalette.mint,
                    icon: "checkmark"
                )
            }
            Text("只改变发往上游的时区字段（device/广告链），不碰系统设置。自动模式每次检测后同步为出口 IP 时区；VPN 换国家后重测一次即切换。当前上报：\(ClientIdentity.effectiveTimezone())（系统：\(TimeZone.current.identifier)）。")
                .font(.caption)
                .foregroundStyle(.secondary)
            Picker("模式", selection: $tzMode) {
                Text("跟随系统").tag(TimezoneMode.system)
                Text("自动跟随出口").tag(TimezoneMode.auto)
                Text("手动指定").tag(TimezoneMode.manual)
            }
            .pickerStyle(.segmented)
            .controlSize(.small)
            .onChange(of: tzMode) { _, newValue in
                ClientIdentity.timezoneMode = newValue
                if newValue == .manual {
                    if ClientIdentity.isValidTimezone(customTimezone) {
                        ClientIdentity.reportedTimezoneOverride = customTimezone
                        overrideNotice = "上报时区已设为 \(customTimezone)。"
                    } else {
                        customTimezone = snapshot?.ipTimezone ?? ClientIdentity.presets[0]
                        ClientIdentity.reportedTimezoneOverride = customTimezone
                        overrideNotice = "上报时区已设为 \(customTimezone)。"
                    }
                } else if newValue == .auto {
                    if ClientIdentity.noteAutoTimezone(snapshot?.ipTimezone) {
                        overrideNotice = "已同步出口时区 \(ClientIdentity.autoTimezone ?? "")。"
                    } else {
                        overrideNotice = "自动模式已开启，下次检测后同步出口时区。"
                    }
                } else {
                    overrideNotice = "已恢复跟随系统。"
                }
                refreshFindingsTimezone()
            }
            if tzMode == .manual {
                TextField("IANA 时区，如 Europe/London", text: $customTimezone)
                    .textFieldStyle(.roundedBorder)
                    .font(.subheadline.monospaced())
                    .onSubmit { applyCustomTimezone() }
                HStack(spacing: 8) {
                    ForEach(ClientIdentity.presets, id: \.self) { preset in
                        Button(preset) {
                            customTimezone = preset
                            applyCustomTimezone()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                    }
                    Spacer()
                    Button("应用") { applyCustomTimezone() }
                        .buttonStyle(.borderedProminent)
                        .tint(AppPalette.violet)
                        .controlSize(.small)
                }
            }
            if let overrideNotice {
                Text(overrideNotice)
                    .font(.caption)
                    .foregroundStyle(AppPalette.mint)
            }
        }
        .softCard()
    }

    private func applyCustomTimezone() {
        let value = customTimezone.trimmingCharacters(in: .whitespacesAndNewlines)
        guard ClientIdentity.isValidTimezone(value) else {
            overrideNotice = "“\(value)”不是合法 IANA 时区，未保存。"
            return
        }
        ClientIdentity.reportedTimezoneOverride = value
        overrideNotice = "上报时区已设为 \(value)，后续上游请求即生效。"
        refreshFindingsTimezone()
    }

    /// 覆写变化后，用新上报时区重算时区一致性（不重新联网）。
    private func refreshFindingsTimezone() {
        guard let snapshot else { return }
        findings = EgressCheck.evaluate(snapshot, localTimezone: localTimezone)
    }
}

struct SettingsView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                PageHeader(icon: "slider.horizontal.3", title: "设置", subtitle: "管理本地服务和安全凭据", tint: AppPalette.warm)

                SettingsCard(title: "本地 API", icon: "network") {
                    SettingRow(title: "监听地址", detail: "仅本机访问") { Text("127.0.0.1").font(.caption.monospaced()).foregroundStyle(.secondary) }
                    Divider()
                    SettingRow(title: "服务端口", detail: "OpenAI-compatible API") { Text("8877").font(.caption.monospaced()).foregroundStyle(.secondary) }
                    Divider()
                    SettingRow(title: "健康检查", detail: "无需 API Key") { Text("/healthz").font(.caption.monospaced()).foregroundStyle(.secondary) }
                }

                SettingsCard(title: "访问凭据", icon: "lock.shield.fill") {
                    VStack(alignment: .leading, spacing: 12) {
                        Text("本地 API Key")
                            .font(.subheadline.weight(.medium))
                        HStack(spacing: 8) {
                            SecureField("本地 API Key", text: $model.apiKey)
                                .textFieldStyle(.roundedBorder)
                            Button { model.regenerateAPIKey() } label: {
                                Label("重新生成", systemImage: "arrow.clockwise")
                            }
                            .buttonStyle(.bordered)
                            .help("生成新的随机 Key；之后客户端需使用新 Key")
                        }
                        Text("Cherry Studio / Pi / curl 等客户端使用这个 Key 访问本地 API；请勿填写 Freebuff authToken。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        if model.apiKeyWasAutoRotated {
                            Label("API Key 已自动更换，请在客户端更新为新 Key（旧 Key 现在返回 401）", systemImage: "exclamationmark.triangle.fill")
                                .font(.caption)
                                .foregroundStyle(AppPalette.warm)
                        }
                    }

                    VStack(alignment: .leading, spacing: 12) {
                        Text("Freebuff authToken")
                            .font(.subheadline.weight(.medium))
                        SecureField("粘贴一个或多个 authToken（换行 / 逗号分隔）", text: $model.tokenInput)
                            .textFieldStyle(.roundedBorder)
                        HStack(spacing: 10) {
                            Button { model.appendInputTokens() } label: { Label("添加并应用", systemImage: "plus") }
                                .buttonStyle(.borderedProminent)
                                .tint(AppPalette.violet)
                            Button { model.importCredentials() } label: { Label("导入旧版 JSON", systemImage: "square.and.arrow.down") }
                                .buttonStyle(.bordered)
                            Spacer()
                            Button { model.saveCredentials() } label: { Label("保存设置", systemImage: "checkmark.shield") }
                                .buttonStyle(.bordered)
                            Button(role: .destructive) { model.clearTokens() } label: { Label("清空全部", systemImage: "trash") }
                                .buttonStyle(.bordered)
                                .disabled(model.tokens.isEmpty)
                        }
                    }

                    if !model.tokens.isEmpty {
                        Divider()
                        VStack(alignment: .leading, spacing: 8) {
                            Text("已配置 \(model.tokens.count) 个账号 · 状态实时刷新")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                            ForEach(Array(model.tokens.enumerated()), id: \.offset) { index, token in
                                TokenManagementRow(
                                    detail: model.accountDetails.first { $0.maskedID == AccountPool.maskedID(for: token) },
                                    onRemove: { model.removeToken(at: index) }
                                )
                            }
                        }
                    }
                }

                SettingsCard(title: "活跃 Session", icon: "bolt.horizontal.circle.fill") {
                    ActiveSessionsView()
                }

                SettingsCard(title: "运行策略", icon: "memorychip") {
                    Text("本地服务默认只监听回环地址。请求队列、session 缓存、对话历史和 SSE 解析均有明确内存上限。")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }

                SettingsCard(title: "请求策略", icon: "slider.horizontal.2.square") {
                    SettingRow(title: "全局上游并发", detail: model.maxUpstreamConcurrency == 1 ? "全局串行，免费档最稳" : "最多 \(model.maxUpstreamConcurrency) 路在途，超出排队") {
                        Stepper("\(model.maxUpstreamConcurrency)", value: $model.maxUpstreamConcurrency, in: 1...4)
                            .font(.caption.monospaced())
                    }
                    Divider()
                    SettingRow(title: "默认思考档位", detail: "仅请求未指定时生效，按模型可用档过滤") {
                        Picker("默认思考档位", selection: Binding(
                            get: { model.defaultReasoningEffort ?? "" },
                            set: { model.defaultReasoningEffort = $0.isEmpty ? nil : $0 }
                        )) {
                            Text("跟随上游").tag("")
                            Text("minimal").tag("minimal")
                            Text("low").tag("low")
                            Text("medium").tag("medium")
                            Text("high").tag("high")
                            Text("xhigh").tag("xhigh")
                            Text("max").tag("max")
                        }
                        .pickerStyle(.menu)
                        .controlSize(.small)
                    }
                    Text("API 仍可逐请求覆盖：chat 用 reasoning_effort、Responses 用 reasoning.effort、Anthropic 用 thinking.budget_tokens；超出模型档位的逐请求值会被钳制到最近可用档。无档位模型（如 MiniMax）不受默认档影响。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Divider()
                    SettingRow(title: "避开高峰贵窗口", detail: model.peakWindowDetail) {
                        Toggle("避开高峰贵窗口", isOn: $model.avoidPeakModels)
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .controlSize(.small)
                    }
                    Text("工作日 00:00–10:00 UTC（太平洋 17:00–03:00，北京周末除外）DeepSeek 系模型按会话加收 peak 附加费（Freebucks 更贵）。开启后只在“我们自己选模型”时避让——请求未指定 model 的缺省，以及额度耗尽后的降级目标——**绝不替换调用方显式指定的模型**。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                SettingsCard(title: "公网访问", icon: "globe.americas.fill") {
                    PublicAccessView()
                }
            }
            .padding(30)
            .frame(maxWidth: 760)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(LiquidBackground())
    }
}

private struct SettingsCard<Content: View>: View {
    let title: String
    let icon: String
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            Label(title, systemImage: icon)
                .font(.headline.weight(.semibold))
            content()
        }
        .softCard()
    }
}

private struct ActiveSessionsView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if model.activeSessions.isEmpty {
                Text("当前没有缓存的活跃 session。发起一次对话后，这里会显示各账号占用的模型与剩余时间，可手动释放。")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            } else {
                TimelineView(.periodic(from: .now, by: 5)) { context in
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(model.activeSessions) { session in
                            HStack(spacing: 10) {
                                Image(systemName: "bolt.fill")
                                    .font(.system(size: 12))
                                    .foregroundStyle(AppPalette.mint)
                                    .frame(width: 20)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(session.maskedToken)
                                        .font(.caption.monospaced())
                                        .textSelection(.enabled)
                                    Text(session.model)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                let remaining = session.expiresAt.timeIntervalSince(context.date)
                                Text(remaining > 0 ? "剩余 \(Self.formattedRemaining(remaining))" : "已过期")
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(remaining > 0 ? Color.secondary : AppPalette.warm)
                                Button {
                                    Task { await model.releaseSession(maskedToken: session.maskedToken) }
                                } label: {
                                    Label("释放", systemImage: "xmark.circle")
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                .help("释放该 session，立即空出账号的单 session 槽位")
                            }
                        }
                    }
                }
            }
        }
        .task { await model.refreshActiveSessions() }
    }

    private static func formattedRemaining(_ interval: TimeInterval) -> String {
        let seconds = max(0, Int(interval.rounded(.up)))
        if seconds >= 60 { return "\(seconds / 60) 分 \(seconds % 60) 秒" }
        return "\(seconds) 秒"
    }
}

private struct SettingRow<Accessory: View>: View {
    let title: String
    let detail: String
    @ViewBuilder let accessory: () -> Accessory

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.subheadline.weight(.medium))
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            accessory()
        }
    }
}

struct PublicAccessView: View {
    @Environment(AppModel.self) private var model

    private var snapshot: TunnelSnapshot { model.tunnelSnapshot }

    var body: some View {
        @Bindable var model = model
        return VStack(alignment: .leading, spacing: 14) {
            Picker("隧道类型", selection: $model.namedTunnelEnabled) {
                Text("快速隧道（随机地址）").tag(false)
                Text("固定域名隧道（named）").tag(true)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .onChange(of: model.namedTunnelEnabled) { _, enabled in
                if !enabled { model.stopTunnel() }
            }

            if model.namedTunnelEnabled {
                VStack(alignment: .leading, spacing: 10) {
                    TextField("隧道名称（如 freebuff-api）", text: $model.tunnelNameInput)
                        .textFieldStyle(.roundedBorder)
                    TextField("固定域名（如 api.example.com，需托管在 Cloudflare）", text: $model.tunnelHostnameInput)
                        .textFieldStyle(.roundedBorder)
                }
            }

            HStack(spacing: 10) {
                Label(snapshot.state.title, systemImage: stateIcon)
                    .font(.subheadline.weight(.semibold))
                Spacer()
                StatusPill(title: pillTitle, color: pillColor, icon: pillIcon)
            }

            TunnelUsageCard(usage: model.tunnelUsage)

            switch snapshot.state {
            case .stopped:
                VStack(alignment: .leading, spacing: 12) {
                    Text("开启后，手机或任意设备可通过 cloudflared 隧道访问本机 API；隧道只在开启时运行，关闭即释放。")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    if !model.apiKeyIsStrong {
                        Label("公网开启前需先设置 ≥16 位的随机 API Key（当前为默认或过短）", systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(AppPalette.warm)
                    }
                    Button { model.startTunnel() } label: {
                        Label(model.namedTunnelEnabled ? "开启固定域名隧道" : "开启公网隧道", systemImage: "bolt.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(AppPalette.violet)
                    .disabled(model.namedTunnelEnabled && model.tunnelNameInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }

            case .needsLogin:
                VStack(alignment: .leading, spacing: 12) {
                    Label("固定域名隧道需要先授权本机登录 Cloudflare 账号（自动创建隧道并配置 DNS 解析）。", systemImage: "person.badge.key.fill")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    HStack(spacing: 10) {
                        Button { model.loginCloudflare() } label: { Label("登录 Cloudflare（浏览器授权）", systemImage: "person.crop.circle.badge.checkmark") }
                            .buttonStyle(.borderedProminent)
                            .tint(AppPalette.violet)
                        Button { model.stopTunnel() } label: { Label("取消", systemImage: "xmark") }
                            .buttonStyle(.bordered)
                    }
                }

            case .loggingIn:
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text("已打开浏览器，请在 Cloudflare 授权页完成登录后回到本应用…")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }

            case .locating, .installing:
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text(snapshot.state.title)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                if case .installing = snapshot.state {
                    Button { model.installCloudflared() } label: { Label("重新安装", systemImage: "arrow.clockwise") }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                }

            case .starting:
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text(model.namedTunnelEnabled ? "正在创建隧道 / 配置 DNS / 连接边缘节点…" : "正在连接 Cloudflare 边缘节点…")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }

            case .active(let url):
                VStack(alignment: .leading, spacing: 14) {
                    HStack(spacing: 10) {
                        Image(systemName: "link")
                            .foregroundStyle(AppPalette.mint)
                        Text(url)
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        CopyButton(value: url, title: "复制公网地址")
                    }
                    .padding(10)
                    .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .glassHighlight(corner: 10)

                    if let dnsWarning = snapshot.dnsWarning {
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(AppPalette.warm)
                            Text(dnsWarning)
                                .font(.caption)
                                .foregroundStyle(AppPalette.warm)
                            Spacer()
                        }
                    }

                    if model.namedTunnelEnabled {
                        HStack(spacing: 8) {
                            Image(systemName: accessIcon)
                                .foregroundStyle(accessColor)
                            Text(accessText)
                                .font(.caption)
                                .foregroundStyle(accessColor)
                            Spacer()
                            Button { model.openAccessDashboard() } label: { Label("打开 Access 控制台", systemImage: "arrow.up.right.square") }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            Button { model.checkNamedTunnelAccess() } label: { Label("重新检测", systemImage: "arrow.clockwise") }
                                .buttonStyle(.borderless)
                                .controlSize(.small)
                        }
                    }

                    HStack(alignment: .top, spacing: 16) {
                        QRCodeImage(url: url)
                        VStack(alignment: .leading, spacing: 8) {
                            Text("手机验证可达性")
                                .font(.subheadline.weight(.semibold))
                            Text("用手机相机扫码，在浏览器中打开能看到服务健康信息；API 请求需携带本地 API Key。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Text("请求会经过限流保护（120 次/分/IP），超出返回 429。")
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                        }
                    }

                    Button(role: .destructive) { model.stopTunnel() } label: { Label("关闭公网隧道", systemImage: "stop.fill") }
                        .buttonStyle(.bordered)
                }

            case .failed(let message):
                VStack(alignment: .leading, spacing: 10) {
                    Label(message, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(AppPalette.warm)
                    HStack(spacing: 10) {
                        Button { model.startTunnel() } label: { Label("重试", systemImage: "arrow.clockwise") }
                            .buttonStyle(.bordered)
                        if model.tunnelRequiresInstall {
                            Button { model.installCloudflared() } label: { Label("自动安装 (brew)", systemImage: "hammer.fill") }
                                .buttonStyle(.borderedProminent)
                                .tint(AppPalette.violet)
                            CopyButton(value: "brew install cloudflared", title: "复制安装命令")
                        }
                    }
                }
            }
        }
        .task { await model.refreshTunnelUsage() }
    }

    private var accessText: String {
        switch model.namedAccessState {
        case .unknown: "Cloudflare Access 保护状态未知"
        case .checking: "正在检测 Cloudflare Access 保护…"
        case .protected: "Cloudflare Access 已保护：未登录用户无法访问"
        case .unprotected: "未检测到 Access 保护：任何人知道地址即可访问，建议开启"
        }
    }

    private var accessIcon: String {
        switch model.namedAccessState {
        case .protected: "lock.shield.fill"
        case .unprotected: "exclamationmark.shield.fill"
        default: "shield.lefthalf.filled"
        }
    }

    private var accessColor: Color {
        switch model.namedAccessState {
        case .protected: AppPalette.mint
        case .unprotected: AppPalette.warm
        default: .secondary
        }
    }

    private var stateIcon: String {
        switch snapshot.state {
        case .stopped: "bolt.slash"
        case .locating, .installing, .starting, .loggingIn: "arrow.triangle.2.circlepath"
        case .needsLogin: "person.badge.key.fill"
        case .active: "checkmark.circle.fill"
        case .failed: "exclamationmark.triangle.fill"
        }
    }

    private var pillTitle: String {
        switch snapshot.state {
        case .stopped: "OFFLINE"
        case .locating, .installing, .starting, .loggingIn: "CONNECTING"
        case .needsLogin: "AUTH REQUIRED"
        case .active: "LIVE"
        case .failed: "ERROR"
        }
    }

    private var pillColor: Color {
        switch snapshot.state {
        case .stopped: .secondary
        case .locating, .installing, .starting, .loggingIn: AppPalette.warm
        case .needsLogin: AppPalette.warm
        case .active: AppPalette.mint
        case .failed: .red
        }
    }

    private var pillIcon: String {
        switch snapshot.state {
        case .active: "checkmark"
        case .failed, .needsLogin: "xmark"
        default: "circle"
        }
    }
}

private struct TunnelUsageCard: View {
    let usage: TunnelUsageSnapshot

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            Label("今日使用情况", systemImage: "chart.bar.fill")
                .font(.subheadline.weight(.semibold))

            HStack(spacing: 10) {
                UsageMetric(
                    icon: "arrow.up.right",
                    value: "\(usage.requestCount)",
                    title: "请求量",
                    tint: AppPalette.blue
                )
                UsageMetric(
                    icon: "externaldrive.fill",
                    value: Self.formatBytes(usage.totalBytes),
                    title: "流量",
                    tint: AppPalette.violet
                )
            }

            HStack(spacing: 14) {
                Label("入站 \(Self.formatBytes(usage.bytesIn))", systemImage: "arrow.down.circle")
                Label("出站 \(Self.formatBytes(usage.bytesOut))", systemImage: "arrow.up.circle")
            }
            .font(.caption)
            .foregroundStyle(.secondary)

            Text("按本地日期统计，仅统计公网隧道开启期间到达本地服务的请求")
                .font(.caption2)
                .foregroundStyle(.tertiary)
        }
        .softCard(padding: 13)
    }

    private static func formatBytes(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}

private struct UsageMetric: View {
    let icon: String
    let value: String
    let title: String
    let tint: Color

    var body: some View {
        HStack(spacing: 9) {
            Image(systemName: icon)
                .foregroundStyle(tint)
            VStack(alignment: .leading, spacing: 2) {
                Text(value)
                    .font(.headline.weight(.bold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                Text(title)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 9)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .glassHighlight(corner: 10)
    }
}

private struct QRCodeImage: View {
    let url: String

    var body: some View {
        if let image = Self.makeQRCode(url) {
            Image(nsImage: image)
                .interpolation(.none)
                .resizable()
                .frame(width: 118, height: 118)
                .overlay {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(.primary.opacity(0.12), lineWidth: 1)
                }
        }
    }

    private static func makeQRCode(_ value: String) -> NSImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(value.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 8, y: 8))
        let rep = NSCIImageRep(ciImage: scaled)
        let image = NSImage(size: rep.size)
        image.addRepresentation(rep)
        return image
    }
}

struct TokenManagementRow: View {
    let detail: AccountDetail?
    let onRemove: () -> Void

    private var isCooling: Bool { detail?.isCooling == true }
    private var failures: Int { detail?.consecutiveFailures ?? 0 }

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: isCooling ? "clock.fill" : "person.crop.circle.fill")
                .font(.system(size: 14))
                .foregroundStyle(isCooling ? AppPalette.warm : AppPalette.mint)
                .frame(width: 20)
            Text(detail?.maskedID ?? "••••••")
                .font(.caption.monospaced())
                .textSelection(.enabled)
            Spacer()
            TimelineView(.periodic(from: .now, by: 5)) { context in
                if isCooling, let until = detail?.coolsUntil {
                    Text("冷却 \(Self.formattedRemaining(until.timeIntervalSince(context.date)))")
                        .font(.caption2.monospaced())
                        .foregroundStyle(AppPalette.warm)
                } else if failures > 0 {
                    Text("失败 \(failures) 次")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                } else {
                    Text(isCooling ? "冷却中" : "可用")
                        .font(.caption2)
                        .foregroundStyle(isCooling ? AppPalette.warm : AppPalette.mint)
                }
            }
            .frame(minWidth: 84, alignment: .trailing)
            Button(role: .destructive, action: onRemove) {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.borderless)
            .help("移除该账号")
        }
        .padding(.vertical, 4)
        .padding(.horizontal, 10)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .glassHighlight(corner: 8)
    }

    private static func formattedRemaining(_ interval: TimeInterval) -> String {
        let seconds = max(0, Int(interval.rounded(.up)))
        if seconds >= 60 { return "\(seconds / 60)m \(seconds % 60)s" }
        return "\(seconds)s"
    }
}

/// Freebucks 数值文案：整数不带小数，非整数保留一位。
private func trimmedFreebucks(_ value: Double) -> String {
    value == value.rounded() ? String(Int(value)) : String(format: "%.1f", value)
}
