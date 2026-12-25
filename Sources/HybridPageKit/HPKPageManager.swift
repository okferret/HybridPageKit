import UIKit
import WebKit

@MainActor public final class HPKPageManager {
    public static let shared = HPKPageManager()

    public var showWebViewWithAnimation = true
    public var componentsPrepareWorkRange: CGFloat = UIScreen.main.bounds.height / 2
    public var componentsMaxReuseCount = 10 {
        didSet {
            let limit = max(0, componentsMaxReuseCount)
            if limit == 0 { clearAllReusableWebViews() }
            else {
                for key in Array(idle.keys) {
                    if let entries = idle[key], entries.count > limit { idle[key] = Array(entries.suffix(limit)) }
                }
            }
        }
    }
    /// Number of times a previously used instance may be checked out again.
    public var webViewMaxReuseTimes = Int.max
    public var webViewReuseURL: URL?
    public var log: ((String) -> Void)?

    @MainActor private final class Lease {
        var reuseCount = 0
        let contentInset: UIEdgeInsets
        let insetAdjustment: UIScrollView.ContentInsetAdjustmentBehavior
        let isScrollEnabled: Bool
        let userAgent: String?
        let pageZoom: CGFloat

        init(_ view: HPKWebView) {
            contentInset = view.scrollView.contentInset
            insetAdjustment = view.scrollView.contentInsetAdjustmentBehavior
            isScrollEnabled = view.scrollView.isScrollEnabled
            userAgent = view.customUserAgent
            pageZoom = view.pageZoom
        }

        func restore(_ view: HPKWebView) {
            let scroll = view.scrollView
            scroll.contentInsetAdjustmentBehavior = insetAdjustment
            scroll.contentInset = contentInset
            scroll.isScrollEnabled = isScrollEnabled
            scroll.setContentOffset(CGPoint(x: -scroll.adjustedContentInset.left,
                                            y: -scroll.adjustedContentInset.top), animated: false)
            view.customUserAgent = userAgent
            view.pageZoom = pageZoom
        }
    }

    private struct Entry {
        let view: HPKWebView
        let lease: Lease
    }

    private var idle: [ObjectIdentifier: [Entry]] = [:]
    private let checkedOut = NSMapTable<HPKWebView, Lease>.weakToStrongObjects()
    private var memoryObserver: NotificationToken?

    public init() {
        memoryObserver = NotificationToken(UIApplication.didReceiveMemoryWarningNotification) { [weak self] in
            self?.clearAllReusableWebViews()
        }
    }

    /// Only default-configuration instances are pooled. Configure a separate instance for custom data stores.
    public func dequeueWebView<T: HPKWebView>(_ type: T.Type) -> T {
        let key = ObjectIdentifier(type)
        let (result, lease): (T, Lease)
        if let entry = takeReusableView(type, key: key) {
            result = entry.0
            lease = entry.1
            lease.reuseCount += 1
            result.stopLoading()
            lease.restore(result)
        } else {
            result = type.init(frame: .zero, configuration: WKWebViewConfiguration())
            lease = Lease(result)
        }
        checkedOut.setObject(lease, forKey: result)
        result.componentViewWillLeavePool()
        return result
    }

    private func takeReusableView<T: HPKWebView>(_ type: T.Type, key: ObjectIdentifier) -> (T, Lease)? {
        while let entry = idle[key]?.popLast() {
            if entry.lease.reuseCount < webViewMaxReuseTimes, let candidate = entry.view as? T {
                return (candidate, entry.lease)
            }
        }
        return nil
    }

    /// Return a previously dequeued instance once it is no longer in use.
    /// Do not access or return it again after relinquishing ownership.
    public func enqueueWebView(_ view: HPKWebView) {
        guard let lease = checkedOut.object(forKey: view) else { return }
        checkedOut.removeObject(forKey: view)
        view.stopLoading()
        view.removeFromSuperview()
        view.navigationDelegate = nil
        view.uiDelegate = nil
        view.layer.removeAllAnimations()
        view.alpha = 1
        view.componentViewWillEnterPool()
        let key = ObjectIdentifier(type(of: view))
        guard lease.reuseCount < webViewMaxReuseTimes, idle[key, default: []].count < componentsMaxReuseCount else { return }
        lease.restore(view)
        reset(view)
        idle[key, default: []].append(Entry(view: view, lease: lease))
    }

    public func clearAllReusableWebViews() { idle.removeAll() }

    public func clearReusableWebViews(of type: HPKWebView.Type) {
        idle.removeValue(forKey: ObjectIdentifier(type))
    }

    public func reloadAllReusableWebViews() {
        for entry in idle.values.joined() { reset(entry.view) }
    }

    public static func clearWebsiteData(in store: WKWebsiteDataStore? = nil) async {
        await (store ?? .default()).removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast)
    }

    private func reset(_ view: HPKWebView) {
        if let webViewReuseURL {
            view.load(URLRequest(url: webViewReuseURL))
        } else {
            view.loadHTMLString("", baseURL: nil)
        }
    }
}

final class NotificationToken {
    private let token: any NSObjectProtocol

    @MainActor init(_ name: Notification.Name, handler: @escaping @MainActor () -> Void) {
        token = NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { handler() }
        }
    }

    deinit { NotificationCenter.default.removeObserver(token) }
}
