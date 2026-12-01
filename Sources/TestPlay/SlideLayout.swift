// スライドモードの画面の幾何 (UIKit に依存しない計算だけ)。
//
// 本家の画面は、レイアウトスクリプト (slide-play.txt) の @apply 3d / @angle 45 で「フィールド全体が手前に倒れた台形」に見える。
// 本家のカメラの数式は分からないので、本家の画面収録 (1920×1334) から次の値を測って当てはめている (§10.0 の補足):
//   ・判定線 (平面の Y = 0) は画面の高さの 0.886 の位置
//   ・フィールドの上端 (平面の Y = 1080) は画面のすぐ上 (高さの −0.030)
//   ・左右の縁は、画面の高さの −0.369 の位置 (消失点) で 1 点に集まる
//   ・判定線での縁の半幅は画面の幅の 0.5135 倍 (縁は画面の外に少しはみ出す)
// 平面は「幅 fw = 1080 × 画面の幅 / 高さ、高さ 1080」の単位の板 (スクリプトの @unit 1080 と同じ)。
//
// スマホ (横画面。縦横比 約 2.15 : 1) への対応について:
//   平面の幅 fw は画面の縦横比から決まり、縁の位置は「画面の幅の割合」、縦の位置・HUD・部品の大きさは「画面の高さの割合」。
//   なので縦横比が変わっても式はそのまま使える。スマホの録画 (1920×892) で確かめたところ、
//   判定線 (高さの 0.885。上の 0.886 と 1px 前後の差)、左右の縁 (判定線から画面の上端まで、1〜3px 以内で一致)、
//   HUD の縦位置 (score / combo / acc)、ポーズボタン、HP 枠の大きさは、どれも上の値で合っていたので、定数は変えていない。

import Foundation
import simd

struct SlidePoint { var x: Double; var y: Double }

struct SlidePlane {
    // 実測値 (画面の高さ H を 1 としたとき)
    static let judgeY = 0.886                 // 判定線 (Y = 0) の画面 y
    static let vanishY = -0.3688              // 消失点の画面 y
    static let invGap0 = 0.7969               // 1 / (y − vanishY) = invGap0 + invGapSlope × Y
    static let invGapSlope = 0.001998
    static let halfWidthAtJudge = 0.5135      // 判定線での縁の半幅 / 画面の幅

    static let planeHeight = 1080.0           // 平面の高さ (単位)
    static let windowP = 632.5                // P 空間での窓の高さ (§10.0)
    static let tiltScale = 0.7                // 3D 傾斜のときの表示スケール (§10.0)

    let width: Double                         // 画面の幅 (pt)
    let height: Double                        // 画面の高さ (pt)

    /// 平面の幅 (単位)
    var fieldWidth: Double { SlidePlane.planeHeight * width / height }
    /// 1 単位あたりの pt (フラットな部品。HUD など)
    var unit: Double { height / SlidePlane.planeHeight }

    // 横方向: x = W/2 + (X − fw/2) × kx × H / D(Y)
    private var kx: Double { 2 * SlidePlane.halfWidthAtJudge * SlidePlane.invGap0 / SlidePlane.planeHeight }

    private func d(_ Y: Double) -> Double { SlidePlane.invGap0 + SlidePlane.invGapSlope * Y }

    /// 平面の点 (X, Y。Y は判定線から上向き) → 画面の点 (pt)
    func screen(_ X: Double, _ Y: Double) -> SlidePoint {
        let dd = d(Y)
        let y = height * (SlidePlane.vanishY + 1 / dd)
        let x = width / 2 + (X - fieldWidth / 2) * kx * height / dd
        return SlidePoint(x: x, y: y)
    }

    /// 平面の 1 単位の、その高さでの画面上の大きさ (横方向。pt)
    func horizontalScale(atY Y: Double) -> Double { kx * height / d(Y) }

