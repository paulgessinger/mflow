import CGtk
import Foundation

/// Draws the pages of PDFs with PDF.js, which comes with WebKit and runs in its separate, locked-down process.
final class PDFRenderer {
    nonisolated struct Pages: Decodable, Sendable {
        let count: Int
        let images: [Data]
    }

    /// What the web view may load. Everything else is refused.
    private final class Source {
        var document = Data()
        /// WebKit remembers what it loaded from an address, so every document has its own.
        var path = ""
    }

    private let source = Source()
    private var view: Widget?
    private var last: Task<Pages?, Never>?
    private var rest: Task<Void, Never>?

    isolated deinit { if let view { g_object_unref(view) } }

    /// The only page if there is one, for showing it large, and otherwise small pictures of the first four.
    /// Returns nothing for files that are broken or need a password.
    func render(_ file: URL) async -> Pages? {
        rest?.cancel()
        let work = Task { [last] in
            _ = await last?.value
            return await draw(file)
        }
        last = work
        let pages = await work.value
        // The web process takes memory, so let it go when no more PDFs come.
        rest?.cancel()
        rest = Task { [weak self] in
            try? await Task.sleep(for: .seconds(20))
            guard !Task.isCancelled, let self, let view = self.view else { return }
            self.view = nil
            g_object_unref(view)
        }
        return pages
    }

    private func draw(_ file: URL) async -> Pages? {
        guard let document = await Self.read(file) else { return nil }
        source.document = document
        source.path = "/document/\(UUID().uuidString)"
        defer { source.document = Data() }
        guard let text = await run(Self.script.replacing("/document", with: source.path)) else {
            // The file may be broken, but so may the web process, so start the next one afresh.
            if let view { g_object_unref(view) }
            view = nil
            return nil
        }
        return await Self.decode(text)
    }

    @concurrent private static func read(_ file: URL) async -> Data? { try? Data(contentsOf: file) }
    @concurrent private static func decode(_ text: String) async -> Pages? { try? JSONDecoder().decode(Pages.self, from: Data(text.utf8)) }

    private func run(_ script: String) async -> String? {
        let view = view ?? makeView()
        self.view = view
        g_object_ref(view)
        defer { g_object_unref(view) }
        // WebKit forgets calls made before the page is there.
        for _ in 0..<1000 where webkit_web_view_is_loading(cast(view)) != 0 { try? await Task.sleep(for: .milliseconds(10)) }
        return await withCheckedContinuation { done in
            webkit_web_view_call_async_javascript_function(cast(view), script, -1, nil, nil, nil, nil, whenReady, then { result in
                var error: UnsafeMutablePointer<GError>?
                defer { g_clear_error(&error) }
                let value = webkit_web_view_call_async_javascript_function_finish(cast(view), result, &error)
                #if DEBUG
                if let error { print("PDF:", String(cString: error.pointee.message)) }
                #endif
                guard let value, let text = jsc_value_to_string(value) else {
                    done.resume(returning: nil)
                    return
                }
                defer { g_free(text); g_object_unref(value.address) }
                done.resume(returning: String(cString: text))
            })
        }
    }

    private func makeView() -> Widget {
        let view = mflow_pdf_view({ request, source in
            nonisolated(unsafe) let (request, source) = (request!, source!)
            MainActor.assumeIsolated { PDFRenderer.answer(request, Unmanaged<Source>.fromOpaque(source).takeUnretainedValue()) }
        }, Unmanaged.passRetained(source).toOpaque(), { Unmanaged<AnyObject>.fromOpaque($0!).release() })!
        g_object_ref_sink(view)
        webkit_web_view_load_uri(cast(view), "mflow-pdf://app/page")
        return view
    }

    private static func answer(_ request: OpaquePointer, _ source: Source) {
        let path = String(cString: webkit_uri_scheme_request_get_path(request))
        let bytes: OpaquePointer?, type: String
        switch path {
        case "/page": (bytes, type) = (copy(Data(page.utf8)), "text/html")
        case "/start.mjs": (bytes, type) = (copy(Data(start.utf8)), "text/javascript")
        case source.path: (bytes, type) = (copy(source.document), "application/octet-stream")
        default:
            // WebKit's own copy of PDF.js.
            bytes = g_resources_lookup_data("/org/webkit/pdfjs" + path, GResourceLookupFlags(rawValue: 0), nil)
            type = path.hasSuffix(".mjs") ? "text/javascript" : path.hasSuffix(".wasm") ? "application/wasm" : "application/octet-stream"
        }
        guard let bytes else {
            let error = g_error_new_literal(g_quark_from_string("mflow-pdf"), 404, "Not found")
            webkit_uri_scheme_request_finish_error(request, error)
            g_error_free(error)
            return
        }
        let stream = g_memory_input_stream_new_from_bytes(bytes)
        webkit_uri_scheme_request_finish(request, stream, gint64(g_bytes_get_size(bytes)), type)
        g_object_unref(stream)
        g_bytes_unref(bytes)
    }

    private static func copy(_ data: Data) -> OpaquePointer? { data.withUnsafeBytes { g_bytes_new($0.baseAddress, gsize($0.count)) } }

    private static let page = """
    <!doctype html><meta http-equiv="Content-Security-Policy" content="default-src 'none'; script-src mflow-pdf: 'wasm-unsafe-eval'; \
    worker-src mflow-pdf:; connect-src mflow-pdf:; img-src data: blob:; font-src data: blob:; style-src 'unsafe-inline'">
    <script type="module" src="mflow-pdf://app/start.mjs"></script>
    """
    private static let start = """
    import * as pdfjs from 'mflow-pdf://app/build/pdf.mjs';
    pdfjs.GlobalWorkerOptions.workerSrc = 'mflow-pdf://app/build/pdf.worker.mjs';
    window.pdfjs = pdfjs;
    """
    private static let script = """
    for (let i = 0; i < 500 && !window.pdfjs; i++) await new Promise(resolve => setTimeout(resolve, 20));
    const base = 'mflow-pdf://app/web/';
    const loading = window.pdfjs.getDocument({url: 'mflow-pdf://app/document', cMapUrl: base + 'cmaps/', cMapPacked: true,
        standardFontDataUrl: base + 'standard_fonts/', wasmUrl: base + 'wasm/', isEvalSupported: false, disableRange: true, disableStream: true});
    const timer = setTimeout(() => loading.destroy(), 20000);
    try {
        const pdf = await loading.promise, count = pdf.numPages, images = [];
        for (let number = 1; number <= (count === 1 ? 1 : Math.min(count, 4)); number++) {
            const page = await pdf.getPage(number), size = page.getViewport({scale: 1});
            const scale = count === 1 ? Math.min(1000 / size.width, 1400 / size.height) : Math.min(320 / size.width, 320 / size.height);
            const viewport = page.getViewport({scale}), canvas = document.createElement('canvas');
            canvas.width = Math.ceil(viewport.width);
            canvas.height = Math.ceil(viewport.height);
            await page.render({canvasContext: canvas.getContext('2d'), viewport, intent: 'print'}).promise;
            images.push(canvas.toDataURL('image/png').split(',')[1]);
        }
        return JSON.stringify({count, images});
    } finally {
        clearTimeout(timer);
        await loading.destroy();
    }
    """
}
