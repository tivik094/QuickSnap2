import Cocoa
import CoreImage
import Vision

// MARK: - Модели и протоколы

enum AnnotationTool: Int, CaseIterable {
    case freehand = 0
    case arrow = 1
    case rectangle = 2
    case step = 3
    case blur = 4
    case crop = 5
}

struct AnnotationItem: Equatable {
    let tool: AnnotationTool
    var start: NSPoint
    var end: NSPoint
    let points: [NSPoint]
    var color: NSColor
    var lineWidth: CGFloat
    var stepNumber: Int?
}

private struct CanvasStateSnapshot {
    let image: NSImage
    let pixelatedImage: NSImage?
    let annotations: [AnnotationItem]
    let canvasSize: NSSize
}

protocol EditorWindowActionHandling: AnyObject {
    func saveImage(_ image: NSImage, to url: URL) throws
    func copyImageToPasteboard(_ image: NSImage)
    func copyTextToPasteboard(_ text: String)
    func pinScreenshot(_ image: NSImage)
}

final class DefaultEditorActionHandler: EditorWindowActionHandling {
    func saveImage(_ image: NSImage, to url: URL) throws {
        guard let tiffData = image.tiffRepresentation,
              let bitmap = NSBitmapImageRep(data: tiffData),
              let pngData = bitmap.representation(using: .png, properties: [:]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        try pngData.write(to: url, options: .atomic)
    }

    func copyImageToPasteboard(_ image: NSImage) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.writeObjects([image])
    }

    func copyTextToPasteboard(_ text: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }

    func pinScreenshot(_ image: NSImage) {
        PinnedScreenshotManager.shared.pin(image: image)
    }
}

// MARK: - Холст аннотирования

final class EditorCanvasView: NSView {
    private enum Constants {
        static let annotationCornerRadius: CGFloat = 6.0
        static let maxUndoSnapshots = 15
        static let pixelateScale: CGFloat = 18.0
        static let minCropSize: CGFloat = 12.0
        static let minShapeDragDistance: CGFloat = 4.0
        static let minFreehandPointStep: CGFloat = 1.5
        static let minStepThickness: CGFloat = 1.0
        static let maxStepThickness: CGFloat = 14.0
    }

    private static let sharedCIContext = CIContext(options: [.useSoftwareRenderer: false])
    private static let pixelateQueue = DispatchQueue(label: "com.quicksnap.editor.pixelate", qos: .userInteractive)

    private(set) var baseImage: NSImage
    var currentTool: AnnotationTool = .arrow
    var currentColor: NSColor = NSColor(calibratedRed: 0.96, green: 0.28, blue: 0.28, alpha: 1.0)
    var lineThickness: CGFloat = 3.5
    private(set) var annotations: [AnnotationItem] = []
    var onCropApplied: ((NSSize) -> Void)?

    private var undoStack: [CanvasStateSnapshot] = []
    private var dragStart: NSPoint?
    private var dragCurrent: NSPoint?
    private var activeFreehandPoints: [NSPoint] = []
    private var selectedStepIndex: Int?
    private var isDraggingExistingStep: Bool = false
    private var stepDragInitialPoint: NSPoint?
    private var blurredImage: NSImage?
    private var imageGenerationToken = UUID()

    private var cropSelection: NSRect?
    private var cropStart: NSPoint?

