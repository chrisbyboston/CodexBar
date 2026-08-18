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
    case invalidPiCredential
    case localPiUpdateFailed
    case hostNotConfigured
    case sshUnavailable
    case timedOut
    case connectionFailed(exitCode: Int32?)
    case verificationFailed
    case piUnavailable
    case unsafePiAuthFile
    case piAuthBusy

    var userFacingDescription: String {
        switch self {
        case .invalidLocalCredential:
            L("the local credential was not a complete Codex OAuth login")
        case .invalidPiCredential:
            L("the Codex OAuth login could not be converted to Pi's credential format")
        case .localPiUpdateFailed:
            L("Pi's local credential could not be updated")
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
        case .piUnavailable:
            L("Python 3 is required to safely update Pi's credential store")
        case .unsafePiAuthFile:
            L("Pi's per-user auth file was invalid, linked, shared, or otherwise unsafe to update")
        case .piAuthBusy:
            L("Pi's per-user auth file stayed busy")
        }
    }
}

enum CodexRemoteAuthSyncDestination: String, Equatable, Sendable {
    case codex
    case localPi = "local-pi"
    case pi
}

struct CodexRemoteAuthSyncHostResult: Equatable, Sendable, Identifiable {
    let host: String
    let destination: CodexRemoteAuthSyncDestination
    let failure: CodexRemoteAuthSyncFailureReason?

    init(
        host: String,
        // Provider-specific by design: this Codex-owned sync targets Codex unless Pi is explicitly selected.
        destination: CodexRemoteAuthSyncDestination = .codex,
        failure: CodexRemoteAuthSyncFailureReason?)
    {
        self.host = host
        self.destination = destination
        self.failure = failure
    }

    var id: String {
        "\(self.host.lowercased())#\(self.destination.rawValue)"
    }

    var succeeded: Bool {
        self.failure == nil
    }

    var targetDescription: String {
        switch self.destination {
        // Provider-specific by design: this sync result distinguishes the Codex target from Pi targets.
        case .codex:
            self.host
        case .localPi:
            L("this Mac (Pi)")
        case .pi:
            "\(self.host) (Pi)"
        }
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
            "\(result.targetDescription): \(result.failure?.userFacingDescription ?? L("unknown error"))"
        }.joined(separator: "; ")
        return L(
            "The system account changed on this Mac, but credential sync was incomplete. " +
                "Use Sync now in Settings to retry. ") + details
    }

    var successMessage: String? {
        guard self.failures.isEmpty, !self.successes.isEmpty else { return nil }
        return String(
            format: L("System account switched and synced to %@."),
            self.successes.map(\.targetDescription).joined(separator: ", "))
    }
}

enum CodexRemoteSSHRunError: Error, Equatable, Sendable {
    case sshUnavailable
    case timedOut
    case connectionFailed(exitCode: Int32?)
    case verificationFailed
    case piUnavailable
    case unsafePiAuthFile
    case piAuthBusy
}

protocol CodexRemoteSSHRunning: Sendable {
    func installAndVerify(authData: Data, fingerprint: String, host: String) async throws
}

protocol CodexRemotePiSSHRunning: Sendable {
    func installPiOAuthAndVerify(credentialData: Data, fingerprint: String, host: String) async throws
}

struct DefaultCodexRemoteSSHRunner: CodexRemoteSSHRunning, CodexRemotePiSSHRunning {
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

    func installPiOAuthAndVerify(credentialData: Data, fingerprint: String, host: String) async throws {
        guard RemoteSessionFetcher.sanitizedHosts([host]) == [host],
              fingerprint.count == 64,
              fingerprint.allSatisfy(\.isHexDigit)
        else {
            throw CodexRemoteSSHRunError.connectionFailed(exitCode: nil)
        }
        guard let ssh = self.sshExecutable() else {
            throw CodexRemoteSSHRunError.sshUnavailable
        }

        let launcher = """
        set -eu
        python_path="$(command -v python3 || true)"
        [ -n "$python_path" ] || exit 51
        exec "$python_path" -c \(Self.shellQuote(Self.remotePiMergeScript)) "$1"
        """
        let command = "sh -c \(Self.shellQuote(launcher)) " +
            "codexbar-remote-pi-auth-sync \(Self.shellQuote(fingerprint))"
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
                standardInputData: credentialData,
                label: "sync Codex OAuth to remote Pi auth")
            let expectedOutput = "CODEXBAR_PI_SYNC_OK \(fingerprint)"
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
                switch code {
                case 51: throw CodexRemoteSSHRunError.piUnavailable
                case 52: throw CodexRemoteSSHRunError.unsafePiAuthFile
                case 53, 54: throw CodexRemoteSSHRunError.verificationFailed
                case 55: throw CodexRemoteSSHRunError.piAuthBusy
                default: throw CodexRemoteSSHRunError.connectionFailed(exitCode: code)
                }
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