    /// CALayer 用の 4×4 行列 (行ベクトル形式: [x y z w] × M)。
    /// レイヤーの座標は (lx, ly) = (X, 1080 − Y) (UIKit と同じ「上が 0、下向きが +」)。原点は平面の左上
    var layerMatrix: [Double] {
        let H = height, W = width
        let m = SlidePlane.invGapSlope
        let g0 = SlidePlane.invGap0 + SlidePlane.planeHeight * m      // ly = 0 (Y = 1080) での D
        let kxH = kx * H
        let vy = SlidePlane.vanishY
        // w = g0 − m·ly
        // x·w = kxH·(lx − fw/2) + W/2·w
        // y·w = H·(vy·w + 1)
        let m11 = kxH
        let m21 = -(W / 2) * m
        let m41 = (W / 2) * g0 - kxH * fieldWidth / 2
        let m12 = 0.0
        let m22 = -H * vy * m
        let m42 = H * (vy * g0 + 1)
        let m14 = 0.0
        let m24 = -m
        let m44 = g0
        // 配列は m11 m12 m13 m14 / m21 m22 m23 m24 / m31 m32 m33 m34 / m41 m42 m43 m44
        return [m11, m12, 0, m14,
                m21, m22, 0, m24,
                0,   0,   1, 0,
                m41, m42, 0, m44]
    }

    /// レイヤー座標 (lx, ly) → 画面 (行列で計算したもの。screen() と一致するはず)
    func screenFromLayer(_ lx: Double, _ ly: Double) -> SlidePoint {
        let a = layerMatrix
        let x = lx * a[0] + ly * a[4] + a[12]
        let y = lx * a[1] + ly * a[5] + a[13]
        let w = lx * a[3] + ly * a[7] + a[15]
        return SlidePoint(x: x / w, y: y / w)
    }

    /// Metal 頂点シェーダ用の 4×4 列ベクトル射影行列:
    /// `clip = metalProjectionMatrix * float4(lx, ly, 0, 1)` が直接 Metal NDC (`[-1, 1] x [-1, 1]`, Y 上向き) へ写像され、
    /// `SlidePlane.screen(X, Y)` (ここで `lx = X`, `ly = 1080 - Y`) と完全に一致する。
    var metalProjectionMatrix: simd_float4x4 {
        let a = layerMatrix
        let invW2 = 2.0 / max(width, 1.0)
        let invH2 = 2.0 / max(height, 1.0)
        let col0 = SIMD4<Float>(
            Float(invW2 * a[0] - a[3]),
            Float(a[3] - invH2 * a[1]),
            0,
            Float(a[3])
        )
        let col1 = SIMD4<Float>(
            Float(invW2 * a[4] - a[7]),
            Float(a[7] - invH2 * a[5]),
            0,
            Float(a[7])
        )
        let col2 = SIMD4<Float>(0, 0, 1, 0)
        let col3 = SIMD4<Float>(
            Float(invW2 * a[12] - a[15]),
            Float(a[15] - invH2 * a[13]),
            0,
            Float(a[15])
        )
        return simd_float4x4(columns: (col0, col1, col2, col3))
    }
}

// MARK: - 平面の部品の寸法 (本家の画面収録からの実測。平面の単位)

enum SlideFrame {
    /// レーンの枠 (bar0)。元の画像は 62 単位幅。本家に当てはめると、横に約 2.8〜2.85 倍 (約 175 単位幅)、縦は等倍
    static let barWidth = 175.0
    /// 枠の内側の端は、左右とも平面の端から この距離だけ内側 (約 23 単位)
    static let barInset = 23.0
    /// wipe の高さ。本家は約 15 単位、自作は 16 単位で 約 6.4 単位 (理論値 6.37 と一致) だったので、倍率 15 / 6.4 ≒ 2.34 を掛けて約 37
    static let wipeHeight = 37.0
    /// wipe の画像 (note1.png) の高さ (px)。端の細い部分 (左右の 21px) も、高さと同じ倍率で広げるために使う
    static let wipeImagePx = 46.0
}

// MARK: - スクロール速度

