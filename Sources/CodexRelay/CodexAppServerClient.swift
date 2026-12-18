import Foundation

enum CodexClientError: LocalizedError {
    case signedOut
    case executableNotFound
    case profileHomeMissing(String)
    case launchFailed(String)
    case timedOut
    case loginRequiresIsolatedProfile
    case invalidLoginURL
    case loginFailed(String)
    case malformedResponse
    case server(String)
    case exited(String)

    var errorDescription: String? {
        switch self {
        case .signedOut:
            return L10n.tr("Signed out")
        case .executableNotFound:
            return L10n.tr("Codex executable not found. Install or launch ChatGPT/Codex.")
        case .profileHomeMissing(let path):
            return L10n.tr("Codex profile directory not found: \(path)")
        case .launchFailed(let message):
            return L10n.tr("Could not launch Codex: \(message)")
        case .timedOut:
            return L10n.tr("Codex did not respond in time.")
        case .loginRequiresIsolatedProfile:
            return L10n.tr("Additional accounts require an isolated Codex profile.")
        case .invalidLoginURL:
            return L10n.tr("Codex returned an invalid sign-in URL.")
        case .loginFailed(let message):
            return message.isEmpty ? L10n.tr("ChatGPT sign-in failed.") : L10n.tr("ChatGPT sign-in failed: \(message)")
        case .malformedResponse:
            return L10n.tr("Codex returned an unknown response format.")
        case .server(let message):
            return L10n.tr("Codex: \(message)")
        case .exited(let message):
            return message.isEmpty ? L10n.tr("Codex exited before returning rate limits.") : message
        }
    }
}

final class CodexAppServerClient {
    private static let fallbackVersion = "0.7.5"
    private let fileManager = FileManager.default

    private var clientVersion: String {
        Bundle.main.object(
            forInfoDictionaryKey: "CFBundleShortVersionString"
        ) as? String ?? Self.fallbackVersion
    }

