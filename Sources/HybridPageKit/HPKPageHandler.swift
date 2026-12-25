import UIKit
import WebKit

/// Coordinates one native scroll view, WebView or combined page. Retain it for the page lifetime.
@MainActor public final class HPKPageHandler {
    public let componentControllers: [any HPKControllerProtocol]
    public let manager: HPKPageManager
    public private(set) weak var containerScrollView: UIScrollView?
    public private(set) var webView: WKWebView?
    public var componentComparator: ((any HPKModelProtocol, any HPKModelProtocol) -> Bool)? {
        didSet { mutate { self.rebuildNative(preservingExisting: true) } }
    }

    public var visibleComponentModels: [any HPKModelProtocol] { native.visibleItems.compactMap(\.model) }
    public var visibleComponentViews: [UIView] { native.visibleItems.compactMap(\.view) }
    public var visibleWebComponentModels: [any HPKModelProtocol] { web.visibleItems.compactMap(\.model) }
    public var visibleWebComponentViews: [UIView] { web.visibleItems.compactMap(\.view) }

    private let native: ComponentLayout
    private let web: ComponentLayout
    private var nativeModels: [any HPKModelProtocol] = []
    private var webModels: [any HPKModelProtocol] = []
    private var dom: WebComponentDOM?
    private var webSlot = 0
    private var webFactory: (() -> HPKWebView)?
    private var navigationRelay: NavigationRelay?
    private var previousInsetAdjustment: UIScrollView.ContentInsetAdjustmentBehavior?
    private var nativeObservations: [NSKeyValueObservation] = []
    private var webObservations: [NSKeyValueObservation] = []
    private var notifications: [NotificationToken] = []
    private var updateTask: Task<Void, Never>?
    private var domTask: Task<Void, Never>?
    private var originalContainerSize: CGSize?
    private var mutating = false
    private var pendingMutations: [() -> Void] = []
    private var lastWebViewportSize = CGSize.zero
    private var nativeWidth: CGFloat?
    private var nativeContentHeight: CGFloat = 0
    private var lastWebSize = CGSize.zero
    private var webReady = false
    private var pendingReadPosition: CGFloat?
    private var shown = false
    private var documentGeneration = 0

    public init(componentsControllers: [any HPKControllerProtocol], manager: HPKPageManager? = nil) {
        let manager = manager ?? .shared
        self.manager = manager
        componentControllers = componentsControllers
        native = ComponentLayout(manager: manager)
        web = ComponentLayout(manager: manager)
        notifications = [
            NotificationToken(UIApplication.didReceiveMemoryWarningNotification) { [weak self] in
                self?.native.clearPool()
                self?.web.clearPool()
                self?.notify(.memoryWarning)
            },
            NotificationToken(UIApplication.didBecomeActiveNotification) { [weak self] in self?.notify(.didBecomeActive) },
            NotificationToken(UIApplication.willResignActiveNotification) { [weak self] in self?.notify(.willResignActive) }
        ]
    }

    // Controller and pool callbacks may request changes while a layout is traversing items.
    private func mutate(_ action: @escaping () -> Void) {
        if mutating {
            pendingMutations.append(action)
            return
        }
        mutating = true
        action()
        var index = 0
        while index < pendingMutations.count {
            let next = pendingMutations[index]
            index += 1
            next()
        }
        pendingMutations.removeAll(keepingCapacity: true)
        mutating = false
    }

    public func handleSingleScrollView(_ scrollView: UIScrollView) {
        mutate {
            self.detachCurrentPage()
            self.attachContainer(scrollView)
        }
    }

    public func handleSingleWebView(_ webView: WKWebView, domClass: String, indexAttribute: String) {
        mutate {
            self.detachCurrentPage()
            self.dom = WebComponentDOM(className: domClass, indexAttribute: indexAttribute)
            self.attachWebView(webView, managed: false)
            self.updateLayouts(relayout: true)
        }
    }

    /// The WebView is inserted at `webViewIndex` in the sorted native component list.
    @discardableResult
    public func handleHybridPage<T: HPKWebView>(containerScrollView: UIScrollView,
                                                webViewClass: T.Type,
                                                webViewIndex: Int, domClass: String,
                                                indexAttribute: String) -> T {
        let view = manager.dequeueWebView(webViewClass)
        bindHybrid(containerScrollView, view: view, index: webViewIndex, domClass: domClass,
                   indexAttribute: indexAttribute, factory: { [manager] in manager.dequeueWebView(webViewClass) })
        return view
    }

