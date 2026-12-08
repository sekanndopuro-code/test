import Foundation
import Compression

/// mcz / プラグイン zip を読むネイティブ ZIP リーダ。
/// 無圧縮 (stored) と deflate (method 8) に対応。ZIP64 / パスワード付きには対応しない。
/// 大きさ・位置はセントラルディレクトリから読み、展開時のサイズ上限チェックと CRC-32 検証を行う。
struct ZipReader {
    /// 1 エントリあたりの既定最大展開サイズ (128 MB。Zip Bomb による即時 OOM を防ぐ)
    static let defaultMaxEntrySize = 128 * 1024 * 1024

    struct Entry {
        let name: String            // zip の中のパス (/ 区切り。フォルダは末尾が /)
        let flags: Int
        let method: Int             // 0 = stored / 8 = deflate
        let crc32: UInt32
        let compressedSize: Int
        let size: Int
        let localOffset: Int

        var isDirectory: Bool { name.hasSuffix("/") }
    }

    enum ZipError: LocalizedError, Equatable {
        case notZip
        case zip64
        case encrypted
        case unsupportedMethod(Int)
        case tooLarge(Int)
        case checksumMismatch
        case broken

        var errorDescription: String? {
            switch self {
            case .notZip: return "zip (mcz) として読めませんでした"
            case .zip64: return "ZIP64 形式の zip には対応していません"
            case .encrypted: return "パスワード付きの zip には対応していません"
            case .unsupportedMethod(let m): return "未対応の圧縮方式です (method \(m))"
            case .tooLarge(let limit): return "展開後のサイズが大きすぎます (上限 \(limit / (1024 * 1024)) MB)"
            case .checksumMismatch: return "zip の中身が壊れています (CRC が一致しません)"
            case .broken: return "zip の中身が壊れています"
            }
        }
    }

    private let data: Data
    let entries: [Entry]

    init(data source: Data) throws {
        // Data のスライスだと添字が 0 から始まらないので、そのときだけ作り直す
        let d = source.startIndex == 0 ? source : Data(source)
        self.data = d
        let n = d.count
        guard n >= 22 else { throw ZipError.notZip }

        // 末尾から End of Central Directory (0x06054b50) を探す (コメントがあっても最大 65535 バイト手前)
        var eocd = -1
        var i = n - 22
        let lowest = max(0, n - 22 - 65535)
        while i >= lowest {
            if Self.u32(d, i) == 0x06054b50 {
                let commentLen = Self.u16(d, i + 20)
                if i + 22 + commentLen == n {
                    eocd = i
                    break
                }
            }
            i -= 1
        }
        guard eocd >= 0 else { throw ZipError.notZip }

        let total = Self.u16(d, eocd + 10)
        let cdOffset = Int(Self.u32(d, eocd + 16))
        if total == 0xFFFF || cdOffset == 0xFFFFFFFF { throw ZipError.zip64 }

        var list: [Entry] = []
        list.reserveCapacity(total)
        var p = cdOffset
        for _ in 0..<total {
            guard p + 46 <= n, Self.u32(d, p) == 0x02014b50 else { throw ZipError.broken }
            let flags = Self.u16(d, p + 8)
            let method = Self.u16(d, p + 10)
            let crc = Self.u32(d, p + 16)
            let csize32 = Self.u32(d, p + 20)
            let usize32 = Self.u32(d, p + 24)
            let nameLen = Self.u16(d, p + 28)
            let extraLen = Self.u16(d, p + 30)
            let commentLen = Self.u16(d, p + 32)
            let localOffset32 = Self.u32(d, p + 42)
            guard p + 46 + nameLen <= n else { throw ZipError.broken }
            if csize32 == 0xFFFFFFFF || usize32 == 0xFFFFFFFF || localOffset32 == 0xFFFFFFFF {
                throw ZipError.zip64
            }
            let nameData = d.subdata(in: (p + 46)..<(p + 46 + nameLen))
            list.append(Entry(name: Self.decodeName(nameData),
                              flags: flags, method: method, crc32: crc,
                              compressedSize: Int(csize32), size: Int(usize32),
                              localOffset: Int(localOffset32)))
            p += 46 + nameLen + extraLen + commentLen
        }
        self.entries = list
    }

