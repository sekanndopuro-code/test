import Foundation
import Metal
import UIKit

/// `SlideSkin.shared` の全スキン画像を Metal `MTLTexture` 化してキャッシュするストア。
/// ・数字 (`num0...12`) は白テクスチャ 1 セットのみ保持し、Score 青 / Acc 赤の着色は GPU シェーダの `tint` でゼロコスト適用する。
/// ・バックグラウンド事前ロード (`prepareAsync()`) によりテストプレイ初回起動時のメインスレッドフリーズを防止する。
/// ・メモリ警告を受け取ったら即座にテクスチャキャッシュを解放し、次回必要時に再生成する。
final class SlideSkinMetal: @unchecked Sendable {
    static let shared = SlideSkinMetal()

    private let lock = NSLock()
    private var textures: [String: MTLTexture] = [:]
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
        lock.unlock()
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
