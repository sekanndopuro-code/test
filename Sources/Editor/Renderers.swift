import SwiftUI
import UIKit

extension Color {
    static let laneCyan = Color(red: 0.0, green: 0.9, blue: 0.9)

    // ── ノーツの色: 本家 Malody のスクリーンショット (iPad Air 4) から実測した値 ──
    // タップ: 外側の明るい水色の縁 → 濃い青緑の帯 → 中心の白に近い水色 (外へ、ごく弱い水色のにじみ)
    static let tapOuter = Color(red: 0.643, green: 0.910, blue: 1.000)
    static let tapMid = Color(red: 0.016, green: 0.443, blue: 0.635)
    static let tapCore = Color(red: 0.816, green: 0.996, blue: 1.000)
    static let tapGlow = Color(red: 0.250, green: 0.800, blue: 1.000)
    // ウィップ: 黄色の縁 → オリーブ色の帯 → 中心の淡い黄色
    static let wipeOuter = Color(red: 0.969, green: 0.992, blue: 0.290)
    static let wipeMid = Color(red: 0.580, green: 0.588, blue: 0.290)
    static let wipeCore = Color(red: 1.000, green: 0.988, blue: 0.773)
    static let wipeGlow = Color(red: 0.950, green: 0.950, blue: 0.250)
    static let wipeFill = Color.wipeOuter // シークバーの密度表示などで使う黄色
    // スライドの点 (白 → 水色の輪 → 白)。本家は、輪ごとに少しずつ透けている (23個の点を背景との回帰で実測):
    // 外側の白い輪 α=0.86 / 水色の輪 α=0.60 / 中心 α=0.94。色は透けていない場合の色 (背景が透ける分、明るめ)
    static let dotOuter = Color(red: 234.0 / 255.0, green: 251.0 / 255.0, blue: 1.000).opacity(0.86)
    static let dotRing = Color(red: 182.0 / 255.0, green: 242.0 / 255.0, blue: 1.000).opacity(0.60)
    static let dotCenter = Color(red: 243.0 / 255.0, green: 252.0 / 255.0, blue: 254.0 / 255.0).opacity(0.94)
    // スライドのリボン: 白に近い水色を、約 40% の濃さで重ねる (本家の単スライドを実測: R/G/B とも α=0.40)
    // 以前の 55% は、スライドが二重に重なった所を測ってしまった値だった
    static let ribbonFill = Color(red: 0.83, green: 1.0, blue: 1.0).opacity(0.40)
    // 選択中のノーツ: 通常色の「青い成分」を赤にした色 (明るさ・形は通常と同じ)
    static let selTapOuter = Color(red: 1.000, green: 0.660, blue: 0.660)
    static let selTapMid = Color(red: 0.620, green: 0.100, blue: 0.120)
    static let selTapCore = Color(red: 1.000, green: 0.820, blue: 0.820)
    static let selTapGlow = Color(red: 1.000, green: 0.300, blue: 0.300)
    static let selWipeOuter = Color(red: 1.000, green: 0.360, blue: 0.360)
    static let selWipeMid = Color(red: 0.580, green: 0.250, blue: 0.250)
    static let selWipeCore = Color(red: 1.000, green: 0.800, blue: 0.800)
    static let selWipeGlow = Color(red: 1.000, green: 0.300, blue: 0.300)
    static let selDotOuter = Color(red: 1.000, green: 0.940, blue: 0.940).opacity(0.86)
    static let selDotRing = Color(red: 1.000, green: 0.500, blue: 0.500).opacity(0.60)
    static let selDotCenter = Color(red: 1.000, green: 0.900, blue: 0.900).opacity(0.94)
    static let selRibbon = Color(red: 1.0, green: 0.78, blue: 0.78).opacity(0.40)
    // 時刻表示の背後の、明るい半透明パネル (本家の実測: 約 (88, 88, 66) を 55%)。レーン左の番号欄まで続く
    static let timePanel = Color(red: 88.0 / 255.0, green: 88.0 / 255.0, blue: 66.0 / 255.0).opacity(0.55)
}

private func smallestPrime(_ d: Int) -> Int {
    if d < 4 { return max(d, 1) }
    var p = 2
    while p * p <= d {
        if d % p == 0 { return p }
        p += 1
    }
    return d
}

