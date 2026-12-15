import AppKit
import SwiftUI
import VoiceBarCore

@MainActor
final class HUDViewModel: ObservableObject {
    @Published var state: DictationStatus = .idle
    @Published var level: Float = 0
    @Published var modeLabel: String = "Live"
}

@MainActor
final class FloatingHUDController {
    private var panel: NSPanel?
    private let viewModel = HUDViewModel()

    func show(state: DictationStatus, level: Float, modeLabel: String) {
        viewModel.state = state
        viewModel.level = level
        viewModel.modeLabel = modeLabel

        let panel = ensurePanel()
        positionPanel(panel, for: state)
        panel.orderFrontRegardless()
    }

    func update(state: DictationStatus, level: Float, modeLabel: String) {
        viewModel.state = state
        viewModel.level = level
        viewModel.modeLabel = modeLabel
    }

    func hide() {
        panel?.orderOut(nil)
    }

    private func panelSize(for state: DictationStatus) -> NSSize {
        switch state {
        case .error:
            return NSSize(width: 260, height: 36)
        case .listening(.handsFree):
            return NSSize(width: 124, height: 28)
        case .listening(.pushToTalk), .polishing, .done, .idle:
            return NSSize(width: 96, height: 28)
        }
    }

    private func ensurePanel() -> NSPanel {
        if let existing = panel { return existing }

        let hosting = NSHostingView(rootView: FloatingHUDView(vm: viewModel))
        hosting.frame = NSRect(x: 0, y: 0, width: 96, height: 28)

        let p = NSPanel(
            contentRect: hosting.frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.contentView = hosting
        p.backgroundColor = .clear
        p.isOpaque = false
        p.hasShadow = true
        p.level = .floating
        p.ignoresMouseEvents = true
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        p.isReleasedWhenClosed = false

        self.panel = p
        return p
    }

    private func positionPanel(_ panel: NSPanel, for state: DictationStatus) {
        let mouseLocation = NSEvent.mouseLocation
        let screen = NSScreen.screens.first(where: { NSMouseInRect(mouseLocation, $0.frame, false) })
            ?? NSScreen.main
            ?? NSScreen.screens.first

        guard let visible = screen?.visibleFrame else { return }
        let size = panelSize(for: state)
        let x = visible.midX - (size.width / 2)
        let y = visible.minY + 14
        panel.setFrame(NSRect(x: x, y: y, width: size.width, height: size.height), display: true)
    }
}

struct FloatingHUDView: View {
    @ObservedObject var vm: HUDViewModel

    private let obsidian = Color(red: 0.102, green: 0.102, blue: 0.094)
    private let gold = Color(red: 0.831, green: 0.659, blue: 0.263)
    private let ivory = Color(red: 0.98, green: 0.98, blue: 0.97)

    var body: some View {
        Group {
            switch vm.state {
            case .listening(let trigger):
                HStack(spacing: 7) {
                    WaveformBars(level: vm.level, color: gold)
                    Text(trigger == .handsFree ? "Hands-free" : "Live")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(ivory.opacity(0.92))
                }
                .padding(.horizontal, 11)
                .frame(height: 24)
                .background(pillBackground)

            case .polishing:
                HStack(spacing: 6) {
                    ProgressView()
                        .controlSize(.mini)
                        .tint(gold)
                    Text("Working")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(ivory.opacity(0.92))
                }
                .padding(.horizontal, 11)
                .frame(height: 24)
                .background(pillBackground)

            case .done:
                HStack(spacing: 5) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(gold)
                    Text("Done")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(ivory.opacity(0.92))
                }
                .padding(.horizontal, 11)
                .frame(height: 24)
                .background(pillBackground)

            case .error(let msg):
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(.red)
                    Text(msg)
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(ivory)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .padding(.horizontal, 12)
                .frame(maxWidth: 252, minHeight: 28, maxHeight: 30)
                .background(pillBackground)

            case .idle:
                EmptyView()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var pillBackground: some View {
        Capsule()
            .fill(obsidian.opacity(0.92))
            .overlay(
                Capsule()
                    .strokeBorder(gold.opacity(0.45), lineWidth: 0.75)
            )
    }
}

struct WaveformBars: View {
    let level: Float
    let color: Color

    private let weights: [CGFloat] = [0.5, 1.0, 0.78, 0.48]

    var body: some View {
        HStack(spacing: 2) {
            ForEach(0..<weights.count, id: \.self) { idx in
                let dynamic = max(0.2, min(1.0, CGFloat(level) * weights[idx] + 0.15))
                RoundedRectangle(cornerRadius: 1.2)
                    .fill(color)
                    .frame(width: 2.2, height: 4 + (10 * dynamic))
                    .animation(.easeOut(duration: 0.08), value: level)
            }
        }
        .frame(width: 16, height: 14)
    }
}
