import SwiftUI

/// 本家風テスト開始選択ダイアログ (「この位置からテストする」「曲の最初からテストする」「戻る」)
private struct TestChoiceBarShape: Shape {
    func path(in r: CGRect) -> Path {
        var p = Path()
        p.move(to: CGPoint(x: r.minX, y: r.minY))
        p.addLine(to: CGPoint(x: r.maxX - 13.5, y: r.minY))
        p.addLine(to: CGPoint(x: r.maxX, y: r.minY + 13.5))
        p.addLine(to: CGPoint(x: r.maxX, y: r.maxY))
        p.addLine(to: CGPoint(x: r.minX + 8, y: r.maxY))
        p.addLine(to: CGPoint(x: r.minX + 8, y: r.minY + 26.5))
        p.addLine(to: CGPoint(x: r.minX, y: r.minY + 18))
        p.closeSubpath()
        return p
    }
}

private struct TestDialogPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.opacity(configuration.isPressed ? 0.55 : 1)
    }
}

struct TestStartDialog: View {
    let state: EditorState

    private static let barW: CGFloat = 572
    private static let barH: CGFloat = 50
    private static let backW: CGFloat = 192.75
    private static let backH: CGFloat = 50.75
    private static let designW: CGFloat = 620
    private static let designH: CGFloat = 360

    var body: some View {
        ZStack {
            BackdropBlur()
            Color.black.opacity(0.25)
                .contentShape(Rectangle())
                .onTapGesture {}
            GeometryReader { proxy in
                let scale = min(1, (proxy.size.width - 24) / Self.designW, (proxy.size.height - 24) / Self.designH)
                VStack(spacing: 0) {
                    choiceBar("この位置からテストする") {
                        state.startTestPlay(fromBeginning: false)
                    }
                    Spacer().frame(height: 16)
                    choiceBar("曲の最初からテストする") {
                        state.startTestPlay(fromBeginning: true)
                    }
                    Spacer().frame(height: 160)
                    backButton("戻る") {
                        state.showTestDialog = false
                    }
                }
                .frame(width: Self.designW, height: Self.designH)
                .scaleEffect(scale)
                .position(x: proxy.size.width / 2, y: proxy.size.height / 2)
            }
        }
        .ignoresSafeArea()
        .transaction { $0.animation = nil }
    }

    private func choiceBar(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            ZStack {
                TestChoiceBarShape().fill(Color.black.opacity(0.65))
                TestChoiceBarShape().stroke(Color.white.opacity(0.35), lineWidth: 1.0)
                Text(title)
                    .font(.system(size: 20, weight: .regular))
                    .foregroundColor(.white)
            }
            .frame(width: Self.barW, height: Self.barH)
            .contentShape(Rectangle())
        }
        .buttonStyle(TestDialogPressStyle())
    }

    private func backButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 22, weight: .light))
                .foregroundColor(.white)
                .frame(width: Self.backW, height: Self.backH)
                .background(Color.black.opacity(0.25))
                .overlay(Rectangle().strokeBorder(Color.white, lineWidth: 1.75))
                .contentShape(Rectangle())
        }
        .buttonStyle(TestDialogPressStyle())
    }
}