/// レーン描画と当たり判定で共有するレイアウト定数・座標計算ヘルパー。
/// (レーン本体の描画は Metal パイプライン `EditorMetalView` に一本化済み)
enum LaneRenderer {
    /// タップ・ウィップの棒は、拍の線より少し上に描く (本家と同じ。拍の線が棒の下端のすぐ下に見える)
    static let barLift: CGFloat = 8
    /// Slide modify 中に非掴みの seg へシアンの輪を描くか
    static let drawSegRings = true

    /// タップの棒の高さ (pt)。本家の実測 約 12pt。100% (倍率 1.0) のときの値
    static let tapH: CGFloat = 11.5
    /// ウィップの棒の高さの半分 (pt)。100% のときの値 (棒の高さ 12pt)
    static let wipeHalfH: CGFloat = 6.0
    /// タップ / ウィップの当たり判定の、棒の真ん中から上下それぞれの幅 (pt)。100% のときの値 (SETTING の「ノーツの縦幅」で倍率が掛かる)
    static let barHitHalfH: CGFloat = 14

    /// 棒の高さの半分 (pt)。100% のときの値
    static func barHalfHeight(isWipe: Bool) -> CGFloat { isWipe ? wipeHalfH : tapH / 2 }

    /// タップ / ウィップの棒の真ん中の y。lineY = そのノーツの拍の線の y、scale = 「ノーツの縦幅」の倍率 (1.0 〜 2.4)。
    /// 100% のときは lineY − barLift。倍率を上げても棒の下端 (拍の線のすぐ上) は動かさず、上へ伸ばす。
    /// 見た目 (`EditorMetalView`) と、当たり判定 (`EditorState.noteHit`)・投げ縄の選択は、必ずこれで棒の位置をそろえる
    static func barCenterY(lineY: CGFloat, isWipe: Bool, scale: CGFloat) -> CGFloat {
        lineY - barLift - barHalfHeight(isWipe: isWipe) * (scale - 1)
    }

    /// 拍の線から、棒 (縁のにじみ込み) の上端までの高さの最大 (pt)。画面の外にある線の棒が、どこまで画面に掛かるかを決める
    static func barTopReach(scale: CGFloat) -> CGFloat {
        barLift + wipeHalfH * (2 * scale - 1) + 2
    }
}

// MARK: - 左帯の拍番号グリフキャッシュ (120Hz 毎フレームの SwiftUI.Text 動的生成を排除)

/// 数字 `'0'...'9'` と `'-'` を 1 回だけビットマップ化 (`Image`) して再利用する軽量キャッシュ。
private final class StripDigitAtlas {
    struct Glyph {
        let image: Image
        let size: CGSize
    }

    static let shared = StripDigitAtlas()
    private var cache: [Int: [UInt8: Glyph]] = [:]

    private init() {}

