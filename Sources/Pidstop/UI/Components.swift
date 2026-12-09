import AppKit
import SwiftUI

// MARK: - Layout

/// Wraps children onto multiple lines (used for port chips).
struct FlowLayout: Layout {
    var spacing: CGFloat = 4
    var lineSpacing: CGFloat = 4
    /// Caps the first child (e.g. a label) so the following chips still fit next to it.
    var leadingMaxWidth: CGFloat?

    private func childProposal(for index: Int, width: CGFloat) -> ProposedViewSize {
        ProposedViewSize(width: index == 0 ? min(width, leadingMaxWidth ?? width) : width, height: nil)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var x: CGFloat = 0, y: CGFloat = 0, lineHeight: CGFloat = 0, widest: CGFloat = 0
        for (i, view) in subviews.enumerated() {
            let size = view.sizeThatFits(childProposal(for: i, width: maxWidth))
            if x > 0 && x + size.width > maxWidth {
                y += lineHeight + lineSpacing
                x = 0
                lineHeight = 0
            }
            x += size.width + spacing
            lineHeight = max(lineHeight, size.height)
            widest = max(widest, x - spacing)
        }
        return CGSize(width: min(widest, maxWidth), height: y + lineHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x: CGFloat = 0, y: CGFloat = 0, lineHeight: CGFloat = 0
        for (i, view) in subviews.enumerated() {
            let size = view.sizeThatFits(childProposal(for: i, width: bounds.width))
            if x > 0 && x + size.width > bounds.width {
                y += lineHeight + lineSpacing
                x = 0
                lineHeight = 0
            }
            view.place(at: CGPoint(x: bounds.minX + x, y: bounds.minY + y), proposal: ProposedViewSize(size))
            x += size.width + spacing
            lineHeight = max(lineHeight, size.height)
        }
    }
}

struct HeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = nextValue() }
}

// MARK: - Buttons

struct IconButton: View {
    let systemName: String
    let help: String
    var tint: Color = .secondary
    var hoverTint: Color = .primary
    var size: CGFloat = 12
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: size, weight: .semibold))
                .foregroundStyle(hovering ? hoverTint : tint)
                .frame(width: 26, height: 24)
                .background(RoundedRectangle(cornerRadius: 7).fill(Color.primary.opacity(hovering ? 0.1 : 0)))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.12), value: hovering)
    }
}

/// Shows an app's real icon (VS Code, iTerm …) as a button.
struct AppIconButton: View {
    let bundleID: String
    let help: String
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Group {
                if let icon = AppCatalog.icon(for: bundleID) {
                    Image(nsImage: icon).resizable().interpolation(.high)
                } else if bundleID.hasPrefix("cli:") {
                    // Terminal editors (Neovim, Helix …) have no app icon.
                    Image(systemName: "chevron.left.forwardslash.chevron.right").font(.system(size: 11, weight: .semibold))
                } else {
                    Image(systemName: "app.dashed").font(.system(size: 12))
                }
            }
            .frame(width: 18, height: 18)
            .frame(width: 26, height: 24)
            .background(RoundedRectangle(cornerRadius: 7).fill(Color.primary.opacity(hovering ? 0.1 : 0)))
            .scaleEffect(hovering ? 1.08 : 1)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
        .onHover { hovering = $0 }
        .animation(.spring(duration: 0.2), value: hovering)
    }
}

/// Destructive button that needs a second click within 3 s.
struct ConfirmButton: View {
    let systemName: String
    let help: String
    var title: String?
    var confirmTitle = "Sure?"
    let action: () -> Void
    @State private var armed = false
    @State private var hovering = false

    var body: some View {
        Button {
            if armed {
                armed = false
                action()
            } else {
                armed = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 3) { armed = false }
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: armed ? "exclamationmark.triangle.fill" : systemName)
                    .font(.system(size: 11.5, weight: .semibold))
                if armed {
                    Text(confirmTitle).font(.system(size: 11, weight: .semibold))
                } else if let title {
                    Text(title).font(.system(size: 11, weight: .medium))
                }
            }
            .foregroundStyle(armed ? Color.white : (hovering ? Color.red : Color.secondary))
            .padding(.horizontal, armed || title != nil ? 7 : 0)
            .frame(minWidth: 26, minHeight: 24)
            .background(
                RoundedRectangle(cornerRadius: 7)
                    .fill(armed ? Color.red : Color.red.opacity(hovering ? 0.12 : 0))
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(armed ? "Click again to confirm" : help)
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.15), value: armed)
        .animation(.easeOut(duration: 0.12), value: hovering)
    }
}

// MARK: - Chips & badges

struct Pill: View {
    let text: String
    var systemName: String?
    var tint: Color = .secondary

    var body: some View {
        HStack(spacing: 3) {
            if let systemName { Image(systemName: systemName).font(.system(size: 8.5, weight: .bold)) }
            Text(text).font(.system(size: 10, weight: .semibold)).lineLimit(1)
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .foregroundStyle(tint)
        .background(Capsule().fill(tint.opacity(0.13)))
    }
}

struct PortChip: View {
    let port: PortRef
    let action: () -> Void
    @State private var hovering = false

    private var tint: Color {
        switch port.kind {
        case .http: return .accentColor
        case .service: return .purple
        case .debug: return .orange
        }
    }

