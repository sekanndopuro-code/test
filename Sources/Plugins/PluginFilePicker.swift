import UIKit
import UniformTypeIdentifiers
import PhotosUI

// 「ファイル」アプリを開いて、プラグインのファイルを選ばせる。
//
// SwiftUI の .fileImporter は、同じ画面の外側 (RootView) にも .fileImporter があると、開かないことがある。
// そこで、UIKit の書類ピッカー (UIDocumentPickerViewController) を、いちばん手前の画面から直接出す。
//   ・複数のファイルをまとめて選べる (.lua / .zip / 画像 など。種類は問わない)
//   ・フォルダごと選ぶこともできる (presentFolder)
//   ・asCopy: true なので、選んだファイルはアプリの一時フォルダにコピーされて渡される (そのまま読める)
//   ・スワイプ閉じ (presentationControllerDidDismiss) や Stop ボタン (cancelActive) でも必ず 1 回だけコールバックを返す

final class PluginFilePicker: NSObject, UIDocumentPickerDelegate, UIAdaptivePresentationControllerDelegate {
    private static var current: PluginFilePicker?        // delegate は弱参照なので、選び終わるまで自分で持っておく
    private weak var activeController: UIViewController?
    private var completion: (([URL]) -> Void)?
    private var cancelled: (() -> Void)?

    /// ファイルアプリを開く。選び終わったら completion に URL の一覧を渡す。
    /// キャンセルしたとき (開けなかったとき・スワイプ閉じ・中断も) は completion は呼ばれず、cancelled があればそれが呼ばれる。
    /// multiple = false なら、1つだけ選ばせる (ReadBytesSelect 用)
    static func present(multiple: Bool = true, cancelled: (() -> Void)? = nil, completion: @escaping ([URL]) -> Void) {
        presentPicker(types: [UTType.item], asCopy: true, multiple: multiple, cancelled: cancelled, completion: completion)
    }

    /// ファイルアプリから動画を 1 つ選ばせる (ReadVideoSelect 用)。asCopy: true で一時コピーの URL を返す。
    static func presentVideo(cancelled: (() -> Void)? = nil, completion: @escaping ([URL]) -> Void) {
        presentPicker(types: [UTType.movie, UTType.video, UTType.mpeg4Movie, UTType.quickTimeMovie],
                      asCopy: true, multiple: false, cancelled: cancelled, completion: completion)
    }

    /// ファイルアプリを「フォルダを選ぶ」状態で開く (複数のフォルダも選べる)。
    static func presentFolder(cancelled: (() -> Void)? = nil, completion: @escaping ([URL]) -> Void) {
        presentPicker(types: [UTType.folder], asCopy: false, multiple: true, cancelled: cancelled, completion: completion)
    }

    /// 表示中のピッカーがあれば閉じて、待機中のキャンセルコールバックを解放する (Stop ボタン等から呼ぶ)
    static func cancelActive() {
        guard let prev = current else { return }
        prev.finishCancelled(dismissController: true)
    }

    private static func presentPicker(types: [UTType], asCopy: Bool, multiple: Bool,
                                      cancelled: (() -> Void)?, completion: @escaping ([URL]) -> Void) {
        // 先行ピッカーが残っていれば必ずキャンセル解放してから差し替える (セマフォ孤立を防ぐ)
        if let prev = current {
            prev.finishCancelled(dismissController: true)
        }
        guard let top = topViewController(), !top.isBeingDismissed, !top.isBeingPresented else {
            cancelled?()
            return
        }
        let me = PluginFilePicker()
        me.completion = completion
        me.cancelled = cancelled
        let picker = asCopy
            ? UIDocumentPickerViewController(forOpeningContentTypes: types, asCopy: true)
            : UIDocumentPickerViewController(forOpeningContentTypes: types)
        picker.allowsMultipleSelection = multiple
        picker.delegate = me
        picker.presentationController?.delegate = me
        me.activeController = picker
        current = me
        top.present(picker, animated: true)
    }

    /// いま画面のいちばん手前にある UIViewController (シートやフルスクリーンの上でも出せるように)
    static func topViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let windows = scenes.flatMap { $0.windows }
        let window = windows.first(where: { $0.isKeyWindow }) ?? windows.first
        var top = window?.rootViewController
        while let presented = top?.presentedViewController {
            top = presented
        }
        return top
    }

    private func finishCancelled(dismissController: Bool) {
        let vc = activeController
        activeController = nil
        let c = cancelled
        completion = nil
        cancelled = nil
        if PluginFilePicker.current === self {
            PluginFilePicker.current = nil
        }
        if dismissController, let vc = vc, vc.presentingViewController != nil {
            vc.dismiss(animated: true)
        }
        c?()
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        activeController = nil
        let c = completion
        completion = nil
        cancelled = nil
        if PluginFilePicker.current === self {
            PluginFilePicker.current = nil
        }
        c?(urls)
    }

    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        finishCancelled(dismissController: false)
    }

    func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
        finishCancelled(dismissController: false)
    }
}

