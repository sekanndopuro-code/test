import Foundation

/// 展開し終わった mcz。中身は、アプリ内の Documents/MalodySlideEditor/<mcz の名前>/ に書き出してある
/// (Files アプリの「このiPad内 > (アプリ名)」から見える)。
struct MCZUnpacked: Identifiable {
    /// mcz に入っていた譜面 (.mc) 1 つぶん
    struct ChartFile: Identifiable {
        let name: String        // mc のファイル名
        let label: String       // 選ぶ画面に出す補足 (Version / Creator)
        var id: String { name }
    }

    let folder: URL             // 展開先のフォルダ
    let fileNames: [String]     // 展開したファイル名 (フォルダ階層は取り除いてある)
    let charts: [ChartFile]     // その中の .mc (名前順)
    var id: String { folder.path }
}

enum MCZImporter {
    private static let maxTotalBytes = 256 * 1024 * 1024   // 累計展開サイズ上限 (256 MB)
    private static let maxFileCount = 1_000                // 展開ファイル数上限

    /// mcz (zip) を展開して、アプリ内の新しいフォルダに全部書き出す。
    /// - すでに同じ名前のフォルダがあるときは「名前 2」「名前 3」… にする (前に編集した mc を上書きしないため)
    /// - zip の中のフォルダ階層は取り除いて、ファイルを 1 つのフォルダに並べる (大文字小文字を区別せず、同じ名前は最初の 1 つだけ)
    /// - `__MACOSX` や `._` で始まるファイルは無視する
    static func unpack(data: Data, mczName: String) throws -> MCZUnpacked {
        let zip = try ZipReader(data: data)
        let fm = FileManager.default
        let docs = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let root = docs.appendingPathComponent("MalodySlideEditor", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)

        let base = (mczName as NSString).deletingPathExtension
        let folder = uniqueFolder(in: root, base: base)
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)

        var names: [String] = []
        var seenLower = Set<String>()
        var chartLabels: [(name: String, label: String)] = []
        var totalBytes = 0
        do {
            for e in zip.entries where !e.isDirectory {
                let parts = e.name.split(whereSeparator: { $0 == "/" || $0 == "\\" }).map { String($0) }
                guard let leaf = parts.last, !leaf.isEmpty, leaf != ".", leaf != ".." else { continue }
                if parts.contains("__MACOSX") || leaf.hasPrefix("._") || leaf == ".DS_Store" { continue }
                let lower = leaf.lowercased()
                if !seenLower.insert(lower).inserted { continue }
                if names.count >= maxFileCount { throw ZipReader.ZipError.broken }
                let remaining = maxTotalBytes - totalBytes
                if remaining <= 0 || e.size > remaining { throw ZipReader.ZipError.tooLarge(maxTotalBytes) }
                let bytes = try zip.extract(e, maxSize: remaining)
                totalBytes += bytes.count
                try bytes.write(to: folder.appendingPathComponent(leaf), options: .atomic)
                names.append(leaf)
                if (leaf as NSString).pathExtension.lowercased() == "mc" {
                    chartLabels.append((name: leaf, label: label(of: bytes)))
                }
            }
        } catch {
            try? fm.removeItem(at: folder)      // 途中で失敗したら、書きかけのフォルダは残さない
            throw error
        }

        names.sort { $0.localizedStandardCompare($1) == .orderedAscending }
        let charts = chartLabels
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            .map { MCZUnpacked.ChartFile(name: $0.name, label: $0.label) }
        return MCZUnpacked(folder: folder, fileNames: names, charts: charts)
    }

    /// 譜面を選ぶ画面に出す補足。meta の version と creator
    private static func label(of data: Data) -> String {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let meta = root["meta"] as? [String: Any] else { return "" }
        var parts: [String] = []
        if let v = meta["version"] as? String, !v.isEmpty { parts.append(v) }
        if let c = meta["creator"] as? String, !c.isEmpty { parts.append("by \(c)") }
        return parts.joined(separator: "  ")
    }

    private static func uniqueFolder(in root: URL, base: String) -> URL {
        let bad = CharacterSet(charactersIn: "/\\:*?\"<>|")
        var b = base.components(separatedBy: bad).joined(separator: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if b.isEmpty || b == "." || b == ".." { b = "mcz" }
        var url = root.appendingPathComponent(b, isDirectory: true)
        var n = 2
        while FileManager.default.fileExists(atPath: url.path) {
            url = root.appendingPathComponent("\(b) \(n)", isDirectory: true)
            n += 1
        }
        return url
    }
}