    /// For custom configurations or independent browsing history, manage the instance yourself.
    public func handleHybridPage(containerScrollView: UIScrollView, webView: WKWebView,
                                 webViewIndex: Int, domClass: String, indexAttribute: String) {
        bindHybrid(containerScrollView, view: webView, index: webViewIndex, domClass: domClass,
                   indexAttribute: indexAttribute, factory: nil)
    }

    private func bindHybrid(_ scroll: UIScrollView, view: WKWebView, index: Int, domClass: String,
                            indexAttribute: String, factory: (() -> HPKWebView)?) {
        mutate {
            self.detachCurrentPage()
            self.webSlot = index
            self.dom = WebComponentDOM(className: domClass, indexAttribute: indexAttribute)
            self.attachContainer(scroll)
            self.webFactory = factory
            self.attachWebView(view, managed: true)
            self.rebuildNative()
        }
    }

    /// Set a primary delegate instead of replacing the handler's navigation relay.
    public func setNavigationDelegate(_ delegate: (any WKNavigationDelegate)?) {
        navigationRelay?.primary = delegate
        if let navigationRelay {
            // WebKit caches which optional delegate methods the object implements.
            webView?.navigationDelegate = nil
            webView?.navigationDelegate = navigationRelay
        }
    }

    public func notify(_ event: HPKPageEvent) {
        for controller in componentControllers { controller.page(didReceive: event) }
    }

    public func broadcast(_ action: (any HPKControllerProtocol) -> Void) {
        componentControllers.forEach(action)
    }

    public func layoutWithComponentModels(_ models: [any HPKModelProtocol]) {
        mutate {
            self.nativeModels = models
            self.rebuildNative()
        }
    }

    public func layoutWithAddComponentModel(_ model: any HPKModelProtocol) {
        mutate {
            self.nativeModels.removeAll { $0.componentIndex == model.componentIndex }
            self.nativeModels.append(model)
            self.rebuildNative(preservingExisting: true, replacing: model.componentIndex)
        }
    }

    public func layoutWithWebComponentModels(_ models: [any HPKModelProtocol]) {
        mutate {
            self.webModels = models
            self.web.replace(with: [])
            self.relayoutWithWebComponentChange()
        }
    }

    public func relayoutWithComponentChange() { mutate { self.updateLayouts(relayout: true) } }

    public func relayoutWithWebComponentChange() {
        domTask?.cancel()
        guard let view = webView, let dom, webReady, !webModels.isEmpty else { return }
        domTask = Task { @MainActor [weak self, weak view] in
            guard let view, !Task.isCancelled else { return }
            self?.emit(.willLayoutComponents, for: view)
            guard !Task.isCancelled else { return }
            do {
                let frames = try await dom.frames(in: view)
                guard !Task.isCancelled, let self, self.webView === view, self.webReady else { return }
                self.mutate { self.applyWebFrames(frames) }
            } catch {
                if !Task.isCancelled { self?.manager.log?("Web component layout failed: \(error)") }
            }
        }
    }

    public func getAllWebComponentDomFrames() async throws -> [String: CGRect] {
        guard let view = webView, let dom else { return [:] }
        try Task.checkCancellation()
        let generation = documentGeneration
        let frames = try await dom.frames(in: view)
        try Task.checkCancellation()
        guard webView === view, documentGeneration == generation else { throw CancellationError() }
        return frames
    }

    /// Size and margin are CSS pixels, before WebKit zoom scaling.
    public func resizeWebComponent(index: String, size: CGSize, marginLeft: CGFloat? = nil) async throws {
        guard let view = webView, let dom, size.width.isFinite, size.height.isFinite,
              size.width >= 0, size.height >= 0, marginLeft?.isFinite != false else { return }
        try Task.checkCancellation()
        let generation = documentGeneration
        try await dom.resize(index: index, size: size, marginLeft: marginLeft, in: view)
        try Task.checkCancellation()
        guard webView === view, documentGeneration == generation else { throw CancellationError() }
        relayoutWithWebComponentChange()
    }

