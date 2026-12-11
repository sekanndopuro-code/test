import SwiftUI

/// Edit モードでレイヤー2が存在する間、レーン上部 (BPM特定モードの HUD と同じ位置) に表示する
/// コンパクトな Layer 1 / Layer 2 切替バー。
struct LayerSwitchOverlay: View {
    let state: EditorState

    @Environment(\.editorCompact) private var compact
    @Environment(\.designScale) private var designScale

    /// iPhone 横画面では DesignCanvas が縮小されるため、文字とボタン高さを補正して押しやすくする
    private var hudScale: CGFloat {
        let baseK: CGFloat = compact ? min(1.75, max(1.35, 0.78 / max(0.38, designScale))) : 1.0
        return baseK * 1.1
    }

    private func sz(_ v: CGFloat) -> CGFloat {
        (v * hudScale * 10.0).rounded() / 10.0
    }

    private var borderW: CGFloat {
        compact ? 1.4 : 0.9
    }

    var body: some View {
        let l1Count = state.layerNoteCount(1)
        let l2Count = state.layerNoteCount(2)
        let active = state.activeLayer

        HStack(spacing: sz(6)) {
            layerButton(
                title: "Layer 1",
                count: l1Count,
                isActive: active == 1
            ) {
                state.switchLayer(to: 1)
            }

            layerButton(
                title: "Layer 2",
                count: l2Count,
                isActive: active == 2
            ) {
                state.switchLayer(to: 2)
            }
        }
        .padding(.horizontal, sz(8))
        .padding(.vertical, sz(5))
        .background(
            RoundedRectangle(cornerRadius: sz(10), style: .continuous)
                .fill(Color.black.opacity(0.76))
        )
        .overlay(
            RoundedRectangle(cornerRadius: sz(10), style: .continuous)
                .stroke(Color.white.opacity(0.24), lineWidth: borderW)
        )
        .padding(.top, sz(6))
        .padding(.horizontal, sz(8))
    }

    private func layerButton(
        title: String,
        count: Int,
        isActive: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: sz(5)) {
                Text(title)
                    .font(.system(size: sz(13), weight: isActive ? .bold : .semibold))
                    .foregroundColor(isActive ? .white : Color.white.opacity(0.68))
                Text("\(count)")
                    .font(.system(size: sz(11), weight: .semibold, design: .monospaced))
                    .foregroundColor(isActive ? Color.white.opacity(0.95) : Color.white.opacity(0.5))
                    .padding(.horizontal, sz(5))
                    .padding(.vertical, sz(1))
                    .background(
                        Capsule()
                            .fill(isActive ? Color.white.opacity(0.22) : Color.white.opacity(0.08))
                    )
            }
            .padding(.horizontal, sz(11))
            .padding(.vertical, sz(6))
            .frame(minHeight: compact ? (28.0 * hudScale).rounded() : nil)
            .background(
                RoundedRectangle(cornerRadius: sz(7), style: .continuous)
                    .fill(isActive ? Color.panelBlue : Color.white.opacity(0.07))
            )
            .overlay(
                RoundedRectangle(cornerRadius: sz(7), style: .continuous)
                    .stroke(
                        isActive ? Color.panelBlue.opacity(0.95) : Color.white.opacity(0.16),
                        lineWidth: borderW
                    )
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
