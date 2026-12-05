import PDFKit
import UIKit

enum PDFHighlight {
    static func lines(in selection: PDFSelection, document: PDFDocument) -> [(page: PDFPage, bounds: CGRect)] {
        var result: [(PDFPage, CGRect)] = []
        for line in selection.selectionsByLine() {
            for page in line.pages where page.document === document {
                let bounds = line.bounds(for: page)
                guard !bounds.isEmpty, !bounds.isInfinite, bounds.minX.isFinite, bounds.minY.isFinite,
                      bounds.maxX.isFinite, bounds.maxY.isFinite else { continue }
                result.append((page, bounds))
            }
        }
        return result
    }

    static func annotation(for bounds: CGRect) -> PDFAnnotation {
        let annotation = PDFAnnotation(bounds: bounds, forType: .highlight, withProperties: nil)
        annotation.color = .yellow
        let w = bounds.width, h = bounds.height
        annotation.quadrilateralPoints = [CGPoint(x: 0, y: h), CGPoint(x: w, y: h),
                                          .zero, CGPoint(x: w, y: 0)].map { NSValue(cgPoint: $0) }
        annotation.shouldDisplay = true
        annotation.shouldPrint = true
        return annotation
    }
}
