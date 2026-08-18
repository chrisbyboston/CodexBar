import CodexBarCore
import Foundation
import Testing
@testable import CodexBar

@Suite(.serialized)
struct CodexRemoteHostDiscoveryTests {
    @Test
    func `discovers ChatGPT connections from concrete SSH aliases and follows includes`() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("codex-remote-host-discovery-\(UUID().uuidString)", isDirectory: true)
        let sshDirectory = root.appendingPathComponent(".ssh", isDirectory: true)
        let includeDirectory = sshDirectory.appendingPathComponent("config.d", isDirectory: true)
        let configURL = sshDirectory.appendingPathComponent("config")
        let includedConfigURL = includeDirectory.appendingPathComponent("work")
        let stateURL = root.appendingPathComponent("state.json")
        defer { try? FileManager.default.removeItem(at: root) }

        try FileManager.default.createDirectory(at: includeDirectory, withIntermediateDirectories: true)
        try Data("""
        Include config.d/*
        Host local-only
          HostName 192.0.2.1
        Host *.wildcard.example !excluded
        """.utf8).write(to: configURL)
        try Data("""
        Host primary-remote secondary-remote
          User developer
        """.utf8).write(to: includedConfigURL)
        let state: [String: Any] = [
            "codex-managed-remote-connections": [
                ["hostId": "remote-ssh-discovered:secondary-remote", "alias": "secondary-remote"],
                ["hostId": "remote-ssh-discovered:not-configured", "alias": "not-configured"],
                ["hostId": "remote-ssh-discovered:primary-remote", "alias": "primary-remote"],
            ],
            "remote-connection-auto-connect-by-host-id": [
                "remote-ssh-discovered:primary-remote": true,
                "remote-ssh-discovered:secondary-remote": false,
            ],
        ]
        try JSONSerialization.data(withJSONObject: state, options: [.sortedKeys]).write(to: stateURL)

        let candidates = CodexRemoteHostDiscovery(
            sshConfigURL: configURL,
            chatGPTStateURL: stateURL)
            .discover()

        #expect(candidates.map(\.alias) == ["secondary-remote", "primary-remote", "local-only"])
        #expect(candidates.map(\.source) == [.chatGPT, .chatGPT, .sshConfig])
        #expect(candidates.map(\.isAutoConnectedByChatGPT) == [false, true, false])
    }

    @Test
    func `malformed ChatGPT state falls back to concrete SSH aliases`() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("codex-remote-host-fallback-\(UUID().uuidString)", isDirectory: true)
        let configURL = root.appendingPathComponent("config")
        let stateURL = root.appendingPathComponent("state.json")
        defer { try? FileManager.default.removeItem(at: root) }

        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("Host primary-remote\nHost *\nHost -unsafe\n".utf8).write(to: configURL)
        try Data("not-json".utf8).write(to: stateURL)

        let candidates = CodexRemoteHostDiscovery(
            sshConfigURL: configURL,
            chatGPTStateURL: stateURL)
            .discover()

        #expect(candidates == [CodexRemoteHostCandidate(
            alias: "primary-remote",
            source: .sshConfig,
            isAutoConnectedByChatGPT: false)])
    }

    @Test
    func `nested relative includes stay rooted in the user SSH directory`() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("codex-remote-host-nested-include-\(UUID().uuidString)", isDirectory: true)
        let sshDirectory = root.appendingPathComponent(".ssh", isDirectory: true)
        let includeDirectory = sshDirectory.appendingPathComponent("config.d", isDirectory: true)
        let configURL = sshDirectory.appendingPathComponent("config")
        defer { try? FileManager.default.removeItem(at: root) }

        try FileManager.default.createDirectory(at: includeDirectory, withIntermediateDirectories: true)
        try Data("Include config.d/work\n".utf8).write(to: configURL)
        try Data("Include shared\n".utf8).write(
            to: includeDirectory.appendingPathComponent("work"))
        try Data("Host nested-remote\n".utf8).write(
            to: sshDirectory.appendingPathComponent("shared"))

        #expect(CodexRemoteHostDiscovery.sshHosts(in: configURL) == ["nested-remote"])
    }

    @Test
    func `SSH tokenizer keeps quoted aliases and removes comments`() {
        let tokens = CodexRemoteHostDiscovery.sshConfigTokens(
            in: "Host = primary-remote 'quoted alias' \\\"quoted\\\" # ignored")

        #expect(tokens == ["Host", "primary-remote", "quoted alias", "\"quoted\""])
    }
}

