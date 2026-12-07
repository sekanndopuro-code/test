import UIKit

// MARK: - タッチエフェクト描画 (SETTING の「タッチエフェクト」)
//
// 指を置いた位置に出す演出。UIWindow へのジェスチャ装着は WindowTouchHook.swift に統合し、
// ここでは最前面 CALayer のプール描画のみを担当する。
//   - 指を置いた瞬間: 白い輪 (直径 90pt・線 3pt) が、0.5 倍 → 1.5 倍に広がりながら 0.3 秒で透明になる
//   - 触れている間:   赤い半透明の丸 (直径 56pt) が、指についてくる

final class TouchEffectRenderer {
    weak var window: UIWindow?

    private let canvas = UIView()                           // 画面全体を覆う、タッチを通す透明な層
    private var dots: [ObjectIdentifier: CALayer] = [:]     // 触れている指ごとの赤い丸
    private var freeDots: [CALayer] = []                    // 使い回し用
    private var freeRings: [CALayer] = []
    private var liveRings = 0

    private static let dotSize: CGFloat = 56
    private static let ringSize: CGFloat = 90
    private static let ringTime: CFTimeInterval = 0.3
    private static let maxRings = 32                        // 連打しても、同時に出す輪はこの数まで

    init(window: UIWindow) {
        self.window = window
        canvas.isUserInteractionEnabled = false
        canvas.frame = window.bounds
        canvas.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        window.addSubview(canvas)
    }

    func remove() {
        canvas.removeFromSuperview()
        dots.removeAll()
        freeDots.removeAll()
        freeRings.removeAll()
    }

    // MARK: タッチ

    func began(_ t: UITouch) {
        guard let window = window else { return }
        window.bringSubviewToFront(canvas)          // シートなどが後から載っても、いちばん手前に見えるように
        let id = ObjectIdentifier(t)
        if let old = dots.removeValue(forKey: id) {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            old.isHidden = true
            CATransaction.commit()
            freeDots.append(old)
        }
        let p = t.location(in: window)
        let d = freeDots.popLast() ?? makeDot()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        d.position = p
        d.isHidden = false
        CATransaction.commit()
        dots[id] = d
        spawnRing(at: p)
    }

    func moved(_ t: UITouch) {
        guard let window = window, let d = dots[ObjectIdentifier(t)] else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        d.position = t.location(in: window)
        CATransaction.commit()
    }

    func ended(_ t: UITouch) {
        guard let d = dots.removeValue(forKey: ObjectIdentifier(t)) else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        d.isHidden = true
        CATransaction.commit()
        freeDots.append(d)
    }

    /// システム割り込み・非アクティブ化時に、指離しが届かなかった全ドットを回収する
    func cancelAll() {
        guard !dots.isEmpty else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (_, d) in dots {
            d.isHidden = true
            freeDots.append(d)
        }
        CATransaction.commit()
        dots.removeAll()
    }

    // MARK: 層

    private func makeDot() -> CALayer {
        let d = CALayer()
        d.bounds = CGRect(x: 0, y: 0, width: Self.dotSize, height: Self.dotSize)
        d.cornerRadius = Self.dotSize / 2
        d.backgroundColor = UIColor(red: 1, green: 0.3, blue: 0.35, alpha: 0.45).cgColor     // テストプレイと同じ色
        d.zPosition = 3
        d.isHidden = true
        canvas.layer.addSublayer(d)
        return d
    }

    private func makeRing() -> CALayer {
        let r = CALayer()
        r.bounds = CGRect(x: 0, y: 0, width: Self.ringSize, height: Self.ringSize)
        r.cornerRadius = Self.ringSize / 2
        r.borderWidth = 3
        r.borderColor = UIColor.white.cgColor
        r.zPosition = 4
        r.isHidden = true
        canvas.layer.addSublayer(r)
        return r
    }

    /// 白い輪: 0.5 倍 → 1.5 倍、不透明 → 透明 (0.3 秒、一定の速さ)。動きは Core Animation が描く
    private func spawnRing(at p: CGPoint) {
        guard liveRings < Self.maxRings else { return }
        let r = freeRings.popLast() ?? makeRing()
        liveRings += 1

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        r.position = p
        r.isHidden = false
        r.opacity = 0
        r.transform = CATransform3DMakeScale(1.5, 1.5, 1)
        CATransaction.commit()

        let scale = CABasicAnimation(keyPath: "transform.scale")
        scale.fromValue = 0.5
        scale.toValue = 1.5
        scale.duration = Self.ringTime
        scale.timingFunction = CAMediaTimingFunction(name: .linear)

        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 1.0
        fade.toValue = 0.0
        fade.duration = Self.ringTime
        fade.timingFunction = CAMediaTimingFunction(name: .linear)

        let group = CAAnimationGroup()
        group.animations = [scale, fade]
        group.duration = Self.ringTime
        r.add(group, forKey: "touchRing")

        DispatchQueue.main.asyncAfter(deadline: .now() + Self.ringTime + 0.05) { [weak self, weak r] in
            guard let self = self, let r = r else { return }
            r.removeAllAnimations()
            r.isHidden = true
            self.liveRings = max(0, self.liveRings - 1)
            self.freeRings.append(r)
        }
    }
}
