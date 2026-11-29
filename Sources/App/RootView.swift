import SwiftUI
import UniformTypeIdentifiers
import CryptoKit

/// 起動画面: mc / 音源 (/ 背景画像) を選んでエディタを開く
///
/// ファイルは「種類ごとの選択ボタン」ではなく、1つのボタンでまとめて選ぶ。
/// 選んだファイルは **拡張子を見て** mc / 音源 / 背景画像に自動で振り分ける
/// (mc だけ・mc と音源だけ・3つ全部、どの組み合わせでも、順番が混ざっていてもよい)。
struct RootView: View {
    private enum FileKind {
        case mc, audio, image, mcz
    }

    /// 音源として扱う拡張子 (ここに無くても、システムが「音声」と判断する拡張子は音源にする)
    private static let audioExts: Set<String> = [
        "ogg", "mp3", "wav", "m4a", "aac", "flac", "aif", "aiff", "caf"
    ]

    /// 背景画像として扱う拡張子 (ここに無くても、システムが「画像」と判断する拡張子は画像にする)
    private static let imageExts: Set<String> = [
        "png", "jpg", "jpeg", "webp", "heic", "heif", "gif", "bmp", "tif", "tiff"
    ]

    /// 拡張子からファイルの種類を決める。判別できなければ nil
    private static func kind(of url: URL) -> FileKind? {
        let ext = url.pathExtension.lowercased()
        if ext == "mc" { return .mc }
        if ext == "mcz" { return .mcz }
        if audioExts.contains(ext) { return .audio }
        if imageExts.contains(ext) { return .image }
        if !ext.isEmpty, let t = UTType(filenameExtension: ext) {
            if t.conforms(to: .audio) { return .audio }
            if t.conforms(to: .image) { return .image }
        }
        return nil
    }

    /// 「ファイルを選択…」(拡張子で振り分け) と「mczを展開して読み込む…」で、同じ fileImporter を使い分ける
    private enum ImportMode {
        case files, mcz
    }

    @State private var editor: EditorState? = nil
    @State private var showImporter = false
    @State private var importMode: ImportMode = .files
    @State private var pendingMCZ: MCZUnpacked? = nil // 譜面が複数入っていた mcz。どれを開くか選んでもらうまで置いておく
    @State private var mcURL: URL? = nil
    @State private var mcScoped = false // mcURL のアクセス権を開いたままにしているか
    @State private var mcName = ""
    @State private var oggURL: URL? = nil
    @State private var oggName = ""
    @State private var bgURL: URL? = nil
    @State private var bgName = ""
    @State private var busy = false
    @State private var message = ""
    @State private var didCleanupStaging = false

    // iPad の上で iPhone 横画面の見た目を確かめる設定 (PhonePreview.swift)。アプリ全体を包む側と同じ値を読み書きする
    @AppStorage(PhonePreview.deviceKey) private var phoneDevice = PhonePreviewDevice.off.rawValue
    @AppStorage(PhonePreview.realSizeKey) private var phoneRealSize = false

