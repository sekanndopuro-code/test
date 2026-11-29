import SwiftUI
import UIKit
import Observation

/// ソフトウェアキーボードの画面下端との重なり高さ (実寸 pt) を監視する軽量オブザーバ。
/// 従来の `KeyboardLifter` (ルート UIView.transform の強制移動ハック) を撤廃し、
/// 実寸ネイティブオーバーレイ層 (`SidePanelLayer` / `PluginDialogLayer`) のみがこれを使ってクリーンに回避する。
@Observable
final class KeyboardObserver {
    /// 画面下端にドッキングしているキーボードの重なり高さ (実寸 pt)。フローティングや非表示時は 0
    private(set) var overlapHeight: CGFloat = 0
    /// 画面下端にドッキングしているキーボードの上端 Y (ウィンドウ座標の実寸 pt)。非表示・フローティング時は nil
    private(set) var keyboardMinY: CGFloat? = nil

    @ObservationIgnored private var observers: [NSObjectProtocol] = []

    init() {
        let nc = NotificationCenter.default
        observers = [
            nc.addObserver(forName: UIResponder.keyboardWillChangeFrameNotification, object: nil, queue: .main) { [weak self] note in
                self?.handle(note, hidden: false)
            },
            nc.addObserver(forName: UIResponder.keyboardWillHideNotification, object: nil, queue: .main) { [weak self] note in
                self?.handle(note, hidden: true)
            },
        ]
    }

    deinit {
        for o in observers { NotificationCenter.default.removeObserver(o) }
        observers.removeAll()
    }

    private func handle(_ note: Notification, hidden: Bool) {
        let duration = (note.userInfo?[UIResponder.keyboardAnimationDurationUserInfoKey] as? Double) ?? 0.22
        let next: CGFloat
        let nextMinY: CGFloat?
        if hidden {
            next = 0
            nextMinY = nil
        } else if let end = (note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?.cgRectValue {
            let screenH = Self.currentScreenHeight()
            let docked = end.height > 1 && end.minY < screenH - 1 && end.maxY >= screenH - 1
            next = docked ? max(0, screenH - end.minY) : 0
            nextMinY = docked ? end.minY : nil
        } else {
            next = 0
            nextMinY = nil
        }
        guard abs(next - overlapHeight) > 0.5 || nextMinY != keyboardMinY else { return }
        withAnimation(.easeOut(duration: duration)) {
            overlapHeight = next
            keyboardMinY = nextMinY
        }
    }

    private static func currentScreenHeight() -> CGFloat {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let window = scenes.flatMap(\.windows).first(where: \.isKeyWindow) ?? scenes.flatMap(\.windows).first
        return window?.bounds.height ?? UIScreen.main.bounds.height
    }
}
