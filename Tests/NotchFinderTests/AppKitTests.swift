import Testing

// MainActor tests yield while waiting for AppKit, file reads, or animations.
// Serialize across these suites so another suite cannot occupy the same run
// loop or change shared window state while a test is suspended.
@Suite(.serialized)
enum AppKitTests {
    @MainActor struct AgentTests {}
    @MainActor struct ArchitectureRegressionTests {}
    @MainActor struct ArchiveExtractionTests {}
    @MainActor struct ClipboardHistoryStoreTests {}
    @MainActor struct DockIconVisibilityTests {}
    @MainActor struct FilePreviewSessionTests {}
    @MainActor struct FileShelfTests {}
    @MainActor struct FinderFeaturesTests {}
    @MainActor struct FolderPreviewPanelTests {}
    @MainActor struct NotchPanelHistoryTests {}
    @MainActor struct TrashRemovalTests {}
}
