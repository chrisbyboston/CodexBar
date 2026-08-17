import AppKit
import CodexBarCore
import Foundation
import Testing
@testable import CodexBar

@Suite(.serialized)
@MainActor
struct StatusMenuCodexOwnershipFallbackTests {
    @Test
    func `live fallback follows reconciled owner instead of immutable startup account`() throws {
        try self.assertLiveTransition(
            suffix: "different-email",
            startupEmail: "startup@example.com",
            currentEmail: "current@example.com",
            startupAccountID: "account-startup",
            currentAccountID: "account-current")
        try self.assertLiveTransition(
            suffix: "same-email",
            startupEmail: "shared@example.com",
            currentEmail: "shared@example.com",
            startupAccountID: "account-startup",
            currentAccountID: "account-current")
    }

    @Test
    func `known account switch clears diagnostic before rebuilding current card`() throws {
        let settings = self.makeSettings(suffix: "diagnostic-transition")
        settings._test_liveSystemCodexAccount = self.liveAccount(
            email: "account-a@example.com",
            accountID: "account-a")
        settings.codexActiveSource = .liveSystem
        _ = settings.codexVisibleAccountProjection

        let store = self.makeStore(settings: settings)
        store.snapshots[.codex] = self.snapshot(email: "account-a@example.com")
        let staleDiagnostic = "Account A diagnostic"
        store.diagnostics[.codex] = staleDiagnostic
        store.lastCodexAccountScopedRefreshGuard = store.currentCodexAccountScopedRefreshGuard(
            preferCurrentSnapshot: false)

        let controller = StatusItemController(
            store: store,
            settings: settings,
            account: AccountInfo(email: "account-a@example.com", plan: "Startup Plan"),
            updater: DisabledUpdaterController(),
            preferencesSelection: PreferencesSelection(),
            statusBar: .system)
        defer {
            controller.releaseStatusItemsForTesting()
            settings._test_liveSystemCodexAccount = nil
        }

        settings._test_liveSystemCodexAccount = self.liveAccount(
            email: "account-b@example.com",
            accountID: "account-b")
        settings.invalidateCodexAccountReconciliationSnapshotCache()
        _ = settings.codexVisibleAccountProjection

        #expect(store.prepareCodexAccountScopedRefreshIfNeeded())
        #expect(store.diagnostics[.codex] == nil)
        let model = try #require(controller.menuCardModel(for: .codex))
        #expect(model.email == "account-b@example.com")
        #expect(model.subtitleText != staleDiagnostic)
    }

    private func assertLiveTransition(
        suffix: String,
        startupEmail: String,
        currentEmail: String,
        startupAccountID: String,
        currentAccountID: String) throws
    {
        let settings = self.makeSettings(suffix: suffix)
        settings._test_liveSystemCodexAccount = self.liveAccount(
            email: startupEmail,
            accountID: startupAccountID)
        settings.codexActiveSource = .liveSystem
        _ = settings.codexVisibleAccountProjection

        let controller = StatusItemController(
            store: self.makeStore(settings: settings),
            settings: settings,
            account: AccountInfo(email: startupEmail, plan: "Startup Plan"),
            updater: DisabledUpdaterController(),
            preferencesSelection: PreferencesSelection(),
            statusBar: .system)
        defer {
            controller.releaseStatusItemsForTesting()
            settings._test_liveSystemCodexAccount = nil
        }

        settings._test_liveSystemCodexAccount = self.liveAccount(
            email: currentEmail,
            accountID: currentAccountID)
        settings.invalidateCodexAccountReconciliationSnapshotCache()
        settings.cachedCodexAccountMenuProjection = nil
        #expect(controller.accountInfoForCodexMenuDisplay().hasIdentity == false)

        let projection = settings.codexVisibleAccountProjection
        let activeID = try #require(projection.activeVisibleAccountID)
        let activeAccount = try #require(projection.visibleAccounts.first { $0.id == activeID })
        #expect(activeAccount.workspaceAccountID == currentAccountID)

        let fallback = controller.accountInfoForCodexMenuDisplay()
        #expect(fallback.email == currentEmail)
        #expect(fallback.plan == nil)
    }

    private func makeSettings(suffix: String) -> SettingsStore {
        let settings = testSettingsStore(suiteName: "StatusMenuCodexOwnershipFallbackTests-\(suffix)")
        settings.refreshFrequency = .manual
        settings.codexCookieSource = .off
        settings.statusChecksEnabled = false
        return settings
    }

    private func makeStore(settings: SettingsStore) -> UsageStore {
        UsageStore(
            fetcher: UsageFetcher(environment: [:]),
            browserDetection: BrowserDetection(cacheTTL: 0),
            settings: settings,
            startupBehavior: .testing,
            environmentBase: [:])
    }

    private func liveAccount(email: String, accountID: String) -> ObservedSystemCodexAccount {
        ObservedSystemCodexAccount(
            email: email,
            workspaceAccountID: accountID,
            codexHomePath: "/Users/test/.codex",
            observedAt: Date(),
            identity: .providerAccount(id: accountID))
    }

    private func snapshot(email: String) -> UsageSnapshot {
        UsageSnapshot(
            primary: RateWindow(
                usedPercent: 25,
                windowMinutes: 300,
                resetsAt: nil,
                resetDescription: nil),
            secondary: nil,
            updatedAt: Date(),
            identity: ProviderIdentitySnapshot(
                providerID: .codex,
                accountEmail: email,
                accountOrganization: nil,
                loginMethod: "Pro"))
    }
}
