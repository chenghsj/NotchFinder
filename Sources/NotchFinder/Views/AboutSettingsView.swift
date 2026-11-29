import AppKit
import SwiftUI

struct AboutSettingsView: View {
    private static let appIcon = NSWorkspace.shared.icon(forFile: Bundle.main.bundlePath)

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
                VStack(spacing: 6) {
                    Image(nsImage: Self.appIcon)
                        .resizable()
                        .scaledToFit()
                        .frame(width: 120, height: 120)
                        .accessibilityHidden(true)
                    Text(verbatim: appName)
                        .font(.title.weight(.semibold))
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
                .frame(maxWidth: .infinity)
                .padding(.vertical, 10)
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