    public func scrollToContentOffset(_ offset: CGPoint, animated: Bool) {
        guard let scroll = containerScrollView ?? webView?.scrollView, offset.x.isFinite, offset.y.isFinite else { return }
        let inset = scroll.adjustedContentInset
        let x = min(max(offset.x, -inset.left), max(-inset.left, scroll.contentSize.width - scroll.bounds.width + inset.right))
        let y = min(max(offset.y, -inset.top), maxOffsetY(scroll))
        scroll.setContentOffset(CGPoint(x: x, y: y), animated: animated)
    }

    public func scrollToComponentView(_ view: UIView, offsetY: CGFloat = 0, animated: Bool) {
        let webTop = native.items.first(where: { $0.model == nil })?.frame.minY ?? 0
        let top: CGFloat
        if let item = native.items.first(where: { $0.view === view }) {
            top = item.frame.minY
        } else if let item = web.items.first(where: { $0.view === view }) {
            top = webTop + item.frame.minY
        } else { return }
        guard let scroll = containerScrollView ?? webView?.scrollView else { return }
        scrollToContentOffset(CGPoint(x: scroll.contentOffset.x, y: top + offsetY - scroll.adjustedContentInset.top), animated: animated)
    }

    /// Wait for enough content to exist before restoring a saved content offset.
    public func setLastReadPositionY(_ positionY: CGFloat) {
        guard positionY.isFinite else { return }
        pendingReadPosition = positionY
        restoreReadPosition()
    }

    /// Returns the replacement WebView; callers load their content into it again.
    @discardableResult public func resetDefaultWebView() -> HPKWebView? {
        guard let factory = webFactory else { return nil }
        let replacement = factory()
        mutate {
            guard self.webFactory != nil else {
                self.manager.enqueueWebView(replacement)
                return
            }
            let primary = self.navigationRelay?.primary
            let retained = self.native.items.filter { $0.index != nil }
            self.native.reconcile(with: retained, preserving: Set(retained.compactMap(\.index)))
            self.unbindWebView()
            replacement.navigationDelegate = primary
            self.attachWebView(replacement, managed: true)
            self.rebuildNative(preservingExisting: true)
        }
        return replacement
    }

    /// Call when permanently disposing of the page (not on a temporary disappearance).
    public func detach() { mutate { self.detachCurrentPage() } }

    private func detachCurrentPage() {
        nativeObservations = []
        updateTask?.cancel()
        updateTask = nil
        native.replace(with: [])
        unbindWebView()
        if let originalContainerSize { containerScrollView?.contentSize = originalContainerSize }
        originalContainerSize = nil
        nativeWidth = nil
        nativeContentHeight = 0
        containerScrollView = nil
        native.host = nil
        nativeModels = []
        webModels = []
        dom = nil
        webFactory = nil
        pendingReadPosition = nil
    }

    private func attachContainer(_ scrollView: UIScrollView) {
        originalContainerSize = scrollView.contentSize
        containerScrollView = scrollView
        native.host = scrollView
        nativeObservations = [
            scrollView.observe(\.contentOffset) { [weak self] _, _ in Self.queueUpdate(self) },
            scrollView.observe(\.contentInset) { [weak self] _, _ in Self.queueUpdate(self) },
            scrollView.observe(\.bounds) { [weak self] _, _ in Self.queueUpdate(self) }
        ]
    }

    private func attachWebView(_ view: WKWebView, managed: Bool) {
        webView = view
        web.host = view.scrollView
        lastWebSize = view.scrollView.contentSize
        lastWebViewportSize = view.scrollView.bounds.size
        webReady = !view.isLoading && view.url != nil && webFactory == nil
        shown = false
        documentGeneration &+= 1
        if managed {
            previousInsetAdjustment = view.scrollView.contentInsetAdjustmentBehavior
            view.scrollView.contentInsetAdjustmentBehavior = .never
        }
        let relay = NavigationRelay()
        relay.primary = view.navigationDelegate
        relay.onEvent = { [weak self] view, event in
            guard let self else { return }
            self.mutate { self.onNavigation(event, in: view) }
        }
        navigationRelay = relay
        view.navigationDelegate = relay
        webObservations = [
            view.scrollView.observe(\.contentSize) { [weak self] _, _ in Self.queueUpdate(self) },
            view.scrollView.observe(\.contentOffset) { [weak self] _, _ in Self.queueUpdate(self) },
            view.scrollView.observe(\.contentInset) { [weak self] _, _ in Self.queueUpdate(self) },
            view.scrollView.observe(\.bounds) { [weak self] _, _ in Self.queueUpdate(self) },
            view.scrollView.observe(\.zoomScale) { [weak self] _, _ in
                Task { @MainActor [weak self] in self?.relayoutWithWebComponentChange() }
            }
        ]
        emit(.initialized, for: view)
    }

