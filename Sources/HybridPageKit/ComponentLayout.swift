import UIKit

@MainActor final class ComponentLayout {
    struct Item {
        var index: String? = nil
        let model: (any HPKModelProtocol)?
        let controller: (any HPKControllerProtocol)?
        var frame: CGRect
        var view: UIView?
        var inner: UIScrollView?
        var wasScrollEnabled: Bool?
        var reuseKey: ReuseKey?
        var prepared = false
        var visible = false
    }

    struct ReuseKey: Hashable {
        let controller: ObjectIdentifier
        let identifier: String
    }

    weak var host: UIScrollView?
    let manager: HPKPageManager
    var items: [Item] = []
    private var pool: [ReuseKey: [UIView]] = [:]

    init(manager: HPKPageManager) { self.manager = manager }

    var visibleItems: [Item] { items.filter { $0.visible && $0.model != nil } }

    func replace(with replacement: [Item]) {
        reconcile(with: replacement, preserving: [])
    }

    func reconcile(with replacement: [Item], preserving keys: Set<String>, preservingWebView: Bool = false) {
        for index in items.indices {
            let keep = items[index].index.map { keys.contains($0) } ?? preservingWebView
            if keep { continue }
            transition(index, prepared: false, visible: false)
            if let enabled = items[index].wasScrollEnabled {
                items[index].inner?.isScrollEnabled = enabled
            }
            items[index].view?.removeFromSuperview()
        }
        items = replacement
    }

    func clearPool() { pool.removeAll() }

    func layoutNative(width: CGFloat, webHeight: CGFloat) -> CGFloat {
        var top: CGFloat = 0
        for index in items.indices {
            let height: CGFloat
            if let model = items[index].model, let controller = items[index].controller {
                height = controller.height(for: model, width: width)
            } else {
                height = webHeight
            }
            let safeHeight = height.isFinite ? max(0, height) : 0
            items[index].frame = CGRect(x: 0, y: top, width: width, height: safeHeight)
            top += safeHeight
        }
        return top
    }

    func update(viewport: CGRect, nested: Bool, relayout: Bool) {
        guard let host else { return }
        let range = manager.componentsPrepareWorkRange
        let preload = viewport.isEmpty ? CGRect.null : viewport.insetBy(dx: 0, dy: -(range.isFinite ? max(0, range) : 0))
        let states = items.map { item in
            (prepared: !item.frame.intersection(preload).isEmpty,
             visible: !viewport.isEmpty && !item.frame.intersection(viewport).isEmpty)
        }
        // Recycle departures before mounting arrivals, independent of scroll direction.
        for index in items.indices where items[index].prepared && !states[index].prepared {
            transition(index, prepared: false, visible: false)
        }
        for index in items.indices {
            let (prepared, visible) = states[index]
            if items[index].reuseKey == nil || prepared {
                let isNew = items[index].view == nil
                mount(index, in: host, nested: nested)
                position(index, viewport: viewport, relayout: relayout && !isNew && items[index].prepared)
            }
            transition(index, prepared: prepared, visible: visible)
        }
    }

    private func takeReusableView(for key: ReuseKey) -> UIView? {
        guard let cached = pool.removeValue(forKey: key) else { return nil }
        let limit = max(0, manager.componentsMaxReuseCount)
        guard limit > 0, let last = cached.last else { return nil }
        if cached.count > 1 { pool[key] = Array(cached.dropLast().suffix(limit - 1)) }
        return last
    }

    private func mount(_ index: Int, in host: UIScrollView, nested: Bool) {
        if items[index].view == nil, let controller = items[index].controller, let model = items[index].model {
            let view: UIView
            if let key = items[index].reuseKey, let cached = takeReusableView(for: key) {
                view = cached
            } else {
                view = controller.makeView(for: model)
            }
            view.frame = items[index].frame
            if items[index].reuseKey != nil { (view as? any HPKViewProtocol)?.componentViewWillLeavePool() }
            controller.configure(view, for: model)
            if nested && items[index].reuseKey == nil {
                items[index].inner = controller.innerScrollView(in: view, for: model)
            }
            items[index].view = view
        }
        guard let view = items[index].view else { return }
        if view.superview !== host { host.addSubview(view) }
        if let inner = items[index].inner, items[index].wasScrollEnabled == nil {
            items[index].wasScrollEnabled = inner.isScrollEnabled
            inner.isScrollEnabled = false
        }
    }

    private func position(_ index: Int, viewport: CGRect, relayout: Bool) {
        guard let view = items[index].view else { return }
        let logicalFrame = items[index].frame
        var frame = logicalFrame
        if let inner = items[index].inner {
            frame.size.height = min(frame.height, viewport.height)
            let displacement = min(max(0, viewport.minY - frame.minY), max(0, logicalFrame.height - frame.height))
            frame.origin.y += displacement
            if view.frame != frame { view.frame = frame }
            let target = displacement - inner.adjustedContentInset.top
            if inner.contentOffset.y != target {
                inner.contentOffset = CGPoint(x: inner.contentOffset.x, y: target)
            }
        } else if view.frame != frame {
            view.frame = frame
        }
        if relayout { send(.didRelayout, for: items[index]) }
    }

    private func transition(_ index: Int, prepared: Bool, visible: Bool) {
        let previous = items[index]
        items[index].prepared = prepared
        items[index].visible = visible
        if !previous.prepared && prepared { send(.willPrepare, for: previous) }
        if !previous.visible && visible { send(.willDisplay, for: previous) }
        if previous.visible && !visible { send(.didEndDisplay, for: previous) }
        if previous.prepared && !prepared {
            send(.didEndPrepare, for: previous)
            if let key = previous.reuseKey, let view = previous.view {
                view.removeFromSuperview()
                (view as? any HPKViewProtocol)?.componentViewWillEnterPool()
                if pool[key, default: []].count < manager.componentsMaxReuseCount {
                    pool[key, default: []].append(view)
                }
                items[index].view = nil
            }
        }
    }

    private func send(_ event: HPKComponentEvent, for item: Item) {
        if let view = item.view, let model = item.model {
            item.controller?.component(view, model: model, didReceive: event)
        }
    }
}
