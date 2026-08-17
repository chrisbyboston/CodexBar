import CodexBarCore
import Foundation
@testable import CodexBar

@MainActor
extension StatusMenuTests {
    func isolateCodexAccountStateForTesting(_ settings: SettingsStore, email: String) {
        settings._test_managedCodexAccountStoreURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("StatusMenuTests-\(UUID().uuidString)")
        settings._test_liveSystemCodexAccount = ObservedSystemCodexAccount(
            email: email,
            codexHomePath: "/tmp/codex-menu-test",
            observedAt: Date())
    }
}
