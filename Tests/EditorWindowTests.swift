import XCTest
import Cocoa
@testable import QuickSnap

final class MockEditorActionHandler: EditorWindowActionHandling {
    private(set) var savedImages: [(image: NSImage, url: URL)] = []
    private(set) var copiedImages: [NSImage] = []
    private(set) var copiedTexts: [String] = []
    private(set) var pinnedImages: [NSImage] = []
    var shouldThrowOnSave: Error?
    var onSaveCalled: (() -> Void)?

    func saveImage(_ image: NSImage, to url: URL) throws {
        defer { onSaveCalled?() }
        if let error = shouldThrowOnSave {
            throw error
        }
        savedImages.append((image, url))
    }

    func copyImageToPasteboard(_ image: NSImage) {
        copiedImages.append(image)
    }

    func copyTextToPasteboard(_ text: String) {
        copiedTexts.append(text)
    }

    func pinScreenshot(_ image: NSImage) {
        pinnedImages.append(image)
    }
}

final class EditorWindowTests: XCTestCase {

    private func makeTestImage(width: Int = 400, height: Int = 300, color: NSColor = .systemBlue) -> NSImage {
        let size = NSSize(width: width, height: height)
        let image = NSImage(size: size)
        image.lockFocus()
        color.setFill()
        NSRect(origin: .zero, size: size).fill()
        image.unlockFocus()
        return image
    }

    private func makeMouseEvent(type: NSEvent.EventType, location: NSPoint, modifiers: NSEvent.ModifierFlags = []) -> NSEvent {
        NSEvent.mouseEvent(
            with: type,
            location: location,
            modifierFlags: modifiers,
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: 0,
            context: nil,
            eventNumber: 0,
            clickCount: 1,
            pressure: 1.0
        )!
    }

