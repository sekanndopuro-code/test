import Foundation
import SwiftUI
import UIKit
import CryptoKit

// Adv. メニューに並ぶプラグインの一覧。
//   ・内蔵プラグイン (BuiltinPlugins) は常に先頭に並ぶ
//   ・「プラグイン(lua)を読み込む」で入れたものは、Documents/Plugins/ に保存される (次回起動時も自動で読み直す)
//       - Info.plist に UIFileSharingEnabled / LSSupportsOpeningDocumentsInPlace を入れると、Files アプリの「このiPad内 > (アプリ名) > Plugins」に見える。
//         Files アプリで .lua / フォルダを入れたり消したりしたら、アプリに戻ったとき・Adv. を開いたときに一覧を読み直す (reload)
//       - .lua を選ぶ → Plugins/<ファイル名>/ に保存。一緒に選んだ画像などもそこに入る
//       - .zip を選ぶ → 中身を Plugins/<zip の名前>/ に展開する (.lua と画像など。Malody V のプラグインの配り方)
//       - フォルダを選ぶ → 中の .lua / .zip / 画像 (サブフォルダも) を、フォルダの並びのまま Plugins/<フォルダ名>/ に入れる
//       - 画像だけを選ぶ → Plugins/ の直下に入れる。どのプラグインからも探せる共通の置き場 (PluginImageCache が、.lua のフォルダに無いときここまで探す)
//       - プラグインが読む画像 (AddSprite の画像・PluginIcon) は、その .lua と同じフォルダから探す
//   ・読み込むときと起動時に、プラグインのトップレベルを一度実行して PluginName などの情報を取り出す (譜面には触らない)

struct PluginItem: Identifiable {
    let id: String             // "builtin/ファイル名" または "user/<Plugins フォルダからの相対パス>"
    var fileName: String
    /// 内蔵プラグインはメモリ上に保持、ユーザープラグインは空文字にして実行時にオンデマンド読み込みする
    var source: String
    var isBuiltin: Bool
    var baseDir: URL?          // この .lua があるフォルダ (画像はここから探す)。内蔵は nil
    var relPath: String        // Plugins フォルダからの相対パス。内蔵は ""
    var fileSize: Int = 0
    var mtimeInterval: TimeInterval = 0
    var info: PluginInfo?      // nil = 検査中

    /// 実行・検査用の Lua ソースを取得する (ユーザープラグインはディスクからオンデマンド読み込み)
    func loadSource() -> String {
        if !source.isEmpty || isBuiltin { return source }
        let url = PluginStore.directory.appendingPathComponent(relPath)
        guard let data = try? Data(contentsOf: url), let decoded = PluginStore.decode(data) else { return "" }
        return decoded
    }

    var title: String {
        if let n = info?.name, !n.isEmpty { return n }
        return (fileName as NSString).deletingPathExtension
    }

    var subtitle: String {
        guard let i = info else { return "読み込み中…" }
        if !i.error.isEmpty { return "エラー: " + i.error }
        var parts: [String] = []
        if isInteractive { parts.append("操作型") }
        if let m = i.mode { parts.append("mode \(m)") }
        if !i.require.isEmpty { parts.append("v" + i.require) }
        parts.append(fileName)
        return parts.joined(separator: " · ")
    }

    /// 押して使える状態か (検査が済んでいて、エラーがなく、Run() か OnActive などがある)
    var isRunnable: Bool {
        guard let i = info else { return false }
        return i.error.isEmpty && (i.hasRun || i.hasTool)
    }

    /// 操作型 (PluginType 2): 押すと「アクティブ」になり、レーンのタッチを受け取る。もう一度押すと終わる
    var isInteractive: Bool {
        guard let i = info else { return false }
        return i.hasTool && (i.type == 2 || !i.hasRun)
    }

    var hasError: Bool {
        guard let i = info else { return false }
        return !i.error.isEmpty
    }
}

