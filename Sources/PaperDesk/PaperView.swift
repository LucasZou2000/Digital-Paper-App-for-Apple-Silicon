import AppKit
import PDFKit

/// Only the scroll geometry spans the whole book. One movable surface paints
/// the visible PDF pages and a small margin, never an image per page.
@MainActor final class PaperView: NSScrollView {
    static let pageChanged = Notification.Name("PaperDeskPageChanged")
    private final class Strip: NSView {
        override var isFlipped: Bool { true }
    }
    private final class Surface: NSView {
        weak var owner: PaperView?
        override var isFlipped: Bool { true }
        override func draw(_ dirtyRect: NSRect) {
            guard let context = NSGraphicsContext.current?.cgContext else { return }
            owner?.paint(context)
        }
    }

    private let strip = Strip()
    private let surface = Surface()
    private var sizes = [CGSize]()
    private var frames = [CGRect]()
    private var lastSize = CGSize.zero
    private var viewport = CGRect.zero
    private var arranging = false
    private var index = 0
    private var scale: CGFloat = 1
    private var anchor: (page: PDFPage, point: CGPoint)?
    private(set) var currentSelection: PDFSelection?
    var autoScales = true { didSet { arrange() } }
    var scaleFactor: CGFloat {
        get { scale }
        set { scale = min(6, max(0.15, newValue)); autoScales = false }
    }
    var currentPage: PDFPage? { document?.page(at: index) }
    var visiblePages: [PDFPage] {
        let rect = documentVisibleRect
        return intersecting(rect).compactMap { frames[$0].intersects(rect) ? document?.page(at: $0) : nil }
    }

