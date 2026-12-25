import UIKit
import WebKit
import XCTest
@testable import HybridPageKit

private struct Row: HPKModelProtocol {
    let componentIndex: String
    var height: CGFloat = 100
}

@MainActor private final class Rows: HPKControllerProtocol {
    var events: [String: [HPKComponentEvent]] = [:]
    var creations = 0
    var measurements = 0
    var webFinished = false
    var finishCount = 0
    var showCount = 0
    var reusable = true
    var onComponent: ((String, HPKComponentEvent) -> Void)?

    func supports(_ model: any HPKModelProtocol) -> Bool { model is Row }
    func height(for model: any HPKModelProtocol, width: CGFloat) -> CGFloat {
        measurements += 1
        return (model as? Row)?.height ?? 0
    }
    func makeView(for model: any HPKModelProtocol) -> UIView {
        creations += 1
        return UIView()
    }
    func reuseIdentifier(for model: any HPKModelProtocol) -> String? { reusable ? "row" : nil }
    func component(_ view: UIView, model: any HPKModelProtocol, didReceive event: HPKComponentEvent) {
        events[model.componentIndex, default: []].append(event)
        onComponent?(model.componentIndex, event)
    }
    func webView(_ webView: WKWebView, didReceive event: HPKWebViewEvent) {
        if case .didFinish = event { webFinished = true; finishCount += 1 }
        if case .didShow = event { showCount += 1 }
    }
}

@MainActor private final class PolicyDelegate: NSObject, WKNavigationDelegate {
    var requests = 0
    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        requests += 1
        decisionHandler(.allow)
    }
}

final class HybridPageKitTests: XCTestCase {
    @MainActor func testNativeSortingReuseAndStateTransitions() async {
        let manager = HPKPageManager()
        manager.componentsPrepareWorkRange = 50
        let rows = Rows()
        let handler = HPKPageHandler(componentsControllers: [rows], manager: manager)
        let scroll = UIScrollView(frame: CGRect(x: 0, y: 0, width: 320, height: 100))
        handler.handleSingleScrollView(scroll)
        handler.layoutWithComponentModels([Row(componentIndex: "4"), Row(componentIndex: "2"),
                                           Row(componentIndex: "3"), Row(componentIndex: "1"), Row(componentIndex: "5")])
        XCTAssertEqual(scroll.contentSize.height, 500)
        XCTAssertEqual(handler.visibleComponentModels.map(\.componentIndex), ["1"])
        XCTAssertEqual(rows.events["1"], [.willPrepare, .willDisplay])
        XCTAssertEqual(rows.events["2"], [.willPrepare])
        let view = handler.visibleComponentViews.first
        let measures = rows.measurements
        handler.scrollToContentOffset(CGPoint(x: 0, y: 10_000), animated: false)
        let scrolled = await eventually { handler.visibleComponentModels.map(\.componentIndex) == ["5"] }
        XCTAssertTrue(scrolled)
        XCTAssertEqual(scroll.contentOffset.y, 400)
        XCTAssertEqual(rows.events["1"], [.willPrepare, .willDisplay, .didEndDisplay, .didEndPrepare])
        XCTAssertEqual(rows.creations, 2)
        XCTAssertEqual(rows.measurements, measures)
        XCTAssertTrue(handler.visibleComponentViews.first === view)
        handler.detach()
        XCTAssertTrue(scroll.subviews.allSatisfy { $0 !== view })
    }

    @MainActor func testReadingPositionWaitsForNativeContent() {
        let handler = HPKPageHandler(componentsControllers: [Rows()])
        let scroll = UIScrollView(frame: CGRect(x: 0, y: 0, width: 320, height: 100))
        handler.handleSingleScrollView(scroll)
        handler.setLastReadPositionY(150)
        XCTAssertEqual(scroll.contentOffset.y, 0)
        handler.layoutWithComponentModels([Row(componentIndex: "1", height: 400)])
        XCTAssertEqual(scroll.contentOffset.y, 150)
        handler.detach()
    }