@Suite(.serialized)
@MainActor
struct CodexRemoteAuthSettingsPersistenceTests {
    @Test
    func `remote sync requires explicit persisted host approval`() throws {
        let suite = "CodexRemoteAuthSettingsPersistenceTests-approval"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        let configStore = testConfigStore(suiteName: suite)

        let initial = Self.makeSettingsStore(userDefaults: defaults, configStore: configStore)
        #expect(initial.codexRemoteAuthSyncEnabled == false)
        #expect(initial.codexRemoteAuthSyncApprovedHosts.isEmpty)

        initial.setCodexRemoteAuthSyncApproved(true, host: "primary-remote")
        initial.setCodexRemoteAuthSyncApproved(true, host: "PRIMARY-REMOTE")
        initial.setCodexRemoteAuthSyncApproved(true, host: "-unsafe")
        initial.codexRemoteAuthSyncEnabled = true

        let reloaded = Self.makeSettingsStore(userDefaults: defaults, configStore: configStore)
        #expect(reloaded.codexRemoteAuthSyncEnabled)
        #expect(reloaded.codexRemoteAuthSyncApprovedHosts == ["primary-remote"])

        reloaded.setCodexRemoteAuthSyncApproved(false, host: "primary-remote")
        #expect(reloaded.codexRemoteAuthSyncApprovedHosts.isEmpty)
    }

    private static func makeSettingsStore(
        userDefaults: UserDefaults,
        configStore: CodexBarConfigStore) -> SettingsStore
    {
        SettingsStore(
            userDefaults: userDefaults,
            configStore: configStore,
            zaiTokenStore: NoopZaiTokenStore(),
            syntheticTokenStore: NoopSyntheticTokenStore())
    }
}

@Suite(.serialized)
struct CodexRemoteAuthSynchronizerTests {
    @Test
    func `sync sends exact credential to each sanitized host and sorts results`() async throws {
        let authData = try Self.oauthAuthData(accountID: "acct-target")
        let runner = RecordingCodexRemoteSSHRunner()
        let report = await CodexRemoteAuthSynchronizer(runner: runner).sync(
            authData: authData,
            hosts: ["server-b", "server-a", "SERVER-A", "-unsafe"])

        #expect(report.results.map(\.host) == ["server-a", "server-b"])
        #expect(report.failures.isEmpty)
        let calls = await runner.recordedCalls()
        #expect(Set(calls.map(\.host)) == Set(["server-a", "server-b"]))
        #expect(calls.allSatisfy { $0.authData == authData })
        #expect(calls.allSatisfy { $0.fingerprint == CodexAuthFingerprint.fingerprint(data: authData) })
    }

    @Test
    func `partial failure reports only coarse host error and never credential text`() async throws {
        let authData = try Self.oauthAuthData(accountID: "acct-secret")
        let runner = RecordingCodexRemoteSSHRunner(failures: [
            "server-b": .connectionFailed(exitCode: 23),
        ])
        let report = await CodexRemoteAuthSynchronizer(runner: runner).sync(
            authData: authData,
            hosts: ["server-a", "server-b"])

        #expect(report.successes.map(\.host) == ["server-a"])
        #expect(report.failures.map(\.host) == ["server-b"])
        #expect(report.failures.first?.failure == .connectionFailed(exitCode: 23))
        let warning = try #require(report.warningMessage)
        #expect(warning.contains("server-b"))
        #expect(!warning.contains("access-acct-secret"))
        #expect(!warning.contains("refresh-acct-secret"))
    }