    init(frame: NSRect, image: NSImage) {
        self.baseImage = image
        super.init(frame: frame)
        configureLayer()
        regeneratePixelatedImageAsync(from: image)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func configureLayer() {
        wantsLayer = true
        layer?.cornerRadius = 10
        layer?.masksToBounds = true
        layer?.borderWidth = 1.0
        layer?.borderColor = NSColor.white.withAlphaComponent(0.14).cgColor

        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        setAccessibilityIdentifier("editor.canvas")
        setAccessibilityLabel("Холст редактирования скриншота")
    }

    // MARK: - Управление историей (Undo)

    private func pushUndoSnapshot() {
        if undoStack.count >= Constants.maxUndoSnapshots {
            undoStack.removeFirst()
        }
        let snapshot = CanvasStateSnapshot(
            image: baseImage,
            pixelatedImage: blurredImage,
            annotations: annotations,
            canvasSize: bounds.size
        )
        undoStack.append(snapshot)
    }

    func undo() {
        selectedStepIndex = nil
        guard let prev = undoStack.popLast() else { return }

        let sizeChanged = prev.canvasSize != bounds.size
        baseImage = prev.image
        annotations = prev.annotations

        if let cachedBlur = prev.pixelatedImage {
            blurredImage = cachedBlur
        } else {
            regeneratePixelatedImageAsync(from: prev.image)
        }

        if sizeChanged {
            onCropApplied?(prev.canvasSize)
        }
        needsDisplay = true
    }

    // MARK: - Генерация пикселизации

    private func regeneratePixelatedImageAsync(from source: NSImage) {
        let token = UUID()
        imageGenerationToken = token
        let targetSize = source.size

        var proposedRect = NSRect(origin: .zero, size: targetSize)
        guard let cgSource = source.cgImage(forProposedRect: &proposedRect, context: nil, hints: nil) else {
            self.blurredImage = nil
            return
        }

        Self.pixelateQueue.async { [weak self] in
            let ciImage = CIImage(cgImage: cgSource)
            guard let filter = CIFilter(name: "CIPixellate") else { return }
            filter.setValue(ciImage, forKey: kCIInputImageKey)
            filter.setValue(Constants.pixelateScale, forKey: kCIInputScaleKey)

            guard let output = filter.outputImage?.cropped(to: ciImage.extent),
                  let cgImg = Self.sharedCIContext.createCGImage(output, from: ciImage.extent) else {
                return
            }

            let resultImage = NSImage(cgImage: cgImg, size: targetSize)
            DispatchQueue.main.async {
                guard let self = self, self.imageGenerationToken == token else { return }
                self.blurredImage = resultImage
                if self.annotations.contains(where: { $0.tool == .blur }) || self.currentTool == .blur {
                    self.needsDisplay = true
                }
            }
        }
    }

    // MARK: - Управление маркерами шагов

    private func stepRadius(for lineWidth: CGFloat) -> CGFloat {
        12.0 + lineWidth * 1.4
    }

    private func hitTestStep(at point: NSPoint) -> Int? {
        for idx in annotations.indices.reversed() {
            let item = annotations[idx]
            guard item.tool == .step else { continue }
            let hitRadius = stepRadius(for: item.lineWidth) + 4.0
            if hypot(point.x - item.end.x, point.y - item.end.y) <= hitRadius {
                return idx
            }
        }
        return nil
    }

    private func renumberSteps() {
        var next = 1
        for idx in annotations.indices where annotations[idx].tool == .step {
            annotations[idx].stepNumber = next
            next += 1
        }
    }

    func removeStep(at index: Int) {
        guard annotations.indices.contains(index), annotations[index].tool == .step else { return }
        pushUndoSnapshot()
        annotations.remove(at: index)
        selectedStepIndex = nil
        renumberSteps()
        NSSound(named: "Tink")?.play()
        needsDisplay = true
    }

    func deleteSelectedStep() -> Bool {
        guard let idx = selectedStepIndex else { return false }
        removeStep(at: idx)
        return true
    }

    func updateSelectedStep(color: NSColor? = nil, lineWidth: CGFloat? = nil) {
        guard let idx = selectedStepIndex,
              annotations.indices.contains(idx),
              annotations[idx].tool == .step else { return }

        let oldItem = annotations[idx]
        var updatedItem = oldItem
        if let c = color { updatedItem.color = c }
        if let w = lineWidth { updatedItem.lineWidth = w }

        guard oldItem != updatedItem else { return }
        pushUndoSnapshot()
        annotations[idx] = updatedItem
        needsDisplay = true
    }

    func clearStepSelection() {
        if selectedStepIndex != nil {
            selectedStepIndex = nil
            needsDisplay = true
        }
    }

    // MARK: - События мыши

    override func rightMouseDown(with event: NSEvent) {
        let loc = convert(event.locationInWindow, from: nil)
        if let hitIdx = hitTestStep(at: loc) {
            removeStep(at: hitIdx)
            return
        }
        super.rightMouseDown(with: event)
    }

    override func scrollWheel(with event: NSEvent) {
        let loc = convert(event.locationInWindow, from: nil)
        if let hitIdx = hitTestStep(at: loc) {
            selectedStepIndex = hitIdx
            let delta: CGFloat = event.scrollingDeltaY > 0 ? 0.6 : -0.6
            let clamped = min(Constants.maxStepThickness, max(Constants.minStepThickness, annotations[hitIdx].lineWidth + delta))
            if annotations[hitIdx].lineWidth != clamped {
                annotations[hitIdx].lineWidth = clamped
                needsDisplay = true
            }
            return
        }
        super.scrollWheel(with: event)
    }

    override func mouseDown(with event: NSEvent) {
        let loc = convert(event.locationInWindow, from: nil)
        if currentTool == .crop {
            selectedStepIndex = nil
            cropStart = loc
            cropSelection = nil
            needsDisplay = true
            return
        }

        if currentTool == .step, let hitIdx = hitTestStep(at: loc) {
            if event.modifierFlags.contains(.command) {
                removeStep(at: hitIdx)
                return
            }
            selectedStepIndex = hitIdx
            isDraggingExistingStep = true
            stepDragInitialPoint = annotations[hitIdx].end
            dragStart = loc
            dragCurrent = loc
            needsDisplay = true
            return
        }

        selectedStepIndex = nil
        isDraggingExistingStep = false
        stepDragInitialPoint = nil
        dragStart = loc
        dragCurrent = loc
        activeFreehandPoints = (currentTool == .freehand) ? [loc] : []
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        let loc = convert(event.locationInWindow, from: nil)
        if currentTool == .crop, let start = cropStart {
            cropSelection = normalizedRect(from: start, to: loc).intersection(bounds)
        } else if isDraggingExistingStep, let idx = selectedStepIndex, annotations.indices.contains(idx) {
            let clampedLoc = NSPoint(
                x: max(0, min(bounds.width, loc.x)),
                y: max(0, min(bounds.height, loc.y))
            )
            annotations[idx].start = clampedLoc
            annotations[idx].end = clampedLoc
            dragCurrent = clampedLoc
        } else {
            dragCurrent = loc
            if currentTool == .freehand {
                if let last = activeFreehandPoints.last,
                   hypot(loc.x - last.x, loc.y - last.y) >= Constants.minFreehandPointStep {
                    activeFreehandPoints.append(loc)
                }
            }
        }
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        let loc = convert(event.locationInWindow, from: nil)

        if currentTool == .crop {
            defer {
                cropStart = nil
                cropSelection = nil
                needsDisplay = true
            }
            if let start = cropStart {
                let rect = normalizedRect(from: start, to: loc).intersection(bounds)
                if rect.width > Constants.minCropSize, rect.height > Constants.minCropSize {
                    applyLiveCrop(rect)
                }
            }
            return
        }

        if isDraggingExistingStep {
            if let idx = selectedStepIndex,
               annotations.indices.contains(idx),
               let initialPoint = stepDragInitialPoint,
               initialPoint != annotations[idx].end {
                let currentPos = annotations[idx].end
                annotations[idx].start = initialPoint
                annotations[idx].end = initialPoint
                pushUndoSnapshot()
                annotations[idx].start = currentPos
                annotations[idx].end = currentPos
            }
            isDraggingExistingStep = false
            stepDragInitialPoint = nil
            dragStart = nil
            dragCurrent = nil
            needsDisplay = true
            return
        }

        defer {
            dragStart = nil
            dragCurrent = nil
            activeFreehandPoints.removeAll()
            needsDisplay = true
        }

        guard let start = dragStart, let end = dragCurrent else { return }

        switch currentTool {
        case .freehand:
            activeFreehandPoints.append(end)
            if activeFreehandPoints.count >= 2 {
                pushUndoSnapshot()
                annotations.append(AnnotationItem(
                    tool: .freehand,
                    start: start,
                    end: end,
                    points: activeFreehandPoints,
                    color: currentColor,
                    lineWidth: lineThickness,
                    stepNumber: nil
                ))
            }

        case .step:
            pushUndoSnapshot()
            let nextStep = annotations.filter { $0.tool == .step }.count + 1
            annotations.append(AnnotationItem(
                tool: .step,
                start: end,
                end: end,
                points: [],
                color: currentColor,
                lineWidth: lineThickness,
                stepNumber: nextStep
            ))
            selectedStepIndex = annotations.count - 1

        case .arrow, .rectangle, .blur:
            if hypot(end.x - start.x, end.y - start.y) > Constants.minShapeDragDistance {
                pushUndoSnapshot()
                annotations.append(AnnotationItem(
                    tool: currentTool,
                    start: start,
                    end: end,
                    points: [],
                    color: currentColor,
                    lineWidth: lineThickness,
                    stepNumber: nil
                ))
            }

        case .crop:
            break
        }
    }

    private func normalizedRect(from p1: NSPoint, to p2: NSPoint) -> NSRect {
        NSRect(
            x: min(p1.x, p2.x),
            y: min(p1.y, p2.y),
            width: abs(p2.x - p1.x),
            height: abs(p2.y - p1.y)
        )
    }

    // MARK: - Кадрирование и рендеринг

    private func applyLiveCrop(_ crop: NSRect) {
        guard bounds.width > 0, bounds.height > 0,
              let currentRendered = renderFinalImage() else { return }

        var proposed = NSRect(origin: .zero, size: currentRendered.size)
        guard let fullCG = currentRendered.cgImage(forProposedRect: &proposed, context: nil, hints: nil) else { return }

        let scaleX = CGFloat(fullCG.width) / bounds.width
        let scaleY = CGFloat(fullCG.height) / bounds.height
        let cropPx = CGRect(
            x: round(crop.minX * scaleX),
            y: round((bounds.height - crop.maxY) * scaleY),
            width: round(crop.width * scaleX),
            height: round(crop.height * scaleY)
        ).intersection(CGRect(x: 0, y: 0, width: fullCG.width, height: fullCG.height))

        guard let croppedCG = fullCG.cropping(to: cropPx),
              croppedCG.width > 0,
              croppedCG.height > 0 else { return }

        pushUndoSnapshot()

        let croppedRep = NSBitmapImageRep(cgImage: croppedCG)
        croppedRep.size = crop.size
        let newImage = NSImage(size: crop.size)
        newImage.addRepresentation(croppedRep)

        baseImage = newImage
        annotations.removeAll()
        blurredImage = nil
        regeneratePixelatedImageAsync(from: newImage)
        NSSound(named: "Tink")?.play()
        onCropApplied?(crop.size)
    }

    override func draw(_ dirtyRect: NSRect) {
        baseImage.draw(in: bounds)

        for (idx, item) in annotations.enumerated() {
            drawAnnotation(item)
            if idx == selectedStepIndex, item.tool == .step {
                drawStepSelectionRing(around: item)
            }
        }

        if !isDraggingExistingStep, let start = dragStart, let end = dragCurrent {
            let previewStep = (currentTool == .step) ? (annotations.filter { $0.tool == .step }.count + 1) : nil
            drawAnnotation(AnnotationItem(
                tool: currentTool,
                start: start,
                end: end,
                points: activeFreehandPoints,
                color: currentColor,
                lineWidth: lineThickness,
                stepNumber: previewStep
            ))
        }

        if let crop = cropSelection, crop.width > 2, crop.height > 2 {
            drawCropOverlay(crop)
        }
    }

    private func drawStepSelectionRing(around item: AnnotationItem) {
        let r = stepRadius(for: item.lineWidth) + 4.0
        let ringRect = NSRect(x: item.end.x - r, y: item.end.y - r, width: r * 2, height: r * 2)
        let ring = NSBezierPath(ovalIn: ringRect)
        ring.lineWidth = 1.5
        ring.setLineDash([4.0, 3.0], count: 2, phase: 0)
        NSColor.white.withAlphaComponent(0.95).setStroke()
        ring.stroke()
    }

    private func drawCropOverlay(_ crop: NSRect) {
        NSGraphicsContext.saveGraphicsState()
        let dimPath = NSBezierPath(rect: bounds)
        dimPath.append(NSBezierPath(rect: crop))
        dimPath.windingRule = .evenOdd
        NSColor.black.withAlphaComponent(0.55).setFill()
        dimPath.fill()
        NSGraphicsContext.restoreGraphicsState()

        let border = NSBezierPath(roundedRect: crop, xRadius: 4, yRadius: 4)
        border.lineWidth = 2.0
        NSColor.white.withAlphaComponent(0.9).setStroke()
        border.stroke()

        let badge = "\(Int(crop.width)) × \(Int(crop.height))"
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .semibold),
            .foregroundColor: NSColor.white
        ]
        let size = badge.size(withAttributes: attrs)
        let badgeRect = NSRect(
            x: crop.minX,
            y: max(8, crop.minY - size.height - 10),
            width: size.width + 12,
            height: size.height + 6
        )
        NSColor.black.withAlphaComponent(0.82).setFill()
        NSBezierPath(roundedRect: badgeRect, xRadius: 5, yRadius: 5).fill()
        badge.draw(at: NSPoint(x: badgeRect.minX + 6, y: badgeRect.minY + 3), withAttributes: attrs)
    }

    private func drawAnnotation(_ item: AnnotationItem) {
        let radius = Constants.annotationCornerRadius
        switch item.tool {
        case .crop:
            break

        case .rectangle:
            let rect = normalizedRect(from: item.start, to: item.end)
            let path = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
            path.lineWidth = item.lineWidth
            item.color.setStroke()
            path.stroke()

        case .blur:
            let rect = normalizedRect(from: item.start, to: item.end)
            NSGraphicsContext.saveGraphicsState()
            NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).addClip()
            if let blurred = blurredImage {
                blurred.draw(in: bounds)
            } else {
                NSColor.black.withAlphaComponent(0.75).setFill()
                rect.fill()
            }
            NSGraphicsContext.restoreGraphicsState()

        case .arrow:
            drawArrow(from: item.start, to: item.end, color: item.color, lineWidth: item.lineWidth)

        case .step:
            drawStepBadge(at: item.end, number: item.stepNumber ?? 1, color: item.color, lineWidth: item.lineWidth)

        case .freehand:
            drawFreehand(points: item.points, color: item.color, lineWidth: item.lineWidth)
        }
    }

    private func drawFreehand(points: [NSPoint], color: NSColor, lineWidth: CGFloat) {
        guard points.count >= 2 else { return }
        let path = NSBezierPath()
        path.lineWidth = lineWidth
        path.lineCapStyle = .round
        path.lineJoinStyle = .round

        path.move(to: points[0])
        if points.count == 2 {
            path.line(to: points[1])
        } else {
            for i in 1..<(points.count - 1) {
                let mid = NSPoint(
                    x: (points[i].x + points[i + 1].x) * 0.5,
                    y: (points[i].y + points[i + 1].y) * 0.5
                )
                path.curve(
                    to: mid,
                    controlPoint1: NSPoint(x: (points[i - 1].x + 2 * points[i].x) / 3, y: (points[i - 1].y + 2 * points[i].y) / 3),
                    controlPoint2: NSPoint(x: (2 * points[i].x + mid.x) / 3, y: (2 * points[i].y + mid.y) / 3)
                )
            }
            if let last = points.last {
                path.line(to: last)
            }
        }
        color.setStroke()
        path.stroke()
    }

    private func drawStepBadge(at center: NSPoint, number: Int, color: NSColor, lineWidth: CGFloat) {
        let radius = stepRadius(for: lineWidth)
        let badgeRect = NSRect(
            x: center.x - radius,
            y: center.y - radius,
            width: radius * 2,
            height: radius * 2
        )

        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.38)
        shadow.shadowOffset = NSSize(width: 0, height: -1.5)
        shadow.shadowBlurRadius = 4.0
        shadow.set()

        let circle = NSBezierPath(ovalIn: badgeRect)
        color.setFill()
        circle.fill()
        NSGraphicsContext.restoreGraphicsState()

        circle.lineWidth = 2.0
        NSColor.white.setStroke()
        circle.stroke()

        let text = "\(number)"
        let fontSize = round(radius * 1.05)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: fontSize, weight: .bold),
            .foregroundColor: NSColor.white
        ]
        let textSize = text.size(withAttributes: attrs)
        let textOrigin = NSPoint(
            x: center.x - textSize.width / 2,
            y: center.y - textSize.height / 2 + 0.5
        )
        text.draw(at: textOrigin, withAttributes: attrs)
    }

    private func drawArrow(from start: NSPoint, to end: NSPoint, color: NSColor, lineWidth: CGFloat) {
        let angle = atan2(end.y - start.y, end.x - start.x)
        let arrowLength: CGFloat = 14.0 + lineWidth * 1.4
        let arrowAngle: CGFloat = .pi / 6.5

        let lineEnd = NSPoint(
            x: end.x - (arrowLength * 0.7) * cos(angle),
            y: end.y - (arrowLength * 0.7) * sin(angle)
        )

        let path = NSBezierPath()
        path.lineWidth = lineWidth
        path.lineCapStyle = .round
        path.move(to: start)
        path.line(to: lineEnd)
        color.setStroke()
        path.stroke()

        let head = NSBezierPath()
        head.move(to: end)
        head.line(to: NSPoint(x: end.x - arrowLength * cos(angle - arrowAngle), y: end.y - arrowLength * sin(angle - arrowAngle)))
        head.line(to: NSPoint(x: end.x - arrowLength * cos(angle + arrowAngle), y: end.y - arrowLength * sin(angle + arrowAngle)))
        head.close()
        color.setFill()
        head.fill()
    }

    func renderFinalImage() -> NSImage? {
        var proposedRect = NSRect(origin: .zero, size: baseImage.size)
        let targetPixelsW: Int
        let targetPixelsH: Int
        let colorSpace: CGColorSpace

        if let cgBase = baseImage.cgImage(forProposedRect: &proposedRect, context: nil, hints: nil) {
            targetPixelsW = cgBase.width
            targetPixelsH = cgBase.height
            colorSpace = cgBase.colorSpace ?? (window?.screen?.colorSpace?.cgColorSpace ?? CGColorSpaceCreateDeviceRGB())
        } else {
            let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
            targetPixelsW = Int(bounds.width * scale)
            targetPixelsH = Int(bounds.height * scale)
            colorSpace = window?.screen?.colorSpace?.cgColorSpace ?? CGColorSpaceCreateDeviceRGB()
        }

        guard targetPixelsW > 0, targetPixelsH > 0,
              let cgContext = CGContext(
                data: nil,
                width: targetPixelsW,
                height: targetPixelsH,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else {
            return nil
        }

        let scaleX = CGFloat(targetPixelsW) / max(bounds.width, 1)
        let scaleY = CGFloat(targetPixelsH) / max(bounds.height, 1)
        cgContext.scaleBy(x: scaleX, y: scaleY)

        let nsContext = NSGraphicsContext(cgContext: cgContext, flipped: false)
        let previousContext = NSGraphicsContext.current
        NSGraphicsContext.current = nsContext
        defer { NSGraphicsContext.current = previousContext }

        baseImage.draw(in: bounds)
        for item in annotations {
            drawAnnotation(item)
        }

        guard let finalCG = cgContext.makeImage() else { return nil }
        let rep = NSBitmapImageRep(cgImage: finalCG)
        rep.size = bounds.size

        let result = NSImage(size: bounds.size)
        result.addRepresentation(rep)
        return result
    }

    func extractTextOffline(completion: @escaping (Result<String, Error>) -> Void) {
        let sourceImage = renderFinalImage() ?? baseImage
        var proposed = NSRect(origin: .zero, size: sourceImage.size)
        guard let cgImage = sourceImage.cgImage(forProposedRect: &proposed, context: nil, hints: nil) else {
            completion(.success(""))
            return
        }

        DispatchQueue.global(qos: .userInitiated).async {
            let request = VNRecognizeTextRequest { req, error in
                if let error = error {
                    DispatchQueue.main.async { completion(.failure(error)) }
                    return
                }
                let observations = req.results as? [VNRecognizedTextObservation] ?? []
                let lines = observations.compactMap { $0.topCandidates(1).first?.string }
                let fullText = lines.joined(separator: "\n")
                DispatchQueue.main.async { completion(.success(fullText)) }
            }
            request.recognitionLevel = .accurate
            request.usesLanguageCorrection = true
            request.recognitionLanguages = ["ru-RU", "en-US"]

            let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
            do {
                try handler.perform([request])
            } catch {
                DispatchQueue.main.async { completion(.failure(error)) }
            }
        }
    }
}