    static let remotePiMergeScript = #"""
    import hashlib
    import json
    import os
    import stat
    import sys
    import tempfile
    import time

    MAXIMUM_BYTES = 1024 * 1024
    EXPECTED_KEYS = {"type", "access", "refresh", "expires", "accountId"}

    class PiSyncError(Exception):
        def __init__(self, code):
            super().__init__(str(code))
            self.code = code

    def fail(code):
        raise PiSyncError(code)

    def ensure_private_directory(path):
        try:
            info = os.lstat(path)
        except FileNotFoundError:
            try:
                os.mkdir(path, 0o700)
            except FileExistsError:
                return ensure_private_directory(path)
            info = os.lstat(path)
        if stat.S_ISLNK(info.st_mode) or not stat.S_ISDIR(info.st_mode):
            fail(52)
        if info.st_uid != os.geteuid():
            fail(52)

    def read_private_regular_file(path):
        flags = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0)
        try:
            descriptor = os.open(path, flags)
        except (FileNotFoundError, OSError):
            fail(52)
        try:
            info = os.fstat(descriptor)
            if not stat.S_ISREG(info.st_mode) or info.st_uid != os.geteuid():
                fail(52)
            if info.st_size > MAXIMUM_BYTES:
                fail(52)
            chunks = []
            remaining = MAXIMUM_BYTES + 1
            while remaining > 0:
                chunk = os.read(descriptor, min(65536, remaining))
                if not chunk:
                    break
                chunks.append(chunk)
                remaining -= len(chunk)
            data = b"".join(chunks)
            if len(data) > MAXIMUM_BYTES:
                fail(52)
            return data
        finally:
            os.close(descriptor)

    def write_private_stage(directory, data, stages):
        descriptor, path = tempfile.mkstemp(prefix=".auth.json.codexbar-stage-", dir=directory)
        stages.append(path)
        try:
            os.fchmod(descriptor, 0o600)
            with os.fdopen(descriptor, "wb", closefd=True) as output:
                output.write(data)
                output.flush()
                os.fsync(output.fileno())
        except BaseException:
            try:
                os.close(descriptor)
            except OSError:
                pass
            raise
        return path

    def canonical_without_codex(root):
        remainder = dict(root)
        remainder.pop("openai-codex", None)
        return json.dumps(remainder, sort_keys=True, separators=(",", ":"), ensure_ascii=False)

    expected = sys.argv[1] if len(sys.argv) == 2 else ""
    failure_code = 0
    lock_acquired = False
    swapped = False
    committed = False
    original = None
    target = None
    target_directory = None
    lock_path = None
    stages = []

    try:
        if len(expected) != 64 or any(character not in "0123456789abcdefABCDEF" for character in expected):
            fail(53)
        payload = sys.stdin.buffer.read(MAXIMUM_BYTES + 1)
        if len(payload) > MAXIMUM_BYTES or hashlib.sha256(payload).hexdigest() != expected.lower():
            fail(53)
        try:
            credential = json.loads(payload.decode("utf-8"))
        except (UnicodeDecodeError, json.JSONDecodeError):
            fail(53)
        if not isinstance(credential, dict) or set(credential.keys()) != EXPECTED_KEYS:
            fail(53)
        if credential.get("type") != "oauth":
            fail(53)
        for key in ("access", "refresh", "accountId"):
            if not isinstance(credential.get(key), str) or not credential[key]:
                fail(53)
        if type(credential.get("expires")) is not int or credential["expires"] <= 0:
            fail(53)

        home = os.environ.get("HOME", "")
        if not home or not os.path.isabs(home):
            fail(52)
        home = os.path.abspath(home)
        pi_directory = os.path.join(home, ".pi")
        target_directory = os.path.join(pi_directory, "agent")
        ensure_private_directory(pi_directory)
        ensure_private_directory(target_directory)
        resolved_home = os.path.realpath(home)
        resolved_target_directory = os.path.realpath(target_directory)
        if os.path.commonpath([resolved_home, resolved_target_directory]) != resolved_home:
            fail(52)

        target = os.path.join(target_directory, "auth.json")
        lock_path = target + ".lock"
        for _ in range(50):
            try:
                os.mkdir(lock_path, 0o700)
                lock_acquired = True
                break
            except FileExistsError:
                time.sleep(0.1)
        if not lock_acquired:
            fail(55)

        if os.path.lexists(target):
            if stat.S_ISLNK(os.lstat(target).st_mode):
                fail(52)
            original = read_private_regular_file(target)
            try:
                root = json.loads(original.decode("utf-8"))
            except (UnicodeDecodeError, json.JSONDecodeError):
                fail(52)
            if not isinstance(root, dict):
                fail(52)
        else:
            root = {}

        unrelated = canonical_without_codex(root)
        root["openai-codex"] = credential
        if canonical_without_codex(root) != unrelated:
            fail(54)
        updated = (json.dumps(root, indent=2, ensure_ascii=False) + "\n").encode("utf-8")
        stage = write_private_stage(target_directory, updated, stages)
        staged_root = json.loads(read_private_regular_file(stage).decode("utf-8"))
        if staged_root.get("openai-codex") != credential or canonical_without_codex(staged_root) != unrelated:
            fail(54)

        os.replace(stage, target)
        os.chmod(target, 0o600)
        swapped = True
        directory_descriptor = os.open(target_directory, os.O_RDONLY | getattr(os, "O_DIRECTORY", 0))
        try:
            os.fsync(directory_descriptor)
        finally:
            os.close(directory_descriptor)

        installed_root = json.loads(read_private_regular_file(target).decode("utf-8"))
        if installed_root.get("openai-codex") != credential:
            fail(54)
        if canonical_without_codex(installed_root) != unrelated:
            fail(54)
        committed = True
    except PiSyncError as error:
        failure_code = error.code
    except BaseException:
        failure_code = 52
    finally:
        if swapped and not committed and target is not None and target_directory is not None:
            try:
                if original is None:
                    try:
                        os.unlink(target)
                    except FileNotFoundError:
                        pass
                else:
                    rollback_stage = write_private_stage(target_directory, original, stages)
                    os.replace(rollback_stage, target)
                    os.chmod(target, 0o600)
            except BaseException:
                failure_code = 54
        for stage_path in stages:
            try:
                os.unlink(stage_path)
            except FileNotFoundError:
                pass
            except OSError:
                failure_code = 54
        if lock_acquired and lock_path is not None:
            try:
                os.rmdir(lock_path)
            except OSError:
                failure_code = 54

    if failure_code:
        sys.exit(failure_code)
    print("CODEXBAR_PI_SYNC_OK " + expected.lower())
    """#
}

enum CodexLocalPiRunError: Error, Equatable, Sendable {
    case piUnavailable
    case unsafePiAuthFile
    case piAuthBusy
    case verificationFailed
    case updateFailed
}

protocol CodexLocalPiAuthRunning: Sendable {
    func installPiOAuthAndVerify(credentialData: Data, fingerprint: String) async throws
}

struct DefaultCodexLocalPiAuthRunner: CodexLocalPiAuthRunning {
    private static let maximumOutputBytes = 1024
    private static let forwardedEnvironmentKeys: Set<String> = [
        "HOME", "LANG", "LC_ALL", "LC_CTYPE", "LOGNAME", "PATH", "TMPDIR", "USER",
    ]

    let environment: [String: String]
    let pythonExecutablePath: String?

    init(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        pythonExecutablePath: String? = nil)
    {
        self.environment = environment
        self.pythonExecutablePath = pythonExecutablePath
    }

    func installPiOAuthAndVerify(credentialData: Data, fingerprint: String) async throws {
        guard fingerprint.count == 64, fingerprint.allSatisfy(\.isHexDigit) else {
            throw CodexLocalPiRunError.verificationFailed
        }
        guard let python = self.pythonExecutable() else {
            throw CodexLocalPiRunError.piUnavailable
        }
        let processEnvironment = self.environment.filter { Self.forwardedEnvironmentKeys.contains($0.key) }

        do {
            let result = try await SubprocessRunner.run(
                binary: python,
                arguments: ["-c", DefaultCodexRemoteSSHRunner.remotePiMergeScript, fingerprint],
                environment: processEnvironment,
                timeout: 10,
                maxOutputBytes: Self.maximumOutputBytes,
                standardInputData: credentialData,
                label: "sync Codex OAuth to local Pi auth")
            let expectedOutput = "CODEXBAR_PI_SYNC_OK \(fingerprint)"
            guard result.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == expectedOutput else {
                throw CodexLocalPiRunError.verificationFailed
            }
        } catch let error as CodexLocalPiRunError {
            throw error
        } catch let error as SubprocessRunnerError {
            switch error {
            case .binaryNotFound:
                throw CodexLocalPiRunError.piUnavailable
            case .timedOut:
                throw CodexLocalPiRunError.updateFailed
            case let .nonZeroExit(code, _):
                switch code {
                case 51: throw CodexLocalPiRunError.piUnavailable
                case 52: throw CodexLocalPiRunError.unsafePiAuthFile
                case 53, 54: throw CodexLocalPiRunError.verificationFailed
                case 55: throw CodexLocalPiRunError.piAuthBusy
                default: throw CodexLocalPiRunError.updateFailed
                }
            case .launchFailed, .outputTooLarge:
                throw CodexLocalPiRunError.updateFailed
            }
        } catch {
            throw CodexLocalPiRunError.updateFailed
        }
    }

    private func pythonExecutable() -> String? {
        if let pythonExecutablePath {
            return FileManager.default.isExecutableFile(atPath: pythonExecutablePath) ? pythonExecutablePath : nil
        }
        if FileManager.default.isExecutableFile(atPath: "/usr/bin/python3") {
            return "/usr/bin/python3"
        }
        let path = self.environment["PATH"] ?? "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
        return path.split(separator: ":")
            .map { String($0) + "/python3" }
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }
}

struct CodexPiOAuthCredentialPayload: Equatable, Sendable {
    let data: Data

    static func make(fromCodexAuthData authData: Data) -> Self? {
        guard let credentials = try? CodexOAuthCredentialsStore.parse(data: authData),
              !credentials.isAPIKey,
              !credentials.accessToken.isEmpty,
              !credentials.refreshToken.isEmpty,
              let payload = jwtPayload(credentials.accessToken),
              let accountID = nonEmpty(Self.accountID(in: payload)),
              let parsedAccountID = nonEmpty(credentials.accountId),
              accountID == parsedAccountID,
              let expiration = payload["exp"] as? NSNumber
        else { return nil }

        let expirationMilliseconds = expiration.doubleValue * 1000
        guard expirationMilliseconds.isFinite,
              expirationMilliseconds > 0,
              expirationMilliseconds <= Double(Int64.max)
        else { return nil }

        let object: [String: Any] = [
            "type": "oauth",
            "access": credentials.accessToken,
            "refresh": credentials.refreshToken,
            "expires": Int64(expirationMilliseconds.rounded(.down)),
            "accountId": accountID,
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else {
            return nil
        }
        return Self(data: data)
    }

    private static func jwtPayload(_ token: String) -> [String: Any]? {
        let parts = token.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3 else { return nil }
        var encoded = String(parts[1])
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        encoded += String(repeating: "=", count: (4 - encoded.count % 4) % 4)
        guard let payloadData = Data(base64Encoded: encoded),
              let payload = try? JSONSerialization.jsonObject(with: payloadData) as? [String: Any]
        else { return nil }
        return payload
    }

    private static func accountID(in payload: [String: Any]) -> String? {
        if let accountID = payload["chatgpt_account_id"] as? String {
            return accountID
        }
        let auth = payload["https://api.openai.com/auth"] as? [String: Any]
        return auth?["chatgpt_account_id"] as? String
    }

    private static func nonEmpty(_ value: String?) -> String? {
        let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed?.isEmpty == false ? trimmed : nil
    }
}

struct CodexRemoteAuthSynchronizer: Sendable {
    static let maximumCredentialBytes = 1024 * 1024
    static let localPiHost = "this Mac"

    let runner: any CodexRemoteSSHRunning
    let piRunner: any CodexRemotePiSSHRunning
    let localPiRunner: any CodexLocalPiAuthRunning

    init(
        runner: any CodexRemoteSSHRunning = DefaultCodexRemoteSSHRunner(),
        piRunner: any CodexRemotePiSSHRunning = DefaultCodexRemoteSSHRunner(),
        localPiRunner: any CodexLocalPiAuthRunning = DefaultCodexLocalPiAuthRunner())
    {
        self.runner = runner
        self.piRunner = piRunner
        self.localPiRunner = localPiRunner
    }

    func sync(
        authData: Data?,
        hosts: [String],
        piHosts: [String] = [],
        syncLocalPi: Bool = false) async -> CodexRemoteAuthSyncReport
    {
        let sanitizedHosts = RemoteSessionFetcher.sanitizedHosts(hosts).sorted {
            $0.localizedCaseInsensitiveCompare($1) == .orderedAscending
        }
        let hostsByKey = Dictionary(uniqueKeysWithValues: sanitizedHosts.map { ($0.lowercased(), $0) })
        let sanitizedPiHosts = RemoteSessionFetcher.sanitizedHosts(piHosts)
            .compactMap { hostsByKey[$0.lowercased()] }
            .sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
        let piHostKeys = Set(sanitizedPiHosts.map { $0.lowercased() })
        guard let authData, Self.isValidOAuthCredential(authData) else {
            let codexResults = sanitizedHosts.map {
                CodexRemoteAuthSyncHostResult(host: $0, failure: .invalidLocalCredential)
            }
            let piResults = sanitizedPiHosts.map {
                CodexRemoteAuthSyncHostResult(
                    host: $0,
                    destination: .pi,
                    failure: .invalidLocalCredential)
            }
            let localPiResults = syncLocalPi
                ? [CodexRemoteAuthSyncHostResult(
                    host: Self.localPiHost,
                    destination: .localPi,
                    failure: .invalidLocalCredential)]
                : []
            let results = (codexResults + piResults + localPiResults).sorted(by: Self.sortResults)
            return CodexRemoteAuthSyncReport(results: results)
        }

        let fingerprint = CodexAuthFingerprint.fingerprint(data: authData)
        let runner = self.runner
        let piRunner = self.piRunner
        let piCredential = CodexPiOAuthCredentialPayload.make(fromCodexAuthData: authData)
        var localResults: [CodexRemoteAuthSyncHostResult] = []
        if syncLocalPi {
            if let piCredential {
                do {
                    try await self.localPiRunner.installPiOAuthAndVerify(
                        credentialData: piCredential.data,
                        fingerprint: CodexAuthFingerprint.fingerprint(data: piCredential.data))
                    localResults.append(CodexRemoteAuthSyncHostResult(
                        host: Self.localPiHost,
                        destination: .localPi,
                        failure: nil))
                } catch let error as CodexLocalPiRunError {
                    localResults.append(CodexRemoteAuthSyncHostResult(
                        host: Self.localPiHost,
                        destination: .localPi,
                        failure: Self.failureReason(for: error)))
                } catch {
                    localResults.append(CodexRemoteAuthSyncHostResult(
                        host: Self.localPiHost,
                        destination: .localPi,
                        failure: .localPiUpdateFailed))
                }
            } else {
                localResults.append(CodexRemoteAuthSyncHostResult(
                    host: Self.localPiHost,
                    destination: .localPi,
                    failure: .invalidPiCredential))
            }
        }

        let remoteResults = await withTaskGroup(
            of: [CodexRemoteAuthSyncHostResult].self,
            returning: [CodexRemoteAuthSyncHostResult].self)
        { group in
            for host in sanitizedHosts {
                group.addTask {
                    var results: [CodexRemoteAuthSyncHostResult] = []
                    do {
                        try await runner.installAndVerify(
                            authData: authData,
                            fingerprint: fingerprint,
                            host: host)
                        results.append(CodexRemoteAuthSyncHostResult(host: host, failure: nil))
                    } catch let error as CodexRemoteSSHRunError {
                        results.append(CodexRemoteAuthSyncHostResult(
                            host: host,
                            failure: Self.failureReason(for: error)))
                        return results
                    } catch {
                        results.append(CodexRemoteAuthSyncHostResult(
                            host: host,
                            failure: .connectionFailed(exitCode: nil)))
                        return results
                    }

                    guard piHostKeys.contains(host.lowercased()) else { return results }
                    guard let piCredential else {
                        results.append(CodexRemoteAuthSyncHostResult(
                            host: host,
                            destination: .pi,
                            failure: .invalidPiCredential))
                        return results
                    }
                    let piFingerprint = CodexAuthFingerprint.fingerprint(data: piCredential.data)
                    do {
                        try await piRunner.installPiOAuthAndVerify(
                            credentialData: piCredential.data,
                            fingerprint: piFingerprint,
                            host: host)
                        results.append(CodexRemoteAuthSyncHostResult(
                            host: host,
                            destination: .pi,
                            failure: nil))
                    } catch let error as CodexRemoteSSHRunError {
                        results.append(CodexRemoteAuthSyncHostResult(
                            host: host,
                            destination: .pi,
                            failure: Self.failureReason(for: error)))
                    } catch {
                        results.append(CodexRemoteAuthSyncHostResult(
                            host: host,
                            destination: .pi,
                            failure: .connectionFailed(exitCode: nil)))
                    }
                    return results
                }
            }

            var results: [CodexRemoteAuthSyncHostResult] = []
            for await hostResults in group {
                results.append(contentsOf: hostResults)
            }
            return results
        }
        let results = (localResults + remoteResults).sorted(by: Self.sortResults)
        return CodexRemoteAuthSyncReport(results: results)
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
        case .piUnavailable: .piUnavailable
        case .unsafePiAuthFile: .unsafePiAuthFile
        case .piAuthBusy: .piAuthBusy
        }
    }

    private static func failureReason(for error: CodexLocalPiRunError) -> CodexRemoteAuthSyncFailureReason {
        switch error {
        case .piUnavailable: .piUnavailable
        case .unsafePiAuthFile: .unsafePiAuthFile
        case .piAuthBusy: .piAuthBusy
        case .verificationFailed: .verificationFailed
        case .updateFailed: .localPiUpdateFailed
        }
    }

    private static func sortResults(
        _ lhs: CodexRemoteAuthSyncHostResult,
        _ rhs: CodexRemoteAuthSyncHostResult) -> Bool
    {
        let hostComparison = lhs.host.localizedCaseInsensitiveCompare(rhs.host)
        if hostComparison != .orderedSame {
            return hostComparison == .orderedAscending
        }
        return lhs.destination.rawValue < rhs.destination.rawValue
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
    private let log = CodexBarLog.logger(LogCategories.provider(.codex, scope: "auth-sync"))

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
        let syncLocalPi = self.settingsStore.codexLocalPiAuthSyncEnabled
        let approvedHosts = self.settingsStore.codexRemoteAuthSyncEnabled
            ? self.settingsStore.codexRemoteAuthSyncApprovedHosts
            : []
        guard syncLocalPi || !approvedHosts.isEmpty else { return nil }

        let configuredHostKeys = approvedHosts.isEmpty
            ? Set<String>()
            : Set(self.discovery.discover().map { $0.alias.lowercased() })
        let availableHosts = approvedHosts.filter { configuredHostKeys.contains($0.lowercased()) }
        let availableHostKeys = Set(availableHosts.map { $0.lowercased() })
        let piHosts = self.settingsStore.codexRemotePiAuthSyncApprovedHosts
            .filter { availableHostKeys.contains($0.lowercased()) }
        let unavailableResults = approvedHosts
            .filter { !configuredHostKeys.contains($0.lowercased()) }
            .map { CodexRemoteAuthSyncHostResult(host: $0, failure: .hostNotConfigured) }
        let attemptedReport = await self.synchronizer.sync(
            authData: authData,
            hosts: availableHosts,
            piHosts: piHosts,
            syncLocalPi: syncLocalPi)
        let results = (attemptedReport.results + unavailableResults).sorted {
            let hostComparison = $0.host.localizedCaseInsensitiveCompare($1.host)
            if hostComparison != .orderedSame {
                return hostComparison == .orderedAscending
            }
            return $0.destination.rawValue < $1.destination.rawValue
        }
        let report = CodexRemoteAuthSyncReport(results: results)
        for result in report.results {
            if let failure = result.failure {
                self.log.warning(
                    "Codex auth sync failed",
                    metadata: [
                        "host": result.host,
                        "destination": result.destination.rawValue,
                        "reason": "\(failure)",
                    ])
            } else {
                self.log.info(
                    "Codex auth sync verified",
                    metadata: ["host": result.host, "destination": result.destination.rawValue])
            }
        }
        return report
    }
}