    func glyphs(fontSize: CGFloat, scaleX: CGFloat, alpha: Double) -> [UInt8: Glyph] {
        // 0.5pt 刻みで量子化してキャッシュキーにする (帯幅や compact 切替時のみ再生成)
        let key = Int((fontSize * 2.0).rounded())
        if let hit = cache[key] { return hit }
        if cache.count > 8 { cache.removeAll(keepingCapacity: true) }

        let scale = max(UIScreen.main.scale, 2.0)
        let font = UIFont.systemFont(ofSize: fontSize, weight: .regular)
        let color = UIColor(white: 1.0, alpha: CGFloat(alpha))
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
        let chars: [UInt8] = Array("0123456789-".utf8)
        var table: [UInt8: Glyph] = [:]
        table.reserveCapacity(chars.count)

        for byte in chars {
            let s = String(UnicodeScalar(byte)) as NSString
            let raw = s.size(withAttributes: attrs)
            let wPt = max(1, ceil(raw.width * scaleX))
            let hPt = max(1, ceil(raw.height))
            let pxW = max(1, Int(ceil(wPt * scale)))
            let pxH = max(1, Int(ceil(hPt * scale)))
            let cs = CGColorSpaceCreateDeviceRGB()
            guard let cgCtx = CGContext(
                data: nil,
                width: pxW,
                height: pxH,
                bitsPerComponent: 8,
                bytesPerRow: pxW * 4,
                space: cs,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { continue }
            cgCtx.translateBy(x: 0, y: CGFloat(pxH))
            cgCtx.scaleBy(x: scale * scaleX, y: -scale)
            UIGraphicsPushContext(cgCtx)
            s.draw(at: .zero, withAttributes: attrs)
            UIGraphicsPopContext()
            if let cgImg = cgCtx.makeImage() {
                table[byte] = Glyph(image: Image(decorative: cgImg, scale: scale), size: CGSize(width: wPt, height: hPt))
            }
        }
        cache[key] = table
        return table
    }
}

private func drawCachedNumber(_ c: GraphicsContext, _ value: Int, at p: CGPoint,
                              size: CGFloat, scaleX: CGFloat, alpha: Double) {
    let table = StripDigitAtlas.shared.glyphs(fontSize: size, scaleX: scaleX, alpha: alpha)
    let str = String(value)
    var totalW: CGFloat = 0
    var maxH: CGFloat = 0
    for b in str.utf8 {
        if let g = table[b] {
            totalW += g.size.width
            if g.size.height > maxH { maxH = g.size.height }
        }
    }
    var x = p.x - totalW * 0.5
    let y = p.y - maxH * 0.5
    for b in str.utf8 {
        if let g = table[b] {
            c.draw(g.image, in: CGRect(x: x, y: y, width: g.size.width, height: g.size.height))
            x += g.size.width
        }
    }
}

// MARK: - 左の縦長タイムライン

enum StripRenderer {
    /// 帯の本体の右端は、帯の幅 (本家 145pt) より 1.5pt 内側 (本家 143.5pt)。この右に、暗い側面 (斜めの面取り) が 約10pt 続く (SeekRenderer が描く)。
    /// 帯の幅は UI調整モードで広げられる (state.stripWidth) ので、本体の右端は「帯の幅 − faceInset」で決める
    static let faceInset: CGFloat = 1.5
    static let faceTop: CGFloat = 2
    static let faceBottomInset: CGFloat = 2.5
    /// 帯・シークバーの地。本家は半透明の暗い色で、背景画像と、レーンからはみ出したノーツが透けて見える
    /// (本家のスクリーンショットの実測: 背景を 約 58% 暗くした色)。不透明にしたいときは opacity を 1 に近づける
    static let faceColor = Color.black.opacity(0.58)