    private var suffix: String? {
        switch port.kind {
        case .http: return nil
        case .service(let s): return s
        case .debug: return "debug"
        }
    }

    private var helpText: String {
        let who = "\(port.ownerLabel) · PID \(port.pid)"
        let reach = port.scope == .any ? "\nAlso reachable from your LAN" : ""
        return port.kind.opensInBrowser
            ? "Open http://localhost:\(port.port)\n\(who)\(reach)"
            : "Copy localhost:\(port.port)\n\(who)\(reach)"
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 3) {
                Text(verbatim: ":\(port.port)").font(.system(size: 11, weight: .semibold, design: .monospaced))
                if let suffix {
                    Text(suffix).font(.system(size: 9.5, weight: .medium)).opacity(0.75)
                }
                if hovering {
                    Image(systemName: port.kind.opensInBrowser ? "arrow.up.right" : "doc.on.doc")
                        .font(.system(size: 8, weight: .bold))
                        .transition(.scale.combined(with: .opacity))
                }
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 2.5)
            .foregroundStyle(tint)
            .background(Capsule().fill(tint.opacity(hovering ? 0.24 : 0.12)))
            .overlay(Capsule().strokeBorder(tint.opacity(hovering ? 0.35 : 0), lineWidth: 0.5))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help(helpText)
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.12), value: hovering)
    }
}

/// Who started a process. Only "orphaned" gets a coloured pill — everything else stays quiet.
struct LauncherBadge: View {
    let launcher: Launcher

    var body: some View {
        switch launcher {
        case .orphan:
            Pill(text: "orphaned", systemName: "exclamationmark.triangle.fill", tint: .orange)
                .help("The terminal that started this is gone – it keeps running unnoticed in the background.")
        case .agent(let n), .agentTool(let n):
            quiet(n, "sparkle", tint: .pink).help("Started by \(n)")
        case .terminal(let n):
            quiet(n, "terminal")
        case .editorTerminal(let n):
            quiet(n, "chevron.left.forwardslash.chevron.right").help("Running in the \(n) integrated terminal")
        case .editor(let n):
            quiet(n, "puzzlepiece.extension")
        case .app(let n):
            quiet(n, "app")
        case .pidstop:
            quiet("Pidstop", nil, tint: .green)
                .help("Restarted by Pidstop – output goes to a log file")
        case .gitHook:
            quiet("git", "arrow.triangle.branch")
        }
    }

    /// `symbol: nil` shows Pidstop's own stopwatch instead of an SF Symbol.
    private func quiet(_ text: String, _ symbol: String?, tint: Color? = nil) -> some View {
        HStack(spacing: 3) {
            if let symbol {
                Image(systemName: symbol).font(.system(size: 8.5, weight: .semibold))
            } else {
                StopwatchMark(height: 10.5)
            }
            Text(text).font(.system(size: 10.5, weight: .medium)).lineLimit(1)
        }
        .foregroundStyle(tint ?? Color.secondary)
    }
}

/// Framework-specific icon in a tinted rounded square.
struct TaskIcon: View {
    let tags: [String]
    let hasPorts: Bool
    var orphan = false

    private var style: (String, Color) {
        for tag in tags {
            switch tag {
            case "Vite": return ("bolt.fill", .purple)
            case "Next.js": return ("n.square.fill", .primary)
            case "Nuxt", "Astro": return ("sparkles", .green)
            case "Ionic", "Capacitor", "Expo", "React Native", "Metro": return ("iphone", .blue)
            case "Electron": return ("atom", .teal)
            case "Storybook": return ("book.fill", .pink)
            case "Headless Browser", "Playwright": return ("globe", .orange)
            case "http.server", "Django", "Flask", "Uvicorn": return ("chevron.left.forwardslash.chevron.right", .yellow)
            case "MongoDB": return ("leaf.fill", .green)
            case "Redis": return ("cylinder.split.1x2.fill", .red)
            case "MinIO": return ("externaldrive.fill", .pink)
            case "Postgres", "MySQL": return ("cylinder.fill", .blue)
            case "ADB", "Tizen SDB": return ("antenna.radiowaves.left.and.right", .green)
            case "SSH tunnel": return ("network", .indigo)
            case "Docker": return ("shippingbox.fill", .blue)
            case "Vitest", "Jest": return ("checkmark.seal.fill", .green)
            case "Webpack": return ("cube.fill", .blue)
            case "Rails": return ("tram.fill", .red)
            case "Debugger": return ("ladybug.fill", .orange)
            default: continue
            }
        }
        return hasPorts ? ("server.rack", .gray) : ("gearshape.2.fill", .gray)
    }

    var body: some View {
        let (symbol, tint) = style
        Image(systemName: symbol)
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(tint)
            .frame(width: 26, height: 26)
            .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(tint.opacity(0.14)))
            .overlay(alignment: .bottomTrailing) {
                if orphan {
                    Circle()
                        .fill(Color.orange)
                        .frame(width: 7, height: 7)
                        .overlay(Circle().strokeBorder(Color(nsColor: .windowBackgroundColor), lineWidth: 1.5))
                        .offset(x: 2, y: 2)
                }
            }
    }
}

struct SectionCard<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 0) { content }
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color.primary.opacity(0.035))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
            )
    }
}