    @Test
    func `invalid and API key credentials never reach SSH`() async throws {
        let runner = RecordingCodexRemoteSSHRunner()
        let synchronizer = CodexRemoteAuthSynchronizer(runner: runner)

        let invalidReport = await synchronizer.sync(authData: Data("{}".utf8), hosts: ["server-a"])
        let apiKeyData = try JSONSerialization.data(withJSONObject: ["OPENAI_API_KEY": "sk-test"])
        let apiKeyReport = await synchronizer.sync(authData: apiKeyData, hosts: ["server-b"])

        #expect(invalidReport.failures.first?.failure == .invalidLocalCredential)
        #expect(apiKeyReport.failures.first?.failure == .invalidLocalCredential)
        #expect(await runner.recordedCalls().isEmpty)
    }

    @Test
    func `default SSH runner atomically installs verifies and removes transient backup`() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("codex-remote-ssh-runner-\(UUID().uuidString)", isDirectory: true)
        let binDirectory = root.appendingPathComponent("bin", isDirectory: true)
        let remoteHome = root.appendingPathComponent("remote-home", isDirectory: true)
        let remoteCodexHome = remoteHome.appendingPathComponent(".codex", isDirectory: true)
        let sshURL = binDirectory.appendingPathComponent("ssh")
        let authURL = remoteCodexHome.appendingPathComponent("auth.json")
        let argumentsURL = remoteHome.appendingPathComponent("ssh-arguments.txt")
        defer { try? FileManager.default.removeItem(at: root) }

        try FileManager.default.createDirectory(at: binDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: remoteCodexHome, withIntermediateDirectories: true)
        let fakeSSH = """
        #!/bin/sh
        : > "$HOME/ssh-arguments.txt"
        for argument do
          printf '%s\\n' "$argument" >> "$HOME/ssh-arguments.txt"
          command="$argument"
        done
        exec sh -c "$command"
        """
        try Data(fakeSSH.utf8).write(to: sshURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: sshURL.path)
        let previousAuth = Data("previous-auth".utf8)
        try previousAuth.write(to: authURL)
        let authData = try Self.oauthAuthData(accountID: "acct-atomic")
        let fingerprint = CodexAuthFingerprint.fingerprint(data: authData)
        let runner = DefaultCodexRemoteSSHRunner(environment: [
            "HOME": remoteHome.path,
            "PATH": binDirectory.path + ":/usr/bin:/bin",
        ], sshExecutablePath: sshURL.path)

        try await runner.installAndVerify(authData: authData, fingerprint: fingerprint, host: "test-host")

        #expect(try Data(contentsOf: authURL) == authData)
        #expect(try Self.transientBackupNames(in: remoteCodexHome).isEmpty)
        let attributes = try FileManager.default.attributesOfItem(atPath: authURL.path)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        let arguments = try String(contentsOf: argumentsURL, encoding: .utf8)
        #expect(!arguments.contains("access-acct-atomic"))
        #expect(!arguments.contains("refresh-acct-atomic"))
        #expect(arguments.contains(fingerprint))
    }

    @Test
    func `default SSH runner restores previous credential when final verification fails`() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("codex-remote-ssh-rollback-\(UUID().uuidString)", isDirectory: true)
        let binDirectory = root.appendingPathComponent("bin", isDirectory: true)
        let remoteHome = root.appendingPathComponent("remote-home", isDirectory: true)
        let remoteCodexHome = remoteHome.appendingPathComponent(".codex", isDirectory: true)
        let sshURL = binDirectory.appendingPathComponent("ssh")
        let sha256URL = binDirectory.appendingPathComponent("sha256sum")
        let authURL = remoteCodexHome.appendingPathComponent("auth.json")
        defer { try? FileManager.default.removeItem(at: root) }

        try FileManager.default.createDirectory(at: binDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: remoteCodexHome, withIntermediateDirectories: true)
        let fakeSSH = """
        #!/bin/sh
        for argument do
          command="$argument"
        done
        exec sh -c "$command"
        """
        try Data(fakeSSH.utf8).write(to: sshURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: sshURL.path)
        let fakeSHA256 = """
        #!/bin/sh
        count=0
        if [ -f "$HOME/hash-count" ]; then
          count=$(cat "$HOME/hash-count")
        fi
        count=$((count + 1))
        printf '%s\n' "$count" > "$HOME/hash-count"
        if [ "$count" -eq 1 ]; then
          exec /usr/bin/shasum -a 256 "$1"
        fi
        printf '%s  %s\n' '0000000000000000000000000000000000000000000000000000000000000000' "$1"
        """
        try Data(fakeSHA256.utf8).write(to: sha256URL)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: sha256URL.path)

        let previousAuth = Data("previous-auth".utf8)
        try previousAuth.write(to: authURL)
        let authData = try Self.oauthAuthData(accountID: "acct-rollback")
        let fingerprint = CodexAuthFingerprint.fingerprint(data: authData)
        let runner = DefaultCodexRemoteSSHRunner(environment: [
            "HOME": remoteHome.path,
            "PATH": binDirectory.path + ":/usr/bin:/bin",
        ], sshExecutablePath: sshURL.path)

        await #expect(throws: CodexRemoteSSHRunError.verificationFailed) {
            try await runner.installAndVerify(
                authData: authData,
                fingerprint: fingerprint,
                host: "test-host")
        }

        #expect(try Data(contentsOf: authURL) == previousAuth)
        #expect(try Self.transientBackupNames(in: remoteCodexHome).isEmpty)
        let attributes = try FileManager.default.attributesOfItem(atPath: authURL.path)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
    }

    private static func transientBackupNames(in directory: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: directory.path)
            .filter { $0.hasPrefix(".auth.json.codexbar-backup-") }
    }

    private static func oauthAuthData(accountID: String) throws -> Data {
        try JSONSerialization.data(withJSONObject: [
            "tokens": [
                "access_token": "access-\(accountID)",
                "refresh_token": "refresh-\(accountID)",
                "account_id": accountID,
            ],
        ], options: [.sortedKeys])
    }
}

