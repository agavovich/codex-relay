import Foundation

enum CodexPlan {
    static func displayName(_ rawValue: String?) -> String? {
        guard let rawValue else { return nil }
        let normalized = rawValue
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "_", with: "")
            .replacingOccurrences(of: "-", with: "")
            .replacingOccurrences(of: " ", with: "")

        switch normalized {
        case "pro": return "PRO ×20"
        case "prolite": return "PRO ×5"
        case "promax": return "PRO MAX"
        case "plus": return "PLUS"
        case "free": return "FREE"
        case "team": return "TEAM"
        case "business": return "BUSINESS"
        case "enterprise": return "ENTERPRISE"
        default: return rawValue.uppercased()
        }
    }
}

struct RateLimitWindow: Codable, Equatable {
    let usedPercent: Double
    let windowDurationMins: Int?
    let resetsAt: TimeInterval?

    var remainingPercent: Double {
        min(100, max(0, 100 - usedPercent))
    }

    var displayTitle: String {
        guard let minutes = windowDurationMins, minutes > 0 else { return L10n.tr("Codex limit") }
        return RateLimitWindowTitle.title(forMinutes: minutes)
    }

    var isExhausted: Bool {
        remainingPercent < 0.5
    }

    func resetDate(after now: Date) -> Date? {
        guard let resetsAt else { return nil }
        return max(Date(timeIntervalSince1970: resetsAt), now)
    }
}

enum RateLimitCountdown {
    static func text(until timestamp: TimeInterval?, now: Date) -> String {
        guard let timestamp else { return "—" }
        return text(until: Date(timeIntervalSince1970: timestamp), now: now)
    }

    static func text(until date: Date, now: Date) -> String {
        let seconds = date.timeIntervalSince(now)
        guard seconds > 0 else { return L10n.tr("now") }
        if seconds < 60 { return L10n.language == "en" ? "<1m" : "<" + L10n.duration(1, unit: .minute) }

        let totalMinutes = Int(ceil(seconds / 60))
        let days = totalMinutes / 1_440
        let hours = (totalMinutes % 1_440) / 60
        let minutes = totalMinutes % 60

        if L10n.language != "en" {
            if days > 0 { return L10n.duration(days, unit: .day) + " " + L10n.duration(hours, unit: .hour) }
            if hours > 0 { return L10n.duration(hours, unit: .hour) + " " + L10n.duration(minutes, unit: .minute) }
            return L10n.duration(minutes, unit: .minute)
        }
        if days > 0 {
            return "\(days)d \(hours)h"
        }
        if hours > 0 {
            return "\(hours)h \(minutes)m"
        }
        return "\(minutes)m"
    }

    static func compactText(until timestamp: TimeInterval?, now: Date) -> String {
        guard let timestamp else { return "—" }
        let seconds = timestamp - now.timeIntervalSince1970
        guard seconds > 0 else { return L10n.tr("NOW") }
        if seconds < 60 { return L10n.language == "en" ? "<1m" : "<" + L10n.duration(1, unit: .minute) }

        let totalMinutes = Int(ceil(seconds / 60))
        if L10n.language != "en" {
            if totalMinutes >= 1_440 { return L10n.duration(totalMinutes / 1_440, unit: .day) }
            if totalMinutes >= 60 { return L10n.duration(totalMinutes / 60, unit: .hour) }
            return L10n.duration(totalMinutes, unit: .minute)
        }
        if totalMinutes >= 1_440 {
            return "\(totalMinutes / 1_440)d"
        }
        if totalMinutes >= 60 {
            return "\(totalMinutes / 60)h"
        }
        return "\(totalMinutes)m"
    }
}

enum RateLimitWindowTitle {
    static func title(forMinutes minutes: Int) -> String {
        let safeMinutes = max(0, minutes)

        if safeMinutes == 10_080 {
            return L10n.tr("WEEK")
        }

        if L10n.language != "en" {
            if safeMinutes > 0, safeMinutes.isMultiple(of: 10_080) {
                return L10n.duration(safeMinutes / 10_080, unit: .weekOfMonth, full: true).uppercased(with: L10n.locale)
            }
            if safeMinutes > 0, safeMinutes.isMultiple(of: 1_440) {
                return L10n.duration(safeMinutes / 1_440, unit: .day, full: true).uppercased(with: L10n.locale)
            }
            if safeMinutes > 0, safeMinutes.isMultiple(of: 60) {
                return L10n.duration(safeMinutes / 60, unit: .hour, full: true).uppercased(with: L10n.locale)
            }
            return L10n.duration(safeMinutes, unit: .minute, full: true).uppercased(with: L10n.locale)
        }
        if safeMinutes > 0, safeMinutes.isMultiple(of: 10_080) {
            let weeks = safeMinutes / 10_080
            return "\(weeks) \(unit(weeks, singular: "week", plural: "weeks"))"
                .uppercased()
        }

        if safeMinutes > 0, safeMinutes.isMultiple(of: 1_440) {
            let days = safeMinutes / 1_440
            return "\(days) \(unit(days, singular: "day", plural: "days"))"
                .uppercased()
        }

        if safeMinutes > 0, safeMinutes.isMultiple(of: 60) {
            let hours = safeMinutes / 60
            return "\(hours) \(unit(hours, singular: "hour", plural: "hours"))"
                .uppercased()
        }

        return "\(safeMinutes) \(unit(safeMinutes, singular: "minute", plural: "minutes"))"
            .uppercased()
    }

