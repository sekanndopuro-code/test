import SwiftUI
import UIKit

/// 画面サイズ・安全領域・プレビュー機種から決定的に計算するレイアウト指標。
/// 従来の `DisplayShape` / `NotchGuard` の `keyWindow()` 漁りを廃止し、
/// SwiftUI の `GeometryReader.safeAreaInsets` ベースの純粋関数として単体テスト可能にしている。
struct EditorLayoutMetrics: Equatable {
    static let referenceCornerRadius: CGFloat = 55
    /// ホームバー搭載 iPad (iPad Pro / Air 4+ / mini 6+ 等) の実寸角丸半径 (pt)
    static let padCornerRadius: CGFloat = 18
    private static let marginPerRadius: CGFloat = 0.46
    private static let islandLength: CGFloat = 125
    private static let notchLength: CGFloat = 209

    let screenSize: CGSize
    let safeAreaInsets: EdgeInsets
    let designScale: CGFloat
    let isCompact: Bool
    let isPhoneLike: Bool
    let panelFontBoost: CGFloat
    /// 左端のノッチ / ダイナミックアイランドが占める縦の範囲 (設計 pt、画面上端から)。無い機種は nil
    let notchBand: ClosedRange<CGFloat>?
    /// 画面の角丸半径の推定 (実寸 pt)。直角の画面は 0
    let cornerRadius: CGFloat
    /// 右ボタン列の上下に角丸ぶん空ける余白 (設計 pt)。直角の画面は 0
    let edgeMargin: CGFloat

    static let `default` = EditorLayoutMetrics.make(
        screenSize: CGSize(width: 1180, height: 820),
        safeAreaInsets: EdgeInsets(),
        previewDevice: .off,
        idiom: .pad
    )

    /// 横画面の左右の安全領域から角の丸み (実寸 pt) を推定する
    static func cornerRadius(forSideInset inset: CGFloat) -> CGFloat {
        if inset < 40 { return referenceCornerRadius }
        if inset < 46 { return 41.5 }
        if inset < 55 { return 53.5 }
        if inset < 61 { return 55 }
        return max(62, inset)
    }

    static func make(
        screenSize: CGSize,
        safeAreaInsets: EdgeInsets,
        previewDevice: PhonePreviewDevice = .off,
        idiom: UIUserInterfaceIdiom = UIDevice.current.userInterfaceIdiom
    ) -> EditorLayoutMetrics {
        let h = max(screenSize.height, 1)
        let s = DesignScreen.scale(forHeight: h)
        let compact = s < DesignScreen.compactThreshold
        let phoneLike = (previewDevice != .off) || (idiom == .phone)
        let fontBoost: CGFloat = compact ? DesignScreen.compactFontBoost : 1

        // 角丸半径 (実寸 pt)
        let radius: CGFloat
        if previewDevice != .off {
            switch previewDevice {
            case .off, .se:                     radius = 0
            case .iphone16:                     radius = cornerRadius(forSideInset: 59)
            case .iphone16Pro, .iphone16ProMax: radius = cornerRadius(forSideInset: 62)
            }
        } else {
            let side = max(safeAreaInsets.leading, safeAreaInsets.trailing)
            if side <= 0 && safeAreaInsets.bottom <= 0 {
                radius = 0
            } else if idiom == .pad && side <= 0 {
                radius = Self.padCornerRadius
            } else {
                radius = cornerRadius(forSideInset: side)
            }
        }

        // 右パネル上下の角丸余白 (設計 pt)
        let margin: CGFloat = radius > 0 ? (marginPerRadius * radius * DesignScreen.height / h) : 0

        // 左端ノッチ / ダイナミックアイランド帯 (設計 pt)
        let bandLength: CGFloat?
        if previewDevice != .off {
            bandLength = previewDevice.hasIsland ? islandLength : nil
        } else if idiom == .phone {
            let side = max(safeAreaInsets.leading, safeAreaInsets.trailing)
            if side >= 55 {
                bandLength = islandLength
            } else if side >= 40 {
                bandLength = notchLength
            } else {
                bandLength = nil
            }
        } else {
            bandLength = nil
        }
        let band: ClosedRange<CGFloat>? = bandLength.map { len in
            ((h / 2 - len / 2) / s)...((h / 2 + len / 2) / s)
        }

        return EditorLayoutMetrics(
            screenSize: screenSize,
            safeAreaInsets: safeAreaInsets,
            designScale: s,
            isCompact: compact,
            isPhoneLike: phoneLike,
            panelFontBoost: fontBoost,
            notchBand: band,
            cornerRadius: radius,
            edgeMargin: margin
        )
    }
}

private struct EditorLayoutMetricsKey: EnvironmentKey {
    static let defaultValue: EditorLayoutMetrics = .default
}

private struct PhonePreviewDeviceKey: EnvironmentKey {
    static let defaultValue: PhonePreviewDevice = .off
}

extension EnvironmentValues {
    var editorLayout: EditorLayoutMetrics {
        get { self[EditorLayoutMetricsKey.self] }
        set { self[EditorLayoutMetricsKey.self] = newValue }
    }

    var phonePreviewDevice: PhonePreviewDevice {
        get { self[PhonePreviewDeviceKey.self] }
        set { self[PhonePreviewDeviceKey.self] = newValue }
    }
}
