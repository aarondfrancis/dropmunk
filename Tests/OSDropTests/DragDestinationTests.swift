import AppKit
import XCTest
@testable import OSDrop
import OSDropCore

/// Use a private pasteboard so test drags never read or change the user's clipboard.
@MainActor
private final class DropDrag: NSObject, NSDraggingInfo {
    let draggingPasteboard = NSPasteboard(name: .init("OSDropTests-\(UUID().uuidString)"))
    var draggingSourceOperationMask: NSDragOperation = .copy
    var draggingDestinationWindow: NSWindow? { nil }
    var draggingLocation: NSPoint { .zero }
    var draggedImageLocation: NSPoint { .zero }
    nonisolated var draggedImage: NSImage? { nil }
    var draggingSource: Any? { nil }
    var draggingSequenceNumber: Int { 1 }
    var draggingFormation: NSDraggingFormation = .none
    var animatesToDestination = false
    var numberOfValidItemsForDrop = 1
    var springLoadingHighlight: NSSpringLoadingHighlight { .none }
    func resetSpringLoading() {}
    func slideDraggedImage(to screenPoint: NSPoint) {}
    func enumerateDraggingItems(
        options enumOpts: NSDraggingItemEnumerationOptions, for view: NSView?, classes classArray: [AnyClass],
        searchOptions: [NSPasteboard.ReadingOptionKey: Any],
        using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void
    ) {}
}

@MainActor
private final class DropTarget: MercuryWellInteractionDelegate {
    var events: [String] = []
    var accept = false
    func mercuryView(_ view: MercuryWellView, didReceive items: [DroppedFileItem]) -> Bool {
        events.append("received \(items.count)")
        return accept
    }
    func mercuryViewDidRequestSettings(from view: MercuryWellView) {}
    func mercuryViewDidBeginDragMove(_ view: MercuryWellView) {}
    func mercuryView(_ view: MercuryWellView, didMoveTo origin: CGPoint) {}
    func mercuryViewDidEndDragMove(_ view: MercuryWellView) {}
    func mercuryViewDragEntered(_ view: MercuryWellView) { events.append("enter") }
    func mercuryViewDragExited(_ view: MercuryWellView) { events.append("exit") }
    func mercuryViewDragEnded(_ view: MercuryWellView) { events.append("end") }
    func mercuryView(_ view: MercuryWellView, hoverChanged hovered: Bool) {}
}

final class DragDestinationTests: XCTestCase {
    @MainActor
    func testCancelledDragCleansUpAfterLeavingTheWell() {
        let drag = DropDrag()
        defer { drag.draggingPasteboard.releaseGlobally() }
        let target = DropTarget()
        let well = MercuryWellView(frame: CGRect(x: 0, y: 0, width: 148, height: 148))
        well.interactionDelegate = target
        drag.draggingPasteboard.declareTypes([.string], owner: nil)
        XCTAssertTrue(drag.draggingPasteboard.setString("Plain text", forType: .string))
        XCTAssertEqual(well.draggingEntered(drag), [])
        drag.draggingPasteboard.declareTypes([.png], owner: nil)
        XCTAssertTrue(drag.draggingPasteboard.setData(Data([1]), forType: .png))
        drag.draggingSourceOperationMask = .move
        XCTAssertEqual(well.draggingEntered(drag), [])
        drag.draggingSourceOperationMask = .copy
        XCTAssertEqual(well.draggingEntered(drag), .copy)
        XCTAssertEqual(well.draggingUpdated(drag), .copy)
        well.draggingExited(drag)
        well.draggingEnded(drag)
        XCTAssertEqual(target.events, ["enter", "exit", "end"])
    }

    @MainActor
    func testDropAcknowledgementRequiresQueueAcceptance() {
        let drag = DropDrag()
        defer { drag.draggingPasteboard.releaseGlobally() }
        let target = DropTarget()
        let well = MercuryWellView(frame: CGRect(x: 0, y: 0, width: 148, height: 148))
        well.interactionDelegate = target
        drag.draggingPasteboard.declareTypes([.png], owner: nil)
        XCTAssertTrue(drag.draggingPasteboard.setData(Data([1]), forType: .png))
        for accept in [false, true] {
            target.events = []
            target.accept = accept
            XCTAssertEqual(well.draggingEntered(drag), .copy)
            XCTAssertEqual(well.performDragOperation(drag), accept)
            XCTAssertEqual(target.events, ["enter", "exit", "end", "received 1"])
        }
        target.events = []
        XCTAssertEqual(well.draggingEntered(drag), .copy)
        drag.draggingPasteboard.clearContents()
        XCTAssertFalse(well.performDragOperation(drag))
        XCTAssertEqual(target.events, ["enter", "exit", "end"])
    }
}
