import Foundation
import Metal
import UIKit

/// `SlideSkin.shared` の全スキン画像を Metal `MTLTexture` 化してキャッシュするストア。
/// ・数字 (`num0...12`) は白テクスチャ 1 セットのみ保持し、Score 青 / Acc 赤の着色は GPU シェーダの `tint` でゼロコスト適用する。
/// ・フレーム冒頭で `snapshot()` を 1 回だけ取得することで、120Hz 描画ループ中の `NSLock` 取得と文字列生成をゼロ化する。
/// ・バックグラウンド事前ロード (`prepareAsync()`) によりテストプレイ初回起動時のメインスレッドフリーズを防止する。
/// ・メモリ警告を受け取ったら即座にテクスチャキャッシュを解放し、次回必要時に再生成する。
final class SlideSkinMetal: @unchecked Sendable {
    static let shared = SlideSkinMetal()

    /// 1 フレームの描画中にロックなし・文字列生成なしで参照できるテクスチャスナップショット
    struct Snapshot {
        var bar0: MTLTexture? = nil
        var judgeLine: MTLTexture? = nil
        var note0: MTLTexture? = nil
        var note1: MTLTexture? = nil
        var note3: MTLTexture? = nil
        var hp0: MTLTexture? = nil
        var hp1: MTLTexture? = nil
        var numbers: [MTLTexture?] = Array(repeating: nil, count: 13)
        var combos: [MTLTexture?] = Array(repeating: nil, count: 10)
        var judges: [MTLTexture?] = Array(repeating: nil, count: 4)
        var lights: [MTLTexture?] = Array(repeating: nil, count: 16)
        var light2s: [MTLTexture?] = Array(repeating: nil, count: 13)
    }

    private let lock = NSLock()
    private var textures: [String: MTLTexture] = [:]
    private var cachedSnapshot = Snapshot()
    private var memoryObserver: NSObjectProtocol?

    private init() {
        memoryObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.clearCache()
        }
    }

    deinit {
        if let obs = memoryObserver {
            NotificationCenter.default.removeObserver(obs)
        }
    }

    func clearCache() {
        lock.lock()
        textures.removeAll()
        cachedSnapshot = Snapshot()
        lock.unlock()
    }

    /// 描画フレーム冒頭で 1 回だけ呼ぶ高速スナップショット取得
    func snapshot() -> Snapshot {
        lock.lock()
        let snap = cachedSnapshot
        lock.unlock()
        return snap
    }

    private func storeInSnapshotLocked(_ name: String, tex: MTLTexture) {
        switch name {
        case "bar0": cachedSnapshot.bar0 = tex
        case "judge": cachedSnapshot.judgeLine = tex
        case "note0": cachedSnapshot.note0 = tex
        case "note1": cachedSnapshot.note1 = tex
        case "note3": cachedSnapshot.note3 = tex
        case "hp0": cachedSnapshot.hp0 = tex
        case "hp1": cachedSnapshot.hp1 = tex
        default:
            if name.hasPrefix("light2_"), let idx = Int(name.dropFirst(7)), idx >= 0, idx < cachedSnapshot.light2s.count {
                cachedSnapshot.light2s[idx] = tex
            } else if name.hasPrefix("light"), let idx = Int(name.dropFirst(5)), idx >= 0, idx < cachedSnapshot.lights.count {
                cachedSnapshot.lights[idx] = tex
            } else if name.hasPrefix("combo"), let idx = Int(name.dropFirst(5)), idx >= 0, idx < cachedSnapshot.combos.count {
                cachedSnapshot.combos[idx] = tex
            } else if name.hasPrefix("num"), let idx = Int(name.dropFirst(3)), idx >= 0, idx < cachedSnapshot.numbers.count {
                cachedSnapshot.numbers[idx] = tex
            } else if name.hasPrefix("score"), let idx = Int(name.dropFirst(5)), idx >= 0, idx < cachedSnapshot.judges.count {
                cachedSnapshot.judges[idx] = tex
            }
        }
    }

    func texture(_ name: String) -> MTLTexture? {
        lock.lock()
        if let cached = textures[name] {
            lock.unlock()
            return cached
        }
        lock.unlock()

        guard let ctx = MetalContext.shared,
              let cg = SlideSkin.shared.image(name),
              let tex = ctx.makeTexture(from: cg) else {
            return nil
        }

        lock.lock()
        textures[name] = tex
        storeInSnapshotLocked(name, tex: tex)
        lock.unlock()
        return tex
    }

    func light(_ i: Int) -> MTLTexture? { texture("light\(i)") }
    func light2(_ i: Int) -> MTLTexture? { texture("light2_\(i)") }
    func combo(_ i: Int) -> MTLTexture? { texture("combo\(i)") }
    func number(_ i: Int) -> MTLTexture? { texture("num\(i)") }
    func judge(_ i: Int) -> MTLTexture? { texture("score\(i)") }

    /// 全スキンテクスチャをバックグラウンドスレッドで事前デコード＆GPU アップロードする
    func prepareAsync() {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            for name in SlideSkin.shared.allImageNames() {
                _ = self.texture(name)
            }
        }
    }
}
