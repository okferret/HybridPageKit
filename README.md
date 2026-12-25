# HybridPageKit · Swift

HybridPageKit 是一个基于 UIKit 和 WebKit 的 Swift 页面布局库，参考 [Objective-C HybridPageKit](https://github.com/dequan1331/HybridPageKit/tree/3500feb2cb3cbd2efbf54c309ea7c9baf7b03e31) 移植。它可以让原生头尾、HTML 正文和嵌在正文中的 UIKit 视图共享同一个滚动容器，例如在文章中嵌入商品卡片或播放器。

| 页面模式 | 适用场景 | 入口 |
| --- | --- | --- |
| 纯原生 | 按顺序排列的 UIKit 组件 | [`handleSingleScrollView(_:)`](Sources/HybridPageKit/HPKPageHandler.swift) |
| 单 WebView | 在现有 WebView 的 HTML 占位符上挂载 UIKit 视图 | [`handleSingleWebView(_:domClass:indexAttribute:)`](Sources/HybridPageKit/HPKPageHandler.swift) |
| 混合页面 | 网页正文与原生头尾连续滚动，正文也可包含原生视图 | [`handleHybridPage`](Sources/HybridPageKit/HPKPageHandler.swift) |

框架提供组件预加载与复用、DOM 占位符测量、导航代理转发和阅读位置恢复，不接管业务数据加载。

## 安装

- **工具链**：Swift 5.9 或更新版本；没有第三方依赖。
- **最低部署版本**：iOS 15、iPadOS 15 和 Mac Catalyst 15（macOS 12 Monterey 起）。iPadOS 与 iOS 共用部署目标；Mac 端需要启用 Mac Catalyst，不支持原生 AppKit、tvOS 或 watchOS。

在 Xcode 选择 **File → Add Package Dependencies**，填写本仓库地址；如果已经检出仓库，选择 **Add Local** 并指向包含 [`Package.swift`](Package.swift) 的目录。将 **HybridPageKit** 库产品添加到应用目标。

## 运行 Demo

在 Xcode 中打开 [`HybridPageKitDemo.xcodeproj`](Demo/HybridPageKitDemo.xcodeproj/project.pbxproj)，选择 `HybridPageKitDemo` scheme，运行目标选 iPhone／iPad 模拟器或 **My Mac（Mac Catalyst）**，按 **⌘R**。Demo 直接引用本仓库的 Swift Package，网页内容完全离线。

- **卡片**：跳至网页正文里的 UIKit 原生组件。
- **改高度**：切换 DOM 占位符高度，观察原生卡片随之变化。
- **页尾**：跳过网页正文，滚动到独立的 UIKit 页尾。

如果 Xcode 提示 Mac Catalyst 目标需要开发团队，可在 **Signing & Capabilities** 中选择团队；仅在当前 Mac 上验证时，也可用以下命令进行临时签名构建，无需证书：

```sh
xcodebuild -project Demo/HybridPageKitDemo.xcodeproj -scheme HybridPageKitDemo \
  -destination "platform=macOS,variant=Mac Catalyst" \
  -derivedDataPath .build/demo-catalyst CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY=- build
```

自动冒烟验证：在 Xcode 的 **Edit Scheme → Run → Arguments** 加入 `--smoke-test` 后启动。控制台出现 `HPK_DEMO_SMOKE PASS inline=true resized=true footer=true` 即表示三个检查均通过。移除启动参数即可手动体验。

## 混合页面示例

```swift
import UIKit
import HybridPageKit

struct Banner: HPKModelProtocol {
    let componentIndex: String
    let text: String
}

final class BannerController: HPKControllerProtocol {
    func supports(_ model: any HPKModelProtocol) -> Bool { model is Banner }
    func height(for model: any HPKModelProtocol, width: CGFloat) -> CGFloat { 72 }
    func makeView(for model: any HPKModelProtocol) -> UIView { UILabel() }
    func reuseIdentifier(for model: any HPKModelProtocol) -> String? { "banner" }
    func configure(_ view: UIView, for model: any HPKModelProtocol) {
        guard let label = view as? UILabel, let banner = model as? Banner else { return }
        label.text = banner.text
        label.textAlignment = .center
        label.backgroundColor = .secondarySystemBackground
    }
}

final class ArticleViewController: UIViewController {
    private lazy var page = HPKPageHandler(componentsControllers: [BannerController()])

    override func viewDidLoad() {
        super.viewDidLoad()
        let scroll = UIScrollView(frame: view.bounds)
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.contentInsetAdjustmentBehavior = .never
        view.addSubview(scroll)
        let safeArea = view.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: safeArea.topAnchor),
            scroll.bottomAnchor.constraint(equalTo: safeArea.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: safeArea.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: safeArea.trailingAnchor)
        ])

        let web = page.handleHybridPage(
            containerScrollView: scroll, webViewClass: HPKWebView.self,
            webViewIndex: 1, domClass: "native-component", indexAttribute: "data-index"
        )
        page.layoutWithComponentModels([
            Banner(componentIndex: "0", text: "文章标题"),
            Banner(componentIndex: "1", text: "相关阅读")
        ])
        page.layoutWithWebComponentModels([
            Banner(componentIndex: "recommendation", text: "网页正文内的原生组件")
        ])
        web.loadHTMLString("""
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <p>文章正文</p>
        <div class="native-component" data-index="recommendation" style="height:72px"></div>
        <p>文章结尾</p>
        """, baseURL: nil)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        page.notify(.didAppear)
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        page.notify(.didDisappear)
        if isMovingFromParent || isBeingDismissed || navigationController?.isBeingDismissed == true {
            page.detach()
        }
    }
}
```

## 布局与生命周期

- **纯原生**：用 `handleSingleScrollView(_:)` 绑定容器，再提交原生模型；**单 WebView**：用 `handleSingleWebView(_:domClass:indexAttribute:)` 绑定现有 WebView，再提交网页模型；**混合**：提交两组模型，WebView 按 `webViewIndex` 插入排好序的原生列表。
- 同一个列表内的 `componentIndex` 必须唯一且在挂载期间保持稳定；修改索引后请重新提交整组模型。原生默认按整数索引排序，非整数按 `0` 处理，同值保持输入顺序。网页组件由同名 DOM 属性定位，尺寸取自 DOM，不使用控制器的原生高度。只测量主文档中的占位符；WebView 视口尺寸变化时自动重新测量；网页脚本更新 DOM 且未改变文档或视口尺寸时，显式调用 `relayoutWithWebComponentChange()`。
- 返回复用标识的组件按可见区和预加载区挂载、回收。同一控制器中，同一个复用标识应对应同一种视图。原生组件高度变化后调用 `relayoutWithComponentChange()`；可用 `resizeWebComponent(index:size:marginLeft:)` 修改占位符，单位为 CSS 像素。异步查询或调整期间若解绑或提交了新文档，旧任务不再返回成功布局；已提交给 WebKit 的脚本无法撤回。
- API 运行于主线程。持有 `HPKPageHandler` 至页面结束，并在明确销毁或换绑页面时调用 `detach()` 归还托管 WebView，并恢复外层容器原本的内容尺寸。组件回调中请求布局或解绑时，变更会在当前布局遍历结束后按顺序执行。控制器的出现／消失事件由宿主手动转发；内存警告和 App 前后台通知自动转发。设置导航代理时使用页面处理器的 `setNavigationDelegate(_:)`，并在宿主持有代理。
- WebView 池按类型复用，归还时还原初始滚动开关、内容边距、UA 和页面缩放；子类添加的脚本处理器等状态应在入池钩子中清理。复用池**不清除浏览历史或网站数据**。需要独立历史或指定数据存储时，使用接收现成 WebView 的重载，不入池。手动借出并归还的实例，归还后不可继续操作或再次归还。复用时默认加载空白页；可配置复用 URL。

## 与 Objective-C 版的差异

这是核心功能移植，不是二进制或 API 一比一替换。Swift 协议和闭包替代了宏、选择器广播及生命周期注入；未移植依赖私有 API 的清空历史、全局菜单／双击修补，也未移植上游新闻 Demo App、CocoaPods 或 Carthage 工程。

## 测试

[回归测试](Tests/HybridPageKitTests/HybridPageKitTests.swift)使用本地 HTML，不依赖外网。覆盖三种页面模式，以及双向滚动复用、增量布局、容器尺寸与边距变化、回调中替换布局、DOM 尺寸与节点变化、异步操作取消、导航转发和 WebView 重置。

在 Xcode 打开 [`Package.swift`](Package.swift)，选择 iPhone 或 iPad 模拟器后执行 **Product → Test**。也可运行以下命令，将设备名替换为本机已安装的模拟器：

```sh
xcodebuild -scheme HybridPageKit -destination 'platform=iOS Simulator,name=iPhone 18 Pro' test
```

最近一次验证：iPhone 和 iPad 的 27.3 模拟器分别通过 21 项回归测试，Mac Catalyst Demo 通过卡片跳转、动态改高和页尾跳转三项冒烟检查。最低部署版本已配置，但未在 iOS／iPadOS 15 或 macOS 12 上实测。

## 许可证

本项目采用 MIT 许可证。详见 [`LICENSE`](LICENSE) 和[上游 MIT 声明](LICENSE-UPSTREAM)。
