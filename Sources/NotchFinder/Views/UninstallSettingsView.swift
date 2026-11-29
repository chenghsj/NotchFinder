import SwiftUI

struct UninstallSettingsView: View {
    let uninstall: () throws -> Void
    @State private var confirmsUninstall = false
    @State private var errorMessage: String?

    var body: some View {
        Form {
            Section {
                VStack(alignment: .leading, spacing: 12) {
                    Text(L10n.text("解除安裝 Notch Finder？")).font(.headline)
                    Text(L10n.text("Notch Finder 將結束並移到垃圾桶，同時移除下列項目。"))
                    VStack(alignment: .leading, spacing: 6) {
                        item("登入項目")
                        item("設定、快捷鍵和側邊欄喜好項目")
                        item("本機剪貼簿歷史")
                        item("已儲存的 App 狀態和快取")
                    }
                    Text(L10n.text("若要撤銷已授予的權限，請前往「系統設定」的「隱私權與安全性」。"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Button(L10n.text("解除安裝…")) {
                        errorMessage = nil
                        confirmsUninstall = true
                    }
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("uninstall.review")
                    if let errorMessage {
                        Text(errorMessage).foregroundStyle(.red).textSelection(.enabled)
                    }
                }
                .padding(.vertical, 4)
            }
        }
        .formStyle(.grouped)
        .alert(L10n.text("解除安裝 Notch Finder？"), isPresented: $confirmsUninstall) {
            Button(L10n.text("取消"), role: .cancel) {}
            Button(L10n.text("解除安裝"), role: .destructive) {
                do { try uninstall() }
                catch { errorMessage = error.localizedDescription }
            }
        } message: {
            Text(L10n.text("設定和剪貼簿歷史將永久刪除。你瀏覽或複製過的原始檔案會保留。"))
        }
    }

    private func item(_ key: String) -> some View {
        Label { Text(L10n.text(key)) } icon: {
            Image(systemName: "checkmark.circle.fill").foregroundStyle(.tint)
        }
    }
}