// MARK: - Окно быстрого редактора

final class EditorWindow: NSWindow {
    private enum KeyCode {
        static let backspace: UInt16 = 51
        static let forwardDelete: UInt16 = 117
        static let escape: UInt16 = 53
        static let returnKey: UInt16 = 36
        static let numpadEnter: UInt16 = 76
        static let z: UInt16 = 6
        static let c: UInt16 = 8
        static let t: UInt16 = 17
        static let num1: UInt16 = 18
        static let num2: UInt16 = 19
        static let num3: UInt16 = 20
        static let num4: UInt16 = 21
        static let num5: UInt16 = 23
        static let num6: UInt16 = 22
    }

    private enum Layout {
        static let sidePad: CGFloat = 16
        static let dockBottomMargin: CGFloat = 22
        static let dockHeight: CGFloat = 46
        static let topHeaderHeight: CGFloat = 34
        static let minWindowWidth: CGFloat = 700
        static let minWindowHeight: CGFloat = 240
    }

    private static let paletteColors: [(NSColor, String)] = [
        (NSColor(calibratedRed: 0.96, green: 0.28, blue: 0.28, alpha: 1.0), "Красный"),
        (NSColor(calibratedRed: 0.22, green: 0.62, blue: 1.00, alpha: 1.0), "Синий"),
        (NSColor(calibratedRed: 0.20, green: 0.82, blue: 0.45, alpha: 1.0), "Зелёный"),
        (NSColor(calibratedRed: 1.00, green: 0.80, blue: 0.15, alpha: 1.0), "Жёлтый"),
        (NSColor(calibratedWhite: 0.96, alpha: 1.0), "Белый")
    ]