/// ユーザーのプラグインの検査結果 (PluginName など) の覚え書き。ファイルが変わっていなければ、起動のたびに Lua を動かさずに済む
struct CachedPluginMeta: Codable, Equatable {
    let byteCount: Int
    let mtimeInterval: TimeInterval
    let sha256Hex: String
    let info: PluginInfo
}

enum PluginMetaCache {
    /// Library/Caches の中 (システムが容量を空けるために消してもよい場所。消えても、検査し直すだけ)
    static var fileURL: URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        return caches.appendingPathComponent("plugin_meta_cache_v1.json")
    }

    static func sha256Hex(of data: Data) -> String {
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func mtime(of url: URL) -> TimeInterval {
        let d = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        return d?.timeIntervalSince1970 ?? 0
    }

    static func load(from file: URL = fileURL) -> [String: CachedPluginMeta] {
        guard let data = try? Data(contentsOf: file),
              let dict = try? JSONDecoder().decode([String: CachedPluginMeta].self, from: data) else { return [:] }
        return dict
    }

    static func save(_ dict: [String: CachedPluginMeta], to file: URL = fileURL) {
        guard let data = try? JSONEncoder().encode(dict) else { return }
        try? data.write(to: file, options: .atomic)
    }

    /// 覚え書きが、このファイルの今の中身と合っていれば、その検査結果を返す
    /// (大きさと更新日時が同じ、または中身の SHA-256 が同じとき)
    static func lookup(_ cache: [String: CachedPluginMeta], relPath: String, byteCount: Int, mtime: TimeInterval, data: Data) -> PluginInfo? {
        guard let c = cache[relPath] else { return nil }
        if c.byteCount == byteCount && c.mtimeInterval == mtime { return c.info }
        if c.byteCount == byteCount && c.sha256Hex == sha256Hex(of: data) { return c.info }
        return nil
    }
}

final class PluginStore: ObservableObject {
    static let shared = PluginStore()

    @Published private(set) var items: [PluginItem] = []

