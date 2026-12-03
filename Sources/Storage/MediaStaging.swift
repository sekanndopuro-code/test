import Foundation

/// Files アプリから単体選択した音声・背景画像を一時ステージングする管理ユーティリティ。
/// セキュリティスコープ付き URL を毎回開き直したり、`Data` を RAM に常駐させたりせず、
/// `Caches/StagedMedia/` へ 1 度だけコピーして URL 参照で扱う。
enum MediaStaging {
    /// ステージング先ディレクトリ (`Caches/StagedMedia/`)
    static var directory: URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        return caches.appendingPathComponent("StagedMedia", isDirectory: true)
    }

    /// 指定 URL が `StagedMedia` 配下の一時ファイルかどうか
    static func isStagedURL(_ url: URL) -> Bool {
        let root = directory.resolvingSymlinksInPath().path
        let path = url.resolvingSymlinksInPath().path
        return path.hasPrefix(root + "/")
    }

    /// セキュリティスコープ付き URL からバックグラウンドで `Caches/StagedMedia/` へコピーする。
    /// 元の拡張子を維持する (AVAudioFile 等が拡張子を参照するため)。
    static func stageCopy(from url: URL) throws -> URL {
        let ok = url.startAccessingSecurityScopedResource()
        defer { if ok { url.stopAccessingSecurityScopedResource() } }
        let fm = FileManager.default
        let dir = directory
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let ext = url.pathExtension
        let fileName = ext.isEmpty ? UUID().uuidString : "\(UUID().uuidString).\(ext)"
        let dst = dir.appendingPathComponent(fileName)
        if fm.fileExists(atPath: dst.path) {
            try? fm.removeItem(at: dst)
        }
        try fm.copyItem(at: url, to: dst)
        return dst
    }

    /// メモリ上のデータ (写真から変換した背景 JPEG 等) を `Caches/StagedMedia/` へ書き出す (Documents 書き込み失敗時のフォールバック用)
    static func writeStaged(_ data: Data, fileName: String) throws -> URL {
        let fm = FileManager.default
        let dir = directory
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let ext = (fileName as NSString).pathExtension
        let leaf = ext.isEmpty ? UUID().uuidString : "\(UUID().uuidString).\(ext)"
        let dst = dir.appendingPathComponent(leaf)
        try data.write(to: dst, options: .atomic)
        return dst
    }

    /// `StagedMedia` 配下の一時ファイルであれば削除する (mcz 展開先などの永続ファイルは絶対に消さない)
    static func removeIfStaged(_ url: URL?) {
        guard let url = url, isStagedURL(url) else { return }
        try? FileManager.default.removeItem(at: url)
    }

    /// 古いステージングファイルを一括削除する (アプリ起動時など)
    static func cleanupAll() {
        let fm = FileManager.default
        let dir = directory
        if let items = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) {
            for item in items {
                try? fm.removeItem(at: item)
            }
        }
        cleanupTempExports()
    }

    /// 前回共有時に `temporaryDirectory` に残留した `.mcz` や退避 `_backup.mc` を掃除する
    static func cleanupTempExports() {
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory
        guard let items = try? fm.contentsOfDirectory(at: tmp, includingPropertiesForKeys: nil) else { return }
        for item in items {
            let name = item.lastPathComponent.lowercased()
            if name.hasSuffix(".mcz") || name.hasSuffix("_backup.mc") {
                try? fm.removeItem(at: item)
            }
        }
    }
}