    func fetchAccountUsage(
        for profile: AccountProfile = .current,
        timeout: TimeInterval = 15
    ) throws -> AccountUsageResult {
        let process = Process()
        process.executableURL = try locateCodexExecutable()
        process.arguments = ["app-server", "--stdio"]

        process.environment = try environment(for: profile)

        let inputPipe = Pipe()
        let outputPipe = Pipe()
        let errorPipe = Pipe()
        process.standardInput = inputPipe
        process.standardOutput = outputPipe
        process.standardError = errorPipe

        let stateQueue = DispatchQueue(label: "app.codex-relay.rpc-state")
        let completion = DispatchSemaphore(value: 0)
        var outputBuffer = Data()
        var errorBuffer = Data()
        var accountResult: AccountReadResult?
        var expectedID = 0
        var finalResult: Swift.Result<AccountUsageResult, Error>?

        func finishLocked(_ result: Swift.Result<AccountUsageResult, Error>) {
            guard finalResult == nil else { return }
            finalResult = result
            completion.signal()
        }

        outputPipe.fileHandleForReading.readabilityHandler = { handle in
            let incoming = handle.availableData
            guard !incoming.isEmpty else { return }

            stateQueue.async {
                outputBuffer.append(incoming)

                while let newline = outputBuffer.firstRange(of: Data([0x0A])) {
                    let line = outputBuffer.subdata(in: outputBuffer.startIndex..<newline.lowerBound)
                    outputBuffer.removeSubrange(outputBuffer.startIndex..<newline.upperBound)

                    guard !line.isEmpty,
                          let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                          object["method"] == nil,
                          let responseID = object["id"] as? NSNumber,
                          responseID.intValue == expectedID, finalResult == nil else {
                        continue
                    }

                    do {
                        switch expectedID {
                        case 0:
                            try Self.acknowledge(object, on: inputPipe,
                                request: #"{"method":"account/read","id":1,"params":{"refreshToken":false}}"#)
                            expectedID = 1
                        case 1:
                            let response = try JSONDecoder().decode(RPCResponse<AccountReadResult>.self, from: line)
                            if let error = response.error { throw CodexClientError.server(error.message) }
                            guard let result = response.result else { throw CodexClientError.malformedResponse }
                            guard result.account != nil || !result.requiresOpenaiAuth else {
                                throw CodexClientError.signedOut
                            }
                            accountResult = result
                            // The HUD uses only the count. Avoid fetching reset-credit details on each poll.
                            try Self.send(#"{"method":"account/rateLimits/read","id":2,"params":{"excludeResetCreditDetails":true}}"#, on: inputPipe)
                            expectedID = 2
                        case 2, 3:
                            let response = try JSONDecoder().decode(RPCResponse<RateLimitsResult>.self, from: line)
                            if let error = response.error {
                                // Older servers may reject parameters for this method.
                                guard expectedID == 2, error.code == -32602 else {
                                    throw CodexClientError.server(error.message)
                                }
                                try Self.send(#"{"method":"account/rateLimits/read","id":3}"#, on: inputPipe)
                                expectedID = 3
                                continue
                            }
                            guard let accountResult, let limits = response.result else {
                                throw CodexClientError.malformedResponse
                            }
                            finishLocked(.success(AccountUsageResult(
                                account: accountResult.account,
                                requiresOpenaiAuth: accountResult.requiresOpenaiAuth,
                                rateLimits: limits
                            )))
                        default:
                            continue
                        }
                    } catch {
                        finishLocked(.failure(error))
                    }
                }
            }
        }

        errorPipe.fileHandleForReading.readabilityHandler = { handle in
            let incoming = handle.availableData
            guard !incoming.isEmpty else { return }
            stateQueue.async {
                errorBuffer.append(incoming.prefix(max(0, 16_384 - errorBuffer.count)))
            }
        }

        process.terminationHandler = { _ in
            stateQueue.async {
                guard finalResult == nil else { return }
                let details = String(data: errorBuffer, encoding: .utf8)?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                finishLocked(.failure(CodexClientError.exited(details)))
            }
        }

        do {
            try process.run()
        } catch {
            outputPipe.fileHandleForReading.readabilityHandler = nil
            errorPipe.fileHandleForReading.readabilityHandler = nil
            throw CodexClientError.launchFailed(error.localizedDescription)
        }

        do {
            try initialize(on: inputPipe)
        } catch {
            cleanup(process: process, input: inputPipe, output: outputPipe, error: errorPipe)
            throw CodexClientError.launchFailed(error.localizedDescription)
        }

        let waitResult = completion.wait(timeout: .now() + timeout)
        let result = stateQueue.sync { finalResult }
        cleanup(process: process, input: inputPipe, output: outputPipe, error: errorPipe)

        guard waitResult == .success else {
            throw CodexClientError.timedOut
        }
        guard let result else {
            throw CodexClientError.malformedResponse
        }
        return try result.get()
    }

    func fetchRateLimits(
        for profile: AccountProfile = .current,
        timeout: TimeInterval = 15
    ) throws -> RateLimitsResult {
        try fetchAccountUsage(for: profile, timeout: timeout).rateLimits
    }

    func loginWithChatGPT(
        for profile: AccountProfile,
        timeout: TimeInterval = 300,
        openURL: @escaping @Sendable (URL) -> Void
    ) throws {
        guard !profile.usesCurrentCodexHome else {
            throw CodexClientError.loginRequiresIsolatedProfile
        }

        let process = Process()
        process.executableURL = try locateCodexExecutable()
        process.arguments = ["app-server", "--stdio"]
        process.environment = try environment(for: profile)

        let inputPipe = Pipe()
        let outputPipe = Pipe()
        let errorPipe = Pipe()
        process.standardInput = inputPipe
        process.standardOutput = outputPipe
        process.standardError = errorPipe

        let stateQueue = DispatchQueue(label: "app.codex-relay.login-state")
        let authReady = DispatchSemaphore(value: 0)
        let completion = DispatchSemaphore(value: 0)
        var outputBuffer = Data()
        var errorBuffer = Data()
        var authURL: URL?
        var expectedLoginID: String?
        var startupError: Error?
        var finalResult: Swift.Result<Void, Error>?
        var authWasSignaled = false
        var initialized = false

        func signalAuthLocked() {
            guard !authWasSignaled else { return }
            authWasSignaled = true
            authReady.signal()
        }

        func finishLocked(_ result: Swift.Result<Void, Error>) {
            guard finalResult == nil else { return }
            finalResult = result
            completion.signal()
        }

        func failLocked(_ error: Error) {
            if authURL == nil, startupError == nil {
                startupError = error
                signalAuthLocked()
            }
            finishLocked(.failure(error))
        }

        outputPipe.fileHandleForReading.readabilityHandler = { handle in
            let incoming = handle.availableData
            guard !incoming.isEmpty else { return }

            stateQueue.async {
                outputBuffer.append(incoming)

                while let newline = outputBuffer.firstRange(of: Data([0x0A])) {
                    let line = outputBuffer.subdata(in: outputBuffer.startIndex..<newline.lowerBound)
                    outputBuffer.removeSubrange(outputBuffer.startIndex..<newline.upperBound)

                    guard !line.isEmpty,
                          let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else {
                        continue
                    }

                    guard finalResult == nil else { return }
                    let responseID = (object["id"] as? NSNumber)?.intValue
                    if !initialized {
                        guard responseID == 0, object["method"] == nil else { continue }
                        do {
                            try Self.acknowledge(object, on: inputPipe,
                                request: #"{"method":"account/login/start","id":1,"params":{"type":"chatgpt","useHostedLoginSuccessPage":true,"appBrand":"codex"}}"#)
                            initialized = true
                        } catch {
                            failLocked(error)
                        }
                        continue
                    }

                    if responseID == 1, object["method"] == nil {
                        if let error = object["error"] as? [String: Any] {
                            let message = error["message"] as? String ?? L10n.tr("Unknown server error")
                            failLocked(CodexClientError.server(message))
                            continue
                        }

                        guard let result = object["result"] as? [String: Any],
                              let urlString = result["authUrl"] as? String,
                              let url = URL(string: urlString) else {
                            failLocked(CodexClientError.invalidLoginURL)
                            continue
                        }

                        authURL = url
                        expectedLoginID = result["loginId"] as? String
                        signalAuthLocked()
                        continue
                    }

                    guard authURL != nil, object["method"] as? String == "account/login/completed",
                          let params = object["params"] as? [String: Any] else {
                        continue
                    }

                    let completedLoginID = params["loginId"] as? String
                    if let expectedLoginID, let completedLoginID, completedLoginID != expectedLoginID {
                        continue
                    }

                    if params["success"] as? Bool == true {
                        finishLocked(.success(()))
                    } else {
                        let message = params["error"] as? String ?? ""
                        failLocked(CodexClientError.loginFailed(message))
                    }
                }
            }
        }

        errorPipe.fileHandleForReading.readabilityHandler = { handle in
            let incoming = handle.availableData
            guard !incoming.isEmpty else { return }
            stateQueue.async {
                errorBuffer.append(incoming.prefix(max(0, 16_384 - errorBuffer.count)))
            }
        }

        process.terminationHandler = { _ in
            stateQueue.async {
                guard finalResult == nil else { return }
                let details = String(data: errorBuffer, encoding: .utf8)?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                failLocked(CodexClientError.exited(details))
            }
        }

        do {
            try process.run()
        } catch {
            outputPipe.fileHandleForReading.readabilityHandler = nil
            errorPipe.fileHandleForReading.readabilityHandler = nil
            throw CodexClientError.launchFailed(error.localizedDescription)
        }

        do {
            try initialize(on: inputPipe)
        } catch {
            cleanup(process: process, input: inputPipe, output: outputPipe, error: errorPipe)
            throw CodexClientError.launchFailed(error.localizedDescription)
        }

        let startupWait = authReady.wait(timeout: .now() + min(15, timeout))
        let startup = stateQueue.sync { (authURL, startupError) }

        guard startupWait == .success else {
            cleanup(process: process, input: inputPipe, output: outputPipe, error: errorPipe)
            throw CodexClientError.timedOut
        }
        if let startupError = startup.1 {
            cleanup(process: process, input: inputPipe, output: outputPipe, error: errorPipe)
            throw startupError
        }
        guard let loginURL = startup.0 else {
            cleanup(process: process, input: inputPipe, output: outputPipe, error: errorPipe)
            throw CodexClientError.invalidLoginURL
        }

        openURL(loginURL)

        let completionWait = completion.wait(timeout: .now() + timeout)
        let result = stateQueue.sync { finalResult }
        cleanup(process: process, input: inputPipe, output: outputPipe, error: errorPipe)

        guard completionWait == .success else {
            throw CodexClientError.timedOut
        }
        guard let result else {
            throw CodexClientError.malformedResponse
        }
        try result.get()
        secureCredentialFile(for: profile)
    }

    private func initialize(on input: Pipe) throws {
        let initializeMessage = [
            "method": "initialize",
            "id": 0,
            "params": [
                "clientInfo": [
                    "name": "codex_relay",
                    "title": "Codex Relay",
                    "version": clientVersion
                ]
            ]
        ] as [String: Any]
        let initializeData = try JSONSerialization.data(withJSONObject: initializeMessage)
        try Self.send(String(decoding: initializeData, as: UTF8.self), on: input)
    }

    private static func acknowledge(_ response: [String: Any], on input: Pipe, request: String) throws {
        if let error = response["error"] as? [String: Any], let message = error["message"] as? String {
            throw CodexClientError.server(message)
        }
        guard response["result"] is [String: Any] else { throw CodexClientError.malformedResponse }
        try send(#"{"method":"initialized","params":{}}"# + "\n" + request, on: input)
    }

    private static func send(_ message: String, on input: Pipe) throws {
        try input.fileHandleForWriting.write(contentsOf: Data((message + "\n").utf8))
    }

    private func environment(for profile: AccountProfile) throws -> [String: String] {
        var environment = ProcessInfo.processInfo.environment
        let fallbackPath = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        if let currentPath = environment["PATH"], !currentPath.isEmpty {
            environment["PATH"] = currentPath + ":" + fallbackPath
        } else {
            environment["PATH"] = fallbackPath
        }

        if let configuredHome = profile.codexHomePath {
            let expandedHome = (configuredHome as NSString).expandingTildeInPath
            var isDirectory: ObjCBool = false
            guard fileManager.fileExists(atPath: expandedHome, isDirectory: &isDirectory),
                  isDirectory.boolValue else {
                throw CodexClientError.profileHomeMissing(expandedHome)
            }
            environment["CODEX_HOME"] = expandedHome
        }

        return environment
    }

    private func secureCredentialFile(for profile: AccountProfile) {
        guard let codexHomePath = profile.codexHomePath else { return }
        let authPath = URL(fileURLWithPath: codexHomePath)
            .appendingPathComponent("auth.json")
            .path
        guard fileManager.fileExists(atPath: authPath) else { return }
        try? fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: authPath)
    }

    private func locateCodexExecutable() throws -> URL {
        try CodexExecutableLocator.locate(
            environment: ProcessInfo.processInfo.environment,
            userHome: fileManager.homeDirectoryForCurrentUser.path,
            isExecutable: fileManager.isExecutableFile(atPath:)
        )
    }

    private func cleanup(process: Process, input: Pipe, output: Pipe, error: Pipe) {
        output.fileHandleForReading.readabilityHandler = nil
        error.fileHandleForReading.readabilityHandler = nil
        try? input.fileHandleForWriting.close()

        if process.isRunning {
            process.terminate()
        }
    }
}
