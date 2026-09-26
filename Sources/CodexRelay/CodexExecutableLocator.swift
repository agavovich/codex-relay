import Foundation

enum CodexExecutableLocator {
    static func candidates(environment: [String: String], userHome: String) -> [String] {
        var paths: [String] = []
        if let override = environment["CODEX_BINARY_PATH"], !override.isEmpty {
            paths.append((override as NSString).expandingTildeInPath)
        }
        for root in ["/Applications", userHome + "/Applications"] {
            for app in ["ChatGPT.app", "Codex.app"] {
                let resources = root + "/" + app + "/Contents/Resources/"
                paths += [
                    resources + "codex-cli/bin/codex",
                    resources + "codex-cli/CodexCLI.app/Contents/MacOS/codex",
                    resources + "codex"
                ]
            }
        }
        paths += ["/opt/homebrew/bin/codex", "/usr/local/bin/codex"]
        return paths
    }

    static func locate(environment: [String: String], userHome: String,
                       isExecutable: (String) -> Bool) throws -> URL {
        guard let path = candidates(environment: environment, userHome: userHome)
            .first(where: isExecutable) else {
            throw CodexClientError.executableNotFound
        }
        return URL(fileURLWithPath: path)
    }
}