private actor RecordingCodexRemoteSSHRunner: CodexRemoteSSHRunning {
    struct Call: Sendable {
        let authData: Data
        let fingerprint: String
        let host: String
    }

    private let failures: [String: CodexRemoteSSHRunError]
    private var calls: [Call] = []

    init(failures: [String: CodexRemoteSSHRunError] = [:]) {
        self.failures = failures
    }

    func installAndVerify(authData: Data, fingerprint: String, host: String) async throws {
        self.calls.append(Call(authData: authData, fingerprint: fingerprint, host: host))
        if let failure = self.failures[host] {
            throw failure
        }
    }

    func recordedCalls() -> [Call] {
        self.calls
    }
}

@Suite(.serialized)
@MainActor
struct SettingsCodexRemoteAuthSyncerTests {
    @Test
    func `sync contacts only approved aliases still present in SSH config`() async throws {
        let container = try CodexAccountPromotionTestContainer(
            suiteName: "SettingsCodexRemoteAuthSyncerTests-configured-hosts")
        defer { container.tearDown() }
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("settings-codex-remote-sync-\(UUID().uuidString)", isDirectory: true)
        let configURL = root.appendingPathComponent("config")
        let stateURL = root.appendingPathComponent("state.json")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("Host primary-remote\n".utf8).write(to: configURL)

        container.settings.codexRemoteAuthSyncEnabled = true
        container.settings.codexRemoteAuthSyncApprovedHosts = ["primary-remote", "removed-host"]
        let runner = RecordingCodexRemoteSSHRunner()
        let syncer = SettingsCodexRemoteAuthSyncer(
            settingsStore: container.settings,
            discovery: CodexRemoteHostDiscovery(
                sshConfigURL: configURL,
                chatGPTStateURL: stateURL),
            synchronizer: CodexRemoteAuthSynchronizer(runner: runner))
        let authData = try Self.oauthAuthData()

        let report = try #require(await syncer.sync(authData: authData))

        #expect(await runner.recordedCalls().map(\.host) == ["primary-remote"])
        #expect(report.successes.map(\.host) == ["primary-remote"])
        #expect(report.failures == [CodexRemoteAuthSyncHostResult(
            host: "removed-host",
            failure: .hostNotConfigured)])
    }

    @Test
    func `disabled sync does not inspect or contact hosts`() async throws {
        let container = try CodexAccountPromotionTestContainer(
            suiteName: "SettingsCodexRemoteAuthSyncerTests-disabled")
        defer { container.tearDown() }
        container.settings.codexRemoteAuthSyncEnabled = false
        container.settings.codexRemoteAuthSyncApprovedHosts = ["primary-remote"]
        let runner = RecordingCodexRemoteSSHRunner()
        let syncer = SettingsCodexRemoteAuthSyncer(
            settingsStore: container.settings,
            synchronizer: CodexRemoteAuthSynchronizer(runner: runner))

        let report = try await syncer.sync(authData: Self.oauthAuthData())

        #expect(report == nil)
        #expect(await runner.recordedCalls().isEmpty)
    }

    private static func oauthAuthData() throws -> Data {
        try JSONSerialization.data(withJSONObject: [
            "tokens": [
                "access_token": "access-settings",
                "refresh_token": "refresh-settings",
                "account_id": "acct-settings",
            ],
        ], options: [.sortedKeys])
    }
}