    var body: some View {
        ZStack {
            if let st = editor {
                // どの画面比率でも、高さ 820pt の設計画面に載せる (DesignCanvas / EditorView.swift)
                DesignCanvas { EditorView(state: st) }
                    // 本家と同じく、画面の下端 (ホームインジケータの下) までUIを続ける。
                    // .all = キーボードの分も無視する (キーボードが出ても画面の高さが縮まず、倍率が変わらない)。
                    // BPM / Effect のウィンドウは、SwiftUI の標準のキーボード回避で、キーボードの高さぶんだけ上がる
                    .ignoresSafeArea(.all, edges: [.top, .leading, .trailing, .bottom])
                    // 下端を「遅延」にして、ホームバー (画面下の横棒) を半透明のままにする。本家 Malody と同じく、
                    // はっきり上へ持ち上げるまでは反応しない (横になぞる動きでは、白くならず、アプリの切り替えも起きない)。
                    // ホームバーを隠す (persistentSystemOverlays(.hidden)) と、下端に触れた瞬間に白く出て反応してしまうので、隠さない。
                    // (ノーツ幅スライダーやレーン下側のドラッグで、うっかりホーム画面へ戻るのを防ぐ。ホームへ戻るときは、下端から2回スワイプする)
                    .defersSystemGestures(on: .bottom)
            } else {
                importView
            }
        }
        // 複数選択OK。選んだものは handle → importFiles で拡張子ごとに振り分ける
        .fileImporter(isPresented: $showImporter, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            handle(result)
        }
        // 「ファイル」アプリや共有メニューの「このアプリで開く」で渡された .mc / .mcz を読み込む。
        // 読み込みは「ファイルを選択…」と同じ importFiles を使う (mcz だけなら展開して読み込む)。
        // エディタを開いている最中は、編集中の譜面を守るため無視する (Quit してから開き直す)。
        .onOpenURL { url in
            guard editor == nil else { return }
            importMode = .files
            importFiles([url])
        }
        // キーボードが出たとき、入力中の欄が見えるよう画面を持ち上げる仕組みを起動する。
        // 起動直後に 1 回だけ前回の残骸ステージングファイルを掃除する。
        .onAppear {
            KeyboardLifter.shared.start()
            if !didCleanupStaging {
                didCleanupStaging = true
                Task.detached(priority: .utility) { MediaStaging.cleanupAll() }
            }
        }
        // mcz に譜面 (.mc) が複数入っていたとき、どれを開くか選ぶ
        .sheet(item: $pendingMCZ) { packed in
            MCZChartPicker(folderName: packed.folder.lastPathComponent, charts: packed.charts) { chart in
                pendingMCZ = nil
                loadFromMCZ(packed, chartName: chart.name)
            } onCancel: {
                pendingMCZ = nil
                message = "展開しました (Documents/MalodySlideEditor/\(packed.folder.lastPathComponent)/)。譜面は選ばれていません"
            }
        }
    }

    /// 起動画面。iPhone の横画面は高さが 375〜440pt しかなく、縦に並べた中身が入りきらないので、
    /// 収まらないときだけ縦にスクロールできるようにしてある (収まるときは、これまでどおり真ん中に並ぶ)
    private var importView: some View {
        GeometryReader { geo in
            ScrollView(.vertical, showsIndicators: false) {
                importContent
                    .padding(30)
                    .frame(maxWidth: .infinity, minHeight: geo.size.height)
            }
        }
        .background(Color.black)
    }

    private var importContent: some View {
        VStack(spacing: 18) {
            Text("Malody Slide Editor")
                .font(.system(size: 30, weight: .bold, design: .monospaced))
            Text("mc・音源・背景画像を、まとめて選んでOK (拡張子で自動判別)")
                .foregroundColor(.secondary)

            Button {
                importMode = .files
                showImporter = true
            } label: {
                Label("ファイルを選択…", systemImage: "folder")
                    .font(.title3.bold())
                    .frame(width: 280, height: 50)
            }
            .buttonStyle(.bordered)
            .disabled(busy)

            // mcz を展開して、中の mc・音源・背景画像をまとめて読み込む
            Button {
                importMode = .mcz
                showImporter = true
            } label: {
                Label("mczを展開して読み込む…", systemImage: "archivebox")
                    .font(.title3.bold())
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .frame(width: 280, height: 50)
            }
            .buttonStyle(.bordered)
            .disabled(busy)

            VStack(spacing: 10) {
                fileRow(title: "譜面 (.mc)", name: mcName, required: true)
                fileRow(title: "音源 (.ogg 等)", name: oggName, required: false)
                fileRow(title: "背景画像 (任意)", name: bgName, required: false)
            }

            Button {
                openEditor()
            } label: {
                Text(busy ? "読み込み中…" : "エディタを開く")
                    .font(.title3.bold())
                    .frame(width: 280, height: 50)
            }
            .buttonStyle(.borderedProminent)
            .disabled(mcURL == nil || busy)

            if busy { ProgressView() }
            if !message.isEmpty {
                Text(message)
                    .font(.footnote)
                    .foregroundColor(.orange)
                    .frame(maxWidth: 520)
                    .multilineTextAlignment(.center)
            }

            devTools
        }
    }