    static func draw(ctx: GraphicsContext, size: CGSize, state: EditorState) {
        var c = ctx
        let H = size.height
        let W = size.width
        guard H > 0, W > 0 else { return }
        let faceW = W - faceInset
        // 帯を広げたとき (UI調整モード) は、目盛りの長さ・拍の番号・現在位置の三角も、幅に比例して大きくする (従来の幅 145pt で 1 倍)
        let k = W / UIAdjust.stripWidthDefault
        let faceRect = CGRect(x: 0, y: faceTop, width: faceW, height: max(1, H - faceTop - faceBottomInset))
        c.fill(Path(faceRect), with: .color(faceColor))
        let isBPMDetect = state.bpmDetectMode
        let beats = isBPMDetect ? max(0.05, state.bpmDetect.visibleSec) : state.stripBeats
        let ppb = Double(H) / beats
        guard beats.isFinite, beats > 0, ppb.isFinite, ppb > 0 else { return }
        let center = H * 0.5
        let vb = isBPMDetect ? state.currentSec() : state.currentBeat()
        func y(_ b: Double) -> CGFloat { center - CGFloat((b - vb) * ppb) }

        // 目盛りと番号は、帯の本体からはみ出さないように切り取る
        var inner = c
        inner.clip(to: Path(faceRect))

        let b0 = vb - Double(center) / ppb
        let b1 = vb + Double(H - center) / ppb
        var d: Int
        if isBPMDetect {
            // 実時間 (秒) 軸: ズームに応じて 10分割(0.1s) / 4分割(0.25s) / 2分割(0.5s) / 1s を自動選択
            if ppb >= 120 { d = 10 }
            else if ppb >= 50 { d = 4 }
            else if ppb >= 24 { d = 2 }
            else { d = 1 }
        } else {
            d = max(1, state.snapDen)
            while d > 1 && ppb / Double(d) < 6 { d = d / smallestPrime(d) }
        }
        let s0 = b0 * Double(d)
        let s1 = b1 * Double(d)
        let validRange = s0.isFinite && s1.isFinite && abs(s0) < 1e15 && abs(s1) < 1e15
        let t0 = validRange ? Int(floor(s0)) : 1
        let t1 = validRange ? Int(ceil(s1)) : 0
        if t1 >= t0 && t1 - t0 < 1500 {
            // 色・太さごとの 6 バケットへバッチ結合し、1,500 回 → 最大 6 回の stroke に削減
            var pBeat = Path()      // rem == 0
            var pHalf = Path()      // rd == 2
            var pQuarter = Path()   // rd == 4
            var pTriplet = Path()   // rd == 3, 6, 12
            var pEighth = Path()    // rd == 8
            var pOther = Path()     // その他
            for t in t0...t1 {
                if t < 0 && state.clampToSongLength { continue }    // マイナスの拍は、範囲の制限がオフのときだけ描く
                let b = Double(t) / Double(d)
                let yy = y(b)
                let rem = ((t % d) + d) % d
                // 拍の線は 6.5pt 〜 帯の本体の右端、細かい目盛りは 9pt から約 27pt の長さ (本家の実測)
                let x0: CGFloat = (rem == 0 ? 6.5 : 9) * k
                let x1: CGFloat = rem == 0 ? (faceW - 0.5) : 36 * k
                let pt0 = CGPoint(x: x0, y: yy)
                let pt1 = CGPoint(x: x1, y: yy)
                if rem == 0 {
                    pBeat.move(to: pt0); pBeat.addLine(to: pt1)
                } else {
                    let rd = d / gcdInt(rem, d)
                    switch rd {
                    case 2: pHalf.move(to: pt0); pHalf.addLine(to: pt1)
                    case 4: pQuarter.move(to: pt0); pQuarter.addLine(to: pt1)
                    case 3, 6, 12: pTriplet.move(to: pt0); pTriplet.addLine(to: pt1)
                    case 8: pEighth.move(to: pt0); pEighth.addLine(to: pt1)
                    default: pOther.move(to: pt0); pOther.addLine(to: pt1)
                    }
                }
            }
            if !pOther.isEmpty { inner.stroke(pOther, with: .color(Color.white.opacity(0.18)), lineWidth: 0.7) }
            if !pEighth.isEmpty { inner.stroke(pEighth, with: .color(Color.white.opacity(0.30)), lineWidth: 0.8) }
            if !pTriplet.isEmpty { inner.stroke(pTriplet, with: .color(Color(red: 0.4, green: 0.85, blue: 0.5).opacity(0.50)), lineWidth: 1.0) }
            if !pQuarter.isEmpty { inner.stroke(pQuarter, with: .color(Color(red: 0.85, green: 0.3, blue: 0.85).opacity(0.60)), lineWidth: 1.0) }
            if !pHalf.isEmpty { inner.stroke(pHalf, with: .color(Color(red: 0.40, green: 0.81, blue: 0.93)), lineWidth: 1.0) }
            if !pBeat.isEmpty { inner.stroke(pBeat, with: .color(Color.white.opacity(0.95)), lineWidth: 1.1) }
        }
        // 拍番号 (0拍始まり)。本家は細くて縦長 (数字の高さ 約24.5pt、3桁で幅 約36.5pt)
        // コンパクト表示 (iPhone) では少し大きくし、間引きの間隔も文字の大きさに合わせる
        var step = 1
        let minStepPx = (state.compactLayout ? 34.0 : 28.0) * Double(k)
        while ppb * Double(step) < minStepPx && step < (1 << 30) { step *= 2 }
        if b0.isFinite && b1.isFinite && abs(b0) < 1e15 && abs(b1) < 1e15 {
            let lb0 = state.clampToSongLength ? max(0, Int(floor(b0)) - 1) : Int(floor(b0)) - 1
            let lb1 = Int(ceil(b1))
            if lb1 >= lb0 && lb1 - lb0 < 2000 {
                for b in lb0...lb1 where b % step == 0 {
                    drawCachedNumber(inner, b, at: CGPoint(x: faceW * 0.53, y: y(Double(b) + Double(step) / 2.0)),
                                     size: (state.compactLayout ? 42 : 34.7) * k, scaleX: 0.78, alpha: 0.78)
                }
            }
        }
        // 帯の枠 (本家の実測: 上下と左は明るい線、右は暗い線。右の外側の側面は SeekRenderer が描く)
        var tb = Path()
        tb.move(to: CGPoint(x: 0, y: faceTop))
        tb.addLine(to: CGPoint(x: faceW, y: faceTop))
        tb.move(to: CGPoint(x: 0, y: H - faceBottomInset))
        tb.addLine(to: CGPoint(x: faceW, y: H - faceBottomInset))
        c.stroke(tb, with: .color(Color.white.opacity(0.57)), lineWidth: 1.3)
        var lf = Path()
        lf.move(to: CGPoint(x: 0.4, y: faceTop))
        lf.addLine(to: CGPoint(x: 0.4, y: H - faceBottomInset))
        c.stroke(lf, with: .color(Color.white.opacity(0.60)), lineWidth: 0.8)
        var rt = Path()
        rt.move(to: CGPoint(x: faceW - 0.3, y: faceTop))
        rt.addLine(to: CGPoint(x: faceW - 0.3, y: H - faceBottomInset))
        c.stroke(rt, with: .color(Color.white.opacity(0.18)), lineWidth: 0.8)
        // 現在位置マーカー
        var m = Path()
        m.move(to: CGPoint(x: 0, y: center))
        m.addLine(to: CGPoint(x: W, y: center))
        c.stroke(m, with: .color(.white), lineWidth: 3)
        var tri = Path()
        tri.move(to: CGPoint(x: 0, y: center))
        tri.addLine(to: CGPoint(x: 9 * k, y: center - 7 * k))
        tri.addLine(to: CGPoint(x: 9 * k, y: center + 7 * k))
        tri.closeSubpath()
        c.fill(tri, with: .color(.orange))
    }
}

// MARK: - 曲全体シークバー

enum SeekRenderer {
    // MARK: 本家の実測値 (iPad Air 4 横画面 1180×820pt。2360×1640px のスクリーンショットから)

