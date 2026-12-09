import SwiftUI

// META の列のアイコン。Back と More (•••) は EDIT 中と同じ (PanelIconView の .back / .more)。
// 本家にある Information (レコードの絵) と Quit (電源の絵) は、他のアイコンと同じ太さ (線 4pt、角は丸い) で描いている。
// 自作の Review (四角の中に小さい四角) も、同じ太さで描いた。
// どちらも、他のアイコンと同じく、パスで描いている (SF Symbols に頼らない)。

/// Information: 角丸の四角の中に、レコード盤 (輪 + 真ん中の点)
struct InfoIcon: View {
    let color: Color

    var body: some View {
        Canvas { ctx, size in
            let cx = size.width / 2, cy = size.height / 2
            let box = Path(roundedRect: CGRect(x: cx - 16, y: cy - 15, width: 32, height: 30), cornerRadius: 7)
            ctx.stroke(box, with: .color(color), style: StrokeStyle(lineWidth: 4, lineJoin: .round))
            let ring = Path(ellipseIn: CGRect(x: cx - 7.5, y: cy - 7.5, width: 15, height: 15))
            ctx.stroke(ring, with: .color(color), style: StrokeStyle(lineWidth: 3.4))
            let dot = Path(ellipseIn: CGRect(x: cx - 2.6, y: cy - 2.6, width: 5.2, height: 5.2))
            ctx.fill(dot, with: .color(color))
        }
        .frame(width: 42, height: 36)
    }
}

/// Quit: 電源の絵 (上が欠けた輪 + 縦の棒)
struct PowerIcon: View {
    let color: Color

    static let strokeStyle = StrokeStyle(lineWidth: 4, lineCap: .round, lineJoin: .round)

    /// 原点基準の電源マークパス (輪の中心は y=+2、上 -90° を中心に左右 40° ずつ欠けた輪 + 縦棒)
    static let iconPath: Path = {
        let r: CGFloat = 12.5
        let cy: CGFloat = 2
        var p = Path()
        // SwiftUI (Y-down) では clockwise: false が角度増加方向 (-50° → 0° → 90° → 180° → 230°)
        p.addArc(center: CGPoint(x: 0, y: cy), radius: r,
                 startAngle: .degrees(-50), endAngle: .degrees(230), clockwise: false)
        p.move(to: CGPoint(x: 0, y: cy - r - 4))
        p.addLine(to: CGPoint(x: 0, y: cy - 1))
        return p
    }()

    var body: some View {
        Canvas { ctx, size in
            let center = CGPoint(x: size.width / 2, y: size.height / 2)
            VectorIconPath.stroke(Self.iconPath, in: ctx, at: center, color: color, style: Self.strokeStyle)
        }
        .frame(width: 42, height: 36)
    }
}

/// Review: 正方形の中に、小さい正方形 (META の Review ボタン)。外側は他のアイコンと同じ太さ (線 4pt)、内側は Information の輪と同じ 3.4pt
struct ReviewIcon: View {
    let color: Color

    var body: some View {
        Canvas { ctx, size in
            let cx = size.width / 2, cy = size.height / 2
            let outer = Path(roundedRect: CGRect(x: cx - 15, y: cy - 15, width: 30, height: 30), cornerRadius: 6)
            ctx.stroke(outer, with: .color(color), style: StrokeStyle(lineWidth: 4, lineJoin: .round))
            let inner = Path(roundedRect: CGRect(x: cx - 5.5, y: cy - 5.5, width: 11, height: 11), cornerRadius: 2)
            ctx.stroke(inner, with: .color(color), style: StrokeStyle(lineWidth: 3.4, lineJoin: .round))
        }
        .frame(width: 42, height: 36)
    }
}

/// Review メニューの「ノーツの重なり」アイコン: 2 つのタップバーが一部重なって並ぶ形
struct ReviewNoteOverlapIcon: View {
    let color: Color

    var body: some View {
        Canvas { ctx, size in
            let cx = size.width / 2, cy = size.height / 2
            let leftBar = Path(roundedRect: CGRect(x: cx - 13, y: cy - 6.5, width: 16, height: 7), cornerRadius: 2)
            let rightBar = Path(roundedRect: CGRect(x: cx - 3, y: cy - 0.5, width: 16, height: 7), cornerRadius: 2)
            ctx.stroke(leftBar, with: .color(color), style: StrokeStyle(lineWidth: 2.6, lineJoin: .round))
            ctx.stroke(rightBar, with: .color(color), style: StrokeStyle(lineWidth: 2.6, lineJoin: .round))
        }
        .frame(width: 32, height: 32)
    }
}

/// Review メニューの「中継点のタイミングの重なり」アイコン: 同じ高さ (同じ beat) に 2 つの中継点があるスライド
struct ReviewSegOverlapIcon: View {
    let color: Color

