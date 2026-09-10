import SwiftUI

enum AppPalette {
    static let ink = Color(red: 0.10, green: 0.11, blue: 0.15)
    static let violet = Color(red: 0.44, green: 0.32, blue: 0.92)
    static let blue = Color(red: 0.20, green: 0.52, blue: 0.96)
    static let mint = Color(red: 0.16, green: 0.72, blue: 0.58)
    static let warm = Color(red: 0.98, green: 0.60, blue: 0.25)
    /// 半透明底色：让玻璃能折射出背后的光池（区别于实心 windowBackgroundColor）。
    static let page = Color(nsColor: .windowBackgroundColor).opacity(0.55)
}

/// 液态玻璃样式集中常量：全站玻璃统一为中性无染色，圆角共享。
enum LiquidGlass {
    static let corner: CGFloat = 18
}

/// 玻璃下方的中性半透明底色（无彩色光池，页面整体不再渲染品牌色）。
struct LiquidBackground: View {
    var body: some View {
        AppPalette.page
            .ignoresSafeArea()
    }
}

/// 玻璃卡片顶沿 specular 高光线：细亮渐变条，经典液体玻璃受光边。
/// 非 private 以便页面内联玻璃（SummaryTile / 行卡）复用同一效果。
struct TopSpecularHighlight: View {
    var corner: CGFloat = LiquidGlass.corner

    var body: some View {
        LinearGradient(
            colors: [.white.opacity(0.32), .white.opacity(0.10), .clear],
            startPoint: .top, endPoint: .bottom
        )
        .frame(height: 5)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .clipShape(RoundedRectangle(cornerRadius: corner, style: .continuous))
        .allowsHitTesting(false)
    }
}

extension View {
    /// 给玻璃卡片加统一的顶部受光高光线（需在 glassEffect + clip 之后调用）。
    func glassHighlight(corner: CGFloat = LiquidGlass.corner) -> some View {
        overlay { TopSpecularHighlight(corner: corner) }
    }
}

struct SoftCardModifier: ViewModifier {
    var padding: CGFloat = 16

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: LiquidGlass.corner, style: .continuous)
        return content
            .padding(padding)
            .glassEffect(.regular, in: shape)
            .glassHighlight()
            .overlay {
                shape.strokeBorder(.white.opacity(0.10), lineWidth: 0.5)
            }
    }
}

extension View {
    func softCard(padding: CGFloat = 16) -> some View {
        modifier(SoftCardModifier(padding: padding))
    }
}

/// 相邻玻璃合并容器：包住紧贴的多张玻璃（侧边 List、模型网格、行卡列表），
/// 让它们折射成一片连续液面而非各自孤岛。
extension View {
    func glassContainer() -> some View {
        GlassEffectContainer { self }
    }
}

struct IconBadge: View {
    let systemName: String
    var tint: Color = AppPalette.violet
    var size: CGFloat = 42

    var body: some View {
        Image(systemName: systemName)
            .font(.system(size: size * 0.42, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(
                LinearGradient(colors: [tint, tint.opacity(0.68)], startPoint: .topLeading, endPoint: .bottomTrailing),
                in: RoundedRectangle(cornerRadius: size * 0.28, style: .continuous)
            )
            .overlay {
                RoundedRectangle(cornerRadius: size * 0.28, style: .continuous)
                    // 图标底玻璃式边缘镜面：保留渐变实心的可读性，同时透出顶部光线。
                    .strokeBorder(.white.opacity(0.28), lineWidth: 0.5)
                    .overlay {
                        LinearGradient(
                            colors: [.white.opacity(0.32), .clear],
                            startPoint: .top, endPoint: .bottom
                        )
                        .clipShape(RoundedRectangle(cornerRadius: size * 0.28, style: .continuous))
                        .mask {
                            RoundedRectangle(cornerRadius: size * 0.28, style: .continuous)
                                .strokeBorder(lineWidth: size * 0.05)
                        }
                    }
            }
            .shadow(color: tint.opacity(0.25), radius: 10, y: 5)
    }
}

struct StatusPill: View {
    let title: String
    let color: Color
    var icon: String = "circle.fill"

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: icon)
                .font(.system(size: 8, weight: .bold))
                .foregroundStyle(color)
            Text(title)
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .glassEffect(.regular, in: Capsule())
        .overlay {
            Capsule().strokeBorder(.white.opacity(0.12), lineWidth: 0.5)
        }
    }
}

/// 模型权限档位徽标（对齐 freebuff CLI 的 Unlimited / Premium 分组）：
/// Unlimited 为薄荷绿（无限额度），Premium 为紫色（每日 Premium 池）。
struct PermissionBadge: View {
    let label: String
    var isPremium: Bool = false

    private var tint: Color { isPremium ? AppPalette.violet : AppPalette.mint }

    var body: some View {
        Text(label)
            .font(.caption2.weight(.bold))
            .foregroundStyle(.white)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(tint, in: Capsule())
            .overlay {
                Capsule()
                    .strokeBorder(.white.opacity(0.25), lineWidth: 0.5)
            }
    }
}

struct PageHeader: View {
    let icon: String
    let title: String
    let subtitle: String
    var tint: Color = AppPalette.violet
    @ViewBuilder var trailing: () -> AnyView

    init(icon: String, title: String, subtitle: String, tint: Color = AppPalette.violet, @ViewBuilder trailing: @escaping () -> some View = { EmptyView() }) {
        self.icon = icon
        self.title = title
        self.subtitle = subtitle
        self.tint = tint
        self.trailing = { AnyView(trailing()) }
    }

    var body: some View {
        HStack(spacing: 14) {
            IconBadge(systemName: icon, tint: tint, size: 46)
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.title2.weight(.bold))
                Text(subtitle)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            trailing()
        }
    }
}
