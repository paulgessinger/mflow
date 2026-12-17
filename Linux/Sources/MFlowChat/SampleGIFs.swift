import Foundation

/// A few drawn GIFs, for trying the interface and running tests without GIPHY.
package struct SampleGIFs: GIFSource {
    package init() {}
    package func isAvailable() async -> Bool { true }

    package func find(_ words: String, from offset: Int) async throws -> [GIF] {
        guard offset < 24 else { return [] }
        let all = [("ball", "Jumping ball", 200.0 / 130), ("bars", "Dancing bars", 160.0 / 200), ("ring", "Waiting dots", 1.0)]
        return (0..<12).map { all[($0 + offset) % 3] }.enumerated().compactMap { index, item in
            guard words.isEmpty || item.1.localizedCaseInsensitiveContains(words) else { return nil }
            return GIF(address: URL(string: "https://media.giphy.com/media/\(item.0)/200.gif")!, title: item.1,
                       preview: URL(string: "https://media.giphy.com/media/\(item.0)/200w_d.gif?n=\(offset + index)")!, ratio: item.2)
        }
    }

    package func data(_ url: URL) async throws -> Data {
        guard GIF.accepts(url), let drawing = Self.drawings[url.deletingLastPathComponent().lastPathComponent] else { throw URLError(.fileDoesNotExist) }
        return Data(base64Encoded: drawing)!
    }

    private static let drawings = [
        "ball": """
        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\
        qhl4uXXqFXm2OMc4R7cpUQAAOw==
        """,
        "bars": """
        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
        """,
        "ring": """
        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
        """,
    ]
}
