import SwiftUI
import UIKit

// 操作型プラグイン (PluginType = 2。例: GizaSlide) の実行。
//   ・Run() を1回実行する型と違って、Adv. メニューで押すと「アクティブ」になり、もう一度押す (または別のツールを選ぶ) まで動き続ける
//   ・アクティブの間、レーンのタッチが、プラグインの OnClick / OnDragStart / OnDragMove / OnDragEnd に渡される
//   ・始まりは OnActive、終わりは OnDeactive
//   ・プラグインが AddSprite で出した画像 (つまみなど) は、レーンの上に表示される
// イベントは短く終わるので、メインスレッドで、タッチ処理の中でそのまま実行する
//   (画面の更新と同期するので、書き換えの途中が一瞬映ることがない。1つのイベントは 2 秒まで)

/// プラグインがレーンの上に出している画像 (AddSprite)
struct PluginSprite: Identifiable, Equatable {
    let id: String               // AddSprite に渡した名前
    var image: String            // 画像のファイル名
    var dir: URL?                // 画像のあるフォルダ
    var beat: Double = 0         // 縦の位置 (中心)。EndBeat があるときは、範囲の片端
    var endBeat: Double? = nil   // 範囲の反対側の端。入れると、画像を Beat から EndBeat まで縦に引き伸ばして描く (選択範囲の表示用)。nil なら高さは画像の縦横比のまま
    var x: Double = 50           // 横の位置 (中心。レーン幅に対する %)
    var width: Double = 10       // 幅 (レーン幅に対する %)。高さは画像の縦横比のまま (EndBeat があるときは Beat〜EndBeat の間)
    var visible: Bool = true
}

/// プラグインのフォルダにある画像の読み込み (読み込んだものは覚えておく)
///   ・探す順番: その .lua があるフォルダ → 1つ上のフォルダ → … → Plugins フォルダの直下。
///     画像だけを後から (別々に) 取り込んでも、Plugins フォルダの直下に入るので、どのプラグインからも見つかる
///   ・「見つからなかった」ことも覚えている (描画のたびにディスクを探さないため)。
///     そのため、プラグイン / 画像を取り込んだあとや Plugins フォルダを読み直したあとには、必ず reset() で忘れさせる
final class PluginImageCache {
    static let shared = PluginImageCache()

    private var cache: [String: UIImage] = [:]
    private var missing = Set<String>()
    private var memoryObserver: NSObjectProtocol?

    private init() {
        memoryObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.reset()
        }
    }

    deinit {
        if let obs = memoryObserver {
            NotificationCenter.default.removeObserver(obs)
        }
    }

    /// 覚えている画像と「見つからなかった」記録を全部捨てる (次に描くとき読み直す)
    func reset() {
        cache.removeAll()
        missing.removeAll()
    }

    /// 画像を探すフォルダの並び (dir → 親 → … → Plugins フォルダ)。Plugins の外にあるフォルダは dir だけ
    private func searchDirs(from dir: URL) -> [URL] {
        var out: [URL] = [dir]
        let root = PluginStore.directory.standardizedFileURL.path
        var cur = dir.standardizedFileURL
        var guardCount = 0
        while cur.path.hasPrefix(root + "/") && guardCount < 16 {
            cur = cur.deletingLastPathComponent()
            out.append(cur)
            guardCount += 1
        }
        return out
    }

    func image(dir: URL?, name: String) -> UIImage? {
        guard let dir = dir, !name.isEmpty else { return nil }
        let file = (name as NSString).lastPathComponent          // フォルダをさかのぼる指定 (../) は使わせない
        let key = dir.path + "|" + file
        if let c = cache[key] { return c }
        if missing.contains(key) { return nil }
        for d in searchDirs(from: dir) {
            if let ui = UIImage(contentsOfFile: d.appendingPathComponent(file).path) {
                cache[key] = ui
                return ui
            }
        }
        missing.insert(key)
        return nil
    }
}

final class PluginSession {
    let item: PluginItem
    let bridge: PluginBridge
    private weak var state: EditorState?
    private struct PendingDialogRequest {
        let kind: PluginDialog.Kind
        let message: String
        let defaultText: String
        let callbackRef: Int32
    }

    private var vm: LuaVM?
    private var lastError = ""
    private var pendingDialogRequest: PendingDialogRequest? = nil
    private var activeDialogID: UUID? = nil
    private var activeDialogCallbackRef: Int32? = nil

    init(item: PluginItem, state: EditorState) {
        self.item = item
        self.state = state
        self.bridge = PluginBridge(state: state, pluginName: item.title, assetDir: item.baseDir)
        self.bridge.onMainInputRequest = { [weak self] kind, message, defaultText, cbRef in
            guard let self = self else { return }
            if let old = self.pendingDialogRequest {
                self.vm?.releaseCallbackRef(old.callbackRef)
            }
            self.pendingDialogRequest = PendingDialogRequest(
                kind: kind,
                message: message,
                defaultText: defaultText,
                callbackRef: cbRef
            )
        }
    }

