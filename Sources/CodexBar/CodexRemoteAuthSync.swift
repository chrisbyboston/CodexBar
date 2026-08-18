import CodexBarCore
import Darwin
import Foundation

struct CodexRemoteHostCandidate: Equatable, Identifiable, Sendable {
    enum Source: Equatable, Sendable {
        case chatGPT
        case sshConfig
    }

    let alias: String
    let source: Source
    let isAutoConnectedByChatGPT: Bool

    var id: String {
        self.alias.lowercased()
    }
}

struct CodexRemoteHostDiscovery: Sendable {
    private static let maximumIncludeDepth = 8

    let sshConfigURL: URL
    let chatGPTStateURL: URL

    init(homeURL: URL = FileManager.default.homeDirectoryForCurrentUser) {
        self.sshConfigURL = homeURL
            .appendingPathComponent(".ssh", isDirectory: true)
            .appendingPathComponent("config", isDirectory: false)
        // Provider-specific by design: ChatGPT stores its Codex remote-connection hints in the Codex home.
        self.chatGPTStateURL = homeURL
            .appendingPathComponent(".codex", isDirectory: true)
            .appendingPathComponent(".codex-global-state.json", isDirectory: false)
    }

    init(sshConfigURL: URL, chatGPTStateURL: URL) {
        self.sshConfigURL = sshConfigURL
        self.chatGPTStateURL = chatGPTStateURL
    }

    func discover(fileManager: FileManager = .default) -> [CodexRemoteHostCandidate] {
        let sshHosts = Self.sshHosts(in: self.sshConfigURL, fileManager: fileManager)
        let sshHostByKey = Dictionary(uniqueKeysWithValues: sshHosts.map { ($0.lowercased(), $0) })
        let chatGPTHosts = Self.chatGPTHosts(in: self.chatGPTStateURL, fileManager: fileManager)

        var results: [CodexRemoteHostCandidate] = []
        var seen = Set<String>()
        for chatGPTHost in chatGPTHosts {
            let key = chatGPTHost.alias.lowercased()
            guard let configuredAlias = sshHostByKey[key], seen.insert(key).inserted else { continue }
            results.append(CodexRemoteHostCandidate(
                alias: configuredAlias,
                source: .chatGPT,
                isAutoConnectedByChatGPT: chatGPTHost.isAutoConnected))
        }

        for alias in sshHosts where seen.insert(alias.lowercased()).inserted {
            results.append(CodexRemoteHostCandidate(
                alias: alias,
                source: .sshConfig,
                isAutoConnectedByChatGPT: false))
        }
        return results
    }

    static func sshHosts(in configURL: URL, fileManager: FileManager = .default) -> [String] {
        var collection = SSHHostCollection()
        Self.collectSSHHosts(
            from: configURL.standardizedFileURL,
            includeBaseDirectory: configURL.deletingLastPathComponent().standardizedFileURL,
            fileManager: fileManager,
            depth: 0,
            collection: &collection)
        return RemoteSessionFetcher.sanitizedHosts(collection.hosts)
    }

    private struct SSHHostCollection {
        var visited = Set<String>()
        var hosts: [String] = []
    }

    private static func collectSSHHosts(
        from configURL: URL,
        includeBaseDirectory: URL,
        fileManager: FileManager,
        depth: Int,
        collection: inout SSHHostCollection)
    {
        guard depth <= self.maximumIncludeDepth else { return }
        let path = configURL.standardizedFileURL.path
        guard collection.visited.insert(path).inserted,
              let data = fileManager.contents(atPath: path),
              let contents = String(data: data, encoding: .utf8)
        else { return }

        for line in contents.components(separatedBy: .newlines) {
            let tokens = Self.sshConfigTokens(in: line)
            guard let directive = tokens.first?.lowercased() else { continue }
            let values = Array(tokens.dropFirst())

            if directive == "host" {
                for value in values where Self.isConcreteHostAlias(value) {
                    collection.hosts.append(value)
                }
                continue
            }

            guard directive == "include" else { continue }
            for pattern in values {
                for includedURL in Self.expandInclude(
                    pattern,
                    relativeTo: includeBaseDirectory,
                    fileManager: fileManager)
                {
                    Self.collectSSHHosts(
                        from: includedURL,
                        includeBaseDirectory: includeBaseDirectory,
                        fileManager: fileManager,
                        depth: depth + 1,
                        collection: &collection)
                }
            }
        }
    }

