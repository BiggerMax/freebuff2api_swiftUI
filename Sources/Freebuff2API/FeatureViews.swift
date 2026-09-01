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
                        TimelineView(.periodic(from: .now, by: 1)) { context in
                            VStack(alignment: .leading, spacing: 10) {
                                ForEach(model.accountUsage) { entry in
                                    AccountUsageRow(
                                        entry: entry,
                                        now: context.date,
                                        quota: model.premiumQuotas.first(where: { $0.maskedToken == entry.maskedToken })
                                    )
                                }
                            }
                        }
                    }
                }
                .padding(28)
                .frame(maxWidth: 860)
                .frame(maxWidth: .infinity, alignment: .center)
            }
        }
        .background(AppPalette.page)
        .task {
            await model.refreshAccountsNow()
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(3))
                await model.refreshAccountsNow()
            }
        }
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
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(tint.opacity(0.25), lineWidth: 1)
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
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(.primary.opacity(0.06), lineWidth: 1)
        }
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

    private var baseURL: String { "http://127.0.0.1:8877/v1" }
    private var apiKey: String { model.apiKey.isEmpty ? "freebuff-default-key" : model.apiKey }
    private var selectedModel: String { model.selectedModel }

    /// The complete connection info (base URL + local API Key + model), plus a
    /// ready-to-run curl example, copied with one click.
    private var connectionInfo: String {
        """
        Base URL: \(baseURL)
        API Key: \(apiKey)
        Model: \(selectedModel)

        curl \(baseURL)/chat/completions \\
          -H "Authorization: Bearer \(apiKey)" \\
          -H "Content-Type: application/json" \\
          -d '{"model":"\(selectedModel)","messages":[{"role":"user","content":"你好"}]}'
        """
    }

    var body: some View {
        @Bindable var model = model
        return ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                PageHeader(icon: "link", title: "API 接入指南", subtitle: "复制下面的地址和示例，即可连接本地服务", tint: AppPalette.blue) {
                    CopyButton(value: connectionInfo, title: "复制完整连接信息")
                }

                if model.apiKeyWasAutoRotated {
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(AppPalette.warm)
                        Text("检测到旧 Key 与 Freebuff authToken 相同，已自动更换为新的随机 Key。请复制上面的新连接信息，并更新所有客户端的 API Key（旧 Key 现在会返回 401）。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                    }
                    .softCard(padding: 13)
                }

                GuideSection(number: "01", title: "确认服务已启动", subtitle: "应用启动后会自动监听本机 8877 端口。") {
                    HStack {
                        StatusPill(
                            title: model.isServerRunning ? "服务运行中" : "服务未启动",
                            color: model.isServerRunning ? AppPalette.mint : AppPalette.warm,
                            icon: model.isServerRunning ? "checkmark" : "exclamationmark"
                        )
                        Spacer()
                        CopyButton(value: "http://127.0.0.1:8877/healthz", title: "复制健康检查地址")
                        Button(model.isServerRunning ? "重启服务" : "启动服务") {
                            if model.isServerRunning { model.stopServer() }
                            model.startServer()
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(AppPalette.violet)
                    }
                }

                GuideSection(number: "02", title: "复制连接信息", subtitle: "在 Cherry Studio、Chatbox、Cursor 或其他 OpenAI 客户端中填写。") {
                    GuideRow(label: "Base URL", value: baseURL)
                    Divider()
                    GuideRow(label: "API Key", value: apiKey, sensitive: true)
                    Divider()
                    HStack {
                        Text("Model")
                            .font(.subheadline.weight(.medium))
                            .frame(width: 90, alignment: .leading)
                        Picker("模型", selection: $model.selectedModel) {
                            ForEach(ModelCatalog.sortedByGroup()) { item in
                                Text(item.pickerLabel).tag(item.id)
                            }
                        }
                        .labelsHidden()
                        .frame(maxWidth: 420)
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
                        Spacer()
                    }
                    if let selected = ModelCatalog.sortedByGroup().first(where: { $0.id == model.selectedModel }) {
                        HStack(spacing: 8) {
                            PermissionBadge(label: selected.groupLabel, isPremium: selected.group == "premium")
                            Text(selected.displayName ?? selected.id)
                                .font(.caption.weight(.medium))
                            Text("权限档位，与 freebuff CLI 的 Unlimited / Premium 分组一致")
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                        }
                    }
                    Text("Unlimited：GLM 5.3 Flash · MiMo 2.5 · DeepSeek V4 Flash 07/31　Premium：GPT-5.6 Luna · Solar Pro 4")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                    Text("API Key 为设置页自定义的本地 Key，切勿填写 Freebuff authToken。")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }

                GuideSection(number: "03", title: "一键配置 Claude Code / Codex / Pi", subtitle: "每个工具可分别选择主模型与后台快速模型（Pi 仅主模型），自动写入 ~/.claude、~/.codex 与 ~/.pi 配置文件。") {
                    VStack(alignment: .leading, spacing: 16) {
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
                        Divider().opacity(0.45)
                        ToolConfigCard(
                            icon: "chevron.left.forwardslash.chevron.right",
                            tint: AppPalette.violet,
                            toolName: "Codex",
                            configPath: "~/.codex/config.toml",
                            summary: "写入自定义 provider（Responses API），主模型写入 model，后台快速模型写入 model_small_fast；API Key 直接嵌入 provider 配置，重启终端后直接运行 codex。",
                            mainModel: $model.codexModel,
                            smallFastModel: $model.codexSmallFastModel,
                            snippet: "\(model.codexConfigSnippet)\n\n# \(model.codexAuthPath)\n\(model.codexAuthSnippet)",
                            writeTitle: "一键写入",
                            writeAction: { model.configureCodex() }
                        )
                        Divider().opacity(0.45)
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

                GuideSection(number: "04", title: "OpenAI / curl", subtitle: "最简单的命令行测试方式。") {
                    CodeBlock(title: "获取模型列表", code: "curl \(baseURL)/models \\\n  -H \"Authorization: Bearer \(apiKey)\"")
                    CodeBlock(title: "发送对话请求", code: "curl \(baseURL)/chat/completions \\\n  -H \"Authorization: Bearer \(apiKey)\" \\\n  -H \"Content-Type: application/json\" \\\n  -d '{\"model\":\"\(selectedModel)\",\"messages\":[{\"role\":\"user\",\"content\":\"你好\"}]}'")
                }

                GuideSection(number: "05", title: "Python OpenAI SDK", subtitle: "兼容所有使用 OpenAI-compatible API 的客户端。") {
                    CodeBlock(title: "Python", code: #"""
from openai import OpenAI

client = OpenAI(
    base_url="\(baseURL)",
    api_key="\(apiKey)",
)

result = client.chat.completions.create(
    model="\(selectedModel)",
    messages=[{"role": "user", "content": "你好"}],
)
print(result.choices[0].message.content)
"""#)
                }

                GuideSection(number: "06", title: "Anthropic Messages", subtitle: "Anthropic SDK 使用本地 Messages API。") {
                    CodeBlock(title: "curl", code: "curl \(baseURL)/messages \\\n  -H \"x-api-key: \(apiKey)\" \\\n  -H \"anthropic-version: 2023-06-01\" \\\n  -H \"Content-Type: application/json\" \\\n  -d '{\"model\":\"\(selectedModel)\",\"max_tokens\":512,\"messages\":[{\"role\":\"user\",\"content\":\"你好\"}]}'")
                }

                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "lock.shield.fill")
                        .foregroundStyle(AppPalette.mint)
                    Text("安全提示：当前服务只监听 127.0.0.1，同一台 Mac 上的客户端可以访问；其他设备无法直接访问，也不会把 API 暴露到公网。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .softCard(padding: 13)
            }
            .padding(30)
            .frame(maxWidth: 900)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(AppPalette.page)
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

private struct GuideRow: View {
    let label: String
    let value: String
    var sensitive = false

    var body: some View {
        HStack {
            Text(label)
                .font(.subheadline.weight(.medium))
                .frame(width: 90, alignment: .leading)
            Text(sensitive ? String(repeating: "•", count: min(value.count, 18)) : value)
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
            Spacer()
            CopyButton(value: value, title: "复制 \(label)")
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
    /// surface in light mode, a dark surface for readability in dark mode.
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

private struct CopyButton: View {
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
                }
            }
            .padding(30)
            .frame(maxWidth: 1000)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(AppPalette.page)
        .task {
            // 目录尚未拉取或已过期时先补一次后台拉取；随后按轮询间隔（成功 6 小时、
            // 失败逐级退避）自动保持目录与实际模型名称最新。失败回退内置基线。
            if model.modelCatalogIsStale { await model.pollModelCatalog() }
            while !Task.isCancelled {
                try? await Task.sleep(for: model.catalogRefreshInterval)
                if model.modelCatalogIsStale { await model.pollModelCatalog() }
            }
        }
    }

    private static var isRefreshed: Bool {
        ModelCatalog.local.contains { $0.displayName != nil }
    }
}

private struct ModelCard: View {
    let model: ModelDescriptor

    private var tint: Color {
        model.group == "premium" ? AppPalette.violet : AppPalette.mint
    }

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
            }
            Spacer()
            // 权限档位徽标（对齐 freebuff CLI 的 Unlimited / Premium 分组）。
            PermissionBadge(label: model.groupLabel, isPremium: model.group == "premium")
        }
        .softCard(padding: 13)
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
                }

                HStack(spacing: 14) {
                    OverviewMetric(icon: "person.2.fill", value: "\(model.accountStatus.total)", title: "账号总数", tint: AppPalette.blue)
                    OverviewMetric(icon: "checkmark.circle.fill", value: "\(model.accountStatus.available)", title: "当前可用", tint: AppPalette.mint)
                    OverviewMetric(icon: "clock.fill", value: "\(model.accountStatus.coolingDown)", title: "冷却中", tint: AppPalette.warm)
                }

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
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        VStack(alignment: .leading, spacing: 10) {
                            HStack {
                                Label("账号明细", systemImage: "list.bullet.rectangle")
                                    .font(.headline)
                                Spacer()
                                Text("点击 \(Image(systemName: "xmark.circle.fill")) 移除单个账号")
                                    .font(.caption2)
                                    .foregroundStyle(.tertiary)
                            }
                            ForEach(Array(model.tokens.enumerated()), id: \.offset) { index, token in
                                AccountPoolRow(
                                    detail: model.accountDetails.first { $0.maskedID == AccountPool.maskedID(for: token) },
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
        .background(AppPalette.page)
    }
}

private struct AccountPoolRow: View {
    let detail: AccountDetail?
    let now: Date
    let onRemove: () -> Void

    private var isCooling: Bool { detail?.isCooling == true }
    private var failures: Int { detail?.consecutiveFailures ?? 0 }

    var body: some View {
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
        .padding(.vertical, 6)
        .padding(.horizontal, 12)
        .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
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

                SettingsCard(title: "公网访问", icon: "globe.americas.fill") {
                    PublicAccessView()
                }
            }
            .padding(30)
            .frame(maxWidth: 760)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(AppPalette.page)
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
                TimelineView(.periodic(from: .now, by: 1)) { context in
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
        .task {
            while !Task.isCancelled {
                await model.refreshActiveSessions()
                try? await Task.sleep(for: .seconds(3))
            }
        }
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
                    .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 10, style: .continuous))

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
        .task {
            while !Task.isCancelled {
                await model.refreshTunnelUsage()
                try? await Task.sleep(for: .seconds(2))
            }
        }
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
        .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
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
            TimelineView(.periodic(from: .now, by: 1)) { context in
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
        .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private static func formattedRemaining(_ interval: TimeInterval) -> String {
        let seconds = max(0, Int(interval.rounded(.up)))
        if seconds >= 60 { return "\(seconds / 60)m \(seconds % 60)s" }
        return "\(seconds)s"
    }
}
