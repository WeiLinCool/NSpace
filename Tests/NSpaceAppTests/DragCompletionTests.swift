import AppKit
import Testing
@testable import NSpaceApp

@MainActor
@Test func consecutiveFileDragsFinish() {
    let list = FileListViewController(model: DirectoryViewModel(directory: .temporaryDirectory))
    let table = list.tableView
    var completions = 0
    table.onDragExited = { completions += 1 }

    // 用独立拖放板传文件 URL，只做落点校验，不提交文件操作。
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    let source = URL(fileURLWithPath: #filePath) as NSURL
    for sequence in 1...3 {
        board.clearContents()
        #expect(board.writeObjects([source]))
        let info = FileDrag(board: board, sequence: sequence)
        let operation = list.tableView(table, validateDrop: info, proposedRow: -1, proposedDropOperation: .on)
        #expect(operation == .copy)
        table.draggingEnded(info)
        #expect(completions == sequence)
    }
}

private final class FileDrag: NSObject, NSDraggingInfo {
    let draggingPasteboard: NSPasteboard
    let draggingSequenceNumber: Int

    @MainActor init(board: NSPasteboard, sequence: Int) {
        draggingPasteboard = board
        draggingSequenceNumber = sequence
    }

    var draggingSourceOperationMask: NSDragOperation { .copy }
    var draggingSource: Any? { nil }
    var draggingDestinationWindow: NSWindow? { nil }
    var draggingLocation: NSPoint { .zero }
    var draggedImageLocation: NSPoint { .zero }
    var draggedImage: NSImage? { nil }
    var draggingFormation: NSDraggingFormation = .default
    var animatesToDestination = false
    var numberOfValidItemsForDrop = 1
    var springLoadingHighlight: NSSpringLoadingHighlight { .none }
    func resetSpringLoading() {}
    func slideDraggedImage(to point: NSPoint) {}
    func enumerateDraggingItems(
        options: NSDraggingItemEnumerationOptions, for view: NSView?, classes: [AnyClass],
        searchOptions: [NSPasteboard.ReadingOptionKey: Any],
        using block: @escaping (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void
    ) {}
}
