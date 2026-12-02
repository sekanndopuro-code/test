import Foundation
import Metal
import MetalKit
import UIKit
import CoreGraphics
import simd

// MARK: - Swift / Metal 共有頂点・ユニフォーム構造体

struct SolidVertex {
    var x: Float
    var y: Float
    var r: UInt8
    var g: UInt8
    var b: UInt8
    var a: UInt8
}

struct TexturedVertex {
    var x: Float
    var y: Float
    var u: Float
    var v: Float
    var r: UInt8
    var g: UInt8
    var b: UInt8
    var a: UInt8
}

struct MatrixUniform {
    var matrix: simd_float4x4
}

struct SpectrogramUniforms {
    var opacity: Float
    var contrast: Float
    var strength: Float
    var threshold: Float
    var mode: UInt32
    var pad0: Float = 0
    var pad1: Float = 0
    var pad2: Float = 0
}

struct BeatRibbonVertex {
    var xNorm: Float
    var halfW: Float
    var beatInt: Int32
    var beatFrac: Float
    var r: UInt8
    var g: UInt8
    var b: UInt8
    var a: UInt8
}

struct NoteInstance {
    var xNorm: Float
    var wNorm: Float
    var beatInt: Int32
    var beatFrac: Float
    var flags: UInt32
}

struct EditorUniforms {
    var viewportSize: SIMD2<Float>
    var trackL: Float
    var trackW: Float
    var playY: Float
    var ppb: Float
    var viewBeatInt: Int32
    var viewBeatFrac: Float
    var noteScale: Float
    var barLift: Float
    var spillL: Float
    var pixelScale: Float
}

// MARK: - 倍精度分割 Beat ユーティリティ

enum SplitBeat {
    /// 拍 (Double) を整数部 (Int32) と [0, 1) の小数部 (Float) に分割する。
    /// 頂点シェーダで `float(beatInt - viewBeatInt) + (beatFrac - viewBeatFrac)` を計算することで、
    /// 100,000 拍目・ズーム 1/32 拍 (ppb = 26,240) でも Float32 桁落ちによるジッタを完全に防ぐ。
    @inline(__always)
    static func split(_ beat: Double) -> (int: Int32, frac: Float) {
        guard beat.isFinite else { return (0, 0) }
        let clamped = min(max(beat, -1.0e9), 1.0e9)
        let f = floor(clamped)
        let i = Int32(f)
        let frac = Float(clamped - f)
        return (i, frac)
    }

    /// テストおよび検証用: シェーダと同一の差分計算を CPU で再現する
    @inline(__always)
    static func delta(beat: (int: Int32, frac: Float), view: (int: Int32, frac: Float)) -> Float {
        Float(beat.int - view.int) + (beat.frac - view.frac)
    }
}

// MARK: - RGBA8 カラー定義 (Renderers.swift と一致)

struct RGBA8: Equatable {
    var r: UInt8
    var g: UInt8
    var b: UInt8
    var a: UInt8

    static let white = RGBA8(r: 255, g: 255, b: 255, a: 255)
    static let laneCyan = RGBA8(r: 0, g: 230, b: 230, a: 255)
    static let timePanel = RGBA8(r: 88, g: 88, b: 66, a: 140) // 0.55 * 255 = 140.25
    static let ribbonNormal = RGBA8(r: 212, g: 255, b: 255, a: 102) // (0.83, 1, 1, 0.40)
    static let ribbonSelected = RGBA8(r: 255, g: 199, b: 199, a: 102) // (1.0, 0.78, 0.78, 0.40)
    static let waveform = RGBA8(r: 72, g: 170, b: 214, a: 92) // 0.36 * 255 = 91.8

    static func float(_ r: Float, _ g: Float, _ b: Float, _ a: Float = 1.0) -> RGBA8 {
        func b8(_ v: Float) -> UInt8 { UInt8(min(max((v * 255.0).rounded(), 0), 255)) }
        return RGBA8(r: b8(r), g: b8(g), b: b8(b), a: b8(a))
    }
}