    /// 1 ファイルぶんの中身を取り出す (サイズ上限と CRC-32 を検証)
    func extract(_ e: Entry, maxSize: Int = defaultMaxEntrySize) throws -> Data {
        if e.flags & 1 != 0 { throw ZipError.encrypted }
        guard e.size >= 0, e.compressedSize >= 0 else { throw ZipError.broken }
        if e.size > maxSize { throw ZipError.tooLarge(maxSize) }
        let n = data.count
        let lo = e.localOffset
        guard lo >= 0, lo + 30 <= n, Self.u32(data, lo) == 0x04034b50 else { throw ZipError.broken }
        // ローカルヘッダの名前・extra の長さは、セントラルディレクトリのものと違うことがあるので、ここで読み直す
        let start = lo + 30 + Self.u16(data, lo + 26) + Self.u16(data, lo + 28)
        guard start >= 0, start <= n, e.compressedSize <= n - start else { throw ZipError.broken }
        let out: Data
        if e.compressedSize == 0 && e.size == 0 {
            out = Data()
        } else {
            let raw = data.subdata(in: start..<(start + e.compressedSize))
            switch e.method {
            case 0:
                guard raw.count == e.size else { throw ZipError.broken }
                out = raw
            case 8:
                out = try Self.inflate(raw, expectedSize: e.size)
            default:
                throw ZipError.unsupportedMethod(e.method)
            }
        }
        guard CRC32.checksum(out) == e.crc32 else { throw ZipError.checksumMismatch }
        return out
    }

    // MARK: - 内部

    /// raw deflate (RFC 1951) を展開する。Apple の Compression の COMPRESSION_ZLIB は、zip の deflate をそのまま読める
    private static func inflate(_ src: Data, expectedSize: Int) throws -> Data {
        // +1 バイト余分に確保し、実展開サイズがヘッダ記載の expectedSize を超えるサイズ偽装を検出する
        guard expectedSize >= 0, expectedSize < Int.max else { throw ZipError.broken }
        var out = Data(count: expectedSize + 1)
        let written: Int = out.withUnsafeMutableBytes { (dst: UnsafeMutableRawBufferPointer) -> Int in
            src.withUnsafeBytes { (s: UnsafeRawBufferPointer) -> Int in
                guard let dp = dst.baseAddress?.assumingMemoryBound(to: UInt8.self),
                      let sp = s.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return -1 }
                return compression_decode_buffer(dp, expectedSize + 1, sp, src.count, nil, COMPRESSION_ZLIB)
            }
        }
        guard written == expectedSize else { throw ZipError.broken }
        out.count = expectedSize
        return out
    }

    /// ファイル名の文字コード。UTF-8 で読めればそれ、だめなら Shift_JIS (古い日本語 Windows の zip)
    private static func decodeName(_ d: Data) -> String {
        if let s = String(data: d, encoding: .utf8) { return s }
        if let s = String(data: d, encoding: .shiftJIS) { return s }
        return String(decoding: d, as: UTF8.self)
    }

    private static func u16(_ d: Data, _ o: Int) -> Int {
        guard o >= 0, o + 2 <= d.count else { return 0 }
        return Int(d[o]) | (Int(d[o + 1]) << 8)
    }

    private static func u32(_ d: Data, _ o: Int) -> UInt32 {
        guard o >= 0, o + 4 <= d.count else { return 0 }
        return UInt32(d[o])
            | (UInt32(d[o + 1]) << 8)
            | (UInt32(d[o + 2]) << 16)
            | (UInt32(d[o + 3]) << 24)
    }
}
