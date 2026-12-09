import SwiftUI

// MARK: - FX 表示 (擬似テストプレイ) の可視拍範囲計算
//
// Metal 描画パイプライン (`EditorMetalView`) から利用される共有データ型と計算ヘルパー。
// scroll で間隔が伸び縮みし、jump でその先が飛ぶため、見える表示位置の範囲を
// `EffectMap.timeRanges` で時刻範囲に変換し、さらに拍範囲の配列 (`FXRange`) として返す。

/// FX 表示で、画面に見える表示位置に入る「拍の範囲」と、その範囲の 1 拍の画面の高さ
struct FXRange {
    let lo: Double              // 拍
    let hi: Double
    let pxPerBeat: Double       // 範囲の中の 1 拍の画面の高さ (scroll 0 なら 0 = 全部が同じ高さに重なっている)
}

extension LaneRenderer {
    /// 判定を過ぎたノーツを、あと何拍ぶん描いたままにするか (エディタの FX 表示だけ。テストプレイでは、判定を過ぎたらすぐ消える)。
    /// 0 にすると、判定を過ぎた瞬間に消える
    static let fxKeepBeats = 4.0

    /// 画面 (上下に margin ずつ広げた範囲) に見える表示位置に入る、拍の範囲の一覧。
    /// effect が無ければ 1 つだけ (通常の表示と同じ範囲)。scroll / jump の区間ごとに分かれる
    static func fxRanges(_ g: LaneGeo, _ f: FXWarp, minSec: Double = 0.0, totalSec: Double, margin: CGFloat = 24) -> [FXRange] {
        let pps = g.fxPxPerSec(f)
        guard pps.isFinite, pps > 0 else { return [] }
        // 「ノーツの縦幅」を伸ばすと、画面の外にある拍の線の棒も、上へ伸びて画面に掛かる。そのぶん余白を広げる (100% のときは 24pt のまま)
        let m = max(margin, barTopReach(scale: g.noteScale))
        let pLo = f.pNow - Double(g.H - g.playY + m) / pps
        let pHi = f.pNow + Double(g.playY + m) / pps
        let tMin = min(-1.0, minSec - 30.0, f.nowSec - 30.0)
        let tMax = totalSec + 30            // scroll 0 の区間は、時刻の範囲が果てしなく長くなるので、曲の終わりの少し先で切る
        var out: [FXRange] = []
        for r in f.map.timeRanges(p: pLo, pHi) {
            let t0 = max(r.lo, tMin)
            let t1 = min(r.hi, tMax)
            if !(t1 >= t0) { continue }
            let b0 = f.time.beat(atSec: t0)
            let b1 = f.time.beat(atSec: t1)
            let db = b1 - b0
            let slope = abs(f.map.scroll(at: (t0 + t1) / 2))
            // 範囲の中の 1 拍の高さ = |scroll| × 1 拍の秒数 × 1 秒の高さ (BPM が変わる範囲でも、平均で見る)
            let px = db > 1e-9 ? slope * (t1 - t0) * pps / db : slope * g.ppb
            out.append(FXRange(lo: b0, hi: b1, pxPerBeat: px))
        }
        return out
    }
}