    private let canvas: EditorCanvasView
    private let fileURL: URL
    private let actionHandler: EditorWindowActionHandling
    private let ioQueue = DispatchQueue(label: "com.quicksnap.editor.io", qos: .userInitiated)

    private var toolButtons: [AnnotationTool: DockIconButton] = [:]
    private var colorSwatches: [DockColorSwatch] = []
    private var thicknessButtons: [DockDotButton] = []

    private let strokeGroup = NSStackView()
    private let hoverBadge = NSView()
    private let hoverLabel = NSTextField(labelWithString: "")

    init(
        image: NSImage,
        fileURL: URL,
        actionHandler: EditorWindowActionHandling = DefaultEditorActionHandler()
    ) {
        self.fileURL = fileURL
        self.actionHandler = actionHandler

        let screenFrame = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1200, height: 800)
        let reservedVertical = Layout.dockHeight + Layout.dockBottomMargin + Layout.topHeaderHeight + 22
        let maxW = screenFrame.width * 0.82
        let maxH = screenFrame.height * 0.84 - reservedVertical

        let origW = max(image.size.width, 1)
        let origH = max(image.size.height, 1)
        let ratio = min(maxW / origW, maxH / origH, 1.0)
        let canvasW = origW * ratio
        let canvasH = origH * ratio

