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
        #expect(initial.codexLocalPiAuthSyncEnabled == false)
        #expect(initial.codexRemoteAuthSyncEnabled == false)
        #expect(initial.codexRemoteAuthSyncApprovedHosts.isEmpty)
        #expect(initial.codexRemotePiAuthSyncApprovedHosts.isEmpty)

        initial.setCodexRemotePiAuthSyncApproved(true, host: "primary-remote")
        #expect(initial.codexRemotePiAuthSyncApprovedHosts.isEmpty)

        initial.setCodexRemoteAuthSyncApproved(true, host: "primary-remote")
        initial.setCodexRemoteAuthSyncApproved(true, host: "PRIMARY-REMOTE")
        initial.setCodexRemoteAuthSyncApproved(true, host: "-unsafe")
        initial.setCodexRemotePiAuthSyncApproved(true, host: "primary-remote")
        initial.setCodexRemotePiAuthSyncApproved(true, host: "PRIMARY-REMOTE")
        initial.setCodexRemotePiAuthSyncApproved(true, host: "not-approved")
        initial.codexLocalPiAuthSyncEnabled = true
        initial.codexRemoteAuthSyncEnabled = true

        let reloaded = Self.makeSettingsStore(userDefaults: defaults, configStore: configStore)
        #expect(reloaded.codexLocalPiAuthSyncEnabled)
        #expect(reloaded.codexRemoteAuthSyncEnabled)
        #expect(reloaded.codexRemoteAuthSyncApprovedHosts == ["primary-remote"])
        #expect(reloaded.codexRemotePiAuthSyncApprovedHosts == ["primary-remote"])

        reloaded.setCodexRemoteAuthSyncApproved(false, host: "primary-remote")
        #expect(reloaded.codexRemoteAuthSyncApprovedHosts.isEmpty)
        #expect(reloaded.codexRemotePiAuthSyncApprovedHosts.isEmpty)

        reloaded.codexRemoteAuthSyncApprovedHosts = ["other-remote"]
        reloaded.setCodexRemotePiAuthSyncApproved(true, host: "other-remote")
        reloaded.codexRemoteAuthSyncApprovedHosts = []
        #expect(reloaded.codexRemotePiAuthSyncApprovedHosts.isEmpty)
        #expect(defaults.stringArray(forKey: "codexRemotePiAuthSyncApprovedHosts") == [])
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

        let invalidReport = await synchronizer.sync(
            authData: Data("{}".utf8),
            hosts: ["server-b", "server-a"],
            piHosts: ["SERVER-B"],
            syncLocalPi: true)
        let apiKeyData = try JSONSerialization.data(withJSONObject: ["OPENAI_API_KEY": "sk-test"])
        let apiKeyReport = await synchronizer.sync(authData: apiKeyData, hosts: ["server-b"])

        #expect(invalidReport.failures.map { "\($0.host)#\($0.destination.rawValue)" } == [
            "server-a#codex",
            "server-b#codex",
            "server-b#pi",
            "this Mac#local-pi",
        ])
        #expect(invalidReport.failures.allSatisfy { $0.failure == .invalidLocalCredential })
        #expect(apiKeyReport.failures.first?.failure == .invalidLocalCredential)
        #expect(await runner.recordedCalls().isEmpty)
    }

    @Test
    func `local Pi opt in works without remote hosts and receives only converted OAuth`() async throws {
        let authData = try Self.oauthAuthData(
            accountID: "acct-local-pi",
            expirationSeconds: 2_000_000_123)
        let localRunner = RecordingCodexLocalPiRunner()
        let report = await CodexRemoteAuthSynchronizer(localPiRunner: localRunner).sync(
            authData: authData,
            hosts: [],
            syncLocalPi: true)

        #expect(report.results == [CodexRemoteAuthSyncHostResult(
            host: CodexRemoteAuthSynchronizer.localPiHost,
            destination: .localPi,
            failure: nil)])
        #expect(report.successMessage == "System account switched and synced to this Mac (Pi).")
        let call = try #require(await localRunner.recordedCalls().first)
        let object = try #require(JSONSerialization.jsonObject(with: call.credentialData) as? [String: Any])
        #expect(Set(object.keys) == Set(["type", "access", "refresh", "expires", "accountId"]))
        #expect(object["accountId"] as? String == "acct-local-pi")
        #expect(call.fingerprint == CodexAuthFingerprint.fingerprint(data: call.credentialData))
    }

    @Test
    func `local Pi failure stays local and produces a retryable coarse warning`() async throws {
        let authData = try Self.oauthAuthData(
            accountID: "acct-local-pi-failure",
            expirationSeconds: 2_000_000_123)
        let localRunner = RecordingCodexLocalPiRunner(failure: .unsafePiAuthFile)
        let report = await CodexRemoteAuthSynchronizer(localPiRunner: localRunner).sync(
            authData: authData,
            hosts: [],
            syncLocalPi: true)

        #expect(report.failures == [CodexRemoteAuthSyncHostResult(
            host: CodexRemoteAuthSynchronizer.localPiHost,
            destination: .localPi,
            failure: .unsafePiAuthFile)])
        let warning = try #require(report.warningMessage)
        #expect(warning.contains("this Mac (Pi)"))
        #expect(!warning.contains("refresh-acct-local-pi-failure"))
    }

    @Test
    func `Pi payload contains only the Codex OAuth credential in Pi format`() throws {
        let authData = try Self.oauthAuthData(
            accountID: "acct-pi",
            expirationSeconds: 2_000_000_123)

        let payload = try #require(CodexPiOAuthCredentialPayload.make(fromCodexAuthData: authData))
        let object = try #require(JSONSerialization.jsonObject(with: payload.data) as? [String: Any])

        #expect(Set(object.keys) == Set(["type", "access", "refresh", "expires", "accountId"]))
        #expect(object["type"] as? String == "oauth")
        #expect(object["refresh"] as? String == "refresh-acct-pi")
        #expect(object["accountId"] as? String == "acct-pi")
        #expect((object["expires"] as? NSNumber)?.int64Value == 2_000_000_123_000)
        let expectedAccessToken = try Self.jwt(
            accountID: "acct-pi",
            expirationSeconds: 2_000_000_123)
        #expect(object["access"] as? String == expectedAccessToken)
    }

    @Test
    func `Pi payload rejects opaque expired-shape and mismatched-account access tokens`() throws {
        let opaque = try Self.oauthAuthData(accountID: "acct-opaque")
        let mismatch = try Self.oauthAuthData(
            accountID: "acct-stored",
            accessAccountID: "acct-token",
            expirationSeconds: 2_000_000_123)
        let missingExpiration = try Self.oauthAuthData(
            accountID: "acct-no-exp",
            accessAccountID: "acct-no-exp",
            expirationSeconds: nil,
            usesJWT: true)

        #expect(CodexPiOAuthCredentialPayload.make(fromCodexAuthData: opaque) == nil)
        #expect(CodexPiOAuthCredentialPayload.make(fromCodexAuthData: mismatch) == nil)
        #expect(CodexPiOAuthCredentialPayload.make(fromCodexAuthData: missingExpiration) == nil)
    }

    @Test
    func `Pi opt in runs only after Codex install on explicitly selected hosts`() async throws {
        let authData = try Self.oauthAuthData(
            accountID: "acct-pi-sync",
            expirationSeconds: 2_000_000_123)
        let runner = RecordingCodexRemoteSSHRunner()
        let report = await CodexRemoteAuthSynchronizer(runner: runner, piRunner: runner).sync(
            authData: authData,
            hosts: ["server-b", "server-a"],
            piHosts: ["SERVER-A", "not-approved"])

        #expect(report.results.map { "\($0.host)#\($0.destination.rawValue)" } == [
            "server-a#codex",
            "server-a#pi",
            "server-b#codex",
        ])
        #expect(report.failures.isEmpty)
        #expect(await Set(runner.recordedCalls().map(\.host)) == Set(["server-a", "server-b"]))
        let piCalls = await runner.recordedPiCalls()
        #expect(piCalls.map(\.host) == ["server-a"])
        let piCall = try #require(piCalls.first)
        let piObject = try #require(JSONSerialization.jsonObject(with: piCall.credentialData) as? [String: Any])
        #expect(piObject["accountId"] as? String == "acct-pi-sync")
        #expect(piCall.fingerprint == CodexAuthFingerprint.fingerprint(data: piCall.credentialData))
    }

    @Test
    func `failed Codex install does not partially advance Pi`() async throws {
        let authData = try Self.oauthAuthData(
            accountID: "acct-no-partial",
            expirationSeconds: 2_000_000_123)
        let runner = RecordingCodexRemoteSSHRunner(failures: [
            "server-a": .connectionFailed(exitCode: 23),
        ])
        let report = await CodexRemoteAuthSynchronizer(runner: runner, piRunner: runner).sync(
            authData: authData,
            hosts: ["server-a"],
            piHosts: ["server-a"])

        #expect(report.failures == [CodexRemoteAuthSyncHostResult(
            host: "server-a",
            failure: .connectionFailed(exitCode: 23))])
        #expect(await runner.recordedPiCalls().isEmpty)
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
    func `default SSH runner changes only Pi openai-codex credential under the user home`() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("codex-remote-pi-runner-\(UUID().uuidString)", isDirectory: true)
        let binDirectory = root.appendingPathComponent("bin", isDirectory: true)
        let remoteHome = root.appendingPathComponent("remote-home", isDirectory: true)
        let remotePiHome = remoteHome.appendingPathComponent(".pi/agent", isDirectory: true)
        let sshURL = binDirectory.appendingPathComponent("ssh")
        let authURL = remotePiHome.appendingPathComponent("auth.json")
        let argumentsURL = remoteHome.appendingPathComponent("ssh-arguments.txt")
        defer { try? FileManager.default.removeItem(at: root) }

        try FileManager.default.createDirectory(at: binDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: remotePiHome, withIntermediateDirectories: true)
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

        let originalObject: [String: Any] = [
            "version": 2,
            "fireworks": ["type": "api_key", "key": "unrelated-key"],
            "openai-codex": [
                "type": "oauth",
                "access": "old-access",
                "refresh": "old-refresh",
                "expires": 1,
                "accountId": "old-account",
            ],
            "candidates": [
                "openai-codex": [["id": "candidate-that-must-not-change", "credential": "opaque"]],
            ],
        ]
        let originalData = try JSONSerialization.data(withJSONObject: originalObject, options: [.sortedKeys])
        try originalData.write(to: authURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: authURL.path)

        let codexAuth = try Self.oauthAuthData(
            accountID: "acct-pi-atomic",
            expirationSeconds: 2_000_000_123)
        let credential = try #require(CodexPiOAuthCredentialPayload.make(fromCodexAuthData: codexAuth))
        let fingerprint = CodexAuthFingerprint.fingerprint(data: credential.data)
        let runner = DefaultCodexRemoteSSHRunner(environment: [
            "HOME": remoteHome.path,
            "PATH": binDirectory.path + ":/usr/bin:/bin",
        ], sshExecutablePath: sshURL.path)

        try await runner.installPiOAuthAndVerify(
            credentialData: credential.data,
            fingerprint: fingerprint,
            host: "test-host")

        let installed = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: authURL)) as? [String: Any])
        let expectedCredential = try #require(JSONSerialization.jsonObject(with: credential.data) as? [String: Any])
        #expect(try Self.canonicalDataWithoutCodexCredential(installed) ==
            Self.canonicalDataWithoutCodexCredential(originalObject))
        #expect((installed["openai-codex"] as? NSDictionary)?.isEqual(to: expectedCredential) == true)
        let attributes = try FileManager.default.attributesOfItem(atPath: authURL.path)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        #expect(try Self.piTransientNames(in: remotePiHome).isEmpty)
        let arguments = try String(contentsOf: argumentsURL, encoding: .utf8)
        #expect(!arguments.contains("refresh-acct-pi-atomic"))
        #expect(!arguments.contains("/var/lib/pi-agent"))
        #expect(arguments.contains(fingerprint))
    }

    @Test
    func `default local Pi runner changes only openai-codex under the signed in home`() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("codex-local-pi-runner-\(UUID().uuidString)", isDirectory: true)
        let piHome = root.appendingPathComponent(".pi/agent", isDirectory: true)
        let authURL = piHome.appendingPathComponent("auth.json")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: piHome, withIntermediateDirectories: true)

        let originalObject: [String: Any] = [
            "version": 2,
            "fireworks": ["type": "api_key", "key": "unrelated-key"],
            "openai-codex": [
                "type": "oauth",
                "access": "old-access",
                "refresh": "old-refresh",
                "expires": 1,
                "accountId": "old-account",
            ],
            "candidates": [
                "openai-codex": [["id": "candidate-that-must-not-change", "credential": "opaque"]],
            ],
        ]
        try JSONSerialization.data(withJSONObject: originalObject, options: [.sortedKeys]).write(to: authURL)

        let codexAuth = try Self.oauthAuthData(
            accountID: "acct-local-pi-atomic",
            expirationSeconds: 2_000_000_123)
        let credential = try #require(CodexPiOAuthCredentialPayload.make(fromCodexAuthData: codexAuth))
        let runner = DefaultCodexLocalPiAuthRunner(
            environment: ["HOME": root.path, "PATH": "/usr/bin:/bin"],
            pythonExecutablePath: "/usr/bin/python3")

        try await runner.installPiOAuthAndVerify(
            credentialData: credential.data,
            fingerprint: CodexAuthFingerprint.fingerprint(data: credential.data))

        let installed = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: authURL)) as? [String: Any])
        let expectedCredential = try #require(JSONSerialization.jsonObject(with: credential.data) as? [String: Any])
        #expect(try Self.canonicalDataWithoutCodexCredential(installed) ==
            Self.canonicalDataWithoutCodexCredential(originalObject))
        #expect((installed["openai-codex"] as? NSDictionary)?.isEqual(to: expectedCredential) == true)
        let attributes = try FileManager.default.attributesOfItem(atPath: authURL.path)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        #expect(try Self.piTransientNames(in: piHome).isEmpty)
    }

    @Test
    func `default local Pi runner refuses an auth symlink without changing its target`() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("codex-local-pi-symlink-\(UUID().uuidString)", isDirectory: true)
        let piHome = root.appendingPathComponent(".pi/agent", isDirectory: true)
        let authURL = piHome.appendingPathComponent("auth.json")
        let sharedURL = root.appendingPathComponent("shared-auth.json")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: piHome, withIntermediateDirectories: true)
        let sharedData = Data(#"{"shared":"must-stay-byte-identical"}"#.utf8)
        try sharedData.write(to: sharedURL)
        try FileManager.default.createSymbolicLink(at: authURL, withDestinationURL: sharedURL)

        let codexAuth = try Self.oauthAuthData(
            accountID: "acct-local-pi-linked",
            expirationSeconds: 2_000_000_123)
        let credential = try #require(CodexPiOAuthCredentialPayload.make(fromCodexAuthData: codexAuth))
        let runner = DefaultCodexLocalPiAuthRunner(
            environment: ["HOME": root.path, "PATH": "/usr/bin:/bin"],
            pythonExecutablePath: "/usr/bin/python3")

        await #expect(throws: CodexLocalPiRunError.unsafePiAuthFile) {
            try await runner.installPiOAuthAndVerify(
                credentialData: credential.data,
                fingerprint: CodexAuthFingerprint.fingerprint(data: credential.data))
        }

        #expect(try Data(contentsOf: sharedURL) == sharedData)
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: authURL.path) == sharedURL.path)
        #expect(try Self.piTransientNames(in: piHome).isEmpty)
    }

    @Test
    func `default SSH runner refuses a Pi auth symlink without changing its shared target`() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("codex-remote-pi-symlink-\(UUID().uuidString)", isDirectory: true)
        let binDirectory = root.appendingPathComponent("bin", isDirectory: true)
        let remoteHome = root.appendingPathComponent("remote-home", isDirectory: true)
        let remotePiHome = remoteHome.appendingPathComponent(".pi/agent", isDirectory: true)
        let sshURL = binDirectory.appendingPathComponent("ssh")
        let authURL = remotePiHome.appendingPathComponent("auth.json")
        let sharedURL = root.appendingPathComponent("shared-auth.json")
        defer { try? FileManager.default.removeItem(at: root) }

        try FileManager.default.createDirectory(at: binDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: remotePiHome, withIntermediateDirectories: true)
        let fakeSSH = """
        #!/bin/sh
        for argument do
          command="$argument"
        done
        exec sh -c "$command"
        """
        try Data(fakeSSH.utf8).write(to: sshURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: sshURL.path)
        let sharedData = Data(#"{"shared":"must-stay-byte-identical"}"#.utf8)
        try sharedData.write(to: sharedURL)
        try FileManager.default.createSymbolicLink(at: authURL, withDestinationURL: sharedURL)

        let codexAuth = try Self.oauthAuthData(
            accountID: "acct-pi-linked",
            expirationSeconds: 2_000_000_123)
        let credential = try #require(CodexPiOAuthCredentialPayload.make(fromCodexAuthData: codexAuth))
        let runner = DefaultCodexRemoteSSHRunner(environment: [
            "HOME": remoteHome.path,
            "PATH": binDirectory.path + ":/usr/bin:/bin",
        ], sshExecutablePath: sshURL.path)

        await #expect(throws: CodexRemoteSSHRunError.unsafePiAuthFile) {
            try await runner.installPiOAuthAndVerify(
                credentialData: credential.data,
                fingerprint: CodexAuthFingerprint.fingerprint(data: credential.data),
                host: "test-host")
        }

        #expect(try Data(contentsOf: sharedURL) == sharedData)
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: authURL.path) == sharedURL.path)
        #expect(try Self.piTransientNames(in: remotePiHome).isEmpty)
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

    private static func piTransientNames(in directory: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: directory.path)
            .filter { $0.hasPrefix(".auth.json.codexbar-") || $0 == "auth.json.lock" }
    }

    private static func canonicalDataWithoutCodexCredential(_ object: [String: Any]) throws -> Data {
        var copy = object
        copy.removeValue(forKey: "openai-codex")
        return try JSONSerialization.data(withJSONObject: copy, options: [.sortedKeys])
    }

    private static func oauthAuthData(
        accountID: String,
        accessAccountID: String? = nil,
        expirationSeconds: Int64? = nil,
        usesJWT: Bool = false) throws -> Data
    {
        let accessToken: String = if usesJWT || expirationSeconds != nil {
            try Self.jwt(accountID: accessAccountID ?? accountID, expirationSeconds: expirationSeconds)
        } else {
            "access-\(accountID)"
        }
        return try JSONSerialization.data(withJSONObject: [
            "tokens": [
                "access_token": accessToken,
                "refresh_token": "refresh-\(accountID)",
                "account_id": accountID,
            ],
        ], options: [.sortedKeys])
    }

    private static func jwt(accountID: String, expirationSeconds: Int64? = nil) throws -> String {
        let header = Self.base64URL(Data(#"{"alg":"none"}"#.utf8))
        var payload: [String: Any] = [
            "https://api.openai.com/auth": ["chatgpt_account_id": accountID],
        ]
        if let expirationSeconds {
            payload["exp"] = expirationSeconds
        }
        let payloadData = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
        return "\(header).\(Self.base64URL(payloadData)).signature"
    }

    private static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

private actor RecordingCodexRemoteSSHRunner: CodexRemoteSSHRunning, CodexRemotePiSSHRunning {
    struct Call: Sendable {
        let authData: Data
        let fingerprint: String
        let host: String
    }

    struct PiCall: Sendable {
        let credentialData: Data
        let fingerprint: String
        let host: String
    }

    private let failures: [String: CodexRemoteSSHRunError]
    private let piFailures: [String: CodexRemoteSSHRunError]
    private var calls: [Call] = []
    private var piCalls: [PiCall] = []

    init(
        failures: [String: CodexRemoteSSHRunError] = [:],
        piFailures: [String: CodexRemoteSSHRunError] = [:])
    {
        self.failures = failures
        self.piFailures = piFailures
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

    func installPiOAuthAndVerify(credentialData: Data, fingerprint: String, host: String) async throws {
        self.piCalls.append(PiCall(
            credentialData: credentialData,
            fingerprint: fingerprint,
            host: host))
        if let failure = self.piFailures[host] {
            throw failure
        }
    }

    func recordedPiCalls() -> [PiCall] {
        self.piCalls
    }
}

private actor RecordingCodexLocalPiRunner: CodexLocalPiAuthRunning {
    struct Call: Sendable {
        let credentialData: Data
        let fingerprint: String
    }

    private let failure: CodexLocalPiRunError?
    private var calls: [Call] = []

    init(failure: CodexLocalPiRunError? = nil) {
        self.failure = failure
    }

    func installPiOAuthAndVerify(credentialData: Data, fingerprint: String) async throws {
        self.calls.append(Call(credentialData: credentialData, fingerprint: fingerprint))
        if let failure {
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
        container.settings.setCodexRemotePiAuthSyncApproved(true, host: "primary-remote")
        container.settings.setCodexRemotePiAuthSyncApproved(true, host: "removed-host")
        let runner = RecordingCodexRemoteSSHRunner()
        let syncer = SettingsCodexRemoteAuthSyncer(
            settingsStore: container.settings,
            discovery: CodexRemoteHostDiscovery(
                sshConfigURL: configURL,
                chatGPTStateURL: stateURL),
            synchronizer: CodexRemoteAuthSynchronizer(runner: runner, piRunner: runner))
        let authData = try Self.oauthAuthData()

        let report = try #require(await syncer.sync(authData: authData))

        #expect(await runner.recordedCalls().map(\.host) == ["primary-remote"])
        #expect(await runner.recordedPiCalls().map(\.host) == ["primary-remote"])
        #expect(report.successes.map { "\($0.host)#\($0.destination.rawValue)" } == [
            "primary-remote#codex",
            "primary-remote#pi",
        ])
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

    @Test
    func `local Pi sync runs independently when remote sync is disabled`() async throws {
        let container = try CodexAccountPromotionTestContainer(
            suiteName: "SettingsCodexRemoteAuthSyncerTests-local-only")
        defer { container.tearDown() }
        container.settings.codexLocalPiAuthSyncEnabled = true
        container.settings.codexRemoteAuthSyncEnabled = false
        container.settings.codexRemoteAuthSyncApprovedHosts = ["primary-remote"]
        let remoteRunner = RecordingCodexRemoteSSHRunner()
        let localRunner = RecordingCodexLocalPiRunner()
        let syncer = SettingsCodexRemoteAuthSyncer(
            settingsStore: container.settings,
            synchronizer: CodexRemoteAuthSynchronizer(
                runner: remoteRunner,
                localPiRunner: localRunner))

        let report = try #require(await syncer.sync(authData: Self.oauthAuthData()))

        #expect(report.successes == [CodexRemoteAuthSyncHostResult(
            host: CodexRemoteAuthSynchronizer.localPiHost,
            destination: .localPi,
            failure: nil)])
        #expect(await remoteRunner.recordedCalls().isEmpty)
        #expect(await localRunner.recordedCalls().count == 1)
    }

    private static func oauthAuthData() throws -> Data {
        let payload = try JSONSerialization.data(withJSONObject: [
            "exp": 2_000_000_123,
            "https://api.openai.com/auth": ["chatgpt_account_id": "acct-settings"],
        ], options: [.sortedKeys])
        let encodedPayload = payload.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return try JSONSerialization.data(withJSONObject: [
            "tokens": [
                "access_token": "header.\(encodedPayload).signature",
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