    /// プラグインを読み込んで、OnActive を呼ぶ。読み込めなければ false
    func start() -> Bool {
        let machine = LuaVM(bridge: bridge)
        bridge.captureSnapshot()
        let r = machine.startSession(source: item.loadSource(), chunkName: item.fileName, timeout: 3.0)
        switch r {
        case .ok:
            bridge.flushMain()
        case .aborted:
            bridge.discardSnapshot()
            report("読み込みに時間が掛かりすぎたので止めました")
            return false
        case .failed(let msg):
            bridge.discardSnapshot()
            report(msg.isEmpty ? "プラグインを読み込めませんでした" : msg)
            return false
        }
        vm = machine
        call("OnActive")
        return true
    }

    /// イベントを1つ呼ぶ (OnClick / OnDragStart / OnDragMove / OnDragEnd / OnActive / OnDeactive)。プラグインに無いイベントは何もしない
    func call(_ name: String) {
        guard let machine = vm else { return }
        bridge.captureSnapshot()                               // 譜面の作業コピーを写し取って、その上でイベントを動かす
        let r = machine.callEvent(name, timeout: 2.0)
        switch r.result {
        case .ok:
            bridge.flushMain()                                 // 書き換えを画面に反映する (1イベント = 1回)
            lastError = ""
            presentPendingDialogIfNeeded()
        case .aborted:
            discardPendingDialogRequest()
            bridge.discardSnapshot()
            if name == "OnDeactive" { return }
            report(name + " に時間が掛かりすぎたので止めました")
        case .failed(let msg):
            discardPendingDialogRequest()
            bridge.discardSnapshot()
            if name == "OnDeactive" { return }                  // 終わるときのエラーは、気にしない
            report(name + ": " + msg)
        }
    }

    private func discardPendingDialogRequest() {
        if let req = pendingDialogRequest {
            pendingDialogRequest = nil
            vm?.releaseCallbackRef(req.callbackRef)
        }
    }

    private func presentPendingDialogIfNeeded() {
        guard let req = pendingDialogRequest else { return }
        pendingDialogRequest = nil
        guard let st = state, vm != nil else {
            vm?.releaseCallbackRef(req.callbackRef)
            return
        }
        if let oldRef = activeDialogCallbackRef {
            activeDialogCallbackRef = nil
            vm?.releaseCallbackRef(oldRef)
        }
        activeDialogCallbackRef = req.callbackRef
        let dialog = PluginDialog(
            kind: req.kind,
            title: item.title,
            message: req.message,
            defaultText: req.defaultText
        ) { [weak self] answer in
            guard let self = self else { return }
            self.activeDialogID = nil
            guard let cbRef = self.activeDialogCallbackRef else { return }
            self.activeDialogCallbackRef = nil
            guard let machine = self.vm else { return }
            guard let ans = answer else {
                machine.releaseCallbackRef(cbRef)
                return
            }
            self.bridge.beginGesture()
            self.bridge.captureSnapshot()
            let r = machine.callCallbackRef(cbRef, stringArg: ans, timeout: 2.0)
            switch r {
            case .ok:
                self.bridge.flushMain()
                self.lastError = ""
                self.presentPendingDialogIfNeeded()
            case .aborted:
                self.discardPendingDialogRequest()
                self.bridge.discardSnapshot()
                self.report("入力コールバックに時間が掛かりすぎたので止めました")
            case .failed(let msg):
                self.discardPendingDialogRequest()
                self.bridge.discardSnapshot()
                self.report("入力コールバック: " + msg)
            }
        }
        activeDialogID = dialog.id
        st.pluginDialog = dialog
    }

    /// 終了。OnDeactive を呼んで、エンジンを手放す
    func stop() {
        discardPendingDialogRequest()
        if let id = activeDialogID, state?.pluginDialog?.id == id {
            state?.pluginDialog = nil
        }
        activeDialogID = nil
        if let ref = activeDialogCallbackRef {
            activeDialogCallbackRef = nil
            vm?.releaseCallbackRef(ref)
        }
        call("OnDeactive")
        discardPendingDialogRequest()
        bridge.onMainInputRequest = nil
        bridge.cancel.cancel()
        vm = nil
    }

    /// 触れている位置 (レーン上) を、プラグインの GetClickX / GetClickBeat / GetClickBeatFree に渡す
    func setClick(_ p: CGPoint, g: LaneGeo, state st: EditorState) {
        let x = max(0.0, min(255.0, g.xOf(p.x)))
        let free = max(0.0, g.beatOf(p.y))
        bridge.setClick(x: x, snapped: st.snapBeat(free), free: free)
    }

    /// エラーを画面に出す (同じメッセージが続けて出るときは、1回だけ)
    private func report(_ msg: String) {
        if msg == lastError { return }
        lastError = msg
        state?.showToast("「" + item.title + "」: " + msg)
    }
}
