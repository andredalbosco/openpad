import CoreGraphics
import PDFKit

final class InkAnnotation: PDFAnnotation {
    @TaskLocal private static var appearanceDocument: ObjectIdentifier?
    private var outline: CGPath?

    @discardableResult
    static func add(path: CGPath, to page: PDFPage) -> InkAnnotation? {
        let bounds = path.boundingBoxOfPath
        guard !bounds.isEmpty, !bounds.isInfinite, let outline = path.copy() else { return nil }
        let annotation = InkAnnotation(bounds: bounds, forType: .stamp, withProperties: nil)
        annotation.outline = outline
        annotation.shouldDisplay = true
        annotation.shouldPrint = true
        page.addAnnotation(annotation)
        return annotation
    }

    // PDFKit asks for unrotated page coordinates when encoding an appearance stream.
    // Its display callback instead supplies a context relative to the selected display box.
    static func dataRepresentation(of document: PDFDocument) -> Data? {
        $appearanceDocument.withValue(ObjectIdentifier(document)) {
            document.dataRepresentation()
        }
    }

    override func draw(with box: PDFDisplayBox, in context: CGContext) {
        guard let outline else {
            super.draw(with: box, in: context)
            return
        }
        context.saveGState()
        if let page, let document = page.document, Self.appearanceDocument != ObjectIdentifier(document) {
            page.transform(context, for: box)
        }
        context.setFillColor(gray: 0, alpha: 1)
        context.addPath(outline)
        context.fillPath()
        context.restoreGState()
    }
}