    /// 本家のシークバーは、画面の高さより 約0.16% 長い (821.3pt / 820pt)。曲の頭は画面の下端より 1.3pt 外にある。
    /// 再生位置の線も、ヒストグラムの 120 本も、この高さに対して並ぶ (SeekView のタッチも同じ高さで割る)
    static let regionScale: CGFloat = 821.3 / 820.0
    /// 画面端（上端・ホームバー付近の最下部）と干渉しないよう、シークバーの上下に設ける余白 (設計 pt)
    static let touchTopPad: CGFloat = 12
    static let touchBottomPad: CGFloat = 22

    static func regionBounds(height H: CGFloat) -> (top: CGFloat, bottom: CGFloat) {
        let top = touchTopPad
        let bottom = max(top + 1, H - touchBottomPad)
        return (top, bottom)
    }
    /// 現在表示しているレーンの範囲 (白っぽい帯)。本家には無いので初期値は false (true にすると、これまでどおり出る)
    static let showViewWindow = false
    /// ヒストグラムの棒 (密度の計算は SeekDensity.swift)
    static let barColor = Color(red: 238.0 / 255.0, green: 102.0 / 255.0, blue: 100.0 / 255.0)
    static let barMaxW: CGFloat = 67.4        // 最大の長さ。右端 (W - 0.5) から、左の帯の側面の左端まで届く。1 段 (1/20) = 3.37pt
    static let barHeightRatio: CGFloat = 0.789 // 棒の太さ = 1 本のピッチ (6.84pt) の 0.789 倍 = 5.4pt
    static let barTopRatio: CGFloat = 0.02     // 棒の上端は、その区間の上端から ピッチの 0.02 倍 (0.14pt) 下
    /// 再生位置: 白い線 (太さ 2.3pt) の両端に、橙色の短い縦棒 (6 × 12.3pt)
    static let playLineH: CGFloat = 2.3
    static let capW: CGFloat = 6        // 左の縦棒の幅 (右は 5.2pt。右端の枠線に少し重なるため)
    static let capRightW: CGFloat = 5.2
    static let capH: CGFloat = 12.3
    static let capColor = Color(red: 251.0 / 255.0, green: 176.0 / 255.0, blue: 57.0 / 255.0)