    @MainActor func testPoolLimitsAndClearsDelegates() {
        let manager = HPKPageManager()
        manager.webViewMaxReuseTimes = 1
        let delegate = PolicyDelegate()
        let original = manager.dequeueWebView(HPKWebView.self)
        original.navigationDelegate = delegate
        manager.enqueueWebView(original)
        let reused = manager.dequeueWebView(HPKWebView.self)
        XCTAssertTrue(reused === original)
        XCTAssertNil(reused.navigationDelegate)
        manager.enqueueWebView(reused)
        let next = manager.dequeueWebView(HPKWebView.self)
        XCTAssertFalse(next === reused)
        manager.enqueueWebView(next)
        manager.clearReusableWebViews(of: HPKWebView.self)
        XCTAssertFalse(manager.dequeueWebView(HPKWebView.self) === next)
    }

    @MainActor func testHybridDOMLayoutResizeAndNavigationRelay() async throws {
        let manager = HPKPageManager()
        manager.showWebViewWithAnimation = false
        manager.componentsPrepareWorkRange = 0
        let rows = Rows()
        let handler = HPKPageHandler(componentsControllers: [rows], manager: manager)
        let scroll = UIScrollView(frame: CGRect(x: 0, y: 0, width: 320, height: 200))
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let view = WKWebView(frame: .zero, configuration: configuration)
        handler.handleHybridPage(containerScrollView: scroll, webView: view, webViewIndex: 1,
                                 domClass: "native", indexAttribute: "data-index")
        defer { handler.detach() }
        let delegate = PolicyDelegate()
        handler.setNavigationDelegate(delegate)
        handler.layoutWithComponentModels([Row(componentIndex: "1"), Row(componentIndex: "2")])
        handler.layoutWithWebComponentModels([Row(componentIndex: "a'b")])
        view.loadHTMLString("""
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <body style="margin:0">
          <div style="height:300px"></div>
          <div class="native" data-index="a'b" style="width:80px;height:40px"></div>
          <div style="height:460px"></div>
        </body>
        """, baseURL: nil)
        let loaded = await eventually { rows.webFinished && scroll.contentSize.height >= 1000 }
        XCTAssertTrue(loaded)
        XCTAssertGreaterThan(delegate.requests, 0)
        let frames = try await handler.getAllWebComponentDomFrames()
        XCTAssertEqual(frames["a'b"], CGRect(x: 0, y: 300, width: 80, height: 40))
        XCTAssertTrue(handler.visibleWebComponentViews.isEmpty)
        handler.scrollToContentOffset(CGPoint(x: 0, y: 350), animated: false)
        let displayed = await eventually { handler.visibleWebComponentModels.map(\.componentIndex) == ["a'b"] }
        XCTAssertTrue(displayed)
        XCTAssertEqual(view.frame.minY, 350, accuracy: 1)
        XCTAssertEqual(view.scrollView.contentOffset.y, 250, accuracy: 1)
        let component = try XCTUnwrap(handler.visibleWebComponentViews.first)
        try await handler.resizeWebComponent(index: "a'b", size: CGSize(width: 100, height: 60), marginLeft: 5)
        let resized = await eventually { component.frame == CGRect(x: 5, y: 300, width: 100, height: 60) }
        XCTAssertTrue(resized)
        XCTAssertTrue(handler.visibleWebComponentViews.first === component)
        XCTAssertFalse(view.scrollView.isScrollEnabled)
        handler.detach()
        XCTAssertTrue(view.scrollView.isScrollEnabled)
        XCTAssertTrue(view.navigationDelegate === delegate)
    }

