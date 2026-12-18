import ImageIO
import MFlowCore
import PDFKit
import Synchronization
import UniformTypeIdentifiers

struct AttachmentInfo: Codable, Hashable, Sendable {
    var pageCount: Int?
    var width: Double?
    var height: Double?
    var isImage = false
    var isLocked = false
    var textPages: [String] = []
    var indexedPages: Int?
    var summary: Self {
        guard !textPages.isEmpty else { return self }
        var copy = self
        copy.indexedPages = textPages.count
        copy.textPages = []
        return copy
    }
    var isPlot: Bool {
        if isImage { return true }
        guard pageCount == 1, let width, let height, width > 0, height > 0 else { return false }
        // PDF dimensions are in points. Allow two points around rounded A4 sizes in either orientation.
        return abs(min(width, height) - 595.28) > 2 || abs(max(width, height) - 841.89) > 2
    }
    var aspect: Double { max(1, width ?? 4) / max(1, height ?? 3) }
    var text: String { textPages.joined(separator: "\n") }
}

actor AttachmentRenderer {
    static let shared = AttachmentRenderer()
    private nonisolated let rasters = Mutex(NSCache<NSString, CGImage>())

    init() { rasters.withLock { $0.totalCostLimit = 96 * 1024 * 1024 } }

    private nonisolated func rasterKey(_ url: URL, page: Int, pixelWidth: Int, maxDimension: Int) -> (String, Int) {
        let width = min(maxDimension, max(16, ((pixelWidth + 15) / 16) * 16))
        return ("\(url.path)|\(page)|\(width)|\(maxDimension)", width)
    }

    // A returning row can draw a resident image in its first layout pass.
    // The lock covers only the memory cache. File I/O and decoding stay on the actor.
    nonisolated func cachedImage(_ url: URL, page: Int = 0, pixelWidth: Int, maxDimension: Int = 4096) -> CGImage? {
        let (key, _) = rasterKey(url, page: page, pixelWidth: pixelWidth, maxDimension: maxDimension)
        return rasters.withLock { $0.object(forKey: key as NSString) }
    }

    func inspect(_ url: URL, pdf: Bool) -> AttachmentInfo {
        if pdf {
            guard let document = PDFDocument(url: url) else { return AttachmentInfo() }
            guard !document.isLocked else { return AttachmentInfo(isLocked: true) }
            guard let page = document.page(at: 0)?.pageRef else { return AttachmentInfo() }
            let size = Self.displaySize(of: page)
            return AttachmentInfo(pageCount: document.pageCount, width: size.width, height: size.height)
        }
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Double,
              let height = properties[kCGImagePropertyPixelHeight] as? Double else { return AttachmentInfo() }
        let swap = (5...8).contains(properties[kCGImagePropertyOrientation] as? Int ?? 1)
        return AttachmentInfo(width: swap ? height : width, height: swap ? width : height, isImage: true)
    }

    static func extractText(_ url: URL) async -> [String] {
        await Task.detached(priority: .utility) {
            guard let document = PDFDocument(url: url), !document.isLocked else { return [] }
            return (0..<document.pageCount).map { document.page(at: $0)?.string ?? "" }
        }.value
    }

    private static func displaySize(of page: CGPDFPage) -> CGSize {
        let box = page.getBoxRect(.cropBox).intersection(page.getBoxRect(.mediaBox))
        let swap = abs(page.rotationAngle) % 180 == 90
        return swap ? CGSize(width: box.height, height: box.width) : box.size
    }

    /// Width is expressed in backing pixels; cap the longest side for unusually tall plots.
    func image(_ url: URL, pdf: Bool, page index: Int = 0, pixelWidth: Int, maxDimension: Int = 4096) -> CGImage? {
        let (key, width) = rasterKey(url, page: index, pixelWidth: pixelWidth, maxDimension: maxDimension)
        if let hit = rasters.withLock({ $0.object(forKey: key as NSString) }) { return hit }
        let image: CGImage?
        if pdf {
            guard let doc = PDFDocument(url: url), !doc.isLocked, let page = doc.page(at: index)?.pageRef else { return nil }
            let natural = Self.displaySize(of: page)
            guard natural.width.isFinite, natural.height.isFinite, natural.width > 0, natural.height > 0 else { return nil }
            let factor = min(Double(width) / natural.width, Double(maxDimension) / natural.height)
            let w = max(1, Int((natural.width * factor).rounded()))
            let h = max(1, Int((natural.height * factor).rounded()))
            guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
            let rect = CGRect(x: 0, y: 0, width: w, height: h)
            ctx.setFillColor(gray: 1, alpha: 1)
            ctx.fill(rect)
            ctx.setAllowsAntialiasing(true)
            ctx.interpolationQuality = .high
            // CGPDFPage's fitting transform does not magnify small page boxes.
            // Rotate and translate in page points, then scale points to backing pixels.
            ctx.scaleBy(x: CGFloat(w) / natural.width, y: CGFloat(h) / natural.height)
            ctx.concatenate(page.getDrawingTransform(.cropBox, rect: CGRect(origin: .zero, size: natural),
                                                     rotate: 0, preserveAspectRatio: true))
            ctx.clip(to: page.getBoxRect(.cropBox))
            ctx.drawPDFPage(page)
            image = ctx.makeImage()
        } else {
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
            let info = inspect(url, pdf: false)
            let longest = min(Double(maxDimension), ceil(Double(width) * max(1, 1 / info.aspect)))
            let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                              kCGImageSourceCreateThumbnailWithTransform: true,
                                              kCGImageSourceShouldCacheImmediately: true,
                                              kCGImageSourceThumbnailMaxPixelSize: Int(longest)]
            image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        }
        if let image { rasters.withLock { $0.setObject(image, forKey: key as NSString, cost: image.bytesPerRow * image.height) } }
        return image
    }

    func png(_ url: URL, pdf: Bool, pixelWidth: Int = 2048, maxDimension: Int = 4096) -> Data? {
        guard let cg = image(url, pdf: pdf, pixelWidth: pixelWidth, maxDimension: maxDimension) else { return nil }
        let bytes = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(bytes, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, cg, nil)
        return CGImageDestinationFinalize(dest) ? (bytes as Data) : nil
    }

    /// Two backing pixels per point for a 500-point conversation card.
    func thumbnail(_ url: URL, pdf: Bool) -> Data? {
        png(url, pdf: pdf, pixelWidth: 1024, maxDimension: 1024)
    }
}