    static func draw(ctx: GraphicsContext, size: CGSize, state: EditorState) {
        var c = ctx
        let H = size.height
        let W = size.width
        let top = StripRenderer.faceTop
        let bottom = H - StripRenderer.faceBottomInset
        // 地は本家と同じ半透明の暗い色 (背景画像とはみ出したノーツが透ける)
        c.fill(Path(CGRect(x: 0, y: top, width: W, height: max(1, bottom - top))), with: .color(StripRenderer.faceColor))
        // 左の帯の側面 (暗い平行四辺形)。帯の右端 (負の座標) から 約10.5pt 右まで、上下は斜めに削れる
        let ox = -StripRenderer.faceInset      // 帯の本体の右端 (帯の幅 145pt なら 143.5pt) から帯の幅までの差。帯を広げても変わらない
        let sideW: CGFloat = 10.5
        var side = Path()
        side.move(to: CGPoint(x: ox, y: top))
        side.addLine(to: CGPoint(x: ox + sideW, y: top + sideW))
        side.addLine(to: CGPoint(x: ox + sideW, y: bottom - sideW))
        side.addLine(to: CGPoint(x: ox, y: bottom))
        side.closeSubpath()
        c.fill(side, with: .color(Color(red: 23.0 / 255.0, green: 22.0 / 255.0, blue: 20.0 / 255.0)))

        let total = max(1.0, state.totalSec)
        let (regionTop, regionBottom) = regionBounds(height: H)
        let regionH = regionBottom - regionTop
        func y(_ sec: Double) -> CGFloat { regionBottom - CGFloat(sec / total) * regionH }
        let x0 = ox + sideW        // 側面の右 (これより右が、シークバー本体)
        let right = W - 0.5        // 棒・再生位置の線の右端 (右の枠線の位置)
        // 側面に重なる部分を暗くするための矩形を、描きながら集める。
        // 本家は、側面が「黒 50%」の透明な面で、棒・再生位置の線は その下を通るので、側面の中だけ半分の明るさに見える
        var underSide: [CGRect] = []

        // 表示ウィンドウ (本家には無い。showViewWindow = true のときだけ)
        if showViewWindow {
            let lane = state.geo(CGSize(width: 100, height: H))
            let yTop = y(state.timeMap.sec(atBeat: max(0, lane.beatOf(0))))
            let yBot = y(state.timeMap.sec(atBeat: max(0, lane.beatOf(H))))
            c.fill(Path(CGRect(x: x0, y: yTop, width: W - x0, height: max(2, yBot - yTop))), with: .color(Color.white.opacity(0.12)))
        }

        // ノーツ密度のヒストグラム: 曲全体を 120 等分した 1 本 1 本を 1 つの Path へバッチ結合して 1 回で塗る
        let ratios = state.seekDensityRatios()
        let n = ratios.count
        if n > 0 {
            let pitch = regionH / CGFloat(n)
            let barH = pitch * barHeightRatio
            var barsPath = Path()
            for j in 0..<n {                  // j = 0 が曲の頭 (画面の下)
                let r = CGFloat(ratios[j])
                if r <= 0 { continue }
                let len = barMaxW * r
                let yy = regionTop + CGFloat(n - 1 - j) * pitch + pitch * barTopRatio
                let rect = CGRect(x: right - len, y: yy, width: len, height: barH)
                barsPath.addRect(rect)
                if rect.minX < x0 { underSide.append(rect) }
            }
            if !barsPath.isEmpty {
                c.fill(barsPath, with: .color(barColor))
            }
        }

        // 再生位置 (本家は 白い線 + 両端の橙色の縦棒。ヒストグラムの手前)
        // 制限オフで、再生ラインが曲の外 (マイナス / 曲の終わりより先) にいるときは、バーの両端に止めて描く
        let curSec = state.currentSec()
        let yp = y(state.clampToSongLength ? curSec : min(max(0, curSec), total))
        let lineRect = CGRect(x: ox, y: yp - playLineH / 2, width: right - ox, height: playLineH)
        c.fill(Path(lineRect), with: .color(Color.white))
        underSide.append(lineRect)
        let leftCap = CGRect(x: ox - 0.2, y: yp - capH / 2, width: capW, height: capH)
        let rightCap = CGRect(x: right - capRightW, y: yp - capH / 2, width: capRightW, height: capH)
        c.fill(Path(roundedRect: leftCap, cornerRadius: 2.5), with: .color(capColor))
        c.fill(Path(roundedRect: rightCap, cornerRadius: 2.5), with: .color(capColor))
        underSide.append(leftCap)

        // 側面の黒 50% (側面の形に切り抜いて、側面に掛かる部分だけ)
        // 棒・線・縦棒は互いに重なるので、1 つの Path にまとめて 1 回で塗る (別々に塗ると、重なった所が二重に暗くなって、
        // 縦棒の真ん中に暗い横線が出たり、縦棒の下の棒が透けて見えたりする)
        var dimPath = Path()
        for r in underSide {
            let w = min(r.maxX, x0) - r.minX
            if w > 0 {
                dimPath.addRect(CGRect(x: r.minX, y: r.minY, width: w, height: r.height))
            }
        }
        var dim = c
        dim.clip(to: side)
        dim.fill(dimPath, with: .color(Color.black.opacity(0.5)))

        // 側面の縁 (棒の手前に出る明るい細い線)
        var sideEdge = Path()
        sideEdge.move(to: CGPoint(x: ox, y: top))
        sideEdge.addLine(to: CGPoint(x: ox + sideW, y: top + sideW))
        sideEdge.addLine(to: CGPoint(x: ox + sideW, y: bottom - sideW))
        sideEdge.addLine(to: CGPoint(x: ox, y: bottom))
        c.stroke(sideEdge, with: .color(Color.white.opacity(0.45)), lineWidth: 0.9)

        // 右の枠線 (本家の実測: 明るい細い線。時刻表示のパネルとの境目)
        var l = Path()
        l.move(to: CGPoint(x: W - 0.5, y: 0))
        l.addLine(to: CGPoint(x: W - 0.5, y: H))
        c.stroke(l, with: .color(Color.white.opacity(0.60)), lineWidth: 1)
    }
}

// MARK: - 時刻表示 (縦書き)

/// 本家の時刻表示: 細い字を広い字間 (1文字 20.25pt) で並べ、やわらかく光らせる。
/// 上の時刻 (総時間) は画面の上端から、下の時刻 (現在時刻) は下端から、どちらも 113.5pt の位置が中心。
/// 光彩付きの各グリフ (`0-9`, `:`, `.`, `-`) を初回 1 回だけ @3x 画像キャッシュし、
/// 毎フレーム 18 個の SwiftUI Text 生成＋2 回のぼかしフィルタ実行を完全廃止する。
enum TimeLabelRenderer {
    static let pitch: CGFloat = 20.25   // 1文字の送り幅 (「:」「.」も1文字ぶんの枠を取る)
    static let centerX: CGFloat = 27.25 // 文字の中心 (このビューの左端から)。画面では 238pt
    static let edgeInset: CGFloat = 113.5
    static let fontSize: CGFloat = 25.5 // 数字の高さ 約18pt
    static let compactFontSize: CGFloat = 30.0
    static let dotSize: CGFloat = 3
    static let upperDotY: CGFloat = -0.75 // 「:」の上の点 (文字の中心からの位置。下向きが +)
    static let lowerDotY: CGFloat = 7.75  // 「:」の下の点 と 「.」 (文字の下端に接する)

