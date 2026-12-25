import WebKit

@MainActor struct WebComponentDOM {
    let className: String
    let indexAttribute: String

    private var arguments: [String: Any] { ["className": className, "indexAttribute": indexAttribute] }

    func frames(in webView: WKWebView) async throws -> [String: CGRect] {
        let result = try await webView.callAsyncJavaScript("""
        return Array.from(document.getElementsByClassName(className), element => {
            const rect = element.getBoundingClientRect();
            return { index: element.getAttribute(indexAttribute), x: rect.left + window.scrollX,
                y: rect.top + window.scrollY, width: rect.width, height: rect.height };
        });
        """, arguments: arguments, contentWorld: .defaultClient)
        guard let entries = result as? [[String: Any]] else { return [:] }
        let scale = webView.scrollView.zoomScale
        var frames: [String: CGRect] = [:]
        for entry in entries {
            guard let index = entry["index"] as? String, !index.isEmpty, frames[index] == nil,
                  let x = entry["x"] as? Double, let y = entry["y"] as? Double,
                  let width = entry["width"] as? Double, let height = entry["height"] as? Double,
                  x.isFinite, y.isFinite, width.isFinite, height.isFinite, width > 0, height > 0 else { continue }
            frames[index] = CGRect(x: CGFloat(x) * scale, y: CGFloat(y) * scale,
                                   width: CGFloat(width) * scale, height: CGFloat(height) * scale)
        }
        return frames
    }

    func resize(index: String, size: CGSize, marginLeft: CGFloat?, in webView: WKWebView) async throws {
        var parameters = arguments
        parameters["index"] = index
        parameters["width"] = Double(size.width)
        parameters["height"] = Double(size.height)
        if let marginLeft { parameters["left"] = Double(marginLeft) }
        _ = try await webView.callAsyncJavaScript("""
        for (const element of document.getElementsByClassName(className)) {
            if (element.getAttribute(indexAttribute) !== index) continue;
            element.style.width = width + 'px';
            element.style.height = height + 'px';
            if (typeof left !== 'undefined') element.style.marginLeft = left + 'px';
        }
        """, arguments: parameters, contentWorld: .defaultClient)
    }
}
