import AppKit
import XCTest
@testable import OSDrop
import OSDropCore

/// Use a private pasteboard so test drags never read or change the user's clipboard.
@MainActor
final class DropDrag: NSObject, NSDraggingInfo {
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
    func mercuryView(_ view: MercuryWellView, didReceive items: [DroppedFileItem], choosingDestination: Bool) -> Bool {
        if choosingDestination { events.append("pick") }
        events.append("received \(items.count)")
        return accept
    }
    func mercuryViewDidRequestSettings(from view: MercuryWellView) {}
    func mercuryViewDidBeginDragMove(_ view: MercuryWellView) {}
    func mercuryView(_ view: MercuryWellView, didMoveTo origin: CGPoint) {}
    func mercuryViewDidEndDragMove(_ view: MercuryWellView) {}
    func mercuryViewDragEntered(_ view: MercuryWellView, choosingDestination: Bool) {
        events.append(choosingDestination ? "choose" : "enter")
    }
    func mercuryViewDragExited(_ view: MercuryWellView) { events.append("exit") }
    func mercuryViewDragEnded(_ view: MercuryWellView) { events.append("end") }
    func mercuryView(_ view: MercuryWellView, hoverChanged hovered: Bool) {}
    func mercuryView(_ view: MercuryWellView, perform action: WellAction) {}
}

final class DragDestinationTests: XCTestCase {
    private func choices(_ count: Int = 2) -> [DestinationChoice] {
        let account = UUID()
        var result: [DestinationChoice] = []
        for i in 0..<count {
            let id = DropDestinationID(connectionID: account, destinationID: String(i))
            let choice = DestinationChoice(
                id: id,
                name: i == 0 ? "Inbox" : "Local Files \(i)",
                source: i == 0 ? "HomeOS" : "127.0.0.1",
                isDefault: i == 0
            )
            result.append(choice)
        }
        return result
    }

    @MainActor
    func testPillsFitAboveOrBelowTheWellOnTheCorrectDisplay() throws {
        let bounds = CGRect(x: -1440, y: 232, width: 1440, height: 820)
        let targets = choices()
        let columns: [CGFloat] = [bounds.minX, bounds.midX - 58, bounds.maxX - 116]
        let rows: [CGFloat] = [bounds.minY, bounds.midY - 58, bounds.maxY - 116]
        for x in columns {
            for y in rows {
                let anchor = CGRect(x: x, y: y, width: 116, height: 116)
                let layout = DestinationStackLayout(choices: targets, anchor: anchor, visibleFrame: bounds)
                let pad = DestinationStackLayout.inset
                let pills = layout.frame.insetBy(dx: pad, dy: pad)
                XCTAssertEqual(layout.rows, 2)
                XCTAssertTrue(bounds.insetBy(dx: 12, dy: 12).contains(pills))
                if y == bounds.minY {
                    XCTAssertGreaterThan(pills.minY, anchor.midY + 35)
                } else {
                    XCTAssertLessThan(pills.maxY, anchor.midY - 35)
                }
                if x == bounds.midX - 58 { XCTAssertEqual(pills.midX, anchor.midX, accuracy: 0.5) }
            }
        }
    }

    @MainActor
    func testLongListHasBoundedHeightAndKeyboardCanChooseTheLastScopedID() throws {
        _ = NSApplication.shared
        let targets = choices(32)
        let bounds = CGRect(x: 0, y: 0, width: 800, height: 360)
        let frame = CGRect(x: 345, y: 125, width: 110, height: 110)
        let picker = DestinationPicker(choices: targets, anchor: frame, visibleFrame: bounds)
        XCTAssertGreaterThan(picker.layout.rows, 0)
        XCTAssertLessThan(picker.layout.rows, targets.count)
        let inset = DestinationStackLayout.inset
        XCTAssertTrue(bounds.contains(picker.frame.insetBy(dx: inset, dy: inset)))
        XCTAssertTrue(picker.canBecomeKey)
        XCTAssertFalse(picker.canBecomeMain)
        XCTAssertTrue(picker.styleMask.contains(.nonactivatingPanel))
        XCTAssertNil(picker.highlightedIndex)
        func press(_ code: UInt16, modifiers: NSEvent.ModifierFlags = []) throws {
            picker.sendEvent(try XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0,
                windowNumber: picker.windowNumber, context: nil, characters: "",
                charactersIgnoringModifiers: "", isARepeat: false, keyCode: code
            )))
        }
        try press(36)
        XCTAssertNil(picker.selection, "Return without a selection must not send a private file")
        try press(125)
        XCTAssertEqual(picker.highlightedIndex, 0)
        try press(126)
        XCTAssertEqual(picker.highlightedIndex, 31)
        try press(48)
        XCTAssertEqual(picker.highlightedIndex, 0)
        try press(48, modifiers: .shift)
        XCTAssertEqual(picker.highlightedIndex, 31)
        try press(36)
        XCTAssertEqual(picker.selection, targets.last?.id)
        let next = DestinationPicker(choices: targets, anchor: frame, visibleFrame: bounds)
        next.cancel()
        XCTAssertNil(next.selection)
        XCTAssertNil(next.highlightedIndex)
    }

    @MainActor
    func testCancelledDragCleansUpAfterLeavingTheWell() {
        let drag = DropDrag()
        defer { drag.draggingPasteboard.releaseGlobally() }
        let target = DropTarget()
        let well = MercuryWellView(frame: CGRect(x: 0, y: 0, width: 148, height: 148))
        well.interactionDelegate = target
        well.dropModifiers = { [] }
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
        well.dropModifiers = { [] }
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

    @MainActor
    func testOptionChangesPreviewAndUsesLastDisplayedChoiceAtMouseUp() {
        let drag = DropDrag()
        defer { drag.draggingPasteboard.releaseGlobally() }
        let target = DropTarget()
        let well = MercuryWellView(frame: CGRect(x: 0, y: 0, width: 148, height: 148))
        well.interactionDelegate = target
        well.dropModifiers = { [] }
        drag.draggingPasteboard.declareTypes([.png], owner: nil)
        XCTAssertTrue(drag.draggingPasteboard.setData(Data([1]), forType: .png))
        XCTAssertEqual(well.draggingEntered(drag), .copy)
        well.dropModifiers = { .option }
        XCTAssertEqual(well.draggingUpdated(drag), .copy)
        XCTAssertEqual(well.draggingUpdated(drag), .copy)
        well.dropModifiers = { [] }
        XCTAssertFalse(well.performDragOperation(drag))
        XCTAssertEqual(target.events, ["enter", "choose", "exit", "end", "pick", "received 1"])

        target.events = []
        well.dropModifiers = { .option }
        XCTAssertEqual(well.draggingEntered(drag), .copy)
        well.dropModifiers = { [] }
        XCTAssertEqual(well.draggingUpdated(drag), .copy)
        XCTAssertFalse(well.performDragOperation(drag))
        XCTAssertEqual(target.events, ["choose", "enter", "exit", "end", "received 1"])
    }
}
