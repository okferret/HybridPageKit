import UIKit
import WebKit
import HybridPageKit

@main final class DemoApp: UIResponder, UIApplicationDelegate {
    func application(_ application: UIApplication, configurationForConnecting session: UISceneSession,
                     options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        let configuration = UISceneConfiguration(name: nil, sessionRole: session.role)
        configuration.delegateClass = DemoScene.self
        return configuration
    }
}

final class DemoScene: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options: UIScene.ConnectionOptions) {
        guard let windowScene = scene as? UIWindowScene else { return }
        let window = UIWindow(windowScene: windowScene)
        window.rootViewController = UINavigationController(rootViewController: DemoPage())
        window.makeKeyAndVisible()
        self.window = window
    }
}

private struct Card: HPKModelProtocol {
    let componentIndex: String
    let title: String
    let height: CGFloat
    let color: UIColor
}

private final class Cards: HPKControllerProtocol {
    var onFinish: (() -> Void)?
    func supports(_ model: any HPKModelProtocol) -> Bool { model is Card }
    func height(for model: any HPKModelProtocol, width: CGFloat) -> CGFloat { (model as? Card)?.height ?? 0 }
    func reuseIdentifier(for model: any HPKModelProtocol) -> String? { "card" }
    func makeView(for model: any HPKModelProtocol) -> UIView {
        let label = UILabel()
        label.numberOfLines = 0
        label.textAlignment = .center
        label.font = .preferredFont(forTextStyle: .headline)
        return label
    }
    func configure(_ view: UIView, for model: any HPKModelProtocol) {
        guard let label = view as? UILabel, let card = model as? Card else { return }
        label.text = card.title
        label.textColor = .white
        label.backgroundColor = card.color
        label.accessibilityIdentifier = "card-\(card.componentIndex)"
    }
    func webView(_ webView: WKWebView, didReceive event: HPKWebViewEvent) {
        if case .didFinish = event { onFinish?() }
    }
}