    @MainActor func testSingleWebViewDisplaysNativePlaceholder() async {
        let rows = Rows()
        let handler = HPKPageHandler(componentsControllers: [rows])
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 320, height: 200))
        handler.handleSingleWebView(view, domClass: "native", indexAttribute: "data-index")
        defer { handler.detach() }
        handler.layoutWithWebComponentModels([Row(componentIndex: "inline")])
        view.loadHTMLString("""
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <div class="native" data-index="inline" style="width:80px;height:40px"></div>
        """, baseURL: nil)
        let displayed = await eventually { handler.visibleWebComponentModels.map(\.componentIndex) == ["inline"] }
        XCTAssertTrue(displayed)
        XCTAssertTrue(view.scrollView.isScrollEnabled)
    }

    @MainActor func testResetDefaultWebViewUsesAnotherInstance() {
        let manager = HPKPageManager()
        let handler = HPKPageHandler(componentsControllers: [], manager: manager)
        let scroll = UIScrollView(frame: CGRect(x: 0, y: 0, width: 320, height: 200))
        let original = handler.handleHybridPage(containerScrollView: scroll, webViewClass: HPKWebView.self,
                                                webViewIndex: 0, domClass: "native", indexAttribute: "data-index")
        let replacement = handler.resetDefaultWebView()
        XCTAssertNotNil(replacement)
        XCTAssertTrue(replacement === handler.webView)
        XCTAssertFalse(original === replacement)
        XCTAssertNil(original.superview)
        handler.detach()
    }

    @MainActor func testReverseJumpReusesViewsLeavingViewport() async {
        let manager = HPKPageManager()
        manager.componentsPrepareWorkRange = 0
        let rows = Rows()
        let handler = HPKPageHandler(componentsControllers: [rows], manager: manager)
        let scroll = UIScrollView(frame: CGRect(x: 0, y: 0, width: 320, height: 100))
        handler.handleSingleScrollView(scroll)
        defer { handler.detach() }
        handler.layoutWithComponentModels((1...10).map { Row(componentIndex: String($0)) })
        handler.scrollToContentOffset(CGPoint(x: 0, y: 900), animated: false)
        let atEnd = await eventually { handler.visibleComponentModels.first?.componentIndex == "10" }
        XCTAssertTrue(atEnd)
        handler.scrollToContentOffset(.zero, animated: false)
        let atStart = await eventually { handler.visibleComponentModels.first?.componentIndex == "1" }
        XCTAssertTrue(atStart)
        XCTAssertEqual(rows.creations, 1)
    }

    @MainActor func testAddingNativeModelKeepsExistingViewAndLifecycle() throws {
        let rows = Rows()
        rows.reusable = false
        let handler = HPKPageHandler(componentsControllers: [rows])
        let scroll = UIScrollView(frame: CGRect(x: 0, y: 0, width: 320, height: 100))
        handler.handleSingleScrollView(scroll)
        defer { handler.detach() }
        handler.layoutWithComponentModels([Row(componentIndex: "1")])
        let original = try XCTUnwrap(handler.visibleComponentViews.first)
        handler.layoutWithAddComponentModel(Row(componentIndex: "2"))
        XCTAssertTrue(handler.visibleComponentViews.first === original)
        XCTAssertEqual(rows.events["1"], [.willPrepare, .willDisplay, .didRelayout])
        handler.layoutWithAddComponentModel(Row(componentIndex: "1", height: 125))
        XCTAssertEqual(scroll.contentSize.height, 225)
        XCTAssertFalse(handler.visibleComponentViews.first === original)
    }

    @MainActor func testPooledWebViewRestoresInitialPresentationSettings() async throws {
        let manager = HPKPageManager()
        let view = manager.dequeueWebView(HPKWebView.self)
        let scroll = view.scrollView
        scroll.contentInset = UIEdgeInsets(top: 80, left: 0, bottom: 20, right: 0)
        scroll.isScrollEnabled = false
        view.customUserAgent = "Previous Page"
        view.pageZoom = 2
        manager.enqueueWebView(view)
        let reused = manager.dequeueWebView(HPKWebView.self)
        XCTAssertTrue(reused === view)
        XCTAssertEqual(reused.scrollView.contentInset, .zero)
        XCTAssertTrue(reused.scrollView.isScrollEnabled)
        // Clearing the override can read back as nil or an empty string across SDKs.
        XCTAssertTrue((reused.customUserAgent ?? "").isEmpty)
        XCTAssertEqual(reused.pageZoom, 1)
        let rows = Rows()
        let handler = HPKPageHandler(componentsControllers: [rows], manager: manager)
        handler.handleSingleWebView(reused, domClass: "native", indexAttribute: "data-index")
        defer {
            handler.detach()
            manager.enqueueWebView(reused)
        }
        reused.loadHTMLString("<p>Next page</p>", baseURL: nil)
        let loaded = await eventually { rows.finishCount == 1 }
        XCTAssertTrue(loaded)
        let userAgent = try await reused.evaluateJavaScript("navigator.userAgent") as? String
        XCTAssertFalse(try XCTUnwrap(userAgent).isEmpty)
        XCTAssertNotEqual(userAgent, "Previous Page")
    }

    @MainActor func testEachCommittedDocumentGetsPresentationEvents() async {
        let manager = HPKPageManager()
        manager.showWebViewWithAnimation = false
        let rows = Rows()
        let handler = HPKPageHandler(componentsControllers: [rows], manager: manager)
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 320, height: 200))
        handler.handleSingleWebView(view, domClass: "native", indexAttribute: "data-index")
        defer { handler.detach() }
        view.loadHTMLString("<p>first</p>", baseURL: nil)
        let first = await eventually { rows.finishCount == 1 }
        XCTAssertTrue(first)
        view.loadHTMLString("<p>second</p>", baseURL: nil)
        let second = await eventually { rows.finishCount == 2 }
        XCTAssertTrue(second)
        XCTAssertEqual(rows.showCount, 2)
    }

    @MainActor func testContainerResizeRemeasuresNativeComponents() async {
        let rows = Rows()
        let handler = HPKPageHandler(componentsControllers: [rows])
        let scroll = UIScrollView(frame: CGRect(x: 0, y: 0, width: 320, height: 100))
        handler.handleSingleScrollView(scroll)
        defer { handler.detach() }
        handler.layoutWithComponentModels([Row(componentIndex: "1"), Row(componentIndex: "2")])
        let initialMeasurements = rows.measurements
        scroll.frame.size = CGSize(width: 400, height: 200)
        let resized = await eventually { handler.visibleComponentViews.count == 2 && handler.visibleComponentViews.first?.frame.width == 400 }
        XCTAssertTrue(resized)
        XCTAssertEqual(rows.measurements - initialMeasurements, 2)
        XCTAssertEqual(scroll.contentSize.width, 400)
    }

    @MainActor func testRemovingDOMPlaceholderReleasesItsView() async throws {
        let rows = Rows()
        let handler = HPKPageHandler(componentsControllers: [rows])
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 320, height: 200))
        handler.handleSingleWebView(view, domClass: "native", indexAttribute: "data-index")
        defer { handler.detach() }
        handler.layoutWithWebComponentModels([Row(componentIndex: "inline")])
        view.loadHTMLString("""
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <div class="native" data-index="inline" style="width:80px;height:40px"></div>
        """, baseURL: nil)
        let displayed = await eventually { handler.visibleWebComponentViews.count == 1 }
        XCTAssertTrue(displayed)
        let mounted = try XCTUnwrap(handler.visibleWebComponentViews.first)
        _ = try await view.evaluateJavaScript("document.querySelector('.native').className = ''")
        handler.relayoutWithWebComponentChange()
        let removed = await eventually { handler.visibleWebComponentViews.isEmpty }
        XCTAssertTrue(removed)
        XCTAssertNil(mounted.superview)
        XCTAssertEqual(rows.events["inline"]?.suffix(2).map { $0 }, [.didEndDisplay, .didEndPrepare])
    }

    @MainActor func testRebindRestoresOldContainerContentSize() {
        let page = HPKPageHandler(componentsControllers: [Rows()])
        let first = UIScrollView(frame: CGRect(x: 0, y: 0, width: 320, height: 100))
        let second = UIScrollView(frame: first.frame)
        let originalSize = CGSize(width: 240, height: 275)
        first.contentSize = originalSize
        page.handleSingleScrollView(first)
        page.layoutWithComponentModels([Row(componentIndex: "1", height: 700)])
        XCTAssertEqual(first.contentSize.height, 700)
        page.handleSingleScrollView(second)
        XCTAssertEqual(first.contentSize, originalSize)
        page.detach()
    }

    @MainActor func testInsetOnlyChangesComponentVisibility() async {
        let manager = HPKPageManager()
        manager.componentsPrepareWorkRange = 0
        let page = HPKPageHandler(componentsControllers: [Rows()], manager: manager)
        let scroll = UIScrollView(frame: CGRect(x: 0, y: 0, width: 320, height: 100))
        scroll.contentInsetAdjustmentBehavior = .never
        page.handleSingleScrollView(scroll)
        defer { page.detach() }
        page.layoutWithComponentModels([Row(componentIndex: "1", height: 80), Row(componentIndex: "2", height: 500)])
        XCTAssertEqual(page.visibleComponentModels.count, 2)
        // Drain attachment updates before changing only the bottom inset.
        try? await Task.sleep(nanoseconds: 100_000_000)
        scroll.contentInset.bottom = 30
        let updated = await eventually { page.visibleComponentModels.map(\.componentIndex) == ["1"] }
        XCTAssertTrue(updated)
    }

    @MainActor func testWillPrepareCanReplaceCurrentLayout() {
        let rows = Rows()
        let page = HPKPageHandler(componentsControllers: [rows])
        let scroll = UIScrollView(frame: CGRect(x: 0, y: 0, width: 320, height: 100))
        page.handleSingleScrollView(scroll)
        defer { page.detach() }
        rows.onComponent = { [weak page] id, event in
            if id == "1" && event == .willPrepare {
                page?.layoutWithComponentModels([Row(componentIndex: "3", height: 125)])
            }
        }
        page.layoutWithComponentModels([Row(componentIndex: "1"), Row(componentIndex: "2")])
        XCTAssertEqual(page.visibleComponentModels.map(\.componentIndex), ["3"])
        XCTAssertEqual(scroll.contentSize.height, 125)
    }

    @MainActor func testWebViewportResizeUpdatesDOMWithoutContentSizeChange() async throws {
        let page = HPKPageHandler(componentsControllers: [Rows()])
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 320, height: 200))
        page.handleSingleWebView(view, domClass: "native", indexAttribute: "data-index")
        defer { page.detach() }
        page.layoutWithWebComponentModels([Row(componentIndex: "inline")])
        view.loadHTMLString("""
        <!doctype html><meta name="viewport" content="width=device-width, initial-scale=1">
        <style>
        body { margin: 0; height: 1200px; }
        .native { position: absolute; top: 20px; width: 80px; height: 40px; }
        @media (min-height: 300px) { .native { top: 100px; } }
        </style>
        <div class="native" data-index="inline"></div>
        """, baseURL: nil)
        let mounted = await eventually { page.visibleWebComponentViews.first?.frame.minY == 20 }
        XCTAssertTrue(mounted)
        let component = try XCTUnwrap(page.visibleWebComponentViews.first)
        let contentSize = view.scrollView.contentSize
        view.frame.size.height = 400
        let repositioned = await eventually { component.frame.minY == 100 }
        XCTAssertTrue(repositioned)
        XCTAssertEqual(view.scrollView.contentSize, contentSize)
        XCTAssertTrue(page.visibleWebComponentViews.first === component)
    }

    @MainActor func testResetKeepsNativeViewAndNavigationDelegate() throws {
        let rows = Rows()
        rows.reusable = false
        let page = HPKPageHandler(componentsControllers: [rows], manager: HPKPageManager())
        let scroll = UIScrollView(frame: CGRect(x: 0, y: 0, width: 320, height: 200))
        page.handleHybridPage(containerScrollView: scroll, webViewClass: HPKWebView.self,
                              webViewIndex: 1, domClass: "native", indexAttribute: "data-index")
        defer { page.detach() }
        let delegate = PolicyDelegate()
        page.setNavigationDelegate(delegate)
        page.layoutWithComponentModels([Row(componentIndex: "1")])
        let native = try XCTUnwrap(page.visibleComponentViews.first)
        let replacement = try XCTUnwrap(page.resetDefaultWebView())
        XCTAssertTrue(page.visibleComponentViews.first === native)
        XCTAssertTrue((replacement.navigationDelegate as? NavigationRelay)?.primary === delegate)
    }

    @MainActor func testNativeWidthResizeEmitsRelayoutForMountedView() async {
        let rows = Rows()
        let page = HPKPageHandler(componentsControllers: [rows])
        let scroll = UIScrollView(frame: CGRect(x: 0, y: 0, width: 320, height: 100))
        page.handleSingleScrollView(scroll)
        defer { page.detach() }
        page.layoutWithComponentModels([Row(componentIndex: "1")])
        scroll.frame.size.width = 270
        let updated = await eventually { page.visibleComponentViews.first?.frame.width == 270 }
        XCTAssertTrue(updated)
        XCTAssertTrue(rows.events["1"]?.contains(.didRelayout) == true)
    }

    @MainActor func testReducingReuseCapacityDiscardsIdleWebViews() {
        let manager = HPKPageManager()
        let original = manager.dequeueWebView(HPKWebView.self)
        manager.enqueueWebView(original)
        manager.componentsMaxReuseCount = 0
        let next = manager.dequeueWebView(HPKWebView.self)
        XCTAssertFalse(original === next)
        manager.enqueueWebView(next)
    }

    @MainActor func testModelIndexMutationDoesNotCrashReconciliation() {
        final class MutableRow: HPKModelProtocol {
            var componentIndex: String
            init(_ index: String) { componentIndex = index }
        }
        final class MutableRows: HPKControllerProtocol {
            func supports(_ model: any HPKModelProtocol) -> Bool { model is MutableRow }
            func height(for model: any HPKModelProtocol, width: CGFloat) -> CGFloat { 75 }
            func makeView(for model: any HPKModelProtocol) -> UIView { UIView() }
        }
        let page = HPKPageHandler(componentsControllers: [MutableRows()])
        let scroll = UIScrollView(frame: CGRect(x: 0, y: 0, width: 320, height: 250))
        let first = MutableRow("1")
        let second = MutableRow("2")
        page.handleSingleScrollView(scroll)
        defer { page.detach() }
        page.layoutWithComponentModels([first, second])
        XCTAssertEqual(page.visibleComponentModels.count, 2)
        second.componentIndex = "1"
        page.layoutWithComponentModels([first, second])
        XCTAssertEqual(page.visibleComponentModels.count, 1)
        XCTAssertEqual(scroll.contentSize.height, 75)
    }

    @MainActor func testCancelledDOMResizeLeavesPlaceholderUnchanged() async throws {
        let rows = Rows()
        let page = HPKPageHandler(componentsControllers: [rows])
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 320, height: 200))
        page.handleSingleWebView(view, domClass: "native", indexAttribute: "data-index")
        defer { page.detach() }
        view.loadHTMLString("""
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <div class="native" data-index="inline" style="width:80px;height:40px"></div>
        """, baseURL: nil)
        let ready = await eventually { rows.webFinished }
        XCTAssertTrue(ready)
        let pending = Task { @MainActor in
            try await page.resizeWebComponent(index: "inline", size: CGSize(width: 200, height: 120))
        }
        pending.cancel()
        do {
            try await pending.value
            XCTFail("A cancelled resize must not execute")
        } catch is CancellationError {}
        let frames = try await page.getAllWebComponentDomFrames()
        XCTAssertEqual(frames["inline"]?.size, CGSize(width: 80, height: 40))
    }

    @MainActor private func eventually(_ condition: () -> Bool) async -> Bool {
        for _ in 0..<200 {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 25_000_000)
        }
        return condition()
    }
}
