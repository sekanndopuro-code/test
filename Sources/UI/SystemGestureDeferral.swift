import SwiftUI
import UIKit

// MARK: - 音ゲー向けシステムジェスチャ遅延 (ホームバー半透明・2段階スワイプ保護)
//
// iPadOS / iOS で音ゲーや譜面編集を行う際、画面端 (特に下端のホームバー) に触れただけで
// ホーム画面へ戻ったり、Dock / コントロールセンターが反応したりする誤操作を防ぐ。
//
// ポイント:
//   1) `.persistentSystemOverlays(.visible)` でホームバーの自動非表示 (`prefersHomeIndicatorAutoHidden`)
//      を確実に OFF にする。自動非表示が ON だと iOS/iPadOS は下端のジェスチャ遅延を無効化してしまう。
//   2) `.defersSystemGestures(on: .all)` で上下左右すべての端を遅延対象にする。
//      ホームバーは半透明 (暗め) の状態で待機し、1 回目のスワイプでは白く点灯するだけで
//      アプリ側へタッチが届き、明確に上へ持ち上げ直さない限りホームへ戻らない。
//   3) `fullScreenCover` / `fileImporter` / バックグラウンド復帰後にも UIKit へ再通知する
//      `SystemGestureDeferralViewController` を背面に置く。

private struct RhythmGameEdgeProtectionModifier: ViewModifier {
    func body(content: Content) -> some View {
        content
            .statusBarHidden(true)
            .persistentSystemOverlays(.visible)
            .defersSystemGestures(on: .all)
            .background(SystemGestureDeferralReinforcer())
    }
}

extension View {
    /// ホームバーを半透明の遅延状態に保ち、画面端の誤スワイプを防ぐ
    func rhythmGameEdgeProtection() -> some View {
        modifier(RhythmGameEdgeProtectionModifier())
    }
}

private struct SystemGestureDeferralReinforcer: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> SystemGestureDeferralViewController {
        SystemGestureDeferralViewController()
    }

    func updateUIViewController(_ uiViewController: SystemGestureDeferralViewController, context: Context) {
        uiViewController.requestSystemGestureUpdate()
    }
}

final class SystemGestureDeferralViewController: UIViewController {
    override var preferredScreenEdgesDeferringSystemGestures: UIRectEdge { .all }
    override var prefersHomeIndicatorAutoHidden: Bool { false }
    override var prefersStatusBarHidden: Bool { true }

    override func loadView() {
        let v = UIView()
        v.backgroundColor = .clear
        v.isUserInteractionEnabled = false
        view = v
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleDidBecomeActive),
            name: UIApplication.didBecomeActiveNotification,
            object: nil
        )
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        requestSystemGestureUpdate()
    }

    override func didMove(toParent parent: UIViewController?) {
        super.didMove(toParent: parent)
        requestSystemGestureUpdate()
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    @objc private func handleDidBecomeActive() {
        requestSystemGestureUpdate()
    }

    /// 自身と上位のホスティング UIViewController にエッジ遅延・ホームバー状態の再評価を促す
    func requestSystemGestureUpdate() {
        var current: UIViewController? = self
        while let vc = current {
            vc.setNeedsUpdateOfScreenEdgesDeferringSystemGestures()
            vc.setNeedsUpdateOfHomeIndicatorAutoHidden()
            vc.setNeedsStatusBarAppearanceUpdate()
            current = vc.parent
        }
    }
}