    private func makeKeyEvent(keyCode: UInt16, modifiers: NSEvent.ModifierFlags = []) -> NSEvent {
        NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: modifiers,
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: 0,
            context: nil,
            characters: "",
            charactersIgnoringModifiers: "",
            isARepeat: false,
            keyCode: keyCode
        )!
    }

    func testCanvasInitialState() {
        let image = makeTestImage(width: 500, height: 400)
        let canvas = EditorCanvasView(frame: NSRect(x: 0, y: 0, width: 500, height: 400), image: image)

        XCTAssertEqual(canvas.baseImage.size, NSSize(width: 500, height: 400))
        XCTAssertTrue(canvas.annotations.isEmpty)
        XCTAssertEqual(canvas.currentTool, .arrow)
    }

    func testAddArrowAndUndo() {
        let image = makeTestImage()
        let canvas = EditorCanvasView(frame: NSRect(x: 0, y: 0, width: 400, height: 300), image: image)
        canvas.currentTool = .arrow

        canvas.mouseDown(with: makeMouseEvent(type: .leftMouseDown, location: NSPoint(x: 20, y: 20)))
        canvas.mouseDragged(with: makeMouseEvent(type: .leftMouseDragged, location: NSPoint(x: 120, y: 120)))
        canvas.mouseUp(with: makeMouseEvent(type: .leftMouseUp, location: NSPoint(x: 120, y: 120)))

        XCTAssertEqual(canvas.annotations.count, 1)
        XCTAssertEqual(canvas.annotations.first?.tool, .arrow)

        canvas.undo()
        XCTAssertTrue(canvas.annotations.isEmpty)
    }

    func testIgnoreMicroDragForShapes() {
        let image = makeTestImage()
        let canvas = EditorCanvasView(frame: NSRect(x: 0, y: 0, width: 400, height: 300), image: image)
        canvas.currentTool = .rectangle

        canvas.mouseDown(with: makeMouseEvent(type: .leftMouseDown, location: NSPoint(x: 50, y: 50)))
        canvas.mouseDragged(with: makeMouseEvent(type: .leftMouseDragged, location: NSPoint(x: 52, y: 51)))
        canvas.mouseUp(with: makeMouseEvent(type: .leftMouseUp, location: NSPoint(x: 52, y: 51)))

        XCTAssertTrue(canvas.annotations.isEmpty)
    }

    func testStepNumberingAndRenumberingOnDelete() {
        let image = makeTestImage()
        let canvas = EditorCanvasView(frame: NSRect(x: 0, y: 0, width: 400, height: 300), image: image)
        canvas.currentTool = .step

        let points = [NSPoint(x: 40, y: 40), NSPoint(x: 100, y: 100), NSPoint(x: 160, y: 160)]
        for pt in points {
            canvas.mouseDown(with: makeMouseEvent(type: .leftMouseDown, location: pt))
            canvas.mouseUp(with: makeMouseEvent(type: .leftMouseUp, location: pt))
        }

        XCTAssertEqual(canvas.annotations.count, 3)
        XCTAssertEqual(canvas.annotations.compactMap { $0.stepNumber }, [1, 2, 3])

        canvas.removeStep(at: 1)

        XCTAssertEqual(canvas.annotations.count, 2)
        XCTAssertEqual(canvas.annotations.compactMap { $0.stepNumber }, [1, 2])

        canvas.undo()
        XCTAssertEqual(canvas.annotations.count, 3)
        XCTAssertEqual(canvas.annotations.compactMap { $0.stepNumber }, [1, 2, 3])
    }

    func testStepDragSavesUndoHistory() {
        let image = makeTestImage()
        let canvas = EditorCanvasView(frame: NSRect(x: 0, y: 0, width: 400, height: 300), image: image)
        canvas.currentTool = .step

        let initialPos = NSPoint(x: 50, y: 50)
        let movedPos = NSPoint(x: 150, y: 180)

        canvas.mouseDown(with: makeMouseEvent(type: .leftMouseDown, location: initialPos))
        canvas.mouseUp(with: makeMouseEvent(type: .leftMouseUp, location: initialPos))

        canvas.mouseDown(with: makeMouseEvent(type: .leftMouseDown, location: initialPos))
        canvas.mouseDragged(with: makeMouseEvent(type: .leftMouseDragged, location: movedPos))
        canvas.mouseUp(with: makeMouseEvent(type: .leftMouseUp, location: movedPos))

        XCTAssertEqual(canvas.annotations[0].end, movedPos)

        canvas.undo()
        XCTAssertEqual(canvas.annotations.count, 1)
        XCTAssertEqual(canvas.annotations[0].end, initialPos)
    }

    func testLiveCropAndUndoRestoresOriginalSize() {
        let image = makeTestImage(width: 400, height: 300)
        let canvas = EditorCanvasView(frame: NSRect(x: 0, y: 0, width: 400, height: 300), image: image)
        canvas.currentTool = .crop

        var reportedCropSize: NSSize?
        canvas.onCropApplied = { size in
            reportedCropSize = size
        }

        canvas.mouseDown(with: makeMouseEvent(type: .leftMouseDown, location: NSPoint(x: 50, y: 50)))
        canvas.mouseDragged(with: makeMouseEvent(type: .leftMouseDragged, location: NSPoint(x: 250, y: 200)))
        canvas.mouseUp(with: makeMouseEvent(type: .leftMouseUp, location: NSPoint(x: 250, y: 200)))

        XCTAssertEqual(reportedCropSize, NSSize(width: 200, height: 150))
        XCTAssertEqual(canvas.baseImage.size, NSSize(width: 200, height: 150))

        canvas.frame.size = NSSize(width: 200, height: 150)
        canvas.undo()

        XCTAssertEqual(reportedCropSize, NSSize(width: 400, height: 300))
        XCTAssertEqual(canvas.baseImage.size, NSSize(width: 400, height: 300))
    }

    func testRenderFinalImageProducesValidBitmap() {
        let image = makeTestImage(width: 320, height: 240)
        let canvas = EditorCanvasView(frame: NSRect(x: 0, y: 0, width: 320, height: 240), image: image)
        canvas.currentTool = .freehand

        canvas.mouseDown(with: makeMouseEvent(type: .leftMouseDown, location: NSPoint(x: 10, y: 10)))
        canvas.mouseDragged(with: makeMouseEvent(type: .leftMouseDragged, location: NSPoint(x: 50, y: 80)))
        canvas.mouseUp(with: makeMouseEvent(type: .leftMouseUp, location: NSPoint(x: 100, y: 120)))

        let rendered = canvas.renderFinalImage()
        XCTAssertNotNil(rendered)
        XCTAssertEqual(rendered?.size, NSSize(width: 320, height: 240))
    }

    func testSaveAndCopyHotkeyTriggersActionHandler() {
        let expectation = expectation(description: "Асинхронное сохранение файла завершено")
        let mockHandler = MockEditorActionHandler()
        mockHandler.onSaveCalled = {
            expectation.fulfill()
        }

        let targetURL = FileManager.default.temporaryDirectory.appendingPathComponent("test_shot.png")
        let window = EditorWindow(image: makeTestImage(), fileURL: targetURL, actionHandler: mockHandler)

        window.keyDown(with: makeKeyEvent(keyCode: 36))

        XCTAssertEqual(mockHandler.copiedImages.count, 1)
        wait(for: [expectation], timeout: 2.0)
        XCTAssertEqual(mockHandler.savedImages.count, 1)
        XCTAssertEqual(mockHandler.savedImages.first?.url, targetURL)
    }
}