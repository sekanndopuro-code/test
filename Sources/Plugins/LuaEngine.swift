import Foundation

// Lua プラグインを動かす部分。
// 公式 Lua 5.4.9 の C ソース (Vendor/CLua) を、そのままアプリに組み込んで動かしている (Sources/Plugins/CLua が Swift との橋渡し)。
//   ・プラグインの実行 (Run) は、専用の別スレッドで行う (画面は固まらない・「停止」で止められる)
//   ・Editor:〇〇() は、LuaVM → PluginBridge 経由で、譜面の作業コピー (スナップショット) を操作する
//   ・操作型プラグイン (PluginSession) は、メインスレッドで 1 イベントずつ動かす

/// プラグインの先頭にある PluginName などの情報
struct PluginInfo: Codable, Equatable {
    var name: String
    var mode: Int?
    var type: Int?
    var require: String
    var hasRun: Bool           // Run() がある (1回実行する型)
    var hasTool: Bool          // OnActive / OnDragMove などがある (操作型。PluginType 2)
    var icon: String           // PluginIcon (プラグインのフォルダにある画像のファイル名)
    var error: String          // 空でなければ、読み込み時のエラー (構文エラーなど)
}

enum PluginRunResult {
    case ok
    case aborted
    case failed(String)
}

enum LuaEngine {
    struct InspectInput {
        let id: String
        let name: String
        let source: String
    }

    // MARK: - 読み込み時の検査 (PluginName などを読む。譜面には触らない)

    static func inspect(_ inputs: [InspectInput], completion: @escaping ([String: PluginInfo]) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            var out: [String: PluginInfo] = [:]
            for input in inputs {
                // プラグインごとに、新しい VM (トップレベルのコードだけを実行する)。10秒たっても終わらないとき (無限ループなど) は打ち切る
                let bridge = PluginBridge(state: nil, pluginName: "")
                let vm = LuaVM(bridge: bridge)
                out[input.id] = vm.inspect(source: input.source, chunkName: input.name, timeout: 10.0)
            }
            DispatchQueue.main.async { completion(out) }
        }
    }

    // MARK: - zip の解凍 (プラグインのパッケージ: .lua + 画像)

    struct ZipEntry {
        let name: String       // zip の中のパス (例: "GizaSlide.lua" / "img/grip.png")
        let data: Data
    }

    /// zip を解凍する (ネイティブ ZipReader をバックグラウンドキューで実行)。completion には (ファイルの一覧, エラーの説明) を渡す。エラーがなければ説明は空
    static func unzip(_ data: Data, completion: @escaping ([ZipEntry], String) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let maxTotalBytes = 64 * 1024 * 1024
            let maxFileCount = 500
            var entries: [ZipEntry] = []
            var errorText = ""
            do {
                let zip = try ZipReader(data: data)
                var total = 0
                for e in zip.entries where !e.isDirectory {
                    let norm = e.name.replacingOccurrences(of: "\\", with: "/")
                    if norm.hasPrefix("__MACOSX/") || (norm as NSString).lastPathComponent == ".DS_Store" { continue }
                    let parts = norm.split(separator: "/").map(String.init)
                    if norm.hasPrefix("/") || parts.contains("..") {
                        throw ZipReader.ZipError.broken
                    }
                    if entries.count >= maxFileCount {
                        throw ZipReader.ZipError.broken
                    }
                    let remaining = maxTotalBytes - total
                    if remaining <= 0 || e.size > remaining {
                        throw ZipReader.ZipError.tooLarge(maxTotalBytes)
                    }
                    let bytes = try zip.extract(e, maxSize: remaining)
                    total += bytes.count
                    entries.append(ZipEntry(name: norm, data: bytes))
                }
            } catch {
                entries = []
                errorText = error.localizedDescription
            }
            DispatchQueue.main.async { completion(entries, errorText) }
        }
    }

    // MARK: - 実行

    /// プラグインの Run() を別スレッドで実行する。メインスレッドから呼ぶこと (開始前に、譜面のスナップショットを写し取るため)。
    /// 譜面の書き換えはスナップショットの上で行われ、書き戻す (bridge.flushMain) のは、呼び出し側が .ok を受け取ったときと、ダイアログを出す直前だけ
    static func run(source: String, name: String, bridge: PluginBridge,
                    completion: @escaping (PluginRunResult) -> Void) {
        bridge.captureSnapshot()
        DispatchQueue.global(qos: .userInitiated).async {
            let vm = LuaVM(bridge: bridge)
            let result = vm.run(source: source, chunkName: name)
            DispatchQueue.main.async { completion(result) }
        }
    }
}