// MARK: - 拍番号用 @3x グリフアトラス (0-9, -)

final class DigitAtlas {
    struct GlyphMetric {
        var u0: Float
        var v0: Float
        var u1: Float
        var v1: Float
        var advancePt: Float
        var widthPt: Float
        var heightPt: Float
    }

    let texture: MTLTexture
    let baseFontSize: CGFloat = 28.0
    let scaleX: CGFloat = 0.77
    private let glyphs: [Character: GlyphMetric]

    init?(context: MetalContext) {
        let chars: [Character] = ["0", "1", "2", "3", "4", "5", "6", "7", "8", "9", "-"]
        let sx = scaleX
        let font = UIFont.systemFont(ofSize: baseFontSize, weight: .regular)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: UIColor.white
        ]
        let pad: CGFloat = 4.0
        var sizes: [CGSize] = []
        var totalW: CGFloat = pad
        var maxH: CGFloat = 0
        for ch in chars {
            let s = (String(ch) as NSString).size(withAttributes: attrs)
            let w = ceil(s.width * sx)
            let h = ceil(s.height)
            sizes.append(CGSize(width: w, height: h))
            totalW += w + pad
            if h > maxH { maxH = h }
        }
        let atlasW = max(16, Int(ceil(totalW)))
        let atlasH = max(16, Int(ceil(maxH + pad * 2)))
        let scale: CGFloat = 3.0

        let fmt = UIGraphicsImageRendererFormat()
        fmt.scale = scale
        fmt.opaque = false
        let img = UIGraphicsImageRenderer(size: CGSize(width: atlasW, height: atlasH), format: fmt).image { rendererCtx in
            let cg = rendererCtx.cgContext
            var xCursor = pad
            for (idx, ch) in chars.enumerated() {
                let sz = sizes[idx]
                let yTop = (CGFloat(atlasH) - sz.height) * 0.5
                cg.saveGState()
                cg.translateBy(x: xCursor, y: yTop)
                cg.scaleBy(x: sx, y: 1.0)
                (String(ch) as NSString).draw(at: .zero, withAttributes: attrs)
                cg.restoreGState()
                xCursor += sz.width + pad
            }
        }
        guard let cgImg = img.cgImage, let tex = context.makeTexture(from: cgImg) else { return nil }
        self.texture = tex

        var map: [Character: GlyphMetric] = [:]
        var xCursor = pad
        for (idx, ch) in chars.enumerated() {
            let sz = sizes[idx]
            let yTop = (CGFloat(atlasH) - sz.height) * 0.5
            let m = GlyphMetric(
                u0: Float((xCursor - 1.0) / CGFloat(atlasW)),
                v0: Float((yTop - 1.0) / CGFloat(atlasH)),
                u1: Float((xCursor + sz.width + 1.0) / CGFloat(atlasW)),
                v1: Float((yTop + sz.height + 1.0) / CGFloat(atlasH)),
                advancePt: Float(sz.width),
                widthPt: Float(sz.width + 2.0),
                heightPt: Float(sz.height + 2.0)
            )
            map[ch] = m
            xCursor += sz.width + pad
        }
        self.glyphs = map
    }

    func metric(for ch: Character) -> GlyphMetric? {
        glyphs[ch]
    }
}

// MARK: - スライド点テクスチャ (通常 / 選択中)

final class SlideDotTextures {
    let normal: MTLTexture
    let selected: MTLTexture
    let radiusPt: Float = 11.4

    init?(context: MetalContext) {
        guard let n = Self.makeDot(selected: false, context: context),
              let s = Self.makeDot(selected: true, context: context) else { return nil }
        self.normal = n
        self.selected = s
    }

