import SwiftUI
import CoreImage.CIFilterBuiltins

struct IOSLoginView: View {
    @Environment(\.dynamicTypeSize) private var typeSize
    @StateObject private var session = MobileLoginSession()
    @EnvironmentObject private var appState: AppState
    @Environment(\.dismiss) private var dismiss
    @State private var refreshID = UUID()
    @State private var mode = 0
    @State private var cookie = ""
    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 24) {
                    if typeSize.isAccessibilitySize { modePicker.pickerStyle(.menu) }
                    else { modePicker.pickerStyle(.segmented) }
                    if mode == 0 {
                        if let key = session.key, let qr = Self.qrImage(key) {
                            Image(uiImage: qr).interpolation(.none).resizable().scaledToFit().frame(maxWidth: 260).padding(12).background(.white).clipShape(RoundedRectangle(cornerRadius: 16))
                                .accessibilityLabel("网易云登录二维码")
                            ShareLink(item: Image(uiImage: qr), preview: SharePreview("澄音登录二维码", image: Image(uiImage: qr))) { Label("保存或分享二维码", systemImage: "square.and.arrow.up") }
                        } else if session.isLoading { ProgressView() }
                        Text(session.status).font(.headline).multilineTextAlignment(.center)
                        Button("刷新二维码") { refreshID = UUID() }.buttonStyle(.bordered)
                        Text("用另一台设备上的网易云音乐扫码。也可以保存二维码，再在网易云音乐「扫一扫」中从相册选取。").font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    } else {
                        SecureField("Cookie", text: $cookie).textInputAutocapitalization(.never).autocorrectionDisabled().textFieldStyle(.roundedBorder)
                        Button("登录") {
                            Task { await session.login(cookie: cookie); cookie = "" }
                        }.buttonStyle(.borderedProminent).disabled(cookie.isEmpty || session.isLoading)
                        Text("粘贴网易云音乐网页版的登录 Cookie。它只保存在本机钥匙串中。").font(.footnote).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
                        if session.isLoading { ProgressView("正在验证…") }
                    }
                    if let error = session.errorMessage { Text(error).foregroundStyle(.red).font(.subheadline) }
                }.padding(24).frame(maxWidth: 520).frame(maxWidth: .infinity)
            }
            .navigationTitle("登录网易云音乐").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } } }
        }
        .task(id: "\(mode)-\(refreshID)") { if mode == 0 { await session.poll() } }
        .onReceive(session.$account) { account in
            if let account { appState.didLogin(account: account); dismiss() }
        }
        .onDisappear { session.cancel(); cookie = "" }
    }
    private var modePicker: some View {
        Picker("登录方式", selection: $mode) {
            Text("扫码登录").tag(0)
            Text("Cookie 登录").tag(1)
        }.accessibilityValue(mode == 0 ? "扫码登录" : "Cookie 登录")
    }

    private static func qrImage(_ key: String) -> UIImage? {
        guard let url = try? NeteaseMobileRoute.qrURL(key: key) else { return nil }
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(url.absoluteString.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 8, y: 8)),
              let cg = CIContext().createCGImage(output, from: output.extent) else { return nil }
        return UIImage(cgImage: cg)
    }
}