    static func sshConfigTokens(in line: String) -> [String] {
        var tokens: [String] = []
        var current = ""
        var quote: Character?
        var isEscaped = false

        func finishToken() {
            guard !current.isEmpty else { return }
            tokens.append(current)
            current = ""
        }

        for character in line {
            if isEscaped {
                current.append(character)
                isEscaped = false
                continue
            }
            if character == "\\" {
                isEscaped = true
                continue
            }
            if let activeQuote = quote {
                if character == activeQuote {
                    quote = nil
                } else {
                    current.append(character)
                }
                continue
            }
            if character == "\"" || character == "'" {
                quote = character
                continue
            }
            if character == "#" {
                break
            }
            if character.isWhitespace || character == "=" {
                finishToken()
            } else {
                current.append(character)
            }
        }
        if isEscaped {
            current.append("\\")
        }
        finishToken()
        return tokens
    }

    private static func isConcreteHostAlias(_ value: String) -> Bool {
        guard !value.hasPrefix("!"),
              !value.contains(where: { "*?[]".contains($0) })
        else { return false }
        return RemoteSessionFetcher.sanitizedHosts([value]).count == 1
    }

    private static func expandInclude(
        _ rawPattern: String,
        relativeTo directoryURL: URL,
        fileManager: FileManager) -> [URL]
    {
        let expandedPattern: String = if rawPattern == "~" {
            fileManager.homeDirectoryForCurrentUser.path
        } else if rawPattern.hasPrefix("~/") {
            fileManager.homeDirectoryForCurrentUser
                .appendingPathComponent(String(rawPattern.dropFirst(2)))
                .path
        } else if rawPattern.hasPrefix("/") {
            rawPattern
        } else {
            directoryURL.appendingPathComponent(rawPattern).path
        }

        guard expandedPattern.contains(where: { "*?[]".contains($0) }) else {
            return [URL(fileURLWithPath: expandedPattern, isDirectory: false)]
        }

        var matches = glob_t()
        defer { globfree(&matches) }
        let status = expandedPattern.withCString { pattern in
            glob(pattern, 0, nil, &matches)
        }
        guard status == 0, let paths = matches.gl_pathv else { return [] }
        return (0..<Int(matches.gl_pathc)).compactMap { index in
            paths[index].map { URL(fileURLWithPath: String(cString: $0), isDirectory: false) }
        }.sorted { $0.path < $1.path }
    }

    private struct ChatGPTHost: Equatable {
        let alias: String
        let isAutoConnected: Bool
    }

    private static func chatGPTHosts(in stateURL: URL, fileManager: FileManager) -> [ChatGPTHost] {
        guard let data = fileManager.contents(atPath: stateURL.path),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rawConnections = root["codex-managed-remote-connections"] as? [[String: Any]]
        else { return [] }

        let autoConnect = root["remote-connection-auto-connect-by-host-id"] as? [String: Bool] ?? [:]
        var results: [ChatGPTHost] = []
        for connection in rawConnections {
            guard let alias = connection["alias"] as? String,
                  let hostID = connection["hostId"] as? String,
                  RemoteSessionFetcher.sanitizedHosts([alias]).count == 1
            else { continue }
            results.append(ChatGPTHost(
                alias: alias,
                isAutoConnected: autoConnect[hostID] == true))
        }
        return results
    }
}

enum CodexRemoteAuthSyncFailureReason: Equatable, Sendable {
    case invalidLocalCredential
    case hostNotConfigured
    case sshUnavailable
    case timedOut
    case connectionFailed(exitCode: Int32?)
    case verificationFailed

    var userFacingDescription: String {
        switch self {
        case .invalidLocalCredential:
            L("the local credential was not a complete Codex OAuth login")
        case .hostNotConfigured:
            L("the approved alias is no longer in SSH config")
        case .sshUnavailable:
            L("SSH is unavailable on this Mac")
        case .timedOut:
            L("the SSH operation timed out")
        case .connectionFailed:
            L("the remote host rejected or could not complete the update")
        case .verificationFailed:
            L("the remote credential did not match after the update")
        }
    }
}