    private func unbindWebView() {
        domTask?.cancel()
        domTask = nil
        webObservations = []
        web.replace(with: [])
        web.host = nil
        if let view = webView {
            if view.navigationDelegate === navigationRelay { view.navigationDelegate = navigationRelay?.primary }
            if let previousInsetAdjustment { view.scrollView.contentInsetAdjustmentBehavior = previousInsetAdjustment }
            if webFactory != nil, let pooled = view as? HPKWebView { manager.enqueueWebView(pooled) }
        }
        self.previousInsetAdjustment = nil
        navigationRelay = nil
        webView = nil
        webReady = false
    }

    private nonisolated static func queueUpdate(_ handler: HPKPageHandler?) {
        Task { @MainActor [weak handler] in handler?.scheduleUpdate() }
    }

    private func scheduleUpdate() {
        guard updateTask == nil else { return }
        updateTask = Task { @MainActor [weak self] in
            guard !Task.isCancelled, let self else { return }
            self.updateTask = nil
            self.mutate { self.updateObservedGeometry() }
        }
    }

    private func updateObservedGeometry() {
        let view = webView
        let size = view?.scrollView.contentSize ?? .zero
        let viewportSize = view?.scrollView.bounds.size ?? .zero
        let sizeChanged = size != lastWebSize
        let viewportChanged = viewportSize != lastWebViewportSize
        let oldSize = lastWebSize
        lastWebSize = size
        lastWebViewportSize = viewportSize
        if sizeChanged, let view { emit(.contentSizeDidChange(old: oldSize, new: size), for: view) }
        if sizeChanged || viewportChanged { relayoutWithWebComponentChange() }
        updateLayouts(relayout: sizeChanged)
    }

    private func onNavigation(_ event: HPKWebViewEvent, in view: WKWebView) {
        guard webView === view else { return }
        switch event {
        case .didCommit, .processDidTerminate:
            shown = false
            documentGeneration &+= 1
            webReady = false
            domTask?.cancel()
            web.replace(with: [])
        case .didFinish:
            webReady = true
            relayoutWithWebComponentChange()
            updateLayouts(relayout: true)
        default: break
        }
        emit(event, for: view)
        if case .didFinish = event { show(view) }
    }

    private func emit(_ event: HPKWebViewEvent, for view: WKWebView) {
        for controller in componentControllers { controller.webView(view, didReceive: event) }
    }

    private func show(_ view: WKWebView) {
        guard webView === view, !shown else { return }
        shown = true
        emit(.willShow, for: view)
        guard manager.showWebViewWithAnimation else { emit(.didShow, for: view); return }
        let generation = documentGeneration
        UIView.transition(with: view, duration: 0.2, options: .transitionCrossDissolve, animations: nil) { [weak self, weak view] _ in
            guard let self, let view, self.webView === view, self.documentGeneration == generation else { return }
            self.emit(.didShow, for: view)
        }
    }

    private func rebuildNative(preservingExisting: Bool = false, replacing excluded: String? = nil) {
        guard containerScrollView != nil else { return }
        let existing = Dictionary(uniqueKeysWithValues: native.items.compactMap { item in
            item.index.map { ($0, item) }
        })
        var preserved = Set<String>()
        var items = makeItems(nativeModels).map { item in
            guard preservingExisting, let key = item.index, key != excluded,
                  let previous = existing[key], previous.reuseKey == item.reuseKey,
                  previous.controller === item.controller else { return item }
            preserved.insert(key)
            return previous
        }
        var preservingWebView = false
        if let view = webView {
            let existingWeb = native.items.first { $0.model == nil && $0.view === view }
            preservingWebView = existingWeb != nil
            items.insert(existingWeb ?? .init(model: nil, controller: nil, frame: .zero, view: view, inner: view.scrollView),
                         at: min(max(0, webSlot), items.count))
        }
        native.reconcile(with: items, preserving: preserved, preservingWebView: preservingWebView)
        updateLayouts(relayout: true)
    }