    var body: some View {
        Canvas { ctx, size in
            let cx = size.width / 2, cy = size.height / 2
            let p0 = CGPoint(x: cx - 9, y: cy + 11)
            let p1 = CGPoint(x: cx - 9, y: cy)
            let p2 = CGPoint(x: cx + 9, y: cy)
            let p3 = CGPoint(x: cx + 9, y: cy - 11)
            var line = Path()
            line.move(to: p0)
            line.addLine(to: p1)
            line.addLine(to: p2)
            line.addLine(to: p3)
            ctx.stroke(line, with: .color(color), style: StrokeStyle(lineWidth: 2.6, lineCap: .round, lineJoin: .round))
            for pt in [p1, p2] {
                let dot = Path(ellipseIn: CGRect(x: pt.x - 3.6, y: pt.y - 3.6, width: 7.2, height: 7.2))
                ctx.fill(dot, with: .color(color))
            }
        }
        .frame(width: 32, height: 32)
    }
}

/// BPM特定モード: メトロノーム (台形の本体 + 底線 + 斜めの振り子針)。他のMETAアイコンと同じ線幅4pt・角丸で統一
struct BPMDetectIcon: View {
    let color: Color
    var compact: Bool = false

    var body: some View {
        Canvas { ctx, size in
            let cx = size.width / 2
            let cy = size.height / 2
            let scale: CGFloat = compact ? 0.58 : 1.0
            let lw: CGFloat = compact ? 2.4 : 3.8
            var bodyPath = Path()
            bodyPath.move(to: CGPoint(x: cx - 7 * scale, y: cy - 14 * scale))
            bodyPath.addLine(to: CGPoint(x: cx + 7 * scale, y: cy - 14 * scale))
            bodyPath.addLine(to: CGPoint(x: cx + 14 * scale, y: cy + 14 * scale))
            bodyPath.addLine(to: CGPoint(x: cx - 14 * scale, y: cy + 14 * scale))
            bodyPath.closeSubpath()
            ctx.stroke(bodyPath, with: .color(color), style: StrokeStyle(lineWidth: lw, lineCap: .round, lineJoin: .round))

            var arm = Path()
            arm.move(to: CGPoint(x: cx, y: cy + 9 * scale))
            arm.addLine(to: CGPoint(x: cx + 10.5 * scale, y: cy - 9 * scale))
            ctx.stroke(arm, with: .color(color), style: StrokeStyle(lineWidth: lw * 0.85, lineCap: .round))

            let weight = Path(ellipseIn: CGRect(
                x: cx + 4.5 * scale - 2.6 * scale,
                y: cy - 0.5 * scale - 2.6 * scale,
                width: 5.2 * scale,
                height: 5.2 * scale
            ))
            ctx.fill(weight, with: .color(color))
        }
        .frame(width: compact ? 24 : 42, height: compact ? 22 : 36)
    }
}

/// トレースモード (Trace Wipe): 飾りワイプを表す六角バー + 軌跡の点線。他のMETAアイコンと同じ線幅・角丸で統一
struct TraceWipeIcon: View {
    let color: Color

    var body: some View {
        Canvas { ctx, size in
            let cx = size.width / 2
            let cy = size.height / 2

            // 中央のワイプ六角形（塗りなし・太線）
            var hex = Path()
            hex.move(to: CGPoint(x: cx - 15, y: cy))
            hex.addLine(to: CGPoint(x: cx - 9, y: cy - 6.5))
            hex.addLine(to: CGPoint(x: cx + 9, y: cy - 6.5))
            hex.addLine(to: CGPoint(x: cx + 15, y: cy))
            hex.addLine(to: CGPoint(x: cx + 9, y: cy + 6.5))
            hex.addLine(to: CGPoint(x: cx - 9, y: cy + 6.5))
            hex.closeSubpath()
            ctx.stroke(hex, with: .color(color), style: StrokeStyle(lineWidth: 3.4, lineCap: .round, lineJoin: .round))

            // 上下にうっすら軌跡ライン（飾りワイプ＝トレースの象徴）
            var ghostTop = Path()
            ghostTop.move(to: CGPoint(x: cx - 9, y: cy - 13))
            ghostTop.addLine(to: CGPoint(x: cx + 9, y: cy - 13))
            ctx.stroke(ghostTop, with: .color(color.opacity(0.6)),
                       style: StrokeStyle(lineWidth: 2.6, lineCap: .round, dash: [4, 4]))

            var ghostBot = Path()
            ghostBot.move(to: CGPoint(x: cx - 9, y: cy + 13))
            ghostBot.addLine(to: CGPoint(x: cx + 9, y: cy + 13))
            ctx.stroke(ghostBot, with: .color(color.opacity(0.6)),
                       style: StrokeStyle(lineWidth: 2.6, lineCap: .round, dash: [4, 4]))
        }
        .frame(width: 42, height: 36)
    }
}