    private static func makeDot(selected: Bool, context: MetalContext) -> MTLTexture? {
        let r: CGFloat = 11.4
        let fmt = UIGraphicsImageRendererFormat()
        fmt.scale = 3.0
        fmt.opaque = false
        let ui = UIGraphicsImageRenderer(size: CGSize(width: r * 2, height: r * 2), format: fmt).image { _ in
            func band(_ outer: CGFloat, _ inner: CGFloat, _ col: UIColor) {
                let p = UIBezierPath(ovalIn: CGRect(x: r - outer, y: r - outer, width: outer * 2, height: outer * 2))
                p.append(UIBezierPath(ovalIn: CGRect(x: r - inner, y: r - inner, width: inner * 2, height: inner * 2)))
                p.usesEvenOddFillRule = true
                col.setFill()
                p.fill()
            }
            let outer = selected
                ? UIColor(red: 1.000, green: 0.940, blue: 0.940, alpha: 0.86)
                : UIColor(red: 234.0 / 255.0, green: 251.0 / 255.0, blue: 1.000, alpha: 0.86)
            let ring = selected
                ? UIColor(red: 1.000, green: 0.500, blue: 0.500, alpha: 0.60)
                : UIColor(red: 182.0 / 255.0, green: 242.0 / 255.0, blue: 1.000, alpha: 0.60)
            let center = selected
                ? UIColor(red: 1.000, green: 0.900, blue: 0.900, alpha: 0.94)
                : UIColor(red: 243.0 / 255.0, green: 252.0 / 255.0, blue: 254.0 / 255.0, alpha: 0.94)
            band(11.4, 7.8, outer)
            band(7.8, 4.5, ring)
            band(4.5, 0, center)
        }
        guard let cg = ui.cgImage else { return nil }
        return context.makeTexture(from: cg)
    }
}

// MARK: - MetalContext シングルトン

final class MetalContext {
    static let shared: MetalContext? = MetalContext()

    let device: MTLDevice
    let commandQueue: MTLCommandQueue
    let library: MTLLibrary
    let pixelFormat: MTLPixelFormat = .bgra8Unorm

    // 7 パイプラインステート
    let solidPipeline: MTLRenderPipelineState
    let beatRibbonPipeline: MTLRenderPipelineState
    let tapInstancePipeline: MTLRenderPipelineState
    let wipeInstancePipeline: MTLRenderPipelineState
    let texturedAlphaPipeline: MTLRenderPipelineState
    let texturedPremulPipeline: MTLRenderPipelineState
    let texturedScreenPipeline: MTLRenderPipelineState
    let spectrogramPipeline: MTLRenderPipelineState

    let linearSampler: MTLSamplerState
    let spectrogramLUTTexture: MTLTexture
    private(set) var digitAtlas: DigitAtlas?
    private(set) var dotTextures: SlideDotTextures?