    private struct GlyphStamp {
        let image: Image
        let size: CGSize
    }

    private static let regularGlyphs: [Character: GlyphStamp] = buildGlyphCache(fontSize: fontSize)
    private static let compactGlyphs: [Character: GlyphStamp] = buildGlyphCache(fontSize: compactFontSize)

    private static var lastTotalKey: (Double, Bool) = (.nan, true)
    private static var cachedTotalStr: String = "00:00.000"

    private static func buildGlyphCache(fontSize: CGFloat) -> [Character: GlyphStamp] {
        let chars: [Character] = ["0", "1", "2", "3", "4", "5", "6", "7", "8", "9", ":", ".", "-"]
        let font = UIFont.systemFont(ofSize: fontSize, weight: .light)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: UIColor.white
        ]
        let pad: CGFloat = 10
        let cellW: CGFloat = ceil(fontSize * 0.9) + pad * 2
        let cellH: CGFloat = ceil(fontSize * 1.35) + pad * 2
        let cellSize = CGSize(width: cellW, height: cellH)
        let fmt = UIGraphicsImageRendererFormat()
        fmt.scale = 3.0
        fmt.opaque = false

        var map: [Character: GlyphStamp] = [:]
        map.reserveCapacity(chars.count)
        for ch in chars {
            let ui = UIGraphicsImageRenderer(size: cellSize, format: fmt).image { rctx in
                let cg = rctx.cgContext
                cg.setShadow(offset: .zero, blur: 5.0, color: UIColor.white.withAlphaComponent(0.85).cgColor)
                let cx = cellW * 0.5
                let cy = cellH * 0.5
                if ch == ":" {
                    UIColor.white.setFill()
                    cg.fill(CGRect(x: cx - dotSize * 0.5, y: cy + upperDotY - dotSize * 0.5, width: dotSize, height: dotSize))
                    cg.fill(CGRect(x: cx - dotSize * 0.5, y: cy + lowerDotY - dotSize * 0.5, width: dotSize, height: dotSize))
                } else if ch == "." {
                    UIColor.white.setFill()
                    cg.fill(CGRect(x: cx - dotSize * 0.5, y: cy + lowerDotY - dotSize * 0.5, width: dotSize, height: dotSize))
                } else {
                    let s = String(ch) as NSString
                    let sz = s.size(withAttributes: attrs)
                    s.draw(at: CGPoint(x: cx - sz.width * 0.5, y: cy + 0.25 - sz.height * 0.5), withAttributes: attrs)
                }
            }
            map[ch] = GlyphStamp(image: Image(uiImage: ui), size: cellSize)
        }
        return map
    }