    var document: PDFDocument? {
        didSet {
            currentSelection = nil
            anchor = nil
            index = 0
            frames.removeAll()
            sizes.removeAll()
            if let doc = document {
                let ref = doc.documentRef
                sizes = (0..<doc.pageCount).map { i in
                    let page = ref?.page(at: i + 1)
                    let box = page?.getBoxRect(.cropBox) ?? doc.page(at: i)?.bounds(for: .cropBox) ?? .zero
                    guard box.width > 0, box.height > 0, box.width < 100_000, box.height < 100_000
                    else { return CGSize(width: 595, height: 842) }
                    let angle = page.map { Int($0.rotationAngle) } ?? doc.page(at: i)?.rotation ?? 0
                    return angle % 180 == 0 ? box.size : CGSize(width: box.height, height: box.width)
                }
            }
            arrange()
        }
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        hasVerticalScroller = true
        hasHorizontalScroller = true
        autohidesScrollers = true
        backgroundColor = .windowBackgroundColor
        documentView = strip
        surface.owner = self
        strip.addSubview(surface)
        setAccessibilityLabel("PDF 阅读区")
    }

    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        if lastSize != contentSize { arrange() }
    }

    private func arrange() {
        guard !arranging else { return }
        arranging = true
        defer { arranging = false }
        let area = contentSize
        lastSize = area
        guard area.width > 0, area.height > 0, !sizes.isEmpty else {
            surface.frame = .zero
            strip.frame = .zero
            frames.removeAll()
            viewport = .zero
            return
        }
        // The center of the old viewport may be part way through a long page.
        // Preserve that point while zooming, resizing or opening the find bar.
        var center: CGPoint?
        if frames.indices.contains(index), !viewport.isEmpty {
            let old = frames[index]
            center = CGPoint(x: (viewport.midX - old.minX) / old.width,
                             y: (viewport.midY - old.minY) / old.height)
        }
        let widest = sizes.map(\.width).max() ?? 1
        if autoScales { scale = max(0.01, (area.width - 16) / widest) }
        let width = max(area.width, widest * scale + 16)
        var top: CGFloat = 8
        frames = sizes.map { size in
            let w = size.width * scale, h = size.height * scale
            let rect = CGRect(x: (width - w) / 2, y: top, width: w, height: h)
            top += h + 8
            return rect
        }
        strip.frame.size = CGSize(width: width, height: max(area.height, top))
        let frame = frames[index]
        if let center {
            let x = frame.minX + frame.width * center.x - area.width / 2
            let y = frame.minY + frame.height * center.y - area.height / 2
            position(index, x: x, y: y)
        } else { reveal(index) }
    }

    override func reflectScrolledClipView(_ clipView: NSClipView) {
        super.reflectScrolledClipView(clipView)
        guard !arranging, !frames.isEmpty, lastSize == contentSize, viewport != documentVisibleRect else { return }
        updateSurface()
    }

    private func firstPage(at y: CGFloat) -> Int {
        var lo = 0, hi = frames.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if frames[mid].maxY < y { lo = mid + 1 }
            else { hi = mid }
        }
        return min(lo, max(0, frames.count - 1))
    }

    private func intersecting(_ rect: CGRect) -> Range<Int> {
        guard !frames.isEmpty else { return 0..<0 }
        return firstPage(at: rect.minY)..<(firstPage(at: rect.maxY) + 1)
    }

    private func updateSurface(focus: Int? = nil) {
        let visible = documentVisibleRect
        guard !visible.isEmpty else { return }
        viewport = visible
        if arranging || !surface.frame.contains(visible) {
            let bounds = visible.insetBy(dx: -96, dy: -180).integral.intersection(strip.bounds)
            surface.frame = bounds.isNull ? .zero : bounds
            surface.needsDisplay = true
        }
        let next = focus ?? firstPage(at: visible.midY)
        if next != index {
            index = next
            NotificationCenter.default.post(name: Self.pageChanged, object: self)
        }
    }

    private func paint(_ context: CGContext) {
        let rect = surface.frame
        for i in intersecting(rect) where frames[i].intersects(rect) {
            guard let page = document?.page(at: i) else { continue }
            let box = frames[i].offsetBy(dx: -rect.minX, dy: -rect.minY)
            context.saveGState()
            context.clip(to: box)
            context.setFillColor(CGColor.white)
            context.fill(box)
            context.translateBy(x: box.minX, y: box.maxY)
            context.scaleBy(x: scale, y: -scale)
            page.draw(with: .cropBox, to: context)
            currentSelection?.draw(for: page, with: .cropBox, active: true)
            context.restoreGState()
        }
    }

    private func reveal(_ i: Int, point: CGPoint? = nil) {
        guard frames.indices.contains(i) else { return }
        let box = frames[i], area = contentSize
        let x = point.map { box.minX + $0.x * scale } ?? box.midX
        let y = point.map { box.maxY - $0.y * scale - area.height / 3 }
            ?? (box.minY - max(8, (area.height - box.height) / 2))
        position(i, x: x - area.width / 2, y: y)
    }

    private func position(_ i: Int, x: CGFloat, y: CGFloat) {
        let area = contentSize
        let origin = CGPoint(x: max(0, min(strip.bounds.width - area.width, x)),
                             y: max(0, min(strip.bounds.height - area.height, y)))
        // Multiple pages can share one scroll position at low magnification.
        // An explicit jump still needs to update the page number.
        let layingOut = arranging
        arranging = true
        contentView.scroll(to: origin)
        reflectScrolledClipView(contentView)
        arranging = layingOut
        updateSurface(focus: i)
    }

    func go(to page: PDFPage) {
        guard let doc = document, page.document === doc else { return }
        let i = doc.index(for: page)
        guard sizes.indices.contains(i) else { return }
        if frames.isEmpty { index = i }
        else { reveal(i) }
    }

    func go(to destination: PDFDestination) {
        guard let page = destination.page, let doc = document, page.document === doc else { return }
        let point = destination.point.applying(page.transform(for: .cropBox))
        let i = doc.index(for: page)
        guard sizes.indices.contains(i) else { return }
        if CGRect(origin: .zero, size: sizes[i]).insetBy(dx: -1, dy: -1).contains(point) {
            reveal(i, point: point)
        } else { go(to: page) }
    }

    func go(to selection: PDFSelection) {
        guard let page = selection.pages.first else { return }
        let rect = selection.bounds(for: page)
        go(to: PDFDestination(page: page, at: CGPoint(x: rect.midX, y: rect.midY)))
    }

    func turn(_ step: Int) {
        let next = index + step
        if frames.indices.contains(next) { reveal(next) }
    }

    override func magnify(with event: NSEvent) { scaleFactor *= 1 + event.magnification }

    func setCurrentSelection(_ selection: PDFSelection?) {
        currentSelection = selection
        surface.needsDisplay = true
    }

    override var acceptsFirstResponder: Bool { true }
    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 123: turn(-1)
        case 124: turn(1)
        default: super.keyDown(with: event)
        }
    }

    private func hit(_ event: NSEvent) -> (page: PDFPage, point: CGPoint)? {
        let p = strip.convert(event.locationInWindow, from: nil)
        let i = firstPage(at: p.y)
        guard frames.indices.contains(i), frames[i].contains(p), let page = document?.page(at: i) else { return nil }
        let point = CGPoint(x: (p.x - frames[i].minX) / scale, y: (frames[i].maxY - p.y) / scale)
        return (page, point.applying(page.transform(for: .cropBox).inverted()))
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        anchor = hit(event)
        setCurrentSelection(nil)
        if event.clickCount == 2, let anchor {
            setCurrentSelection(anchor.page.selectionForWord(at: anchor.point))
        }
    }

    override func mouseDragged(with event: NSEvent) {
        strip.autoscroll(with: event)
        guard let anchor, let end = hit(event) else { return }
        setCurrentSelection(document?.selection(from: anchor.page, at: anchor.point, to: end.page, at: end.point))
    }

    override func mouseUp(with event: NSEvent) {
        defer { anchor = nil }
        guard currentSelection == nil, let anchor, let annotation = anchor.page.annotation(at: anchor.point) else { return }
        if let target = annotation.destination ?? (annotation.action as? PDFActionGoTo)?.destination { go(to: target) }
    }

    @objc func copy(_ sender: Any?) {
        guard let text = currentSelection?.string, !text.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}