struct CodexRemoteAuthSyncHostResult: Equatable, Sendable, Identifiable {
    let host: String
    let failure: CodexRemoteAuthSyncFailureReason?

    var id: String {
        self.host.lowercased()
    }

    var succeeded: Bool {
        self.failure == nil
    }
}

struct CodexRemoteAuthSyncReport: Equatable, Sendable {
    let results: [CodexRemoteAuthSyncHostResult]

    var failures: [CodexRemoteAuthSyncHostResult] {
        self.results.filter { !$0.succeeded }
    }

    var successes: [CodexRemoteAuthSyncHostResult] {
        self.results.filter(\.succeeded)
    }

    var warningMessage: String? {
        guard !self.failures.isEmpty else { return nil }
        let details = self.failures.map { result in
            "\(result.host): \(result.failure?.userFacingDescription ?? L("unknown error"))"
        }.joined(separator: "; ")
        return L(
            "The system account changed on this Mac, but remote credential sync was incomplete. " +
                "Use Sync now in Settings to retry. ") + details
    }

    var successMessage: String? {
        guard self.failures.isEmpty, !self.successes.isEmpty else { return nil }
        return String(
            format: L("System account switched and synced to %@."),
            self.successes.map(\.host).joined(separator: ", "))
    }
}

enum CodexRemoteSSHRunError: Error, Equatable, Sendable {
    case sshUnavailable
    case timedOut
    case connectionFailed(exitCode: Int32?)
    case verificationFailed
}

protocol CodexRemoteSSHRunning: Sendable {
    func installAndVerify(authData: Data, fingerprint: String, host: String) async throws
}

struct DefaultCodexRemoteSSHRunner: CodexRemoteSSHRunning {
    private static let maximumOutputBytes = 1024
    private static let forwardedEnvironmentKeys: Set<String> = [
        "HOME", "LANG", "LC_ALL", "LC_CTYPE", "LOGNAME", "PATH", "SSH_AUTH_SOCK", "TMPDIR", "USER",
    ]

    let environment: [String: String]
    let sshExecutablePath: String?

    init(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        sshExecutablePath: String? = nil)
    {
        self.environment = environment
        self.sshExecutablePath = sshExecutablePath
    }

    func installAndVerify(authData: Data, fingerprint: String, host: String) async throws {
        guard RemoteSessionFetcher.sanitizedHosts([host]) == [host],
              fingerprint.count == 64,
              fingerprint.allSatisfy(\.isHexDigit)
        else {
            throw CodexRemoteSSHRunError.connectionFailed(exitCode: nil)
        }
        guard let ssh = self.sshExecutable() else {
            throw CodexRemoteSSHRunError.sshUnavailable
        }

        let command = "sh -c \(Self.shellQuote(Self.remoteInstallScript)) " +
            "codexbar-remote-auth-sync \(Self.shellQuote(fingerprint))"
        let processEnvironment = self.environment.filter { Self.forwardedEnvironmentKeys.contains($0.key) }

        do {
            let result = try await SubprocessRunner.run(
                binary: ssh,
                arguments: [
                    "-o", "BatchMode=yes",
                    "-o", "ConnectTimeout=5",
                    "-o", "ServerAliveInterval=5",
                    "-o", "ServerAliveCountMax=1",
                    "-o", "StrictHostKeyChecking=yes",
                    "-o", "LogLevel=ERROR",
                    host,
                    command,
                ],
                environment: processEnvironment,
                timeout: 20,
                maxOutputBytes: Self.maximumOutputBytes,
                standardInputData: authData,
                label: "sync Codex auth to SSH host")
            let expectedOutput = "CODEXBAR_SYNC_OK \(fingerprint)"
            guard result.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == expectedOutput else {
                throw CodexRemoteSSHRunError.verificationFailed
            }
        } catch let error as CodexRemoteSSHRunError {
            throw error
        } catch let error as SubprocessRunnerError {
            switch error {
            case .binaryNotFound:
                throw CodexRemoteSSHRunError.sshUnavailable
            case .timedOut:
                throw CodexRemoteSSHRunError.timedOut
            case let .nonZeroExit(code, _):
                if code == 43 || code == 44 {
                    throw CodexRemoteSSHRunError.verificationFailed
                }
                throw CodexRemoteSSHRunError.connectionFailed(exitCode: code)
            case .launchFailed, .outputTooLarge:
                throw CodexRemoteSSHRunError.connectionFailed(exitCode: nil)
            }
        } catch {
            throw CodexRemoteSSHRunError.connectionFailed(exitCode: nil)
        }
    }