    private func makeItems(_ models: [any HPKModelProtocol]) -> [ComponentLayout.Item] {
        let sorted = models.enumerated().sorted { lhs, rhs in
            let (a, b) = (lhs.element, rhs.element)
            if let compare = componentComparator {
                if compare(a, b) { return true }
                if compare(b, a) { return false }
            } else {
                let (x, y) = (Int(a.componentIndex) ?? 0, Int(b.componentIndex) ?? 0)
                if x != y { return x < y }
            }
            return lhs.offset < rhs.offset
        }
        var indices = Set<String>()
        return sorted.compactMap { entry in
            let model = entry.element
            guard let controller = componentControllers.first(where: { $0.supports(model) }) else { return nil }
            let index = model.componentIndex
            guard indices.insert(index).inserted else {
                manager.log?("Duplicate component index: \(index)")
                return nil
            }
            let key = controller.reuseIdentifier(for: model).map {
                ComponentLayout.ReuseKey(controller: ObjectIdentifier(controller), identifier: $0)
            }
            return .init(index: index, model: model, controller: controller, frame: .zero, reuseKey: key)
        }
    }

    private func applyWebFrames(_ frames: [String: CGRect]) {
        // Preserve mounted views when only the DOM geometry has changed.
        let existing = Dictionary(uniqueKeysWithValues: web.items.compactMap { item in
            item.index.map { ($0, item) }
        })
        let replacement: [ComponentLayout.Item] = makeItems(webModels).compactMap { item in
            guard let id = item.index, let frame = frames[id] else { return nil }
            var updated = existing[id] ?? item
            updated.frame = frame
            return updated
        }
        let preserved = Set(replacement.compactMap(\.index).filter { existing[$0] != nil })
        web.reconcile(with: replacement, preserving: preserved)
        updateLayouts(relayout: true)
    }

    private func updateLayouts(relayout: Bool) {
        var outerViewport: CGRect?
        if let container = containerScrollView {
            let visible = viewport(for: container)
            outerViewport = visible
            let height = webView.map { max(1, $0.scrollView.contentSize.height) } ?? 0
            let width = container.bounds.width
            let nativeGeometryChanged = relayout || nativeWidth != width
            if nativeGeometryChanged {
                nativeWidth = width
                nativeContentHeight = native.layoutNative(width: width, webHeight: height)
            }
            let size = CGSize(width: width, height: nativeContentHeight)
            if container.contentSize != size { container.contentSize = size }
            native.update(viewport: visible, nested: true, relayout: nativeGeometryChanged)
        }
        if let scroll = webView?.scrollView {
            var visible = viewport(for: scroll)
            if let outerViewport, let container = containerScrollView {
                visible = visible.intersection(container.convert(outerViewport, to: scroll))
            }
            web.update(viewport: visible, nested: false, relayout: relayout)
        }
        restoreReadPosition()
    }

    private func viewport(for scroll: UIScrollView) -> CGRect {
        let inset = scroll.adjustedContentInset
        return CGRect(x: scroll.bounds.minX + inset.left, y: scroll.bounds.minY + inset.top,
                      width: max(0, scroll.bounds.width - inset.left - inset.right),
                      height: max(0, scroll.bounds.height - inset.top - inset.bottom))
    }

    private func maxOffsetY(_ scroll: UIScrollView) -> CGFloat {
        max(-scroll.adjustedContentInset.top, scroll.contentSize.height - scroll.bounds.height + scroll.adjustedContentInset.bottom)
    }

    private func restoreReadPosition() {
        guard let y = pendingReadPosition, let scroll = containerScrollView ?? webView?.scrollView,
              webView == nil || webReady, scroll.bounds.height > 0, y <= maxOffsetY(scroll) else { return }
        pendingReadPosition = nil
        scrollToContentOffset(CGPoint(x: scroll.contentOffset.x, y: y), animated: false)
    }
}
