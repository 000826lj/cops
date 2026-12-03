import AVFoundation
import SwiftUI

struct CameraView: View {
    @Environment(\.dismiss) private var dismiss
    @StateObject private var camera = CameraCaptureService()
    @State private var message = ""
    @State private var isCapturing = false
    @State private var showSettings = false

    var body: some View {
        ZStack {
            CameraPreview(session: camera.session)
                .ignoresSafeArea()
                .background(Color.black)

            VStack {
                HStack {
                    Button(action: { dismiss() }) {
                        Image(systemName: "xmark")
                            .font(.title3.weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(12)
                            .background(.black.opacity(0.45), in: Circle())
                    }
                    Spacer()
                }
                .padding()
                Spacer()
                if !message.isEmpty {
                    Text(message)
                        .font(.callout)
                        .foregroundStyle(.white)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .background(.black.opacity(0.65), in: Capsule())
                        .padding(.bottom, 20)
                }
                Button(action: capture) {
                    Circle()
                        .fill(.white)
                        .frame(width: 72, height: 72)
                        .overlay(Circle().stroke(.black.opacity(0.35), lineWidth: 3))
                }
                .disabled(isCapturing)
                .padding(.bottom, 30)
            }
        }
        .task {
            do {
                guard await camera.requestCameraAccess() else {
                    message = "请在设置中允许访问相机"
                    showSettings = true
                    return
                }
                try camera.configure()
                camera.start()
            } catch {
                message = error.localizedDescription
            }
        }
        .onDisappear { camera.stop() }
        .alert("需要相机权限", isPresented: $showSettings) {
            Button("打开设置") {
                UIApplication.shared.open(URL(string: UIApplication.openSettingsURLString)!)
            }
            Button("取消", role: .cancel) { dismiss() }
        } message: {
            Text("请在系统设置中允许家庭相册备份访问相机。")
        }
    }

    private func capture() {
        isCapturing = true
        message = "正在拍照并上传..."
        Task {
            do {
                guard let token = KeychainStore.shared.get("authToken") else { throw BackupError.unauthorized }
                let data = try await camera.capturePhoto()
                try await APIClient.shared.uploadCapturedPhoto(data, token: token)
                await MainActor.run {
                    message = "已上传"
                    isCapturing = false
                }
                try? await Task.sleep(nanoseconds: 600_000_000)
                await MainActor.run { dismiss() }
            } catch {
                await MainActor.run {
                    message = error.localizedDescription
                    isCapturing = false
                }
            }
        }
    }
}

private struct CameraPreview: UIViewRepresentable {
    let session: AVCaptureSession

    func makeUIView(context: Context) -> PreviewView {
        let view = PreviewView()
        view.videoPreviewLayer.session = session
        view.videoPreviewLayer.videoGravity = .resizeAspectFill
        return view
    }

    func updateUIView(_ uiView: PreviewView, context: Context) {
        uiView.videoPreviewLayer.session = session
    }
}

private final class PreviewView: UIView {
    override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
    var videoPreviewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
}