    /// 見た目の確認用 (デモ譜面・iPhone 表示プレビュー)
    private var devTools: some View {
        VStack(spacing: 10) {
            Divider().frame(maxWidth: 360)
            Text("確認用")
                .font(.caption)
                .foregroundColor(.secondary)

            // ファイルなしで、エディタをすぐ開く (音源なし・保存先は一時フォルダ)
            Button {
                openDemo()
            } label: {
                Label("デモ譜面で開く", systemImage: "wand.and.stars")
            }
            .buttonStyle(.bordered)
            .disabled(busy)

            // iPad の中に iPhone と同じ大きさの枠を作って、iPhone での見え方を確かめる (iPad のときだけ出す)
            if PhonePreview.isAvailable {
                Menu {
                    Picker("iPhone表示", selection: $phoneDevice) {
                        ForEach(PhonePreviewDevice.allCases) { d in
                            Text(d.label).tag(d.rawValue)
                        }
                    }
                    .pickerStyle(.inline)
                    Toggle("実寸に近づける (×0.86)", isOn: $phoneRealSize)
                } label: {
                    Label("iPhone表示: " + (PhonePreviewDevice(rawValue: phoneDevice)?.label ?? "オフ"),
                          systemImage: "iphone.landscape")
                }
                .buttonStyle(.bordered)
                Text("切り替えると、選んだファイルはいったん外れます")
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }
        }
        .padding(.top, 6)
    }

    /// デモ譜面を一時フォルダに書き出して、そのままエディタを開く
    private func openDemo() {
        do {
            let url = try DemoChart.writeToTemp()
            if mcScoped, let old = mcURL {
                old.stopAccessingSecurityScopedResource() // 前に選んでいた mc のアクセス権を閉じる
            }
            MediaStaging.removeIfStaged(oggURL)
            MediaStaging.removeIfStaged(bgURL)
            mcURL = url
            mcScoped = false // アプリ内のファイルなので、アクセス権は要らない
            mcName = url.lastPathComponent
            oggURL = nil
            oggName = ""
            bgURL = nil
            bgName = ""
            openEditor()
        } catch {
            message = "デモ譜面を作れませんでした: \(error.localizedDescription)"
        }
    }

    /// 読み込み状況の表示だけ (選ぶのは上の「ファイルを選択…」ボタン)
    private func fileRow(title: String, name: String, required: Bool) -> some View {
        HStack(spacing: 14) {
            Text(title)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .frame(width: 150, alignment: .leading)
            Text(name.isEmpty ? (required ? "未選択 (必須)" : "未選択") : name)
                .foregroundColor(name.isEmpty ? .secondary : .green)
                .lineLimit(1)
                .frame(width: 280, alignment: .leading)
        }
    }

    private func handle(_ result: Result<[URL], Error>) {
        switch result {
        case .failure(let e):
            if (e as? CocoaError)?.code == .userCancelled { return }
            message = "ファイルを開けませんでした: \(e.localizedDescription)"
        case .success(let urls):
            if urls.isEmpty { return }
            if importMode == .mcz {
                importMCZ(from: urls)
            } else {
                importFiles(urls)
            }
        }
    }

