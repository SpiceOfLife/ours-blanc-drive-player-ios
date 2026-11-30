import UIKit
import UniformTypeIdentifiers

/// Presents the Files folder picker (the only part of the app that is touch-operated — it's the system sheet).
@MainActor
final class FolderPicker: NSObject, UIDocumentPickerDelegate {
    static let shared = FolderPicker()
    private var completion: ((URL?) -> Void)?

    func present(_ done: @escaping (URL?) -> Void) {
        completion = done
        let p = UIDocumentPickerViewController(forOpeningContentTypes: [.folder])
        p.delegate = self
        p.allowsMultipleSelection = false
        p.directoryURL = Library.documentsDir
        var top = UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first?.rootViewController
        while let next = top?.presentedViewController { top = next }
        top?.present(p, animated: true)
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        completion?(urls.first); completion = nil
    }

    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        completion?(nil); completion = nil
    }
}