    private init?() {
        guard let dev = MTLCreateSystemDefaultDevice(),
              let queue = dev.makeCommandQueue() else {
            return nil
        }
        let lib: MTLLibrary
        if let bundleLib = try? dev.makeDefaultLibrary(bundle: Bundle(for: MetalContext.self)) {
            lib = bundleLib
        } else if let defaultLib = dev.makeDefaultLibrary() {
            lib = defaultLib
        } else {
            return nil
        }

        self.device = dev
        self.commandQueue = queue
        self.library = lib

        func makePipeline(vertex: String, fragment: String, blend: BlendKind) -> MTLRenderPipelineState? {
            guard let vf = lib.makeFunction(name: vertex),
                  let ff = lib.makeFunction(name: fragment) else { return nil }
            let desc = MTLRenderPipelineDescriptor()
            desc.vertexFunction = vf
            desc.fragmentFunction = ff
            let att = desc.colorAttachments[0]!
            att.pixelFormat = .bgra8Unorm
            att.isBlendingEnabled = true
            att.rgbBlendOperation = .add
            att.alphaBlendOperation = .add
            switch blend {
            case .straightAlpha:
                att.sourceRGBBlendFactor = .sourceAlpha
                att.destinationRGBBlendFactor = .oneMinusSourceAlpha
                att.sourceAlphaBlendFactor = .one
                att.destinationAlphaBlendFactor = .oneMinusSourceAlpha
            case .premultipliedAlpha:
                att.sourceRGBBlendFactor = .one
                att.destinationRGBBlendFactor = .oneMinusSourceAlpha
                att.sourceAlphaBlendFactor = .one
                att.destinationAlphaBlendFactor = .oneMinusSourceAlpha
            case .screen:
                att.sourceRGBBlendFactor = .one
                att.destinationRGBBlendFactor = .oneMinusSourceColor
                att.sourceAlphaBlendFactor = .zero
                att.destinationAlphaBlendFactor = .one
            }
            return try? dev.makeRenderPipelineState(descriptor: desc)
        }

        enum BlendKind { case straightAlpha, premultipliedAlpha, screen }

        guard let solid = makePipeline(vertex: "solidVertex", fragment: "solidFragment", blend: .straightAlpha),
              let ribbon = makePipeline(vertex: "beatRibbonVertex", fragment: "solidFragment", blend: .straightAlpha),
              let tap = makePipeline(vertex: "tapInstanceVertex", fragment: "tapInstanceFragment", blend: .straightAlpha),
              let wipe = makePipeline(vertex: "wipeInstanceVertex", fragment: "wipeInstanceFragment", blend: .straightAlpha),
              let texAlpha = makePipeline(vertex: "texturedVertex", fragment: "texturedAlphaFragment", blend: .straightAlpha),
              let texPremul = makePipeline(vertex: "texturedVertex", fragment: "texturedPremulFragment", blend: .premultipliedAlpha),
              let texScreen = makePipeline(vertex: "texturedVertex", fragment: "texturedPremulFragment", blend: .screen),
              let specPipe = makePipeline(vertex: "texturedVertex", fragment: "spectrogramFragment", blend: .premultipliedAlpha) else {
            return nil
        }

        let sampDesc = MTLSamplerDescriptor()
        sampDesc.minFilter = .linear
        sampDesc.magFilter = .linear
        sampDesc.mipFilter = .notMipmapped
        sampDesc.sAddressMode = .clampToEdge
        sampDesc.tAddressMode = .clampToEdge
        guard let sampler = dev.makeSamplerState(descriptor: sampDesc) else { return nil }

        self.solidPipeline = solid
        self.beatRibbonPipeline = ribbon
        self.tapInstancePipeline = tap
        self.wipeInstancePipeline = wipe
        self.texturedAlphaPipeline = texAlpha
        self.texturedPremulPipeline = texPremul
        self.texturedScreenPipeline = texScreen
        self.spectrogramPipeline = specPipe
        self.linearSampler = sampler

        let lutDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm,
            width: 256,
            height: 1,
            mipmapped: false
        )
        lutDesc.usage = [.shaderRead]
        guard let lutTex = dev.makeTexture(descriptor: lutDesc) else { return nil }
        AudioVisualDSP.colorLUT.withUnsafeBytes { raw in
            if let base = raw.baseAddress {
                lutTex.replace(
                    region: MTLRegionMake2D(0, 0, 256, 1),
                    mipmapLevel: 0,
                    withBytes: base,
                    bytesPerRow: 256 * 4
                )
            }
        }
        self.spectrogramLUTTexture = lutTex