    /// 選ばれたファイルを、拡張子で mc / 音源 / 背景画像に振り分けてバックグラウンドで受け取る。
    /// - 今回の選択に **mc が入っている** → 別の譜面に切り替えたものとして、前の音源・背景は引き継がない
    /// - mc が入っていない → いま選んでいる mc はそのままで、音源 / 背景画像だけ入れ替える (足す)
    /// - 音源・画像は RAM に常駐させず、`MediaStaging` でディスクへステージングして URL のみ保持する
    private func importFiles(_ urls: [URL]) {
        var mcs: [URL] = []
        var audios: [URL] = []
        var images: [URL] = []
        var mczs: [URL] = []
        var skipped: [String] = []
        var notes: [String] = []

        for url in urls {
            switch Self.kind(of: url) {
            case .mc?:
                mcs.append(url)
            case .audio?:
                audios.append(url)
            case .image?:
                images.append(url)
            case .mcz?:
                mczs.append(url)
            case nil:
                skipped.append(url.lastPathComponent)
            }
        }

        // mcz だけを選んだときは、「mczを展開して読み込む…」と同じ (展開して、中の mc / 音源 / 背景を読み込む)
        if !mczs.isEmpty && mcs.isEmpty && audios.isEmpty && images.isEmpty {
            importMCZ(from: mczs)
            return
        }
        if !mczs.isEmpty {
            notes.append("mcz は mc などと同時には読めないので無視しました。「mczを展開して読み込む…」から、mcz だけ選んでください")
        }
        if !skipped.isEmpty {
            notes.append("種類を判別できなかったので無視しました: " + skipped.joined(separator: ", "))
        }
        for (label, list) in [("mc", mcs), ("音源", audios), ("画像", images)] where list.count > 1 {
            notes.append("\(label)が \(list.count) 個選ばれたので、最初の「\(list[0].lastPathComponent)」だけ使います")
        }

        let pickMC = mcs.first
        let pickAudio = audios.first
        let pickImage = images.first
        if pickMC == nil && pickAudio == nil && pickImage == nil {
            message = notes.joined(separator: "\n")
            return
        }

        busy = true
        message = ""
        let initialNotes = notes
        Task { @MainActor in
            struct StagedResult {
                var mc: (url: URL, scoped: Bool, name: String)?
                var audio: (url: URL, name: String)?
                var image: (url: URL, name: String)?
                var errors: [String] = []
            }

            let res = await Task.detached(priority: .userInitiated) { () -> StagedResult in
                var out = StagedResult()
                // mc: オートセーブで書き戻すため、アクセス権は開いたままにして読込可能かだけ検証する
                if let url = pickMC {
                    let ok = url.startAccessingSecurityScopedResource()
                    do {
                        _ = try Data(contentsOf: url, options: .mappedIfSafe)
                        out.mc = (url, ok, url.lastPathComponent)
                    } catch {
                        if ok { url.stopAccessingSecurityScopedResource() }
                        out.errors.append("\(url.lastPathComponent) の読込に失敗しました: \(error.localizedDescription)")
                    }
                }
                if let url = pickAudio {
                    do {
                        let staged = try MediaStaging.stageCopy(from: url)
                        out.audio = (staged, url.lastPathComponent)
                    } catch {
                        out.errors.append("\(url.lastPathComponent) の読込に失敗しました: \(error.localizedDescription)")
                    }
                }
                if let url = pickImage {
                    do {
                        let staged = try MediaStaging.stageCopy(from: url)
                        out.image = (staged, url.lastPathComponent)
                    } catch {
                        out.errors.append("\(url.lastPathComponent) の読込に失敗しました: \(error.localizedDescription)")
                    }
                }
                return out
            }.value

            if let mc = res.mc {
                if mcScoped, let old = mcURL {
                    old.stopAccessingSecurityScopedResource() // 前に選んでいた mc のアクセス権を閉じる
                }
                mcURL = mc.url
                mcScoped = mc.scoped
                mcName = mc.name
                // 別の譜面に切り替えたので、前の音源・背景は外す (今回いっしょに選んだものは、この下で入る)
                MediaStaging.removeIfStaged(oggURL)
                MediaStaging.removeIfStaged(bgURL)
                oggURL = nil
                oggName = ""
                bgURL = nil
                bgName = ""
            }
            if let audio = res.audio {
                MediaStaging.removeIfStaged(oggURL)
                oggURL = audio.url
                oggName = audio.name
            }
            if let image = res.image {
                MediaStaging.removeIfStaged(bgURL)
                bgURL = image.url
                bgName = image.name
            }
            busy = false
            message = (initialNotes + res.errors).joined(separator: "\n")
        }
    }

