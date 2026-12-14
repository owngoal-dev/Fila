import FilaBackendKit
import FilaBackendUI
import UIKit

@MainActor
enum ClipboardPaste {
    static func paste(into folder: FileReference, mode: TransferMode, from presenter: UIViewController) {
        guard let paste = FileClipboard.shared.beginPaste() else { return }
        Task {
            let delivered = await FileDelivery.deliver(paste.items.map(FileReference.init), into: folder, mode: mode, from: presenter)
            FileClipboard.shared.finishPaste(paste, moved: delivered && mode == .move)
        }
    }
}