        self.digitAtlas = DigitAtlas(context: self)
        self.dotTextures = SlideDotTextures(context: self)
    }

    // MARK: - 座標行列

    static func orthoMatrix(width: Float, height: Float) -> simd_float4x4 {
        let w = max(width, 1.0)
        let h = max(height, 1.0)
        return simd_float4x4(columns: (
            SIMD4<Float>(2.0 / w, 0, 0, 0),
            SIMD4<Float>(0, -2.0 / h, 0, 0),
            SIMD4<Float>(0, 0, 1, 0),
            SIMD4<Float>(-1, 1, 0, 1)
        ))
    }

    // MARK: - テクスチャ生成ユーティリティ

    /// CGImage を乗算済み RGBA8Unorm MTLTexture へ変換する (どのスレッドから呼んでも安全)
    func makeTexture(from cgImage: CGImage) -> MTLTexture? {
        let w = cgImage.width
        let h = cgImage.height
        guard w > 0, h > 0 else { return nil }
        let bytesPerRow = w * 4
        var pixels = [UInt8](repeating: 0, count: bytesPerRow * h)
        let info = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        let ok: Bool = pixels.withUnsafeMutableBytes { raw in
            guard let ptr = raw.baseAddress,
                  let ctx = CGContext(
                      data: ptr,
                      width: w,
                      height: h,
                      bitsPerComponent: 8,
                      bytesPerRow: bytesPerRow,
                      space: CGColorSpaceCreateDeviceRGB(),
                      bitmapInfo: info
                  ) else { return false }
            ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard ok else { return nil }

        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm,
            width: w,
            height: h,
            mipmapped: false
        )
        desc.usage = [.shaderRead]
        guard let tex = device.makeTexture(descriptor: desc) else { return nil }
        pixels.withUnsafeBytes { raw in
            if let base = raw.baseAddress {
                tex.replace(
                    region: MTLRegionMake2D(0, 0, w, h),
                    mipmapLevel: 0,
                    withBytes: base,
                    bytesPerRow: bytesPerRow
                )
            }
        }
        return tex
    }

    /// 乗算済み RGBA8 `Data` (SpectrogramTilePixels.rgba 等) から直接 MTLTexture を生成する
    func makePremulTexture(rgbaData: Data, width: Int, height: Int) -> MTLTexture? {
        let bytesPerRow = width * 4
        guard width > 0, height > 0, rgbaData.count >= bytesPerRow * height else { return nil }
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm,
            width: width,
            height: height,
            mipmapped: false
        )
        desc.usage = [.shaderRead]
        guard let tex = device.makeTexture(descriptor: desc) else { return nil }
        rgbaData.withUnsafeBytes { raw in
            if let base = raw.baseAddress {
                tex.replace(
                    region: MTLRegionMake2D(0, 0, width, height),
                    mipmapLevel: 0,
                    withBytes: base,
                    bytesPerRow: bytesPerRow
                )
            }
        }
        return tex
    }

    /// RG8Unorm `Data` (SpectrogramTilePixels.rg) から直接 MTLTexture を生成する
    func makeRGTexture(rgData: Data, width: Int, height: Int) -> MTLTexture? {
        let bytesPerRow = width * 2
        guard width > 0, height > 0, rgData.count >= bytesPerRow * height else { return nil }
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rg8Unorm,
            width: width,
            height: height,
            mipmapped: false
        )
        desc.usage = [.shaderRead]
        guard let tex = device.makeTexture(descriptor: desc) else { return nil }
        rgData.withUnsafeBytes { raw in
            if let base = raw.baseAddress {
                tex.replace(
                    region: MTLRegionMake2D(0, 0, width, height),
                    mipmapLevel: 0,
                    withBytes: base,
                    bytesPerRow: bytesPerRow
                )
            }
        }
        return tex
    }
}

extension MetalContext {
    /// バックグラウンド中の Metal コマンド発行 (gpusReturnNotPermittedKillClient) を防ぐ。
    /// `.inactive` (コントロールセンター等) では画面が見えているため描画を許可し、`.background` のみ抑止する。
    static func isForegroundDrawable(for view: UIView) -> Bool {
        guard view.window != nil else { return false }
        if UIApplication.shared.applicationState == .background { return false }
        if let scene = view.window?.windowScene, scene.activationState == .background { return false }
        return true
    }
}