        let winW = max(canvasW + Layout.sidePad * 2, Layout.minWindowWidth)
        let winH = max(canvasH + reservedVertical, Layout.minWindowHeight)
        let winSize = NSSize(width: winW, height: winH)
        let winOrigin = NSPoint(
            x: screenFrame.midX - winSize.width / 2,
            y: screenFrame.midY - winSize.height / 2
        )

        let canvasX = round((winW - canvasW) / 2)
        let canvasY = Layout.dockBottomMargin + Layout.dockHeight + 14
        self.canvas = EditorCanvasView(
            frame: NSRect(x: canvasX, y: canvasY, width: canvasW, height: canvasH),
            image: image
        )

        super.init(
            contentRect: NSRect(origin: winOrigin, size: winSize),
            styleMask: [.titled, .closable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )

        configureWindow(size: winSize)
    }

    private func configureWindow(size winSize: NSSize) {
        title = ""
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        level = .normal
        isReleasedWhenClosed = false
        isOpaque = false
        backgroundColor = .clear
        appearance = NSAppearance(named: .darkAqua)

        let glassBackground = NSVisualEffectView(frame: NSRect(origin: .zero, size: winSize))
        glassBackground.autoresizingMask = [.width, .height]
        glassBackground.material = .hudWindow
        glassBackground.blendingMode = .behindWindow
        glassBackground.state = .active
        contentView = glassBackground

        setupHeaderTitle(in: glassBackground)

        canvas.onCropApplied = { [weak self] newSize in
            self?.resizeForCanvas(newSize)
        }

        glassBackground.addSubview(canvas)
        setupToolbar()
        setupHoverBadge()
    }

    private func setupHeaderTitle(in root: NSView) {
        let headerLabel = NSTextField(labelWithString: "QuickSnap — Быстрая разметка")
        headerLabel.font = NSFont.systemFont(ofSize: 12.5, weight: .medium)
        headerLabel.textColor = NSColor.white.withAlphaComponent(0.84)
        headerLabel.alignment = .center
        headerLabel.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(headerLabel)
        NSLayoutConstraint.activate([
            headerLabel.centerXAnchor.constraint(equalTo: root.centerXAnchor),
            headerLabel.topAnchor.constraint(equalTo: root.topAnchor, constant: 8)
        ])
    }

    private func resizeForCanvas(_ newCanvasSize: NSSize) {
        let reservedVertical = Layout.dockHeight + Layout.dockBottomMargin + Layout.topHeaderHeight + 22
        let winW = max(newCanvasSize.width + Layout.sidePad * 2, Layout.minWindowWidth)
        let winH = max(newCanvasSize.height + reservedVertical, Layout.minWindowHeight)
        let oldFrame = self.frame
        let newOrigin = NSPoint(
            x: round(oldFrame.midX - winW / 2),
            y: round(oldFrame.midY - winH / 2)
        )
        setFrame(NSRect(origin: newOrigin, size: NSSize(width: winW, height: winH)), display: true, animate: true)
        canvas.frame = NSRect(
            x: round((winW - newCanvasSize.width) / 2),
            y: Layout.dockBottomMargin + Layout.dockHeight + 14,
            width: newCanvasSize.width,
            height: newCanvasSize.height
        )
    }

    private func setupHoverBadge() {
        guard let root = self.contentView else { return }
        hoverBadge.wantsLayer = true
        hoverBadge.layer?.backgroundColor = NSColor(calibratedWhite: 0.06, alpha: 0.94).cgColor
        hoverBadge.layer?.cornerRadius = 7
        hoverBadge.layer?.masksToBounds = true
        hoverBadge.layer?.borderWidth = 0.5
        hoverBadge.layer?.borderColor = NSColor.white.withAlphaComponent(0.24).cgColor
        hoverBadge.alphaValue = 0.0
        hoverBadge.isHidden = true

        hoverLabel.textColor = .white
        hoverLabel.font = NSFont.systemFont(ofSize: 11.5, weight: .medium)
        hoverLabel.alignment = .center
        hoverLabel.translatesAutoresizingMaskIntoConstraints = false
        hoverBadge.addSubview(hoverLabel)
        NSLayoutConstraint.activate([
            hoverLabel.centerXAnchor.constraint(equalTo: hoverBadge.centerXAnchor),
            hoverLabel.centerYAnchor.constraint(equalTo: hoverBadge.centerYAnchor)
        ])

        root.addSubview(hoverBadge)
    }

    private func showHoverHint(_ text: String?, anchorView: NSView) {
        guard let root = self.contentView else { return }
        guard let text = text, !text.isEmpty else {
            hoverBadge.alphaValue = 0.0
            hoverBadge.isHidden = true
            return
        }
        hoverLabel.stringValue = text
        hoverLabel.sizeToFit()
        let badgeW = round(hoverLabel.frame.width + 18)
        let badgeH: CGFloat = 24
        let anchorFrame = anchorView.convert(anchorView.bounds, to: root)
        let x = max(Layout.sidePad, min(root.bounds.width - badgeW - Layout.sidePad, round(anchorFrame.midX - badgeW / 2)))
        let y = Layout.dockBottomMargin + Layout.dockHeight + 8
        hoverBadge.frame = NSRect(x: x, y: y, width: badgeW, height: badgeH)
        hoverBadge.isHidden = false
        hoverBadge.alphaValue = 1.0
    }

