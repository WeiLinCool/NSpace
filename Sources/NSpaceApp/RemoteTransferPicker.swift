import AppKit
import RemoteLocations

enum RemoteSelection {
    case key, folder, upload(RemotePath), download(RemoteEntry)
}

@MainActor
protocol RemoteOpenPanel: AnyObject {
    typealias Factory = @MainActor () -> any RemoteOpenPanel
    var sheetParent: NSWindow? { get }
    func choose(_ selection: RemoteSelection, in window: NSWindow,
                completion: @escaping @MainActor (URL?) -> Void)
}

extension NSOpenPanel: RemoteOpenPanel {
    func choose(_ selection: RemoteSelection, in window: NSWindow,
                completion: @escaping @MainActor (URL?) -> Void) {
        allowsMultipleSelection = false
        resolvesAliases = false
        let folder: Bool
        switch selection {
        case .key:
            folder = false
            showsHiddenFiles = true
            title = L10n.remote("chooseKey")
        case .folder:
            folder = true
            showsHiddenFiles = false
            title = L10n.remote("chooseFolder")
        case .upload(let directory):
            folder = false
            prompt = L10n.remote("uploadHere")
            message = L10n.remote("chooseSource", directory.path)
        case .download(let item):
            folder = true
            prompt = L10n.remote("downloadHere")
            message = L10n.remote("chooseDestination", item.name)
        }
        canChooseDirectories = folder
        canChooseFiles = !folder
        beginSheetModal(for: window) { [weak window] result in
            completion(result == .OK && window?.isVisible == true ? self.url : nil)
        }
    }
}

/// AppKit may report OK before removing the open panel from its parent.
/// Only the matching confirmation can start work while that sheet is attached.
@MainActor
final class RemoteTransferPicker {
    final class Request {
        fileprivate weak var sheet: AnyObject?
        fileprivate weak var session: RemoteSession?
        fileprivate let generation: Int

        fileprivate init(sheet: AnyObject, session: RemoteSession, generation: Int) {
            self.sheet = sheet
            self.session = session
            self.generation = generation
        }
    }

    private var pending: Request?
    var isPending: Bool { pending != nil }
    func owns(_ request: Request) -> Bool { pending === request }

    func begin(sheet: AnyObject, session: RemoteSession, generation: Int) -> Request? {
        guard pending == nil else { return nil }
        let request = Request(sheet: sheet, session: session, generation: generation)
        pending = request
        return request
    }

    /// A presenter may install its own host window. Bind it only at presentation,
    /// never by inspecting whatever happens to be attached when OK arrives.
    func didPresent(_ sheet: AnyObject, for request: Request) {
        guard pending === request else { return }
        request.sheet = sheet
    }

    func cancel(_ request: Request) {
        if pending === request { pending = nil }
    }

    func invalidate() { pending = nil }

    /// Consume a matching request even on rejection. A duplicate callback must
    /// neither retry a transfer nor invalidate a newer panel's selection.
    func claimStart(completing request: Request?, attachedSheet: AnyObject?,
                    session: RemoteSession?, generation: Int, busy: Bool) -> Bool {
        guard let request else { return !busy && pending == nil && attachedSheet == nil }
        guard pending === request else { return false }
        pending = nil
        guard !busy, let session, request.session === session, request.generation == generation else {
            return false
        }
        return attachedSheet == nil || attachedSheet === request.sheet
    }
}
