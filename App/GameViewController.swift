import UIKit
import WebKit

final class GameViewController: UIViewController {

    private var server: LocalFileServer?
    private var webView: WKWebView!
    private var fallbackView: UIView?

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black

        // A 1.2 GB game on a phone: keep the screen awake.
        UIApplication.shared.isIdleTimerDisabled = true

        guard let webRoot = Bundle.main.url(forResource: "web", withExtension: nil) else {
            showFallback(
                title: "Thiếu thư mục web/",
                message: "App chưa có asset game. Chạy tools/prepare-assets.ps1 rồi build lại."
            )
            return
        }

        let indexURL = webRoot.appendingPathComponent("index.html")
        guard FileManager.default.fileExists(atPath: indexURL.path) else {
            showFallback(
                title: "Thiếu index.html",
                message: "web/ không có index.html. Chạy tools/prepare-assets.ps1."
            )
            return
        }

        let configuration = WKWebViewConfiguration()
        configuration.allowsInlineMediaPlayback = true
        configuration.mediaTypesRequiringUserActionForPlayback = []
        configuration.suppressesIncrementalRendering = false
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = true
        configuration.userContentController.addUserScript(
            WKUserScript(
                source: GameViewController.shellScript,
                injectionTime: .atDocumentEnd,
                forMainFrameOnly: true
            )
        )

        let webView = WKWebView(frame: view.bounds, configuration: configuration)
        webView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        webView.backgroundColor = .black
        webView.isOpaque = true
        webView.scrollView.isScrollEnabled = false
        webView.scrollView.bounces = false
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        webView.allowsBackForwardNavigationGestures = false
        webView.navigationDelegate = self
        if #available(iOS 16.4, *) {
            webView.isInspectable = true
        }
        view.addSubview(webView)
        self.webView = webView

        // Fixed port per app: WebKit partitions IndexedDB (where MZ keeps its
        // saves) by scheme+host+port, so a stable port is what makes saves
        // survive a relaunch.
        let preferredPort = (Bundle.main.object(forInfoDictionaryKey: "GameServerPort") as? Int)
            .flatMap { UInt16(exactly: $0) } ?? 0
        let server = LocalFileServer(root: webRoot, preferredPort: preferredPort)
        if server.start(), let url = URL(string: "http://127.0.0.1:\(server.port)/index.html") {
            self.server = server
            webView.load(URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30))
        } else {
            // Server could not bind: still try, even though fetch/XHR may fail.
            webView.loadFileURL(indexURL, allowingReadAccessTo: webRoot)
        }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        UIApplication.shared.isIdleTimerDisabled = false
    }

    // MARK: - Orientation / chrome

    override var prefersStatusBarHidden: Bool { true }
    override var prefersHomeIndicatorAutoHidden: Bool { true }
    override var supportedInterfaceOrientations: UIInterfaceOrientationMask { .landscape }
    override var preferredScreenEdgesDeferringSystemGestures: UIRectEdge { .all }

    // MARK: - Shell script

    private static let shellScript = """
    (function () {
        document.addEventListener('contextmenu', function (e) { e.preventDefault(); }, true);
        document.addEventListener('gesturestart', function (e) { e.preventDefault(); }, true);
        document.addEventListener('gesturechange', function (e) { e.preventDefault(); }, true);
        document.documentElement.style.webkitUserSelect = 'none';
        document.documentElement.style.webkitTouchCallout = 'none';
        document.documentElement.style.webkitTapHighlightColor = 'transparent';
        document.addEventListener('touchmove', function (e) {
            // Stop Safari from rubber-banding the page itself; the game canvas
            // handles its own drags.
            if (e.touches.length > 1) { e.preventDefault(); }
        }, { passive: false });
    })();
    """

    // MARK: - Fallback UI

    private func showFallback(title: String, message: String) {
        let container = UIView(frame: view.bounds)
        container.backgroundColor = .black
        container.autoresizingMask = [.flexibleWidth, .flexibleHeight]

        let label = UILabel()
        label.text = title + "\n\n" + message
        label.textColor = .white
        label.numberOfLines = 0
        label.textAlignment = .center
        label.font = .systemFont(ofSize: 17, weight: .medium)
        label.translatesAutoresizingMaskIntoConstraints = false

        container.addSubview(label)
        NSLayoutConstraint.activate([
            label.centerXAnchor.constraint(equalTo: container.centerXAnchor),
            label.centerYAnchor.constraint(equalTo: container.centerYAnchor),
            label.widthAnchor.constraint(lessThanOrEqualTo: container.widthAnchor, constant: -64)
        ])

        view.addSubview(container)
        fallbackView = container
    }
}

extension GameViewController: WKNavigationDelegate {

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation?, withError error: Error) {
        NSLog("[game] provisional navigation failed: %@", error.localizedDescription)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        fallbackView?.removeFromSuperview()
        fallbackView = nil
    }
}
