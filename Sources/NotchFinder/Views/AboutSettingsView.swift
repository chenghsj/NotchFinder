import AppKit
import SwiftUI

struct AboutSettingsView: View {
    private static let appIcon = NSWorkspace.shared.icon(forFile: Bundle.main.bundlePath)

    @Bindable var settings: NotchSettings
    let updates: AppUpdates
    let uninstall: () throws -> Void

    private let bundle = Bundle.main

    private var appName: String {
        bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String
            ?? bundle.object(forInfoDictionaryKey: "CFBundleName") as? String
            ?? "Notch Finder"
    }

    var body: some View {
        let repository = GitHubRelease.repositoryURL
        Form {
            Section {
                HStack(spacing: 14) {
                    Image(nsImage: Self.appIcon)
                        .resizable()
                        .scaledToFit()
                        .frame(width: 64, height: 64)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(verbatim: appName)
                            .font(.title2.weight(.semibold))
                        if let version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String {
                            Text(L10n.text("版本 %@", version))
                                .font(.callout)
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
                        if let copyright = bundle.object(forInfoDictionaryKey: "NSHumanReadableCopyright") as? String {
                            Text(verbatim: copyright)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .padding(.vertical, 4)
            }

            Section {
                Toggle(L10n.text("自動檢查更新"), isOn: $settings.checksForUpdates)
                Toggle(L10n.text("自動下載並安裝更新"), isOn: $settings.automaticallyUpdates)
                    .disabled(!settings.checksForUpdates)
                Button(updates.manualCheckTitle, action: updates.checkManually)
                    .disabled(updates.manualCheckUnavailable)
            } header: {
                Text(L10n.text("軟體更新"))
            } footer: {
                if settings.updateReadyToInstall {
                    Text(L10n.text("更新已就緒，退出 Notch Finder 後安裝。"))
                } else if settings.installsUpdatesOnQuit {
                    Text(L10n.text("下載並驗證更新後，等你退出 Notch Finder 再安裝。"))
                }
            }

            Section {
                resourceLink(L10n.text("專案首頁"), symbol: "globe", detail: "chenghsj/NotchFinder",
                             destination: repository)
                resourceLink(L10n.text("回報問題"), symbol: "lifepreserver", detail: "GitHub Issues",
                             destination: repository.appending(component: "issues"))
                resourceLink(L10n.text("開源授權"), symbol: "doc.text", detail: "MIT License",
                             destination: repository.appending(path: "blob/HEAD/LICENSE"))

                if let minimum = bundle.object(forInfoDictionaryKey: "LSMinimumSystemVersion") as? String {
                    LabeledContent {
                        Text(L10n.text("macOS %@ 或更新版本", minimum))
                    } label: {
                        Label(L10n.text("系統需求"), systemImage: "desktopcomputer")
                    }
                }
            }

            UninstallSettingsView(uninstall: uninstall)
        }
        .formStyle(.grouped)
    }

    private func resourceLink(_ title: String, symbol: String, detail: String, destination: URL) -> some View {
        Link(destination: destination) {
            HStack {
                Label(title, systemImage: symbol)
                    .foregroundStyle(.primary)
                Spacer(minLength: 12)
                Text(verbatim: detail)
                    .foregroundStyle(.tint)
                    .multilineTextAlignment(.trailing)
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .help(destination.absoluteString)
    }
}