    private func setupToolbar() {
        guard let root = self.contentView else { return }

        let dockGlass = NSView()
        dockGlass.translatesAutoresizingMaskIntoConstraints = false
        dockGlass.wantsLayer = true
        dockGlass.layer?.cornerRadius = 15
        dockGlass.layer?.masksToBounds = true
        dockGlass.layer?.backgroundColor = NSColor(calibratedWhite: 0.06, alpha: 0.88).cgColor
        dockGlass.layer?.borderWidth = 1.0
        dockGlass.layer?.borderColor = NSColor.white.withAlphaComponent(0.14).cgColor

        let dock = NSStackView()
        dock.orientation = .horizontal
        dock.alignment = .centerY
        dock.spacing = 8
        dock.edgeInsets = NSEdgeInsets(top: 7, left: 10, bottom: 7, right: 10)
        dock.translatesAutoresizingMaskIntoConstraints = false

        dock.addArrangedSubview(buildToolsSection())
        dock.addArrangedSubview(makeSeparator())
        dock.addArrangedSubview(buildStrokeStyleSection())
        dock.addArrangedSubview(buildActionsSection())

        dockGlass.addSubview(dock)
        root.addSubview(dockGlass)

        NSLayoutConstraint.activate([
            dock.topAnchor.constraint(equalTo: dockGlass.topAnchor),
            dock.bottomAnchor.constraint(equalTo: dockGlass.bottomAnchor),
            dock.leadingAnchor.constraint(equalTo: dockGlass.leadingAnchor),
            dock.trailingAnchor.constraint(equalTo: dockGlass.trailingAnchor),

            dockGlass.centerXAnchor.constraint(equalTo: root.centerXAnchor),
            dockGlass.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -Layout.dockBottomMargin),
            dockGlass.heightAnchor.constraint(equalToConstant: Layout.dockHeight)
        ])