@MainActor
final class RecordingCodexRemoteAuthSyncer: CodexRemoteAuthSyncing {
    private(set) var authData: [Data?] = []
    let report: CodexRemoteAuthSyncReport?

    init(report: CodexRemoteAuthSyncReport?) {
        self.report = report
    }

    func sync(authData: Data?) async -> CodexRemoteAuthSyncReport? {
        self.authData.append(authData)
        return self.report
    }
}

@Suite(.serialized)
@MainActor
struct CodexRemoteAuthPromotionIntegrationTests {
    @Test
    func `manual retry syncs current live credential without changing accounts`() async throws {
        let container = try CodexAccountPromotionTestContainer(
            suiteName: "CodexRemoteAuthPromotionIntegrationTests-manual-retry")
        defer { container.tearDown() }
        let liveAuth = try container.writeLiveOAuthAuthFile(
            email: "live@example.com",
            accountID: "acct-live")
        let expectedReport = CodexRemoteAuthSyncReport(results: [
            CodexRemoteAuthSyncHostResult(host: "primary-remote", failure: nil),
        ])
        let syncer = RecordingCodexRemoteAuthSyncer(report: expectedReport)
        let service = container.makeService(remoteAuthSyncer: syncer)

        let report = await service.syncCurrentSystemAccount()

        #expect(report == expectedReport)
        #expect(syncer.authData == [liveAuth])
    }

    @Test
    func `successful promotion syncs the resulting live credential and returns report`() async throws {
        let container = try CodexAccountPromotionTestContainer(
            suiteName: "CodexRemoteAuthPromotionIntegrationTests-promoted")
        defer { container.tearDown() }
        let target = try container.createManagedAccount(
            persistedEmail: "target@example.com",
            authAccountID: "acct-target")
        try container.persistAccounts([target])
        try container.removeLiveAuthFile()
        let targetAuth = try container.managedAuthData(for: target)
        let expectedReport = CodexRemoteAuthSyncReport(results: [
            CodexRemoteAuthSyncHostResult(host: "primary-remote", failure: nil),
        ])
        let syncer = RecordingCodexRemoteAuthSyncer(report: expectedReport)

        let result = try await container.makeService(remoteAuthSyncer: syncer)
            .promoteManagedAccount(id: target.id)

        #expect(syncer.authData == [targetAuth])
        #expect(result.remoteSyncReport == expectedReport)
        #expect(result.outcome == .promoted)
    }

    @Test
    func `converged promotion still repairs remote drift from live credential`() async throws {
        let container = try CodexAccountPromotionTestContainer(
            suiteName: "CodexRemoteAuthPromotionIntegrationTests-converged")
        defer { container.tearDown() }
        let target = try container.createManagedAccount(
            persistedEmail: "same@example.com",
            authAccountID: "acct-same")
        try container.persistAccounts([target])
        let liveAuth = try container.writeLiveOAuthAuthFile(
            email: "same@example.com",
            accountID: "acct-same")
        let syncer = RecordingCodexRemoteAuthSyncer(report: nil)

        let result = try await container.makeService(remoteAuthSyncer: syncer)
            .promoteManagedAccount(id: target.id)

        #expect(result.outcome == .convergedNoOp)
        #expect(syncer.authData == [liveAuth])
    }
}