    /// プラグインの置き場所。Files アプリの「(アプリ名)」の直下に「Plugins」が見えるよう、Documents の直下に置く
    static var directory: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return docs.appendingPathComponent("Plugins", isDirectory: true)
    }

    /// 前の版の置き場所 (Documents/MalodySlideEditor/Plugins)
    private static var legacyDirectory: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return docs
            .appendingPathComponent("MalodySlideEditor", isDirectory: true)
            .appendingPathComponent("Plugins", isDirectory: true)
    }

    /// 前の版の置き場所に入れてあったプラグインを、新しい置き場所へ移す (同じ名前が新しい方にあるときは、そちらを残す)
    private static func migrateLegacyDirectory() {
        let fm = FileManager.default
        let old = legacyDirectory
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: old.path, isDirectory: &isDir), isDir.boolValue else { return }
        try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
        guard let names = try? fm.contentsOfDirectory(atPath: old.path) else { return }
        for name in names {
            let dst = directory.appendingPathComponent(name)
            if fm.fileExists(atPath: dst.path) { continue }
            try? fm.moveItem(at: old.appendingPathComponent(name), to: dst)
        }
        if let rest = try? fm.contentsOfDirectory(atPath: old.path), rest.isEmpty {
            try? fm.removeItem(at: old)
        }
    }

    /// 検査中のプラグインの id (同じものを二重に検査しないため)
    private var inspecting = Set<String>()
    private var reloadGeneration: Int = 0
    private static let ioQueue = DispatchQueue(label: "msd.pluginStoreIO", qos: .userInitiated)

    private init() {
        var list: [PluginItem] = []
        for e in BuiltinPlugins.all {
            list.append(PluginItem(id: "builtin/" + e.fileName, fileName: e.fileName, source: e.source,
                                   isBuiltin: true, baseDir: nil, relPath: "", info: e.info))
        }
        items = list
        reload(migrateFirst: true)
        // Files アプリで Plugins フォルダをいじって戻ってきたとき、一覧を読み直す
        NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.reload()
        }
    }

    /// Plugins フォルダの中身を読み直す (Files アプリで .lua やフォルダを足した / 消したあと)。
    /// メインスレッドを塞がないようファイル列挙はバックグラウンドで行い、サイズと更新日時が変わっていないものは再読込・再検査を省く。
    func reload(migrateFirst: Bool = false) {
        PluginImageCache.shared.reset()         // 画像を Files アプリで足した / 消したあとに、読み直せるように
        reloadGeneration &+= 1
        let gen = reloadGeneration
        var existing: [String: (size: Int, mtime: TimeInterval, info: PluginInfo?)] = [:]
        for it in items where !it.isBuiltin {
            existing[it.id] = (it.fileSize, it.mtimeInterval, it.info)
        }
        PluginStore.ioQueue.async { [weak self] in
            if migrateFirst { PluginStore.migrateLegacyDirectory() }
            let user = PluginStore.loadUserItems(existing: existing)
            DispatchQueue.main.async {
                guard let self = self, self.reloadGeneration == gen else { return }
                self.items = self.items.filter { $0.isBuiltin } + user
                self.inspectPending()
            }
        }
    }

    // MARK: - 読み込み

    /// 文字コードは UTF-8 を基本に、だめなら Shift_JIS → Latin-1 の順に試す
    static func decode(_ data: Data) -> String? {
        if let s = String(data: data, encoding: .utf8) {
            return s.hasPrefix("\u{FEFF}") ? String(s.dropFirst()) : s
        }
        if let s = String(data: data, encoding: .shiftJIS) { return s }
        return String(data: data, encoding: .isoLatin1)
    }

    /// Plugins フォルダからの相対パス
    static func relPath(of url: URL) -> String {
        let base = directory.standardizedFileURL.path + "/"
        let p = url.standardizedFileURL.path
        if p.hasPrefix(base) { return String(p.dropFirst(base.count)) }
        return url.lastPathComponent
    }

    /// フォルダ (の中のフォルダも) に .lua が1つでもあるか
    static func containsLua(_ folder: URL) -> Bool {
        guard let en = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil) else { return false }
        for case let u as URL in en {
            if u.pathExtension.lowercased() == "lua" { return true }
        }
        return false
    }

    /// フォルダ名に使えない文字を直す
    static func safeName(_ s: String) -> String {
        var out = ""
        for ch in s {
            if "/\\:*?\"<>|".contains(ch) {
                out.append("_")
            } else {
                out.append(ch)
            }
        }
        let t = out.trimmingCharacters(in: .whitespaces)
        return t.isEmpty ? "plugin" : t
    }

    private static func loadUserItems(
        existing: [String: (size: Int, mtime: TimeInterval, info: PluginInfo?)] = [:]
    ) -> [PluginItem] {
        let fm = FileManager.default
        try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let keys: [URLResourceKey] = [.fileSizeKey, .contentModificationDateKey]
        guard let en = fm.enumerator(at: directory, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles]) else { return [] }
        var urls: [URL] = []
        for case let u as URL in en {
            if u.pathExtension.lowercased() == "lua" { urls.append(u) }
        }
        urls.sort { relPath(of: $0).localizedCaseInsensitiveCompare(relPath(of: $1)) == .orderedAscending }
        var out: [PluginItem] = []
        let cache = PluginMetaCache.load()
        for url in urls {
            let vals = try? url.resourceValues(forKeys: Set(keys))
            let size = vals?.fileSize ?? 0
            let mtime = vals?.contentModificationDate?.timeIntervalSince1970 ?? 0
            let rel = relPath(of: url)
            let id = "user/" + rel

            var info: PluginInfo? = nil
            if let prev = existing[id], prev.size == size, prev.mtime == mtime, let prevInfo = prev.info {
                info = prevInfo
            } else if let c = cache[rel], c.byteCount == size, c.mtimeInterval == mtime {
                info = c.info
            } else if let data = try? Data(contentsOf: url) {
                info = PluginMetaCache.lookup(cache, relPath: rel, byteCount: data.count, mtime: mtime, data: data)
            }

            // ユーザープラグインのソース本文はメモリ常駐させず、実行・検査時にオンデマンドで読む
            out.append(PluginItem(id: id, fileName: url.lastPathComponent, source: "", isBuiltin: false,
                                  baseDir: url.deletingLastPathComponent(), relPath: rel,
                                  fileSize: size, mtimeInterval: mtime, info: info))
        }
        return out
    }

    /// 検査が済んでいないプラグインの PluginName などを読む (別スレッド)
    private func inspectPending() {
        let pending = items.filter { $0.info == nil && !inspecting.contains($0.id) }
        if pending.isEmpty { return }
        for item in pending { inspecting.insert(item.id) }
        PluginStore.ioQueue.async { [weak self] in
            let todo = pending.map { LuaEngine.InspectInput(id: $0.id, name: $0.fileName, source: $0.loadSource()) }
            LuaEngine.inspect(todo) { result in
                guard let self = self else { return }
                for t in todo { self.inspecting.remove(t.id) }
                for (id, info) in result {
                    if let i = self.items.firstIndex(where: { $0.id == id }) {
                        self.items[i].info = info
                    }
                }
                self.saveMetaCache()
            }
        }
    }

    private static let metaCacheQueue = DispatchQueue(label: "msd.pluginMetaCache", qos: .utility)

    /// ユーザーのプラグインの検査結果を、覚え書きに書き出す (別スレッド。ファイルの大きさ・更新日時・SHA-256 とセットで覚える)
    private func saveMetaCache() {
        let snapshot = items.filter { !$0.isBuiltin && $0.info != nil }.map { (rel: $0.relPath, info: $0.info!) }
        PluginStore.metaCacheQueue.async {
            var dict: [String: CachedPluginMeta] = [:]
            for e in snapshot {
                let url = PluginStore.directory.appendingPathComponent(e.rel)
                guard let data = try? Data(contentsOf: url) else { continue }
                dict[e.rel] = CachedPluginMeta(byteCount: data.count,
                                               mtimeInterval: PluginMetaCache.mtime(of: url),
                                               sha256Hex: PluginMetaCache.sha256Hex(of: data),
                                               info: e.info)
            }
            PluginMetaCache.save(dict)
        }
    }

    // MARK: - 追加

    private struct ImportFile {
        let name: String
        let data: Data
    }

    /// フォルダを選んだときに読む、画像の拡張子
    private static let folderImageExts: Set<String> = ["png", "jpg", "jpeg", "gif", "webp", "bmp", "heic", "heif", "tif", "tiff"]
    /// フォルダ 1 つから読むファイルの数の上限 (間違えて大きなフォルダを選んでも固まらないように)
    private static let folderFileLimit = 300

    /// フォルダの中 (サブフォルダも) の .lua / .zip / 画像を読む。files の path は、フォルダの中での相対パス
    private static func readFolder(_ folder: URL) -> (files: [(path: String, data: Data)], zips: [ImportFile], problems: [String]) {
        var files: [(path: String, data: Data)] = []
        var zips: [ImportFile] = []
        var problems: [String] = []
        let fm = FileManager.default
        guard let en = fm.enumerator(at: folder, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else {
            return (files, zips, [folder.lastPathComponent + ": 開けませんでした"])
        }
        let base = folder.standardizedFileURL.path + "/"
        var count = 0
        for case let u as URL in en {
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: u.path, isDirectory: &isDir), isDir.boolValue { continue }
            let ext = u.pathExtension.lowercased()
            if ext != "lua" && ext != "zip" && !folderImageExts.contains(ext) { continue }
            if count >= folderFileLimit {
                problems.append(folder.lastPathComponent + ": ファイルが多いので、途中の \(folderFileLimit) 個までにしました")
                break
            }
            guard let data = try? Data(contentsOf: u) else {
                problems.append(u.lastPathComponent + ": 読み込めませんでした")
                continue
            }
            count += 1
            if ext == "zip" {
                zips.append(ImportFile(name: u.lastPathComponent, data: data))
                continue
            }
            let p = u.standardizedFileURL.path
            let rel = p.hasPrefix(base) ? String(p.dropFirst(base.count)) : u.lastPathComponent
            files.append((path: rel, data: data))
        }
        return (files, zips, problems)
    }

    /// 選んだファイル / フォルダ (.lua / .zip / 画像など) を取り込む。検査に通ったプラグインだけ一覧に加えて、アプリ内に保存する。
    ///   ・.lua と画像を一緒に選んだ → 最初の .lua の名前のフォルダに、まとめて入れる
    ///   ・フォルダを選んだ → 中身をフォルダの並びのまま、そのフォルダ名の下に入れる
    ///   ・画像だけを選んだ → Plugins フォルダの直下に入れる (どのプラグインからも使える)。.lua を先に入れて、画像をあとから足してもよい
    /// completion には、結果の説明文 (画面に出す) を渡す
    func importFiles(_ urls: [URL], completion: @escaping (String) -> Void) {
        PluginStore.ioQueue.async { [weak self] in
            var luaFiles: [ImportFile] = []
            var otherFiles: [ImportFile] = []
            var zipFiles: [ImportFile] = []
            var folderPackages: [(folder: String, files: [(path: String, data: Data)])] = []
            var problems: [String] = []

            for url in urls {
                let scoped = url.startAccessingSecurityScopedResource()
                defer {
                    if scoped { url.stopAccessingSecurityScopedResource() }
                }
                var isDir: ObjCBool = false
                if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue {
                    // フォルダ: 中の .lua / 画像を 1 つの束にする。中の .zip は、選んだ zip と同じように展開する
                    let r = PluginStore.readFolder(url)
                    if !r.files.isEmpty {
                        folderPackages.append((folder: PluginStore.safeName(url.lastPathComponent), files: r.files))
                    }
                    zipFiles.append(contentsOf: r.zips)
                    problems.append(contentsOf: r.problems)
                    if r.files.isEmpty && r.zips.isEmpty && r.problems.isEmpty {
                        problems.append(url.lastPathComponent + ": .lua も画像も見つかりませんでした")
                    }
                    continue
                }
                guard let data = try? Data(contentsOf: url) else {
                    problems.append(url.lastPathComponent + ": 読み込めませんでした")
                    continue
                }
                let name = url.lastPathComponent
                switch (name as NSString).pathExtension.lowercased() {
                case "lua": luaFiles.append(ImportFile(name: name, data: data))
                case "zip": zipFiles.append(ImportFile(name: name, data: data))
                default: otherFiles.append(ImportFile(name: name, data: data))
                }
            }

            // 画像 (など) だけを選んだとき: プラグインのフォルダが決まらないので、Plugins フォルダの直下に入れる。
            if luaFiles.isEmpty && zipFiles.isEmpty && folderPackages.isEmpty && !otherFiles.isEmpty {
                let fm = FileManager.default
                try? fm.createDirectory(at: PluginStore.directory, withIntermediateDirectories: true)
                var saved: [String] = []
                for f in otherFiles {
                    let dest = PluginStore.directory.appendingPathComponent(PluginStore.safeName(f.name))
                    do {
                        try f.data.write(to: dest, options: .atomic)
                        saved.append(f.name)
                    } catch {
                        problems.append(f.name + ": 保存できませんでした")
                    }
                }
                var lines: [String] = []
                if !saved.isEmpty {
                    lines.append("画像を追加しました (どのプラグインからも使えます):")
                    for s in saved { lines.append("・" + s) }
                }
                if !problems.isEmpty {
                    if !lines.isEmpty { lines.append("") }
                    lines.append("追加できなかったファイル:")
                    for p in problems { lines.append("・" + p) }
                }
                let msg = lines.isEmpty ? "追加するファイルがありません" : lines.joined(separator: "\n")
                DispatchQueue.main.async {
                    PluginImageCache.shared.reset()
                    completion(msg)
                }
                return
            }

            // 取り込むファイルの束: (フォルダ名, 中のファイル)
            var packages: [(folder: String, files: [(path: String, data: Data)])] = folderPackages
            if !luaFiles.isEmpty {
                // .lua を直接選んだとき: 最初の .lua の名前のフォルダに、選んだ .lua と画像などをまとめて入れる
                var files: [(path: String, data: Data)] = []
                for f in luaFiles { files.append((path: f.name, data: f.data)) }
                for f in otherFiles { files.append((path: f.name, data: f.data)) }
                let folder = PluginStore.safeName((luaFiles[0].name as NSString).deletingPathExtension)
                packages.append((folder: folder, files: files))
            }

            // zip は1つずつ解凍する (別スレッド)
            func unzipNext(_ i: Int) {
                guard let self = self else { return }
                if i >= zipFiles.count {
                    self.install(packages, problems: problems, completion: completion)
                    return
                }
                let zipName = zipFiles[i].name
                LuaEngine.unzip(zipFiles[i].data) { entries, err in
                    if !err.isEmpty {
                        problems.append(zipName + ": " + err)
                    } else {
                        var files: [(path: String, data: Data)] = []
                        for e in entries { files.append((path: e.name, data: e.data)) }
                        let folder = PluginStore.safeName((zipName as NSString).deletingPathExtension)
                        packages.append((folder: folder, files: files))
                    }
                    unzipNext(i + 1)
                }
            }
            unzipNext(0)
        }
    }

    /// 取り込むファイルを Plugins フォルダに書き出して、.lua を検査して、一覧に加える
    private func install(_ packages: [(folder: String, files: [(path: String, data: Data)])],
                         problems initialProblems: [String], completion: @escaping (String) -> Void) {
        PluginStore.ioQueue.async { [weak self] in
            guard let self = self else { return }
            let fm = FileManager.default
            var problems = initialProblems
            var folders: [URL] = []
            var luaURLs: [URL] = []
            try? fm.createDirectory(at: PluginStore.directory, withIntermediateDirectories: true)

            for pkg in packages {
                let folderURL = PluginStore.directory.appendingPathComponent(pkg.folder, isDirectory: true)
                try? fm.createDirectory(at: folderURL, withIntermediateDirectories: true)
                folders.append(folderURL)
                for f in pkg.files {
                    let parts = f.path.split(separator: "/").map { String($0) }.filter { $0 != "." && !$0.isEmpty }
                    if parts.isEmpty || parts.contains("..") {
                        problems.append(f.path + ": 不正なファイル名です")
                        continue
                    }
                    var dir = folderURL
                    for p in parts.dropLast() {
                        dir = dir.appendingPathComponent(p, isDirectory: true)
                    }
                    try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
                    let dest = dir.appendingPathComponent(parts[parts.count - 1])
                    do {
                        try f.data.write(to: dest, options: .atomic)
                    } catch {
                        problems.append(f.path + ": 保存できませんでした")
                        continue
                    }
                    if dest.pathExtension.lowercased() == "lua" { luaURLs.append(dest) }
                }
            }

            DispatchQueue.main.async { PluginImageCache.shared.reset() }

            var candidates: [PluginItem] = []
            var inputs: [LuaEngine.InspectInput] = []
            for url in luaURLs {
                guard let data = try? Data(contentsOf: url), let src = PluginStore.decode(data) else {
                    problems.append(url.lastPathComponent + ": 読み込めませんでした")
                    try? fm.removeItem(at: url)
                    continue
                }
                let rel = PluginStore.relPath(of: url)
                let mtime = PluginMetaCache.mtime(of: url)
                let item = PluginItem(id: "user/" + rel, fileName: url.lastPathComponent, source: "",
                                      isBuiltin: false, baseDir: url.deletingLastPathComponent(), relPath: rel,
                                      fileSize: data.count, mtimeInterval: mtime, info: nil)
                candidates.append(item)
                inputs.append(LuaEngine.InspectInput(id: item.id, name: item.fileName, source: src))
            }

            if candidates.isEmpty {
                for f in folders where !PluginStore.containsLua(f) {
                    try? fm.removeItem(at: f)
                }
                if problems.isEmpty { problems.append("lua ファイルがありません") }
                let msg = PluginStore.summary(added: [], failed: problems)
                DispatchQueue.main.async { completion(msg) }
                return
            }

            let allProblems = problems
            self.finishInstall(candidates: candidates, inputs: inputs, folders: folders, allProblems: allProblems, completion: completion)
        }
    }

    private func finishInstall(candidates: [PluginItem], inputs: [LuaEngine.InspectInput],
                               folders: [URL], allProblems: [String], completion: @escaping (String) -> Void) {
        let fm = FileManager.default
        LuaEngine.inspect(inputs) { [weak self] result in
            guard let self = self else { return }
            var added: [String] = []
            var probs = allProblems
            for var item in candidates {
                let url = PluginStore.directory.appendingPathComponent(item.relPath)
                guard let info = result[item.id] else {
                    probs.append(item.fileName + ": 検査に失敗しました")
                    try? fm.removeItem(at: url)
                    continue
                }
                if !info.error.isEmpty {
                    probs.append(item.fileName + ": " + info.error)
                    try? fm.removeItem(at: url)
                    continue
                }
                if !info.hasRun && !info.hasTool {
                    probs.append(item.fileName + ": Run() も OnActive() もありません")
                    try? fm.removeItem(at: url)
                    continue
                }
                item.info = info
                if let idx = self.items.firstIndex(where: { $0.id == item.id }) {
                    self.items[idx] = item
                } else {
                    self.items.append(item)
                }
                added.append(item.title)
            }
            for f in folders where !PluginStore.containsLua(f) {
                try? fm.removeItem(at: f)
            }
            self.sortUserItems()
            self.saveMetaCache()
            completion(PluginStore.summary(added: added, failed: probs))
        }
    }

    private static func summary(added: [String], failed: [String]) -> String {
        var lines: [String] = []
        if !added.isEmpty {
            lines.append("追加しました:")
            for a in added { lines.append("・" + a) }
        }
        if !failed.isEmpty {
            if !lines.isEmpty { lines.append("") }
            lines.append("追加できなかったファイル:")
            for f in failed { lines.append("・" + f) }
        }
        if lines.isEmpty { lines.append("追加するファイルがありません") }
        return lines.joined(separator: "\n")
    }

    // MARK: - 削除

    func remove(_ item: PluginItem) {
        guard !item.isBuiltin else { return }
        let fm = FileManager.default
        let url = PluginStore.directory.appendingPathComponent(item.relPath)
        try? fm.removeItem(at: url)
        items.removeAll { $0.id == item.id }
        saveMetaCache()
        // そのフォルダに .lua がもう無ければ、画像などごと消す (Plugins フォルダそのものは消さない)
        let folder = url.deletingLastPathComponent()
        let root = PluginStore.directory.standardizedFileURL.path
        if folder.standardizedFileURL.path != root && !PluginStore.containsLua(folder) {
            try? fm.removeItem(at: folder)
        }
    }

    /// 内蔵プラグインは先頭のまま、読み込んだものは名前順に並べ直す
    private func sortUserItems() {
        let builtin = items.filter { $0.isBuiltin }
        let user = items
            .filter { !$0.isBuiltin }
            .sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
        items = builtin + user
    }
}