    // MARK: - mcz を展開して読み込む

    /// 選んだ mcz を展開して (アプリ内 Documents/MalodySlideEditor/<mcz名>/ に書き出す)、中の mc・音源・背景画像を読み込む。
    /// mc が 1 つならそのまま、複数なら選ぶ画面を出す。
    private func importMCZ(from urls: [URL]) {
        let mczs = urls.filter { Self.kind(of: $0) == .mcz }
        guard let url = mczs.first else {
            message = "mcz ファイルを選んでください"
            return
        }
        var note = ""
        if mczs.count > 1 {
            note = "mcz が \(mczs.count) 個選ばれたので、最初の「\(url.lastPathComponent)」だけ使います"
        }
        let name = url.lastPathComponent
        busy = true
        message = ""
        Task { @MainActor in
            do {
                // 読み込みと展開は重いことがあるので、画面を止めないよう別スレッドで行う
                let packed = try await Task.detached(priority: .userInitiated) { () throws -> MCZUnpacked in
                    let ok = url.startAccessingSecurityScopedResource()
                    defer { if ok { url.stopAccessingSecurityScopedResource() } }
                    let data = try Data(contentsOf: url, options: .mappedIfSafe)
                    return try MCZImporter.unpack(data: data, mczName: name)
                }.value
                busy = false
                if packed.charts.isEmpty {
                    message = "「\(name)」の中に .mc が見つかりませんでした"
                } else if packed.charts.count == 1 {
                    loadFromMCZ(packed, chartName: packed.charts[0].name, extraNote: note)
                } else {
                    message = note
                    pendingMCZ = packed
                }
            } catch {
                busy = false
                message = "「\(name)」を展開できませんでした: \(error.localizedDescription)"
            }
        }
    }

    /// 展開したフォルダの中から、選んだ mc と、その音源・背景画像の URL をバックグラウンドで解決する。
    /// 展開済みの実ファイル URL をそのまま参照するため、音源・画像を RAM に常駐させない。
    private func loadFromMCZ(_ packed: MCZUnpacked, chartName: String, extraNote: String = "") {
        let mcFile = packed.folder.appendingPathComponent(chartName)
        busy = true
        message = ""
        Task { @MainActor in
            let resolved: (audio: String?, image: String?)? = await Task.detached(priority: .userInitiated) {
                guard let data = try? Data(contentsOf: mcFile, options: .mappedIfSafe) else { return nil }
                return Self.pickMedia(chartData: data, among: packed.fileNames)
            }.value

            busy = false
            guard let media = resolved else {
                message = "\(chartName) を読み込めませんでした"
                return
            }

            if mcScoped, let old = mcURL {
                old.stopAccessingSecurityScopedResource() // 前に選んでいた mc のアクセス権を閉じる
            }
            MediaStaging.removeIfStaged(oggURL)
            MediaStaging.removeIfStaged(bgURL)

            mcURL = mcFile
            mcScoped = false // アプリ内のファイルなので、アクセス権は要らない
            mcName = chartName
            oggURL = nil
            oggName = ""
            bgURL = nil
            bgName = ""

            var notes: [String] = []
            if !extraNote.isEmpty { notes.append(extraNote) }
            if let a = media.audio {
                let u = packed.folder.appendingPathComponent(a)
                if FileManager.default.fileExists(atPath: u.path) {
                    oggURL = u
                    oggName = a
                } else {
                    notes.append("\(a) が見つかりませんでした")
                }
            } else {
                notes.append("mcz の中に音源が見つかりませんでした (無音で開きます)")
            }
            if let b = media.image {
                let u = packed.folder.appendingPathComponent(b)
                if FileManager.default.fileExists(atPath: u.path) {
                    bgURL = u
                    bgName = b
                } else {
                    notes.append("\(b) が見つかりませんでした")
                }
            }
            notes.append("展開先: Documents/MalodySlideEditor/\(packed.folder.lastPathComponent)/")
            message = notes.joined(separator: "\n")
        }
    }

