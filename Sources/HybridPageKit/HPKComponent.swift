import UIKit
import WebKit

/// An index identifies one component within one layout (native or Web).
@MainActor public protocol HPKModelProtocol {
    var componentIndex: String { get }
}

@MainActor public protocol HPKViewProtocol: AnyObject {
    func componentViewWillLeavePool()
    func componentViewWillEnterPool()
}

public extension HPKViewProtocol {
    func componentViewWillLeavePool() {}
    func componentViewWillEnterPool() {}
}

public enum HPKComponentEvent: Equatable {
    case willPrepare, willDisplay, didEndDisplay, didEndPrepare, didRelayout
}

public enum HPKPageEvent {
    case willAppear, didAppear, willDisappear, didDisappear
    case memoryWarning, didBecomeActive, willResignActive
}

@MainActor public protocol HPKControllerProtocol: AnyObject {
    func supports(_ model: any HPKModelProtocol) -> Bool
    /// Native content height, before clipping any nested scroll view.
    func height(for model: any HPKModelProtocol, width: CGFloat) -> CGFloat
    func makeView(for model: any HPKModelProtocol) -> UIView
    /// Return nil to keep the view attached for the lifetime of the layout.
    func reuseIdentifier(for model: any HPKModelProtocol) -> String?
    func configure(_ view: UIView, for model: any HPKModelProtocol)
    /// Optional scroll view driven by the outer scroll view. Use non-reusable components.
    func innerScrollView(in view: UIView, for model: any HPKModelProtocol) -> UIScrollView?
    func component(_ view: UIView, model: any HPKModelProtocol, didReceive event: HPKComponentEvent)
    func page(didReceive event: HPKPageEvent)
    func webView(_ webView: WKWebView, didReceive event: HPKWebViewEvent)
}

public extension HPKControllerProtocol {
    func reuseIdentifier(for model: any HPKModelProtocol) -> String? { nil }
    func configure(_ view: UIView, for model: any HPKModelProtocol) {}
    func innerScrollView(in view: UIView, for model: any HPKModelProtocol) -> UIScrollView? { nil }
    func component(_ view: UIView, model: any HPKModelProtocol, didReceive event: HPKComponentEvent) {}
    func page(didReceive event: HPKPageEvent) {}
    func webView(_ webView: WKWebView, didReceive event: HPKWebViewEvent) {}
}
