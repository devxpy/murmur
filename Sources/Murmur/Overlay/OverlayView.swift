import SwiftUI

struct OverlayView: View {
    @ObservedObject var model: OverlayModel

    var body: some View {
        content
            .padding(14)
            .frame(width: width)
            .background(VisualEffectBackground())
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.12), lineWidth: 1)
            )
    }

    private var width: CGFloat {
        switch model.phase {
        case .listening, .finalizing: return model.hasText ? 480 : 260
        case .pending: return 480
        default: return 360
        }
    }

    @ViewBuilder private var content: some View {
        switch model.phase {
        case .hidden:
            EmptyView()
        case .listening, .finalizing:
            listening
        case .pending:
            pending
        case .error(let message):
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundColor(.yellow)
                Text(message).font(.system(size: 13)).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
        }
    }

    private var listening: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                LevelMeter(level: model.phase == .listening ? model.level : 0)
                Text(model.phase == .finalizing ? "Finishing…"
                     : model.handsFree ? "Hands-free · tap \(model.hotkeyName) to stop" : "Listening")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(.secondary)
                Spacer(minLength: 4)
                if let name = model.targetAppName {
                    Label(name, systemImage: "arrow.turn.down.right")
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                } else {
                    Label("Copy", systemImage: "doc.on.clipboard")
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                }
            }
            if model.hasText {
                (Text(model.displayCommitted + (model.committed.isEmpty ? "" : " "))
                    + Text(model.partial).foregroundColor(.secondary))
                    .font(.system(size: 14))
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private var pending: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Image(systemName: "cursorarrow.click.2").foregroundColor(.accentColor)
                Text(model.pendingNote)
                    .font(.system(size: 12))
                    .foregroundColor(.secondary)
                Spacer()
                Button { model.onClose?() } label: { Image(systemName: "xmark") }
                    .buttonStyle(.plain)
                    .foregroundColor(.secondary)
            }
            TextEditor(text: $model.pendingText)
                .font(.system(size: 14))
                .scrollContentBackground(.hidden)
                .padding(6)
                .frame(height: 130)
                .background(Color.black.opacity(0.18))
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            HStack {
                Text("Esc to dismiss").font(.system(size: 11)).foregroundColor(.secondary)
                Spacer()
                Button("Close") { model.onClose?() }
                    .keyboardShortcut(.cancelAction)
                Button(model.copied ? "Copied" : "Copy") { model.onCopy?() }
                    .keyboardShortcut(.return, modifiers: .command)
                    .buttonStyle(.borderedProminent)
            }
        }
    }
}

private struct LevelMeter: View {
    let level: Float
    private let weights: [CGFloat] = [0.5, 0.8, 1.0, 0.75, 0.55]

    var body: some View {
        HStack(spacing: 2) {
            ForEach(0..<weights.count, id: \.self) { i in
                Capsule()
                    .fill(Color.accentColor)
                    .frame(width: 3, height: 4 + CGFloat(level) * 16 * weights[i])
            }
        }
        .frame(height: 20)
        .animation(.easeOut(duration: 0.08), value: level)
    }
}

private struct VisualEffectBackground: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .hudWindow
        view.blendingMode = .behindWindow
        view.state = .active
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {}
}
