import Foundation

enum TestPDF {
    /// Distinct corner colors make rotation, crop origin and vertical orientation independently observable.
    static func write(to url: URL, pages: Int = 1, rotation: Int = 0) throws {
        let commands = """
        0 1 0 rg 0 0 400 300 re f
        1 0 0 rg 50 50 120 60 re f
        0 0 1 rg 170 50 120 60 re f
        1 1 0 rg 50 110 120 60 re f
        0 1 1 rg 170 110 120 60 re f
        BT /F1 9 Tf 0 0 0 rg 95 125 Td (beam residual) Tj ET
        """
        var objects = [
            "<< /Type /Catalog /Pages 2 0 R >>",
            "<< /Type /Pages /Count \(pages) /Kids [\((0..<pages).map { "\(5 + $0) 0 R" }.joined(separator: " "))] >>",
            "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
            "<< /Length \(commands.utf8.count) >>\nstream\n\(commands)\nendstream"
        ]
        for _ in 0..<pages {
            objects.append("<< /Type /Page /Parent 2 0 R /MediaBox [0 0 400 300] /CropBox [50 50 290 170] /Rotate \(rotation) /Resources << /Font << /F1 3 0 R >> >> /Contents 4 0 R >>")
        }
        var bytes = Data("%PDF-1.4\n".utf8)
        var offsets = [0]
        for (index, object) in objects.enumerated() {
            offsets.append(bytes.count)
            bytes.append(Data("\(index + 1) 0 obj\n\(object)\nendobj\n".utf8))
        }
        let start = bytes.count
        bytes.append(Data("xref\n0 \(objects.count + 1)\n0000000000 65535 f \n".utf8))
        for offset in offsets.dropFirst() { bytes.append(Data(String(format: "%010d 00000 n \n", offset).utf8)) }
        bytes.append(Data("trailer\n<< /Size \(objects.count + 1) /Root 1 0 R >>\nstartxref\n\(start)\n%%EOF\n".utf8))
        try bytes.write(to: url)
    }
}