    /// 展開したファイルから、この mc の音源と背景画像を決める。
    /// mc に書いてある名前 (音源 = 曲のファイル / 背景 = meta.background) と同じ名前のファイルを優先し、
    /// 無ければ、拡張子で最初に見つかった音源 / 画像にする。
    private static func pickMedia(chartData: Data, among names: [String]) -> (audio: String?, image: String?) {
        var wantAudio = ""
        var wantImage = ""
        if let c = try? ChartData.parse(chartData) {
            wantAudio = c.soundFile
            wantImage = c.metaString(["background"])
        }
        func find(_ want: String, _ wanted: FileKind) -> String? {
            let w = (want as NSString).lastPathComponent.lowercased()
            if !w.isEmpty, let m = names.first(where: { $0.lowercased() == w }) { return m }
            return names.first(where: { Self.kind(of: URL(fileURLWithPath: $0)) == wanted })
        }
        return (find(wantAudio, .audio), find(wantImage, .image))
    }

    private func openEditor() {
        guard let url = mcURL else { return }
        let audioURL = oggURL
        let audioName = oggName
        let imageURL = bgURL
        let imageName = bgName
        let chartFileName = mcName
        busy = true
        message = ""
        Task { @MainActor in
            do {
                // ファイル読込・JSON パース・SHA-256 算出・PCM 展開・背景サムネイル生成をすべて別スレッドで実行する
                let loaded = try await Task.detached(priority: .userInitiated) {
                    () throws -> (chart: ChartData, digest: SHA256Digest, song: SongPCM?, bgImage: UIImage?, note: String) in
                    let data = try Data(contentsOf: url)
                    let digest = DiskBaseline.hash(data)
                    let chart = try ChartData.parse(data)
                    var song: SongPCM? = nil
                    var note = ""
                    if let au = audioURL {
                        do {
                            song = try SongPCM.decode(url: au)
                        } catch {
                            note = "音源を読み込めませんでした(無音で開きます): \(error.localizedDescription)"
                        }
                    }
                    let bgImage = EditorState.makeBackground(url: imageURL)
                    return (chart, digest, song, bgImage, note)
                }.value

                let st = EditorState(
                    chart: loaded.chart,
                    mcURL: url,
                    mcName: chartFileName,
                    song: loaded.song,
                    oggURL: audioURL,
                    oggFileName: audioName,
                    bgURL: imageURL,
                    bgFileName: imageName,
                    bgImage: loaded.bgImage,
                    baselineDigest: loaded.digest
                )
                st.onClose = { [weak st] in
                    // 写真から入れ替えた背景は、閉じたあとに開き直しても残す
                    if let st = st {
                        if st.bgURL != bgURL {
                            MediaStaging.removeIfStaged(bgURL)
                        }
                        bgURL = st.bgURL
                        bgName = st.bgFileName
                    }
                    editor = nil
                }
                if !loaded.note.isEmpty { st.showToast(loaded.note) }
                editor = st
                busy = false
            } catch {
                busy = false
                message = "mc を解析できませんでした。JSON形式の .mc を選んでください。"
            }
        }
    }
}

/// mcz に譜面 (.mc) が複数入っていたときに、どれを開くか選ぶ画面 (難易度ごとの mc など)
private struct MCZChartPicker: View {
    let folderName: String
    let charts: [MCZUnpacked.ChartFile]
    let onPick: (MCZUnpacked.ChartFile) -> Void
    let onCancel: () -> Void

    var body: some View {
        NavigationStack {
            List(charts) { chart in
                Button {
                    onPick(chart)
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(chart.name)
                            .font(.headline)
                        if !chart.label.isEmpty {
                            Text(chart.label)
                                .font(.footnote)
                                .foregroundColor(.secondary)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
            }
            .navigationTitle("開く譜面を選ぶ (\(folderName))")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("キャンセル", action: onCancel)
                }
            }
        }
        .preferredColorScheme(.dark)
    }
}