        updateToolSelection(.arrow)
    }

    private func makeSeparator() -> NSView {
        let sep = NSView()
        sep.wantsLayer = true
        sep.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.16).cgColor
        sep.translatesAutoresizingMaskIntoConstraints = false
        sep.widthAnchor.constraint(equalToConstant: 1).isActive = true
        sep.heightAnchor.constraint(equalToConstant: 20).isActive = true
        return sep
    }

    private func buildToolsSection() -> NSStackView {
        let tools = NSStackView()
        tools.orientation = .horizontal
        tools.spacing = 4
        tools.alignment = .centerY

        let toolDefs: [(AnnotationTool, String, String)] = [
            (.freehand, "pencil.tip", "Карандаш (1)"),
            (.arrow, "arrow.up.right", "Стрелка (2)"),
            (.rectangle, "rectangle", "Рамка (3)"),
            (.step, "1.circle.fill", "Шаги 1..N (4)"),
            (.blur, "square.grid.3x3.fill", "Пикселизация (5)"),
            (.crop, "crop", "Обрезать (6)")
        ]
        for (tool, sym, tip) in toolDefs {
            let btn = DockIconButton(symbolName: sym, tooltip: tip) { [weak self] in
                self?.updateToolSelection(tool)
            }
            btn.onHover = { [weak self, weak btn] hovered in
                guard let btn = btn else { return }
                self?.showHoverHint(hovered ? tip : nil, anchorView: btn)
            }
            tools.addArrangedSubview(btn)
            toolButtons[tool] = btn
        }
        return tools
    }

    private func buildStrokeStyleSection() -> NSStackView {
        strokeGroup.orientation = .horizontal
        strokeGroup.spacing = 8
        strokeGroup.alignment = .centerY

        let thickGroup = NSStackView()
        thickGroup.orientation = .horizontal
        thickGroup.spacing = 3
        thickGroup.alignment = .centerY

        let dotDefs: [(CGFloat, CGFloat, String)] = [
            (4.0, 2.0, "Тонкая линия"),
            (8.0, 3.5, "Средняя линия"),
            (12.0, 5.5, "Толстая линия")
        ]
        for (idx, (dotSize, lineVal, tip)) in dotDefs.enumerated() {
            let btn = DockDotButton(dotDiameter: dotSize, tooltip: tip) { [weak self] in
                guard let self = self else { return }
                self.canvas.lineThickness = lineVal
                self.canvas.updateSelectedStep(lineWidth: lineVal)
                for (i, tb) in self.thicknessButtons.enumerated() {
                    tb.isSelected = (i == idx)
                }
            }
            btn.onHover = { [weak self, weak btn] hovered in
                guard let btn = btn else { return }
                self?.showHoverHint(hovered ? tip : nil, anchorView: btn)
            }
            thickGroup.addArrangedSubview(btn)
            thicknessButtons.append(btn)
        }
        thicknessButtons[1].isSelected = true
        canvas.lineThickness = 3.5
        strokeGroup.addArrangedSubview(thickGroup)

        let colors = NSStackView()
        colors.orientation = .horizontal
        colors.spacing = 2
        colors.alignment = .centerY
        for (idx, (color, colorName)) in Self.paletteColors.enumerated() {
            let swatch = DockColorSwatch(color: color, name: colorName, isSelected: idx == 0) { [weak self] in
                self?.selectColor(index: idx)
            }
            swatch.onHover = { [weak self, weak swatch] hovered in
                guard let swatch = swatch else { return }
                self?.showHoverHint(hovered ? colorName : nil, anchorView: swatch)
            }
            colorSwatches.append(swatch)
            colors.addArrangedSubview(swatch)
        }
        strokeGroup.addArrangedSubview(colors)
        strokeGroup.addArrangedSubview(makeSeparator())
        return strokeGroup
    }

    private func buildActionsSection() -> NSStackView {
        let actions = NSStackView()
        actions.orientation = .horizontal
        actions.spacing = 5
        actions.alignment = .centerY

        let undoBtn = DockIconButton(symbolName: "arrow.uturn.backward", tooltip: "Отменить (⌘Z)") { [weak self] in
            self?.canvas.undo()
        }
        undoBtn.onHover = { [weak self, weak undoBtn] hovered in
            guard let undoBtn = undoBtn else { return }
            self?.showHoverHint(hovered ? "Отменить (⌘Z)" : nil, anchorView: undoBtn)
        }

        let ocrBtn = DockIconButton(symbolName: "text.viewfinder", tooltip: "Распознать текст (⌘T)") { [weak self] in
            self?.recognizeTextToClipboard()
        }
        ocrBtn.onHover = { [weak self, weak ocrBtn] hovered in
            guard let ocrBtn = ocrBtn else { return }
            self?.showHoverHint(hovered ? "Распознать текст (⌘T)" : nil, anchorView: ocrBtn)
        }

        let pinBtn = DockIconButton(symbolName: "pin.fill", tooltip: "Закрепить поверх окон") { [weak self] in
            self?.pinAndClose()
        }
        pinBtn.onHover = { [weak self, weak pinBtn] hovered in
            guard let pinBtn = pinBtn else { return }
            self?.showHoverHint(hovered ? "Закрепить стикером" : nil, anchorView: pinBtn)
        }

        let doneBtn = buildDoneButton()

        actions.addArrangedSubview(undoBtn)
        actions.addArrangedSubview(ocrBtn)
        actions.addArrangedSubview(pinBtn)
        actions.addArrangedSubview(doneBtn)
        return actions
    }

    private func buildDoneButton() -> NSView {
        let doneBtn = NSView()
        doneBtn.wantsLayer = true
        doneBtn.layer?.backgroundColor = NSColor(calibratedRed: 0.20, green: 0.50, blue: 0.89, alpha: 1.0).cgColor
        doneBtn.layer?.cornerRadius = 8
        doneBtn.layer?.borderWidth = 0.5
        doneBtn.layer?.borderColor = NSColor.white.withAlphaComponent(0.22).cgColor
        doneBtn.toolTip = "Сохранить и скопировать (⌘C / Enter)"
        doneBtn.translatesAutoresizingMaskIntoConstraints = false
        doneBtn.widthAnchor.constraint(equalToConstant: 74).isActive = true
        doneBtn.heightAnchor.constraint(equalToConstant: 32).isActive = true

        doneBtn.setAccessibilityElement(true)
        doneBtn.setAccessibilityRole(.button)
        doneBtn.setAccessibilityIdentifier("dock.action.done")
        doneBtn.setAccessibilityLabel("Готово")

        let doneLabel = NSTextField(labelWithString: "Готово")
        doneLabel.font = NSFont.systemFont(ofSize: 12.5, weight: .semibold)
        doneLabel.textColor = .white
        doneLabel.alignment = .center
        doneLabel.translatesAutoresizingMaskIntoConstraints = false
        doneBtn.addSubview(doneLabel)
        NSLayoutConstraint.activate([
            doneLabel.centerXAnchor.constraint(equalTo: doneBtn.centerXAnchor),
            doneLabel.centerYAnchor.constraint(equalTo: doneBtn.centerYAnchor)
        ])
        doneBtn.addGestureRecognizer(NSClickGestureRecognizer(target: self, action: #selector(saveAndCopy)))
        return doneBtn
    }

    private func updateToolSelection(_ active: AnnotationTool) {
        canvas.currentTool = active
        if active != .step {
            canvas.clearStepSelection()
        }
        for (tool, btn) in toolButtons {
            btn.isSelected = (tool == active)
        }
        let needsStrokeStyle = (active == .freehand || active == .arrow || active == .rectangle || active == .step)
        strokeGroup.isHidden = !needsStrokeStyle
    }

    private func selectColor(index: Int) {
        guard Self.paletteColors.indices.contains(index) else { return }
        let chosen = Self.paletteColors[index].0
        canvas.currentColor = chosen
        canvas.updateSelectedStep(color: chosen)
        for (idx, swatch) in colorSwatches.enumerated() {
            swatch.isSelected = (idx == index)
        }
    }

    private func showStatusBanner(_ message: String) {
        guard let root = self.contentView else { return }
        hoverLabel.stringValue = message
        hoverLabel.sizeToFit()
        let badgeW = round(hoverLabel.frame.width + 20)
        let badgeH: CGFloat = 26
        let x = round((root.bounds.width - badgeW) / 2)
        let y = Layout.dockBottomMargin + Layout.dockHeight + 10
        hoverBadge.frame = NSRect(x: x, y: y, width: badgeW, height: badgeH)
        hoverBadge.isHidden = false
        hoverBadge.alphaValue = 1.0

        DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) { [weak self] in
            guard let self = self, self.hoverLabel.stringValue == message else { return }
            self.hoverBadge.alphaValue = 0.0
            self.hoverBadge.isHidden = true
        }
    }

    @objc private func recognizeTextToClipboard() {
        showStatusBanner("Распознаю текст…")
        canvas.extractTextOffline { [weak self] result in
            guard let self = self else { return }
            switch result {
            case .success(let text):
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.isEmpty {
                    NSSound(named: "Funk")?.play()
                    self.showStatusBanner("Текст на снимке не найден")
                } else {
                    self.actionHandler.copyTextToPasteboard(trimmed)
                    NSSound(named: "Tink")?.play()
                    let linesCount = trimmed.components(separatedBy: .newlines).count
                    self.showStatusBanner("Скопировано строк: \(linesCount)")
                }
            case .failure:
                NSSound(named: "Funk")?.play()
                self.showStatusBanner("Ошибка распознавания")
            }
        }
    }

    private func persistImageAsync(_ image: NSImage, completion: (() -> Void)? = nil) {
        let targetURL = self.fileURL
        let handler = self.actionHandler
        ioQueue.async {
            do {
                try handler.saveImage(image, to: targetURL)
                DispatchQueue.main.async {
                    completion?()
                }
            } catch {
                DispatchQueue.main.async {
                    NSSound(named: "Funk")?.play()
                    let alert = NSAlert(error: error)
                    alert.messageText = "Не удалось сохранить скриншот"
                    alert.informativeText = "Изображение скопировано в буфер обмена, но запись файла завершилась ошибкой: \(error.localizedDescription)"
                    alert.runModal()
                    completion?()
                }
            }
        }
    }

    @objc private func pinAndClose() {
        guard let finalImage = canvas.renderFinalImage() else { return }
        actionHandler.pinScreenshot(finalImage)
        persistImageAsync(finalImage) { [weak self] in
            self?.close()
        }
    }

    @objc private func saveAndCopy() {
        guard let finalImage = canvas.renderFinalImage() else { return }
        actionHandler.copyImageToPasteboard(finalImage)
        NSSound(named: "Pop")?.play()
        persistImageAsync(finalImage) { [weak self] in
            self?.close()
        }
    }

    override func keyDown(with event: NSEvent) {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let isCmd = flags == .command

        switch event.keyCode {
        case KeyCode.backspace, KeyCode.forwardDelete:
            if !canvas.deleteSelectedStep() { close() }
        case KeyCode.escape:
            close()
        case KeyCode.returnKey, KeyCode.numpadEnter:
            saveAndCopy()
        case KeyCode.z where isCmd:
            canvas.undo()
        case KeyCode.c where isCmd:
            saveAndCopy()
        case KeyCode.t where isCmd:
            recognizeTextToClipboard()
        case KeyCode.num1 where flags.isEmpty:
            updateToolSelection(.freehand)
        case KeyCode.num2 where flags.isEmpty:
            updateToolSelection(.arrow)
        case KeyCode.num3 where flags.isEmpty:
            updateToolSelection(.rectangle)
        case KeyCode.num4 where flags.isEmpty:
            updateToolSelection(.step)
        case KeyCode.num5 where flags.isEmpty:
            updateToolSelection(.blur)
        case KeyCode.num6 where flags.isEmpty:
            updateToolSelection(.crop)
        default:
            super.keyDown(with: event)
        }
    }
}

