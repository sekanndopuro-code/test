import Foundation

// アプリに内蔵する Lua プラグイン (Adv. メニューの先頭に並ぶ)。
// 実体は Resources/Plugins/*.lua にバンドルリソースとして同梱し、
// 重複する共通ヘルパーは Resources/Plugins/_common/*.lua に切り出して
// `-- @include _common/<file>` で展開する (現行エンジンは require() 未対応のため)。

enum BuiltinPlugins {
    private final class BundleToken {}

    struct Entry {
        let fileName: String
        let source: String
    }

    /// Adv. メニューでの表示順 (固定)
    static let orderedFileNames: [String] = [
        "quad_InOut.lua",
        "quad_OutIn.lua",
        "join_slides_fixed.lua",
        "join_end_to_start.lua",
        "fold_join.lua",
        "branch_join.lua",
        "bm_ease.lua",
        "bm_img2hold.lua",
        "bm_select.lua",
    ]

    static let all: [Entry] = loadAll()

    /// 指定バンドルの `Plugins/` から全内蔵プラグインを規定順で読み込む
    static func loadAll(from bundle: Bundle = Bundle(for: BundleToken.self)) -> [Entry] {
        var result: [Entry] = []
        result.reserveCapacity(orderedFileNames.count)
        for fileName in orderedFileNames {
            guard let source = loadPluginSource(fileName: fileName, from: bundle) else { continue }
            result.append(Entry(fileName: fileName, source: source))
        }
        return result
    }

    /// 1 本のプラグインを読み込み、`-- @include <相対パス>` を再帰展開する
    static func loadPluginSource(fileName: String, from bundle: Bundle = Bundle(for: BundleToken.self)) -> String? {
        var visited: Set<String> = []
        return readAndExpand(relativePath: fileName, from: bundle, visited: &visited)
    }

    private static func readAndExpand(relativePath: String, from bundle: Bundle, visited: inout Set<String>) -> String? {
        guard !visited.contains(relativePath) else { return nil }
        guard let url = resolveResourceURL(relativePath: relativePath, in: bundle),
              let raw = try? String(contentsOf: url, encoding: .utf8)
        else { return nil }

        visited.insert(relativePath)
        defer { visited.remove(relativePath) }

        var outputLines: [String] = []
        let lines = raw.split(separator: "\n", omittingEmptySubsequences: false)
        outputLines.reserveCapacity(lines.count)
        for lineSub in lines {
            let line = String(lineSub)
            if let includePath = parseIncludeDirective(line) {
                guard let included = readAndExpand(relativePath: includePath, from: bundle, visited: &visited) else {
                    return nil
                }
                outputLines.append(included)
            } else {
                outputLines.append(line)
            }
        }
        return outputLines.joined(separator: "\n")
    }

    /// `-- @include _common/slide_join.lua` 形式の行から相対パスを取り出す
    private static func parseIncludeDirective(_ line: String) -> String? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix("--") else { return nil }
        let afterComment = trimmed.dropFirst(2).trimmingCharacters(in: .whitespaces)
        guard afterComment.hasPrefix("@include") else { return nil }
        let rest = afterComment.dropFirst("@include".count)
        guard let first = rest.first, first == " " || first == "\t" else { return nil }
        let path = rest.trimmingCharacters(in: .whitespaces)
        return path.isEmpty ? nil : path
    }

    /// `Plugins/` 配下の安全な相対パスをバンドル URL に解決する (`..` や絶対パスを拒否)
    private static func resolveResourceURL(relativePath: String, in bundle: Bundle) -> URL? {
        guard !relativePath.hasPrefix("/"), !relativePath.contains("\\") else { return nil }
        let parts = relativePath.split(separator: "/").map(String.init)
        guard !parts.isEmpty, !parts.contains("."), !parts.contains("..") else { return nil }
        let fileComponent = parts.last!
        let subParts = ["Plugins"] + parts.dropLast()
        let subdirectory = subParts.joined(separator: "/")
        let nsFile = fileComponent as NSString
        let ext = nsFile.pathExtension
        let name = nsFile.deletingPathExtension
        return bundle.url(forResource: name, withExtension: ext.isEmpty ? nil : ext, subdirectory: subdirectory)
    }
}
