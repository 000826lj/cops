import SwiftUI

/// 首次安装打开时显示一次的启动加载页，动画结束后自动进入全屏网页。
struct FirstLaunchView: View {
    var body: some View {
        ZStack {
            Color(.systemBackground)
                .ignoresSafeArea()
            VStack(spacing: 20) {
                logoView
                Text("智慧管理")
                    .font(.title2.weight(.bold))
                    .foregroundColor(.primary)
                HStack(spacing: 10) {
                    ProgressView()
                        .progressViewStyle(.circular)
                    Text("正在初始化，请稍候…")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                }
            }
            .padding(36)
        }
    }

    private var logoView: some View {
        Group {
            if let path = Bundle.main.path(forResource: "school-logo", ofType: "png"),
               let image = UIImage(contentsOfFile: path) {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 112, height: 112)
            } else {
                Image(systemName: "photo.on.rectangle.angled")
                    .font(.system(size: 48))
                    .foregroundColor(.accentColor)
            }
        }
    }
}