private final class DemoPage: UIViewController {
    private let cards = Cards()
    private lazy var page = HPKPageHandler(componentsControllers: [cards])
    private let scroll = UIScrollView()
    private let headerHeight: CGFloat = 135
    private var resizeButton: UIBarButtonItem?
    private var expanded = false
    private var hasRunSmokeTest = false

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "混合页"
        view.backgroundColor = .systemBackground
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.contentInsetAdjustmentBehavior = .never
        view.addSubview(scroll)
        let safe = view.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: safe.topAnchor), scroll.bottomAnchor.constraint(equalTo: safe.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: safe.leadingAnchor), scroll.trailingAnchor.constraint(equalTo: safe.trailingAnchor)
        ])

        let inline = UIBarButtonItem(title: "卡片", style: .plain, target: self, action: #selector(jumpToInline))
        let resize = UIBarButtonItem(title: "改高度", style: .plain, target: self, action: #selector(resizeInline))
        let end = UIBarButtonItem(title: "页尾", style: .plain, target: self, action: #selector(jumpToEnd))
        inline.isEnabled = false
        resize.isEnabled = false
        navigationItem.leftBarButtonItems = [inline, resize]
        navigationItem.rightBarButtonItem = end
        resizeButton = resize

        let web = page.handleHybridPage(containerScrollView: scroll, webViewClass: HPKWebView.self,
                                        webViewIndex: 1, domClass: "native", indexAttribute: "data-index")
        page.layoutWithComponentModels([
            Card(componentIndex: "0", title: "原生头部\n向上滑动，进入网页正文", height: headerHeight, color: .systemIndigo),
            Card(componentIndex: "1", title: "原生页尾\n网页和原生组件共享同一条滚动流", height: 190, color: .systemBlue)
        ])
        page.layoutWithWebComponentModels([
            Card(componentIndex: "inline", title: "网页中的 UIKit 原生卡片\n点击「改高度」查看 DOM 与原生布局同步", height: 0, color: .systemTeal)
        ])
        cards.onFinish = { [weak self, weak inline, weak resize] in
            inline?.isEnabled = true
            resize?.isEnabled = true
            guard let self, ProcessInfo.processInfo.arguments.contains("--smoke-test"), !self.hasRunSmokeTest else { return }
            self.hasRunSmokeTest = true
            Task { await self.runSmokeTest() }
        }
        web.loadHTMLString(Self.html, baseURL: nil)
    }

    @objc private func jumpToInline() { Task { try? await scrollToInline(animated: true) } }

    private func scrollToInline(animated: Bool) async throws {
        guard let frame = try await page.getAllWebComponentDomFrames()["inline"] else { return }
        page.scrollToContentOffset(CGPoint(x: 0, y: headerHeight + frame.minY - 40), animated: animated)
    }

    @objc private func resizeInline() {
        guard let resizeButton else { return }
        resizeButton.isEnabled = false
        Task {
            defer { resizeButton.isEnabled = true }
            do {
                try await changeInlineHeight()
                try await scrollToInline(animated: true)
            } catch {
                let alert = UIAlertController(title: "布局更新失败", message: error.localizedDescription, preferredStyle: .alert)
                alert.addAction(UIAlertAction(title: "关闭", style: .cancel))
                present(alert, animated: true)
            }
        }
    }

    private func changeInlineHeight() async throws {
        guard let frame = try await page.getAllWebComponentDomFrames()["inline"] else { return }
        let next = !expanded
        try await page.resizeWebComponent(index: "inline", size: CGSize(width: frame.width, height: next ? 200 : 100))
        expanded = next
    }

    @objc private func jumpToEnd() { scrollToEnd(animated: true) }

    private func scrollToEnd(animated: Bool) {
        page.scrollToContentOffset(CGPoint(x: 0, y: scroll.contentSize.height), animated: animated)
    }

    private func runSmokeTest() async {
        do {
            try await Task.sleep(nanoseconds: 300_000_000)
            try await scrollToInline(animated: false)
            let initial = await eventually { self.page.visibleWebComponentViews.first?.bounds.height == 100 }
            try await changeInlineHeight()
            let resized = await eventually { self.page.visibleWebComponentViews.first?.bounds.height == 200 }
            scrollToEnd(animated: false)
            let footer = await eventually { self.page.visibleComponentModels.contains { $0.componentIndex == "1" } }
            let result = initial && resized && footer ? "PASS" : "FAIL"
            NSLog("HPK_DEMO_SMOKE \(result) inline=\(initial) resized=\(resized) footer=\(footer)")
            try await scrollToInline(animated: false)
        } catch {
            NSLog("HPK_DEMO_SMOKE FAIL \(error)")
        }
    }

    private func eventually(_ condition: () -> Bool) async -> Bool {
        for _ in 0..<80 {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 25_000_000)
        }
        return false
    }

    private static let html = """
    <!doctype html><html lang="zh-CN"><head><meta charset="utf-8">
    <meta name="viewport" content="width=device-width, initial-scale=1">
    <style>
    :root { color-scheme: light dark; } body { margin: 0; font: 18px/1.65 -apple-system, sans-serif; }
    section { padding: 24px; } h1 { line-height: 1.2; } .chapter { min-height: 360px; }
    .native { box-sizing: border-box; height: 100px; }
    </style></head><body>
    <section class="chapter"><h1>网页正文</h1><p>这一段由 WebKit 渲染。上方是 UIKit 原生头部，下方将出现一张嵌入网页的 UIKit 卡片。</p>
    <p>继续滑动，或者点击导航栏中的「卡片」直接跳转。</p></section>
    <div class="native" data-index="inline"></div>
    <section class="chapter"><h2>卡片之后仍是网页</h2><p>点击「改高度」会修改 HTML 占位符，原生卡片高度随之变化。</p>
    <p>继续滑动到末尾，可看到独立的原生页尾。</p></section>
    </body></html>
    """
}
