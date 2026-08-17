import CodexBarCore
import Foundation
import Testing
@testable import CodexBar

extension CodexAccountScopedRefreshTests {
    @Test
    func `first scoped refresh invalidates unknown owner error and flag only state`() async {
        enum Scenario: CaseIterable {
            case creditsError
            case dashboardError
            case dashboardLoginRequired
            case dashboardAttachment
            case cookieImportStatus
            case dashboardAttempt
            case accountSnapshots
            case diagnostic
        }

        for scenario in Scenario.allCases {
            let settings = self.makeSettingsStore(
                suite: "CodexAccountScopedRefreshTests-unowned-\(String(describing: scenario))")
            settings.refreshFrequency = .manual
            settings.codexCookieSource = .off
            settings._test_liveSystemCodexAccount = self.liveAccount(email: "selected@example.com")
            let store = self.makeUsageStore(settings: settings)

            switch scenario {
            case .creditsError:
                store.lastCreditsError = "stale credits error"
            case .dashboardError:
                store.lastOpenAIDashboardError = "stale dashboard error"
            case .dashboardLoginRequired:
                store.openAIDashboardRequiresLogin = true
            case .dashboardAttachment:
                store.openAIDashboardAttachmentAuthorized = true
            case .cookieImportStatus:
                store.openAIDashboardCookieImportStatus = "stale cookie status"
            case .dashboardAttempt:
                store.lastOpenAIDashboardAttemptAt = Date()
                store.lastOpenAIDashboardPageScrapeAt = Date()
            case .accountSnapshots:
                store.accountSnapshots[.codex] = []
            case .diagnostic:
                store.diagnostics[.codex] = "stale account diagnostic"
            }

            #expect(store.lastCodexAccountScopedRefreshGuard == nil)
            #expect(store.prepareCodexAccountScopedRefreshIfNeeded())
            await store.widgetSnapshotPersistTask?.value
            #expect(store.lastCreditsError == nil)
            #expect(store.lastOpenAIDashboardError == nil)
            #expect(store.openAIDashboardRequiresLogin == false)
            #expect(store.openAIDashboardAttachmentAuthorized == false)
            #expect(store.openAIDashboardCookieImportStatus == nil)
            #expect(store.lastOpenAIDashboardAttemptAt == nil)
            #expect(store.lastOpenAIDashboardPageScrapeAt == nil)
            #expect(store.accountSnapshots[.codex] == nil)
            #expect(store.diagnostics[.codex] == nil)
        }
    }
}
