import UIKit
import WebKit

public enum HPKWebViewEvent {
    case initialized
    case didStart(WKNavigation?)
    case didRedirect(WKNavigation?)
    case didCommit(WKNavigation?)
    case didFinish(WKNavigation?)
    case didFail(WKNavigation?, Error, provisional: Bool)
    case processDidTerminate
    case contentSizeDidChange(old: CGSize, new: CGSize)
    case willLayoutComponents
    case willShow, didShow
}

@MainActor open class HPKWebView: WKWebView, HPKViewProtocol {
    public required override init(frame: CGRect, configuration: WKWebViewConfiguration) {
        super.init(frame: frame, configuration: configuration)
    }

    public required init?(coder: NSCoder) { super.init(coder: coder) }

    open func componentViewWillLeavePool() {}
    open func componentViewWillEnterPool() {}

    /// Removes all matching cookies from this WebView's configured data store.
    public func deleteCookies(named name: String) async {
        let store = configuration.websiteDataStore.httpCookieStore
        for cookie in await store.allCookies() where cookie.name == name {
            await store.deleteCookie(cookie)
        }
    }

    public func setCookie(_ cookie: HTTPCookie) async {
        await configuration.websiteDataStore.httpCookieStore.setCookie(cookie)
    }
}

@MainActor final class NavigationRelay: NSObject, WKNavigationDelegate {
    weak var primary: (any WKNavigationDelegate)?
    var onEvent: ((WKWebView, HPKWebViewEvent) -> Void)?

    // Policy, authentication and other optional methods are forwarded only to the primary.
    override func responds(to selector: Selector!) -> Bool {
        super.responds(to: selector) || primary?.responds(to: selector) == true
    }

    override func forwardingTarget(for selector: Selector!) -> Any? {
        if primary?.responds(to: selector) == true { return primary }
        return super.forwardingTarget(for: selector)
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        onEvent?(webView, .didStart(navigation))
        primary?.webView?(webView, didStartProvisionalNavigation: navigation)
    }

    func webView(_ webView: WKWebView, didReceiveServerRedirectForProvisionalNavigation navigation: WKNavigation!) {
        onEvent?(webView, .didRedirect(navigation))
        primary?.webView?(webView, didReceiveServerRedirectForProvisionalNavigation: navigation)
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        onEvent?(webView, .didCommit(navigation))
        primary?.webView?(webView, didCommit: navigation)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        onEvent?(webView, .didFinish(navigation))
        primary?.webView?(webView, didFinish: navigation)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        onEvent?(webView, .didFail(navigation, error, provisional: false))
        primary?.webView?(webView, didFail: navigation, withError: error)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        onEvent?(webView, .didFail(navigation, error, provisional: true))
        primary?.webView?(webView, didFailProvisionalNavigation: navigation, withError: error)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        onEvent?(webView, .processDidTerminate)
        primary?.webViewWebContentProcessDidTerminate?(webView)
    }
}
