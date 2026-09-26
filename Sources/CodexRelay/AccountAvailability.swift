import Foundation

enum AccountAvailability: Equatable {
    case signedOut, sessionExpired, unavailable, codexNotFound

    var requiresSignIn: Bool { self == .signedOut || self == .sessionExpired }

    var message: String {
        switch self {
        case .signedOut: return L10n.tr("Signed out")
        case .sessionExpired: return L10n.tr("Session expired")
        case .unavailable: return L10n.tr("Temporarily unavailable")
        case .codexNotFound: return L10n.tr("Codex executable not found. Install or launch ChatGPT/Codex.")
        }
    }

    static func classify(_ error: Error) -> Self {
        guard let error = error as? CodexClientError else { return .unavailable }
        let message: String
        switch error {
        case .executableNotFound: return .codexNotFound
        case .signedOut: return .signedOut
        case .server(let raw), .exited(let raw): message = raw.lowercased()
        default: return .unavailable
        }
        if ["not logged in", "not signed in", "authentication required", "unauthenticated", "missing authentication", "requires chatgpt authentication"].contains(where: message.contains) {
            return .signedOut
        }
        if ["token expired", "token has expired", "token_expired", "token revoked", "token_revoked", "refresh_token_reused", "refresh_token_expired", "refresh_token_invalidated", "invalid_grant", "invalid authentication", "401 unauthorized", "refresh token has already been used", "refresh token has expired", "refresh token has been revoked"].contains(where: message.contains) {
            return .sessionExpired
        }
        return .unavailable
    }
}
