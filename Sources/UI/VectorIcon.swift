import SwiftUI

/// ベクターアイコンの共通描画ヘルパー。
/// ポリゴン座標群を原点 `(0, 0)` 基準の `Path` に 1 回だけ事前構築し、
/// 描画時は `GraphicsContext` の平行移動のみで塗る (毎フレームの座標配列確保・Path 再構築をゼロ化)。
enum VectorIconPath {
    /// フラットな座標列 `[x0, y0, x1, y1, ...]` の配列から、原点基準の閉じた `Path` を作る
    static func fromPolygons(_ polys: [[Double]]) -> Path {
        var path = Path()
        for flat in polys {
            let count = flat.count / 2
            guard count >= 3 else { continue }
            path.move(to: CGPoint(x: flat[0], y: flat[1]))
            var i = 2
            while i + 1 < flat.count {
                path.addLine(to: CGPoint(x: flat[i], y: flat[i + 1]))
                i += 2
            }
            path.closeSubpath()
        }
        return path
    }

    /// 原点基準の `Path` を `center` へ平行移動して偶奇規則で塗る
    static func draw(_ path: Path, in ctx: GraphicsContext, at center: CGPoint, color: Color) {
        var translated = ctx
        translated.translateBy(x: center.x, y: center.y)
        translated.fill(path, with: .color(color), style: FillStyle(eoFill: true))
    }

    /// 原点基準の `Path` を `center` へ平行移動して線で描く
    static func stroke(
        _ path: Path,
        in ctx: GraphicsContext,
        at center: CGPoint,
        color: Color,
        style: StrokeStyle
    ) {
        var translated = ctx
        translated.translateBy(x: center.x, y: center.y)
        translated.stroke(path, with: .color(color), style: style)
    }
}
