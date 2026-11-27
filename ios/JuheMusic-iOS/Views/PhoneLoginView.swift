import SwiftUI

/// 网易手机号+密码登录：不走二维码，直接调官方账号登录接口拿会话。
/// 密码只在登录那一刻用一次 MD5，不存 App、不写日志；登录态只存本机 Keychain。
struct PhoneLoginView: View {
    @ObservedObject var loginService: LoginService
    @Environment(\.dismiss) private var dismiss
    @State private var phone = ""
    @State private var password = ""
    @State private var isLoggingIn = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 20) {
                Text("用网易手机号+密码登录")
                    .font(.headline)
                TextField("手机号", text: $phone)
                    .keyboardType(.phonePad)
                    .textContentType(.telephoneNumber)
                    .textFieldStyle(.roundedBorder)
                    .padding(.horizontal)
                SecureField("密码", text: $password)
                    .textContentType(.password)
                    .textFieldStyle(.roundedBorder)
                    .padding(.horizontal)
                Button(isLoggingIn ? "正在登录…" : "登录") {
                    guard !isLoggingIn else { return }
                    isLoggingIn = true
                    Task {
                        await loginService.neteasePhoneLogin(phone: phone, password: password)
                        isLoggingIn = false
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(phone.isEmpty || password.isEmpty || isLoggingIn)
                if let detail = loginService.statusDetail {
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal)
                }
                if case .failed(let message) = loginService.state {
                    Text(message)
                        .font(.subheadline)
                        .foregroundStyle(.red)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal)
                }
                Text("密码只在登录那一刻用，不存在 App 里；登录态只存本机 Keychain。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                Spacer()
            }
            .padding(.top)
            .navigationTitle("手机号登录")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
            }
            .onChange(of: loginService.state) { _, newState in
                if newState == .success {
                    Task {
                        try? await Task.sleep(nanoseconds: 800_000_000)
                        dismiss()
                    }
                }
            }
        }
    }
}