    private func sshExecutable() -> String? {
        if let sshExecutablePath {
            return FileManager.default.isExecutableFile(atPath: sshExecutablePath) ? sshExecutablePath : nil
        }
        if FileManager.default.isExecutableFile(atPath: "/usr/bin/ssh") {
            return "/usr/bin/ssh"
        }
        let path = self.environment["PATH"] ?? "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
        let candidates = path.split(separator: ":").map { String($0) + "/ssh" } + ["/bin/ssh"]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    private static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    static let remoteInstallScript = #"""
    set -eu
    expected="$1"
    target_dir="${HOME:?}/.codex"
    target="$target_dir/auth.json"
    stage="$target_dir/.auth.json.codexbar-stage-$$"
    backup="$target_dir/.auth.json.codexbar-backup-$$"
    had_target=0
    swapped=0
    committed=0
    cleanup() {
      status=$?
      trap - EXIT HUP INT TERM
      set +e
      if [ "$swapped" -eq 1 ] && [ "$committed" -eq 0 ]; then
        if [ "$had_target" -eq 1 ] && [ -f "$backup" ]; then
          cp -p "$backup" "$stage"
          chmod 600 "$stage"
          mv -f "$stage" "$target"
        else
          rm -f "$target"
        fi
      fi
      rm -f "$stage" "$backup"
      exit "$status"
    }
    trap cleanup EXIT
    trap 'exit 45' HUP INT TERM
    umask 077
    mkdir -p "$target_dir"
    if [ -L "$target" ] || { [ -e "$target" ] && [ ! -f "$target" ]; }; then
      exit 41
    fi
    cat > "$stage"
    chmod 600 "$stage"
    hash_file() {
      if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$1" | awk '{print $1}'
      elif command -v shasum >/dev/null 2>&1; then
        shasum -a 256 "$1" | awk '{print $1}'
      elif command -v openssl >/dev/null 2>&1; then
        openssl dgst -sha256 "$1" | awk '{print $NF}'
      else
        exit 42
      fi
    }
    if [ "$(hash_file "$stage")" != "$expected" ]; then
      exit 43
    fi
    if [ -f "$target" ]; then
      had_target=1
      cp -p "$target" "$backup"
      chmod 600 "$backup"
    fi
    swapped=1
    mv -f "$stage" "$target"
    chmod 600 "$target"
    if [ "$(hash_file "$target")" != "$expected" ]; then
      exit 44
    fi
    committed=1
    printf 'CODEXBAR_SYNC_OK %s\n' "$expected"
    """#
}

struct CodexRemoteAuthSynchronizer: Sendable {
    static let maximumCredentialBytes = 1024 * 1024

    let runner: any CodexRemoteSSHRunning

    init(runner: any CodexRemoteSSHRunning = DefaultCodexRemoteSSHRunner()) {
        self.runner = runner
    }

    func sync(authData: Data?, hosts: [String]) async -> CodexRemoteAuthSyncReport {
        let sanitizedHosts = RemoteSessionFetcher.sanitizedHosts(hosts).sorted {
            $0.localizedCaseInsensitiveCompare($1) == .orderedAscending
        }
        guard let authData, Self.isValidOAuthCredential(authData) else {
            return CodexRemoteAuthSyncReport(results: sanitizedHosts.map {
                CodexRemoteAuthSyncHostResult(host: $0, failure: .invalidLocalCredential)
            })
        }

        let fingerprint = CodexAuthFingerprint.fingerprint(data: authData)
        let runner = self.runner
        return await withTaskGroup(
            of: CodexRemoteAuthSyncHostResult.self,
            returning: CodexRemoteAuthSyncReport.self)
        { group in
            for host in sanitizedHosts {
                group.addTask {
                    do {
                        try await runner.installAndVerify(
                            authData: authData,
                            fingerprint: fingerprint,
                            host: host)
                        return CodexRemoteAuthSyncHostResult(host: host, failure: nil)
                    } catch let error as CodexRemoteSSHRunError {
                        return CodexRemoteAuthSyncHostResult(host: host, failure: Self.failureReason(for: error))
                    } catch {
                        return CodexRemoteAuthSyncHostResult(
                            host: host,
                            failure: .connectionFailed(exitCode: nil))
                    }
                }
            }

            var results: [CodexRemoteAuthSyncHostResult] = []
            for await result in group {
                results.append(result)
            }
            results.sort { $0.host.localizedCaseInsensitiveCompare($1.host) == .orderedAscending }
            return CodexRemoteAuthSyncReport(results: results)
        }
    }

    static func isValidOAuthCredential(_ data: Data) -> Bool {
        guard data.count <= self.maximumCredentialBytes,
              (try? JSONSerialization.jsonObject(with: data)) != nil,
              let credentials = try? CodexOAuthCredentialsStore.parse(data: data)
        else { return false }
        return !credentials.isAPIKey &&
            !credentials.accessToken.isEmpty &&
            !credentials.refreshToken.isEmpty
    }

    private static func failureReason(for error: CodexRemoteSSHRunError) -> CodexRemoteAuthSyncFailureReason {
        switch error {
        case .sshUnavailable: .sshUnavailable
        case .timedOut: .timedOut
        case let .connectionFailed(exitCode): .connectionFailed(exitCode: exitCode)
        case .verificationFailed: .verificationFailed
        }
    }
}

@MainActor
protocol CodexRemoteAuthSyncing {
    func sync(authData: Data?) async -> CodexRemoteAuthSyncReport?
}

@MainActor
struct DisabledCodexRemoteAuthSyncer: CodexRemoteAuthSyncing {
    func sync(authData: Data?) async -> CodexRemoteAuthSyncReport? {
        nil
    }
}

@MainActor
final class SettingsCodexRemoteAuthSyncer: CodexRemoteAuthSyncing {
    private let settingsStore: SettingsStore
    private let discovery: CodexRemoteHostDiscovery
    private let synchronizer: CodexRemoteAuthSynchronizer
    /// Provider-specific by design: this syncer is invoked only after a Codex system-account promotion.
    private let log = CodexBarLog.logger(LogCategories.provider(.codex, scope: "remote-auth-sync"))

    init(
        settingsStore: SettingsStore,
        discovery: CodexRemoteHostDiscovery = CodexRemoteHostDiscovery(),
        synchronizer: CodexRemoteAuthSynchronizer = CodexRemoteAuthSynchronizer())
    {
        self.settingsStore = settingsStore
        self.discovery = discovery
        self.synchronizer = synchronizer
    }

    func sync(authData: Data?) async -> CodexRemoteAuthSyncReport? {
        guard self.settingsStore.codexRemoteAuthSyncEnabled else { return nil }
        let approvedHosts = self.settingsStore.codexRemoteAuthSyncApprovedHosts
        guard !approvedHosts.isEmpty else { return nil }

        let configuredHostKeys = Set(self.discovery.discover().map { $0.alias.lowercased() })
        let availableHosts = approvedHosts.filter { configuredHostKeys.contains($0.lowercased()) }
        let unavailableResults = approvedHosts
            .filter { !configuredHostKeys.contains($0.lowercased()) }
            .map { CodexRemoteAuthSyncHostResult(host: $0, failure: .hostNotConfigured) }
        let attemptedReport = await self.synchronizer.sync(authData: authData, hosts: availableHosts)
        let results = (attemptedReport.results + unavailableResults).sorted {
            $0.host.localizedCaseInsensitiveCompare($1.host) == .orderedAscending
        }
        let report = CodexRemoteAuthSyncReport(results: results)
        for result in report.results {
            if let failure = result.failure {
                self.log.warning(
                    "Remote Codex auth sync failed",
                    metadata: ["host": result.host, "reason": "\(failure)"])
            } else {
                self.log.info("Remote Codex auth sync verified", metadata: ["host": result.host])
            }
        }
        return report
    }
}
