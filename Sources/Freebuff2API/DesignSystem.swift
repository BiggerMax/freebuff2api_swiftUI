import SwiftUI

enum AppPalette {
    static let ink = Color(red: 0.10, green: 0.11, blue: 0.15)
    static let violet = Color(red: 0.44, green: 0.32, blue: 0.92)
    static let blue = Color(red: 0.20, green: 0.52, blue: 0.96)
    static let mint = Color(red: 0.16, green: 0.72, blue: 0.58)
    static let warm = Color(red: 0.98, green: 0.60, blue: 0.25)
    static let page = Color(nsColor: .windowBackgroundColor)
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
        .background(.thinMaterial, in: Capsule())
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

struct SoftCardModifier: ViewModifier {
    var padding: CGFloat = 16

    func body(content: Content) -> some View {
        content
            .padding(padding)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .strokeBorder(.primary.opacity(0.07), lineWidth: 1)
            }
    }
}

extension View {
    func softCard(padding: CGFloat = 16) -> some View {
        modifier(SoftCardModifier(padding: padding))
    }
}