// MARK: - Базовый контрол дока (DRY)

private class DockControlView: NSView {
    var onHover: ((Bool) -> Void)?
    private(set) var isHovered: Bool = false {
        didSet {
            guard oldValue != isHovered else { return }
            updateAppearance()
            onHover?(isHovered)
        }
    }

    private let onClick: () -> Void
    private var trackingArea: NSTrackingArea?

    init(frame: NSRect, tooltip: String, onClick: @escaping () -> Void) {
        self.onClick = onClick
        super.init(frame: frame)
        self.translatesAutoresizingMaskIntoConstraints = false
        self.widthAnchor.constraint(equalToConstant: frame.width).isActive = true
        self.heightAnchor.constraint(equalToConstant: frame.height).isActive = true
        self.toolTip = tooltip
        self.wantsLayer = true

        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(tooltip)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func updateAppearance() {}

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingArea {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways],
            owner: self,
            userInfo: nil
        )
        trackingArea = area
        addTrackingArea(area)
    }

    override func mouseEntered(with event: NSEvent) { isHovered = true }
    override func mouseExited(with event: NSEvent) { isHovered = false }
    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) {
            onClick()
        }
    }
}

// MARK: - Унифицированные кнопки 32×32 (SF Symbols 15pt Medium)

private final class DockIconButton: DockControlView {
    var isSelected: Bool = false { didSet { updateAppearance() } }
    private let imageView = NSImageView()

    init(symbolName: String, tooltip: String, onClick: @escaping () -> Void) {
        super.init(frame: NSRect(x: 0, y: 0, width: 32, height: 32), tooltip: tooltip, onClick: onClick)
        self.layer?.cornerRadius = 8

        if let sym = NSImage(systemSymbolName: symbolName, accessibilityDescription: tooltip) {
            let cfg = NSImage.SymbolConfiguration(pointSize: 15, weight: .medium)
            imageView.image = sym.withSymbolConfiguration(cfg)
        }
        imageView.contentTintColor = .white
        imageView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(imageView)
        NSLayoutConstraint.activate([
            imageView.centerXAnchor.constraint(equalTo: centerXAnchor),
            imageView.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
        updateAppearance()
    }

    override func updateAppearance() {
        if isSelected {
            layer?.backgroundColor = NSColor.white.withAlphaComponent(0.22).cgColor
            layer?.borderWidth = 1.0
            layer?.borderColor = NSColor.white.withAlphaComponent(0.32).cgColor
            imageView.alphaValue = 1.0
        } else if isHovered {
            layer?.backgroundColor = NSColor.white.withAlphaComponent(0.12).cgColor
            layer?.borderWidth = 0.0
            imageView.alphaValue = 1.0
        } else {
            layer?.backgroundColor = NSColor.clear.cgColor
            layer?.borderWidth = 0.0
            imageView.alphaValue = 0.85
        }
    }
}

private final class DockDotButton: DockControlView {
    var isSelected: Bool = false { didSet { updateAppearance() } }
    private let dotView = NSView()

    init(dotDiameter: CGFloat, tooltip: String, onClick: @escaping () -> Void) {
        super.init(frame: NSRect(x: 0, y: 0, width: 26, height: 32), tooltip: tooltip, onClick: onClick)
        self.layer?.cornerRadius = 8

        dotView.wantsLayer = true
        dotView.layer?.backgroundColor = NSColor.white.cgColor
        dotView.layer?.cornerRadius = dotDiameter / 2
        dotView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(dotView)
        NSLayoutConstraint.activate([
            dotView.centerXAnchor.constraint(equalTo: centerXAnchor),
            dotView.centerYAnchor.constraint(equalTo: centerYAnchor),
            dotView.widthAnchor.constraint(equalToConstant: dotDiameter),
            dotView.heightAnchor.constraint(equalToConstant: dotDiameter)
        ])
        updateAppearance()
    }

    override func updateAppearance() {
        if isSelected {
            layer?.backgroundColor = NSColor.white.withAlphaComponent(0.22).cgColor
            layer?.borderWidth = 1.0
            layer?.borderColor = NSColor.white.withAlphaComponent(0.30).cgColor
            dotView.alphaValue = 1.0
        } else if isHovered {
            layer?.backgroundColor = NSColor.white.withAlphaComponent(0.11).cgColor
            layer?.borderWidth = 0.0
            dotView.alphaValue = 0.75
        } else {
            layer?.backgroundColor = NSColor.clear.cgColor
            layer?.borderWidth = 0.0
            dotView.alphaValue = 0.35
        }
    }
}

private final class DockColorSwatch: DockControlView {
    var isSelected: Bool { didSet { updateAppearance() } }
    private let circle = NSView()
    private let ring = NSView()

    init(color: NSColor, name: String, isSelected: Bool, onClick: @escaping () -> Void) {
        self.isSelected = isSelected
        super.init(frame: NSRect(x: 0, y: 0, width: 26, height: 26), tooltip: name, onClick: onClick)

        ring.wantsLayer = true
        ring.layer?.cornerRadius = 11
        ring.layer?.borderWidth = 1.5
        ring.layer?.borderColor = NSColor.white.cgColor
        ring.translatesAutoresizingMaskIntoConstraints = false
        addSubview(ring)

        circle.wantsLayer = true
        circle.layer?.backgroundColor = color.cgColor
        circle.layer?.cornerRadius = 8.5
        circle.layer?.borderWidth = 1.0
        circle.layer?.borderColor = NSColor.black.withAlphaComponent(0.35).cgColor
        circle.translatesAutoresizingMaskIntoConstraints = false
        addSubview(circle)

        NSLayoutConstraint.activate([
            ring.centerXAnchor.constraint(equalTo: centerXAnchor),
            ring.centerYAnchor.constraint(equalTo: centerYAnchor),
            ring.widthAnchor.constraint(equalToConstant: 22),
            ring.heightAnchor.constraint(equalToConstant: 22),

            circle.centerXAnchor.constraint(equalTo: centerXAnchor),
            circle.centerYAnchor.constraint(equalTo: centerYAnchor),
            circle.widthAnchor.constraint(equalToConstant: 17),
            circle.heightAnchor.constraint(equalToConstant: 17)
        ])
        updateAppearance()
    }

    override func updateAppearance() {
        ring.isHidden = !isSelected
        circle.layer?.transform = isHovered ? CATransform3DMakeScale(1.12, 1.12, 1.0) : CATransform3DIdentity
    }
}