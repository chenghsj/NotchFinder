import AppKit

/// Asks the user before the first agent command of each launch.
///
/// Any program in the account can write the app's preferences, so a saved setting does not prove that
/// the user chose it. The answer is kept only in memory, where other programs cannot forge it.
@MainActor
final class AgentConsent {
    private let settings: NotchSettings
    private let ask: () async -> Bool
    private var question: Task<Bool, Never>?

    init(settings: NotchSettings, ask: @escaping () async -> Bool = AgentConsent.askUser) {
        self.settings = settings
        self.ask = ask
    }

    /// Commands that arrive while the question is open share its answer.
    func isGranted() async -> Bool {
        if settings.isAgentAccessConfirmed { return true }
        guard settings.allowsAgentAccess else { return false }
        let question = question ?? Task {
            let allowed = await ask()
            self.question = nil
            // Turning the setting off meanwhile also answers the question.
            guard settings.allowsAgentAccess else { return false }
            if allowed { settings.confirmAgentAccess() } else { settings.allowsAgentAccess = false }
            return allowed
        }
        self.question = question
        return await question.value
    }

    /// Test copies have their own bundle identifier, and with it their own macOS permissions.
    /// The code signature covers the identifier, unlike an environment variable or a preference.
    nonisolated static func isTestCopy(_ bundleIdentifier: String?) -> Bool {
        bundleIdentifier?.hasPrefix("local.notchfinder.test.") == true
    }

    static func askUser() async -> Bool {
        if isTestCopy(Bundle.main.bundleIdentifier) { return true }
        return await withCheckedContinuation { continuation in
            // A modal alert inside a task would hold up every other main actor task until it closes.
            RunLoop.main.perform(inModes: [.common]) {
                MainActor.assumeIsolated { continuation.resume(returning: runAlert()) }
            }
        }
    }

    private static func runAlert() -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = L10n.text("要允許 Agent 控制 Notch Finder 嗎？")
        alert.informativeText = L10n.text("有程式要求透過指令瀏覽、開啟及搬移檔案。允許後，在結束 Notch Finder 前都有效。若不允許，會關閉「允許 Agent 控制」。")
        // The alert can appear while the user is typing, so Return must not allow access.
        alert.addButton(withTitle: L10n.text("允許")).keyEquivalent = ""
        alert.addButton(withTitle: L10n.text("不允許")).keyEquivalent = "\u{1b}"
        NSApp.activate()
        return alert.runModal() == .alertFirstButtonReturn
    }
}