    static func draw(ctx: GraphicsContext, size: CGSize, state: EditorState) {
        var c = ctx
        // 明るい半透明のパネル (レーンの番号欄まで続く)
        c.fill(Path(CGRect(origin: .zero, size: size)), with: .color(Color.timePanel))
        // コンパクト表示 (iPhone) では時刻の数字も大きくする (送り幅も同じ割合で広げる)
        let compact = state.compactLayout
        let fs: CGFloat = compact ? compactFontSize : fontSize
        let pt: CGFloat = pitch * fs / fontSize
        let cache = compact ? compactGlyphs : regularGlyphs

        let totalSec = state.totalSec
        let clamp = state.clampToSongLength
        if lastTotalKey.0 != totalSec || lastTotalKey.1 != clamp {
            lastTotalKey = (totalSec, clamp)
            cachedTotalStr = state.timeString(totalSec)
        }
        // iPhone では 38pt 欄の中央寄りへ配置し、拡大した回転文字が左右・上下で見切れないようにする
        let cx: CGFloat = compact ? (size.width * 0.5 + 1.0) : centerX
        func insetFor(_ s: String) -> CGFloat {
            let halfSpan = (CGFloat(max(1, s.count) - 1) * pt + fs) * 0.5
            return max(edgeInset, halfSpan + 10.0)
        }
        let botStr = state.timeString(state.currentSec())
        vtext(c, cachedTotalStr, centerX: cx, centerY: insetFor(cachedTotalStr), pitch: pt, cache: cache)
        vtext(c, botStr, centerX: cx, centerY: size.height - insetFor(botStr), pitch: pt, cache: cache)
    }

    private static func vtext(_ ctx: GraphicsContext, _ s: String, centerX: CGFloat, centerY: CGFloat, pitch: CGFloat, cache: [Character: GlyphStamp]) {
        var cc = ctx
        cc.translateBy(x: centerX, y: centerY)
        cc.rotate(by: .degrees(-90)) // 下から上へ読む。この座標では +x が上向き、+y が右向き (字の下向き)
        let count = s.count
        let mid = CGFloat(count - 1) * 0.5
        var i = 0
        for ch in s {
            if let stamp = cache[ch] {
                let x = (CGFloat(i) - mid) * pitch
                let rect = CGRect(
                    x: x - stamp.size.width * 0.5,
                    y: -stamp.size.height * 0.5,
                    width: stamp.size.width,
                    height: stamp.size.height
                )
                cc.draw(stamp.image, in: rect)
            }
            i += 1
        }
    }
}

/// 拡大/縮小ボタンの形: 本家は「正六角形の左半分が画面の外に出た」形 (左端が垂直で、右に尖る五角形)。
/// 外枠 (線の中心) は、左 0.5pt・上下 0.75pt の内側。上辺は x=24.65 まで、右の先端は x=37.7 (本家の実測、幅 39 × 高さ 45)
struct ZoomButtonShape: Shape {
    func path(in r: CGRect) -> Path {
        let top = r.minY + 0.75
        let bottom = r.maxY - 0.75
        let left = r.minX + 0.5
        var p = Path()
        p.move(to: CGPoint(x: left, y: top))
        p.addLine(to: CGPoint(x: r.minX + 24.65, y: top))
        p.addLine(to: CGPoint(x: r.minX + 37.7, y: r.midY))
        p.addLine(to: CGPoint(x: r.minX + 24.65, y: bottom))
        p.addLine(to: CGPoint(x: left, y: bottom))
        p.closeSubpath()
        return p
    }
}
