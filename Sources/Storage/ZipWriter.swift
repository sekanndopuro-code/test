import Foundation
import Compression

enum CRC32 {
    static let table: [UInt32] = (0..<256).map { i -> UInt32 in
        var c = UInt32(i)
        for _ in 0..<8 {
            c = (c & 1) != 0 ? (0xEDB88320 ^ (c >> 1)) : (c >> 1)
        }
        return c
    }

    static func checksum(_ data: Data) -> UInt32 {
        data.withUnsafeBytes { raw in
            guard let ptr = raw.bindMemory(to: UInt8.self).baseAddress else { return 0 }
            let count = raw.count
            return table.withUnsafeBufferPointer { tbl in
                var c: UInt32 = 0xFFFFFFFF
                for i in 0..<count {
                    c = tbl[Int((c ^ UInt32(ptr[i])) & 0xFF)] ^ (c >> 8)
                }
                return c ^ 0xFFFFFFFF
            }
        }
    }
}

private extension Data {
    mutating func u16(_ v: UInt16) {
        append(UInt8(v & 0xFF))
        append(UInt8(v >> 8))
    }

    mutating func u32(_ v: UInt32) {
        append(UInt8(v & 0xFF))
        append(UInt8((v >> 8) & 0xFF))
        append(UInt8((v >> 16) & 0xFF))
        append(UInt8((v >> 24) & 0xFF))
    }
}

/// DEFLATE / 無圧縮 (stored) 対応の最小 ZIP ライタ。mcz (=zip) の書き出し用。
/// 譜面 JSON などは Apple の Compression (raw deflate) で圧縮し、圧縮しても小さくならないデータ (ogg/png/jpg 等) は自動で無圧縮にする。
enum ZipWriteError: Error {
    case limitExceeded
}

struct ZipWriter {
    private var body = Data()
    private var central = Data()
    private var count = 0

    init() {}

    mutating func add(name: String, data: Data, compress: Bool = true) {
        try? addChecked(name: name, data: data, compress: compress)
    }

    mutating func addChecked(name: String, data: Data, compress: Bool = true) throws {
        let nameData = Data(name.utf8)
        guard nameData.count <= Int(UInt16.max),
              data.count <= Int(UInt32.max),
              body.count <= Int(UInt32.max),
              count < Int(UInt16.max) else {
            throw ZipWriteError.limitExceeded
        }

        let crc = CRC32.checksum(data)
        let uncompressedSize = UInt32(data.count)
        let payload: Data
        let method: UInt16
        if compress, data.count >= 64, let deflated = Self.deflate(data), deflated.count < data.count {
            payload = deflated
            method = 8      // deflate
        } else {
            payload = data
            method = 0      // stored
        }
        let entryBytes = 30 + nameData.count + payload.count
        let cdEntryBytes = 46 + nameData.count
        guard body.count <= Int(UInt32.max) - entryBytes,
              central.count <= Int(UInt32.max) - cdEntryBytes else {
            throw ZipWriteError.limitExceeded
        }
        let compressedSize = UInt32(payload.count)
        let offset = UInt32(body.count)

        var h = Data()
        h.reserveCapacity(30)
        h.u32(0x04034b50)
        h.u16(20)
        h.u16(0x0800)           // UTF-8 ファイル名
        h.u16(method)
        h.u16(0)
        h.u16(0x0021)           // 1980-01-01
        h.u32(crc)
        h.u32(compressedSize)
        h.u32(uncompressedSize)
        h.u16(UInt16(nameData.count))
        h.u16(0)
        body.append(h)
        body.append(nameData)
        body.append(payload)

        var c = Data()
        c.reserveCapacity(46)
        c.u32(0x02014b50)
        c.u16(20)
        c.u16(20)
        c.u16(0x0800)
        c.u16(method)
        c.u16(0)
        c.u16(0x0021)
        c.u32(crc)
        c.u32(compressedSize)
        c.u32(uncompressedSize)
        c.u16(UInt16(nameData.count))
        c.u16(0)
        c.u16(0)
        c.u16(0)
        c.u16(0)
        c.u32(0)
        c.u32(offset)
        central.append(c)
        central.append(nameData)
        count += 1
    }

    func finishChecked() throws -> Data {
        guard body.count <= Int(UInt32.max),
              central.count <= Int(UInt32.max),
              count <= Int(UInt16.max) else {
            throw ZipWriteError.limitExceeded
        }
        return finish()
    }

    func finish() -> Data {
        var out = Data()
        out.reserveCapacity(body.count + central.count + 22)
        out.append(body)
        let cdOffset = UInt32(clamping: body.count)
        out.append(central)
        var e = Data()
        e.reserveCapacity(22)
        e.u32(0x06054b50)
        e.u16(0)
        e.u16(0)
        let entryCount = UInt16(clamping: count)
        e.u16(entryCount)
        e.u16(entryCount)
        e.u32(UInt32(clamping: central.count))
        e.u32(cdOffset)
        e.u16(0)
        out.append(e)
        return out
    }

    /// raw deflate (RFC 1951)。圧縮結果が元サイズ以上なら nil を返して無圧縮にフォールバックさせる
    private static func deflate(_ src: Data) -> Data? {
        guard !src.isEmpty else { return nil }
        let dstCap = src.count
        var dst = Data(count: dstCap)
        let written: Int = dst.withUnsafeMutableBytes { d in
            src.withUnsafeBytes { s in
                guard let dp = d.baseAddress?.assumingMemoryBound(to: UInt8.self),
                      let sp = s.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return 0 }
                return compression_encode_buffer(dp, dstCap, sp, src.count, nil, COMPRESSION_ZLIB)
            }
        }
        guard written > 0, written < src.count else { return nil }
        dst.count = written
        return dst
    }
}
