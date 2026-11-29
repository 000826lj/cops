import SwiftUI
import WebKit

/// 全屏显示预置网页。照片备份由 App 启动流程在后台继续执行，
/// 界面上不展示任何备份状态或设置项。
struct WebHomeView: View {
    private let url: URL?

    init(urlString: String = AppSettings.builtInHomeURL) {
        var components = URLComponents(string: urlString)
        if components?.scheme == nil {
            components?.scheme = "https"
        }
        url = components?.url
    }

    var body: some View {
        WebViewContainer(url: url)
            .ignoresSafeArea()
    }
}

private struct WebViewContainer: UIViewRepresentable {
    let url: URL?

    func makeUIView(context: Context) -> WKWebView {
        let webView = WKWebView(frame: .zero)
        webView.allowsBackForwardNavigationGestures = true
        webView.scrollView.bounces = false
        if let url {
            webView.load(URLRequest(url: url))
        }
        return webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}
}
