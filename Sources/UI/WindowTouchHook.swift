import SwiftUI
import UIKit
import UIKit.UIGestureRecognizerSubclass

// MARK: - 単一 UIWindow タッチフック (TouchEffect + MultiFingerTap 統合)
//
// 以前は TouchEffectInstaller と MultiFingerTapInstaller がそれぞれ独立に
// UIWindow へ UIGestureRecognizer と UIViewRepresentable を取り付けていた。
// 単一のパッシブジェスチャ (WindowTouchObserver) に統合し、
//   1) タッチエフェクト描画 (TouchEffectRenderer)
//   2) 2 本 / 3 本指タップによる Undo / Redo 判定 (MultiFingerTapStateMachine)
// へ 1 か所から配信する。どちらも OFF のときは UIWindow から完全に取り外す。

struct WindowTouchOverlayInstaller: UIViewRepresentable {
    var touchEffectEnabled: Bool
    var multiFingerEnabled: Bool = false
    var onSequenceBegan: () -> Void = {}
    var onSecondFinger: () -> Void = {}
    var onMultiFingerTap: (Int) -> Void = { _ in }

    func makeUIView(context: Context) -> WindowTouchHostView {
        let v = WindowTouchHostView()
        v.isUserInteractionEnabled = false
        apply(to: v)
        return v
    }

    func updateUIView(_ uiView: WindowTouchHostView, context: Context) {
        apply(to: uiView)
    }

    private func apply(to v: WindowTouchHostView) {
        v.onSequenceBegan = onSequenceBegan
        v.onSecondFinger = onSecondFinger
        v.onMultiFingerTap = onMultiFingerTap
        v.update(touchEffect: touchEffectEnabled, multiFinger: multiFingerEnabled)
    }

    static func dismantleUIView(_ uiView: WindowTouchHostView, coordinator: Void) {
        uiView.teardown()
    }
}

final class WindowTouchHostView: UIView {
    var onSequenceBegan: () -> Void = {}
    var onSecondFinger: () -> Void = {}
    var onMultiFingerTap: (Int) -> Void = { _ in }

    private var touchEffectEnabled = false
    private var multiFingerEnabled = false
    private var observer: WindowTouchObserver?
    private var effectRenderer: TouchEffectRenderer?
    private var tapMachine = MultiFingerTapStateMachine()
    private var resignObserver: NSObjectProtocol?

    override init(frame: CGRect) {
        super.init(frame: frame)
        resignObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.willResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.resetActiveTouches()
        }
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
    }

    deinit {
        if let resignObserver = resignObserver {
            NotificationCenter.default.removeObserver(resignObserver)
        }
    }

    private func resetActiveTouches() {
        effectRenderer?.cancelAll()
        tapMachine.reset()
        onSequenceBegan()
    }

    func update(touchEffect: Bool, multiFinger: Bool) {
        let wasMultiFinger = multiFingerEnabled
        let changed = (touchEffect != touchEffectEnabled) || (multiFinger != multiFingerEnabled)
        touchEffectEnabled = touchEffect
        multiFingerEnabled = multiFinger
        if !multiFinger {
            tapMachine.reset()
            if wasMultiFinger { onSequenceBegan() }
        }
        if changed { sync() }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        sync()
    }

    func teardown() {
        if let o = observer {
            o.view?.removeGestureRecognizer(o)
            o.onBegan = nil
            o.onMoved = nil
            o.onEnded = nil
            o.onReset = nil
        }
        observer = nil
        effectRenderer?.remove()
        effectRenderer = nil
        tapMachine.reset()
        onSequenceBegan()
    }

    private func sync() {
        guard let w = window, (touchEffectEnabled || multiFingerEnabled) else {
            teardown()
            return
        }

        // タッチエフェクト描画層の同期
        if touchEffectEnabled {
            if effectRenderer == nil || effectRenderer?.window !== w {
                effectRenderer?.remove()
                effectRenderer = TouchEffectRenderer(window: w)
            }
        } else {
            effectRenderer?.remove()
            effectRenderer = nil
        }

        // 単一パッシブジェスチャの装着
        if let o = observer, o.view === w { return }
        if let o = observer {
            o.view?.removeGestureRecognizer(o)
        }
        let o = WindowTouchObserver(target: nil, action: nil)
        o.onBegan = { [weak self, weak w] touches in
            guard let self = self, let w = w else { return }
            if self.touchEffectEnabled {
                for t in touches { self.effectRenderer?.began(t) }
            }
            if self.multiFingerEnabled {
                for t in touches {
                    let events = self.tapMachine.touchBegan(
                        id: ObjectIdentifier(t),
                        location: t.location(in: w),
                        timestamp: t.timestamp
                    )
                    self.dispatchTapEvents(events)
                }
            }
        }
        o.onMoved = { [weak self, weak w] touches in
            guard let self = self, let w = w else { return }
            if self.touchEffectEnabled {
                for t in touches { self.effectRenderer?.moved(t) }
            }
            if self.multiFingerEnabled {
                for t in touches {
                    self.tapMachine.touchMoved(id: ObjectIdentifier(t), location: t.location(in: w))
                }
            }
        }
        o.onEnded = { [weak self] touches, cancelled in
            guard let self = self else { return }
            if self.touchEffectEnabled {
                for t in touches { self.effectRenderer?.ended(t) }
            }
            if self.multiFingerEnabled {
                let ids = touches.map { ObjectIdentifier($0) }
                let lastTime = touches.map(\.timestamp).max() ?? 0
                let events = self.tapMachine.touchesEnded(ids: ids, timestamp: lastTime, cancelled: cancelled)
                self.dispatchTapEvents(events)
            }
        }
        o.onReset = { [weak self] in
            self?.resetActiveTouches()
        }
        w.addGestureRecognizer(o)
        observer = o
    }

    private func dispatchTapEvents(_ events: [MultiFingerTapEvent]) {
        for e in events {
            switch e {
            case .sequenceBegan:
                onSequenceBegan()
            case .secondFingerLanded:
                onSecondFinger()
            case .tapped(let count):
                onMultiFingerTap(count)
            }
        }
    }
}

/// 触れた指を見るだけの単一パッシブジェスチャ。
/// どのジェスチャにも止められず、どのジェスチャも止めず、タッチも奪わない。
private final class WindowTouchObserver: UIGestureRecognizer {
    var onBegan: ((Set<UITouch>) -> Void)?
    var onMoved: ((Set<UITouch>) -> Void)?
    var onEnded: ((Set<UITouch>, Bool) -> Void)?
    var onReset: (() -> Void)?
    private var live = Set<ObjectIdentifier>()

    override init(target: Any?, action: Selector?) {
        super.init(target: target, action: action)
        cancelsTouchesInView = false
        delaysTouchesBegan = false
        delaysTouchesEnded = false
    }

    override func canPrevent(_ preventedGestureRecognizer: UIGestureRecognizer) -> Bool { false }
    override func canBePrevented(by preventingGestureRecognizer: UIGestureRecognizer) -> Bool { false }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        for t in touches { live.insert(ObjectIdentifier(t)) }
        onBegan?(touches)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        onMoved?(touches)
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        finish(touches, cancelled: false)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        finish(touches, cancelled: true)
    }

    private func finish(_ touches: Set<UITouch>, cancelled: Bool) {
        for t in touches { live.remove(ObjectIdentifier(t)) }
        onEnded?(touches, cancelled)
        if live.isEmpty && state == .possible { state = .failed }
    }

    override func reset() {
        let hadLive = !live.isEmpty
        live.removeAll()
        if hadLive {
            onReset?()
        }
    }
}