enum SlideScroll {
    /// P 1 単位あたりの基準平面長 (速度係数 1.0 のとき: 1080 / 632.5 ≒ 1.7075099)
    static let basePlaneScale = SlidePlane.planeHeight / SlidePlane.windowP
    /// ユーザー速度 n (整数。−20...20) → 速度係数 (§10.1: exp(n × 0.05) × 表示スケール 1.0 × 3D の 0.7)
    static func speedFactor(n: Int) -> Double { exp(Double(n) * 0.05) * SlidePlane.tiltScale }
    /// P 1 単位あたりの平面の長さ (単位)。窓 (632.5 / 速度係数) がちょうど平面の高さ 1080 に当たる
    static func planeUnitsPerP(n: Int) -> Double { speedFactor(n: n) * basePlaneScale }
    /// P の距離がこの値以下のノーツから、スプライトを作る (§10.1)
    static func spawnDistance(n: Int) -> Double { SlidePlane.windowP / speedFactor(n: n) }
}

// MARK: - 数字の並べ方 (HUD)
// 画面収録の測定 (1334 高): 数字は等間隔に並び、各字は自分の枠の中央に置かれる。
//   score / acc (font-number): 字の大きさ 約 0.443 単位/px、間隔 16.8 単位
//   combo (font-combo)       : 字の大きさ 約 0.40 単位/px、間隔 55.8 単位
//   縦位置 (上端から): score 約 98.5 / combo 約 136 / acc 約 177.3 単位
// (間隔は元から合っていて、字の大きさが小さすぎた。大きさだけ直した)

enum SlideHUD {
    struct Font {
        var glyphScale: Double      // 元の画像 1px あたりの単位
        var pitch: Double           // 字の中心から次の字の中心まで (単位)
    }
    static let number = Font(glyphScale: 0.443, pitch: 16.8)
    static let combo = Font(glyphScale: 0.40, pitch: 55.8)

    // 位置 (上端からの距離。単位)
    static let scoreY = 98.5
    static let comboY = 136.0
    static let accY = 177.3

    // 文字コード → font-number の番号 (0-9 = 数字, 10 = "%", 11 = ".", 12 = "-")
    static func glyphIndex(_ ch: Character) -> Int? {
        switch ch {
        case "0"..."9": return Int(String(ch))
        case "%": return 10
        case ".": return 11
        case "-": return 12
        default: return nil
        }
    }

    /// 表示する文字列 → 字の番号の列
    static func indices(_ text: String) -> [Int] { text.compactMap { glyphIndex($0) } }

    /// 文字列の i 番目の字の中心 x (中央揃え。中心 x = 0 からの距離。単位)
    static func glyphCenterX(index i: Int, count n: Int, font: Font) -> Double {
        (Double(i) - Double(n - 1) / 2) * font.pitch
    }
}

// MARK: - 判定文字

enum SlideJudgeText {
    /// ui-play-score の番号 (0 = BEST 赤, 1 = COOL 黄, 2 = GOOD 緑, 3 = MISS 灰)
    static func frame(grade: Int) -> Int {
        switch grade {
        case 2: return 0
        case 4: return 1
        case 8: return 2
        default: return 3
        }
    }
    static let size = (w: 575.0, h: 150.0)      // 単位。平面の (中央, Y = 100)
    static let centerY = 100.0
}

// MARK: - ヒット光

enum SlideHitLight {
    static let size2 = (w: 900.0, h: 600.0)     // light2 (横に流れる光。3D平面上の単位)
    static let size = (w: 900.0, h: 900.0)      // light (六角形。2D単位)
    static let visualScale = 1.0                // 本家実測 (900単位等倍で 1px 以内に一致)
    static let offsetY2D = 4.0                  // 2D 六角形の中心 Y 下方向オフセット (単位)
    static let frameMs2 = 24.0                  // light2 の 1 枚あたり (ms)
    static let frameMs = 16.67                  // light の 1 枚あたり (ms)
    static let count2 = 13                      // light2-0 ... 12
    static let count = 16                       // light-0 ... 15
    static let holdLoopFrom = 5                 // 保持中 (hit-3) は light-5 ... 15 をくり返す
}