    private static func unit(
        _ value: Int,
        singular: String,
        plural: String
    ) -> String {
        abs(value) == 1 ? singular : plural
    }
}

struct CreditBalance: Codable, Equatable {
    let hasCredits: Bool?
    let unlimited: Bool?
    let balance: String?
}

enum OrdinaryUsage: Equatable {
    case legacy, unknown, allowed, blocked
}

struct RateLimitSnapshot: Decodable, Equatable {
    let limitId: String?
    let limitName: String?
    let primary: RateLimitWindow?
    let secondary: RateLimitWindow?
    let credits: CreditBalance?
    let spendControlReached: Bool?
    let planType: String?
    let rateLimitReachedType: String?
    // This permission belongs to the account response, not each metered bucket.
    var ordinaryUsage: OrdinaryUsage = .legacy

    private enum CodingKeys: String, CodingKey {
        case limitId, limitName, primary, secondary, credits, spendControlReached, planType, rateLimitReachedType
    }

    var displayWindows: [RateLimitWindow] {
        [primary, secondary]
            .compactMap { $0 }
            .sorted {
                if $0.windowDurationMins != $1.windowDurationMins {
                    return ($0.windowDurationMins ?? .max) < ($1.windowDurationMins ?? .max)
                }
                return ($0.resetsAt ?? .greatestFiniteMagnitude)
                    < ($1.resetsAt ?? .greatestFiniteMagnitude)
            }
    }

    var preferredHUDWindow: RateLimitWindow? {
        let windows = displayWindows
        return windows.first(where: { $0.windowDurationMins == 300 }) ?? windows.first
    }

    var isExhausted: Bool {
        if ordinaryUsage == .blocked || spendControlReached == true || rateLimitReachedType != nil {
            return true
        }
        return ordinaryUsage != .allowed && displayWindows.contains(where: \.isExhausted)
    }

    var isReady: Bool {
        guard !isExhausted else { return false }
        // Older servers omit the field entirely. An explicit null is inconclusive.
        return ordinaryUsage == .allowed || (ordinaryUsage == .legacy && !displayWindows.isEmpty)
    }

    var usableHeadroom: Double {
        displayWindows.map(\.remainingPercent).min() ?? 0
    }

    func nextAvailableDate(now: Date) -> Date? {
        guard isExhausted else { return isReady ? now : nil }
        guard spendControlReached != true,
              rateLimitReachedType?.hasPrefix("workspace_") != true else { return nil }

        let reachedType = rateLimitReachedType?.lowercased()
        if let reachedType {
            if reachedType.contains("primary"), let primary {
                return primary.resetDate(after: now)
            }
            if reachedType.contains("secondary"), let secondary {
                return secondary.resetDate(after: now)
            }
        }

        let exhaustedWindows = displayWindows.filter(\.isExhausted)
        let resetDates = exhaustedWindows.compactMap { $0.resetDate(after: now) }
        // A partial set of reset times cannot predict when all limits clear.
        guard resetDates.count == exhaustedWindows.count else { return nil }
        return resetDates.max()
    }
}

struct RateLimitResetCredits: Codable, Equatable {
    let availableCount: Int
}

struct RateLimitsResult: Decodable, Equatable {
    let codexLimit: RateLimitSnapshot?
    let rateLimitResetCredits: RateLimitResetCredits?

    private enum CodingKeys: String, CodingKey {
        case rateLimits, rateLimitsByLimitId, rateLimitResetCredits, ordinaryUsageAllowed
    }

    private struct Buckets: Decodable {
        let codex: RateLimitSnapshot?
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        // Other products can have unrelated quota formats. Only decode Codex.
        let buckets = try values.decodeIfPresent(Buckets.self, forKey: .rateLimitsByLimitId)
        var snapshot = try buckets?.codex ?? values.decodeIfPresent(RateLimitSnapshot.self, forKey: .rateLimits)
        if let allowed = try values.decodeIfPresent(Bool.self, forKey: .ordinaryUsageAllowed) {
            snapshot?.ordinaryUsage = allowed ? .allowed : .blocked
        } else if values.contains(.ordinaryUsageAllowed) {
            snapshot?.ordinaryUsage = .unknown
        }
        codexLimit = snapshot
        rateLimitResetCredits = try values.decodeIfPresent(RateLimitResetCredits.self, forKey: .rateLimitResetCredits)
    }
}

struct CodexAccountInfo: Codable, Equatable {
    let type: String
    let email: String?
    let planType: String?
}

struct AccountReadResult: Codable, Equatable {
    let account: CodexAccountInfo?
    let requiresOpenaiAuth: Bool
}

struct AccountUsageResult: Equatable {
    let account: CodexAccountInfo?
    let requiresOpenaiAuth: Bool
    let rateLimits: RateLimitsResult
}

struct RPCErrorPayload: Codable, Equatable {
    let code: Int
    let message: String
}

struct RPCResponse<Result: Decodable>: Decodable {
    let id: Int
    let result: Result?
    let error: RPCErrorPayload?
}