// 「写真」アプリ (フォトライブラリ) を開いて、画像を1枚選ばせる (ReadBytesSelect の 'photo')。
//   ・PHPickerViewController は写真アプリ側の画面を借りて出すので、写真ライブラリへのアクセス許可は要らない
//   ・スワイプ閉じや Stop ボタンでも必ず 1 回だけ nil を返してセマフォを解放する
final class PluginPhotoPicker: NSObject, PHPickerViewControllerDelegate, UIAdaptivePresentationControllerDelegate {
    private static var current: PluginPhotoPicker?        // delegate は弱参照なので、選び終わるまで自分で持っておく
    private weak var activeController: UIViewController?
    private var completion: ((Data?) -> Void)?

    /// 写真ピッカーを開く。選び終わったら completion に画像のデータを渡す (別スレッドから呼ばれることがある)。
    /// キャンセル・開けなかった・読めなかった・中断されたときは nil
    static func present(completion: @escaping (Data?) -> Void) {
        if let prev = current {
            prev.finish(nil, dismissController: true)
        }
        guard let top = PluginFilePicker.topViewController(), !top.isBeingDismissed, !top.isBeingPresented else {
            completion(nil)
            return
        }
        var config = PHPickerConfiguration()
        config.filter = .images
        config.selectionLimit = 1
        let me = PluginPhotoPicker()
        me.completion = completion
        let picker = PHPickerViewController(configuration: config)
        picker.delegate = me
        picker.presentationController?.delegate = me
        me.activeController = picker
        current = me
        top.present(picker, animated: true)
    }

    /// 表示中の写真ピッカーがあれば閉じて、待機中のコールバックに nil を返す
    static func cancelActive() {
        guard let prev = current else { return }
        prev.finish(nil, dismissController: true)
    }

    private func finish(_ data: Data?, dismissController: Bool) {
        let vc = activeController
        activeController = nil
        let c = completion
        completion = nil
        if PluginPhotoPicker.current === self {
            PluginPhotoPicker.current = nil
        }
        if dismissController, let vc = vc, vc.presentingViewController != nil {
            vc.dismiss(animated: true)
        }
        c?(data)
    }

    func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
        picker.dismiss(animated: true)          // PHPicker は自分では閉じない
        activeController = nil
        let c = completion
        completion = nil
        if PluginPhotoPicker.current === self {
            PluginPhotoPicker.current = nil
        }
        guard let provider = results.first?.itemProvider else {
            c?(nil)                             // キャンセル (results が空)
            return
        }
        let typeID = provider.registeredTypeIdentifiers.first(where: { UTType($0)?.conforms(to: .image) ?? false })
            ?? UTType.image.identifier
        provider.loadDataRepresentation(forTypeIdentifier: typeID) { data, _ in
            c?(data)
        }
    }

    func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
        finish(nil, dismissController: false)
    }
}

// 「写真」アプリ (フォトライブラリ) を開いて、動画を1本選ばせる (ReadVideoSelect の 'photo')。
// 動画はメモリに丸ごと載せず、一時ファイルへコピーして URL を返す。
final class PluginVideoPhotoPicker: NSObject, PHPickerViewControllerDelegate, UIAdaptivePresentationControllerDelegate {
    private static var current: PluginVideoPhotoPicker?
    private weak var activeController: UIViewController?
    private var completion: ((URL?) -> Void)?

    static func present(completion: @escaping (URL?) -> Void) {
        if let prev = current {
            prev.finish(nil, dismissController: true)
        }
        guard let top = PluginFilePicker.topViewController(), !top.isBeingDismissed, !top.isBeingPresented else {
            completion(nil)
            return
        }
        var config = PHPickerConfiguration()
        config.filter = .videos
        config.selectionLimit = 1
        let me = PluginVideoPhotoPicker()
        me.completion = completion
        let picker = PHPickerViewController(configuration: config)
        picker.delegate = me
        picker.presentationController?.delegate = me
        me.activeController = picker
        current = me
        top.present(picker, animated: true)
    }

    static func cancelActive() {
        guard let prev = current else { return }
        prev.finish(nil, dismissController: true)
    }

    private func finish(_ url: URL?, dismissController: Bool) {
        let vc = activeController
        activeController = nil
        let c = completion
        completion = nil
        if PluginVideoPhotoPicker.current === self {
            PluginVideoPhotoPicker.current = nil
        }
        if dismissController, let vc = vc, vc.presentingViewController != nil {
            vc.dismiss(animated: true)
        }
        c?(url)
    }

    func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
        picker.dismiss(animated: true)
        activeController = nil
        let c = completion
        completion = nil
        if PluginVideoPhotoPicker.current === self {
            PluginVideoPhotoPicker.current = nil
        }
        guard let provider = results.first?.itemProvider else {
            c?(nil)
            return
        }
        let typeID = provider.registeredTypeIdentifiers.first(where: { UTType($0)?.conforms(to: .movie) ?? false })
            ?? UTType.movie.identifier
        provider.loadFileRepresentation(forTypeIdentifier: typeID) { tempURL, _ in
            guard let src = tempURL else {
                c?(nil)
                return
            }
            let ext = src.pathExtension.isEmpty ? "mov" : src.pathExtension
            let dst = FileManager.default.temporaryDirectory
                .appendingPathComponent("mse_plugin_video_\(UUID().uuidString).\(ext)")
            do {
                try FileManager.default.copyItem(at: src, to: dst)
                c?(dst)
            } catch {
                c?(nil)
            }
        }
    }

    func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
        finish(nil, dismissController: false)
    }
}
