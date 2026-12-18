import Foundation

enum RateLimitWindowSelfTest {
    static func run() -> [String] {
        var failures: [String] = []

        func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
            if !condition() {
                failures.append(message)
            }
        }

        let weeklyOnly = makeSnapshot(
            primary: makeWindow(minutes: 10_080, usedPercent: 1),
            secondary: nil
        )
        let summaryNow = Date(timeIntervalSince1970: 1_799_996_400)
        expect(
            weeklyOnly.displayWindows.map(\.windowDurationMins) == [10_080],
            "weekly-only window was not preserved"
        )
        expect(
            weeklyOnly.displayWindows.first?.displayTitle == "WEEK",
            "weekly-only window received the wrong title"
        )
        expect(
            weeklyOnly.displayWindows.first?.remainingPercent == 99,
            "weekly-only remaining percentage is wrong"
        )
        expect(
            ProfileLimitState(snapshot: weeklyOnly).compactSummary(now: summaryNow)
                == "WEEK 99% · ↻ 1h 0m",
            "weekly-only account summary is wrong"
        )

        var stale = ProfileLimitState(snapshot: weeklyOnly, lastUpdated: summaryNow)
        stale.recordFailure(CodexClientError.timedOut, now: summaryNow.addingTimeInterval(20))
        expect(stale.snapshot == weeklyOnly && stale.staleLabel != nil, "brief failure erased the last reading")
        expect(stale.currentSnapshot == nil, "stale limits eligible for recommendation")
        stale.recordFailure(CodexClientError.server("503"), now: summaryNow.addingTimeInterval(590))
        expect(stale.expireStaleData(now: summaryNow.addingTimeInterval(600)), "repeated failures extended cache life")
        expect(stale.snapshot == nil, "old reading remained on screen")
        var due = ProfileLimitState(snapshot: weeklyOnly, lastUpdated: summaryNow.addingTimeInterval(3590))
        due.recordFailure(CodexClientError.timedOut, now: summaryNow.addingTimeInterval(3600))
        expect(due.snapshot == nil, "kept stale numbers across a reset")
        var signedOut = ProfileLimitState(snapshot: weeklyOnly, lastUpdated: summaryNow)
        signedOut.recordFailure(CodexClientError.signedOut, now: summaryNow)
        expect(signedOut.snapshot == nil, "signed-out account kept cached limits")
        expect(ProfileLimitState.shouldRetry(CodexClientError.timedOut), "timeout not retried")
        expect(!ProfileLimitState.shouldRetry(CodexClientError.server("429 timeout")), "throttled request retried")
        expect(!ProfileLimitState.shouldRetry(CodexClientError.server("token expired")), "expired session retried")

        let reversed = makeSnapshot(
            primary: makeWindow(minutes: 10_080),
            secondary: makeWindow(minutes: 300)
        )
        expect(
            reversed.displayWindows.map(\.windowDurationMins) == [300, 10_080],
            "reversed windows were not sorted by duration"
        )
        expect(
            reversed.displayWindows.map(\.displayTitle) == ["5 HOURS", "WEEK"],
            "sorted windows received the wrong titles"
        )
        expect(
            reversed.preferredHUDWindow?.windowDurationMins == 300,
            "five-hour window was not preferred in the collapsed HUD"
        )
        expect(
            weeklyOnly.preferredHUDWindow?.windowDurationMins == 10_080,
            "weekly window was not used as the collapsed HUD fallback"
        )

        let unknownOnly = makeSnapshot(
            primary: makeWindow(minutes: 1_440),
            secondary: nil
        )
        expect(
            unknownOnly.preferredHUDWindow?.windowDurationMins == 1_440,
            "unknown server window was not preserved as the final HUD fallback"
        )

        let commonOrder = makeSnapshot(
            primary: makeWindow(minutes: 300),
            secondary: makeWindow(minutes: 10_080)
        )
        expect(
            commonOrder.displayWindows.map(\.displayTitle) == ["5 HOURS", "WEEK"],
            "common primary-secondary order changed"
        )
        expect(
            ProfileLimitState(snapshot: commonOrder).compactSummary(now: summaryNow)
                == "5 HOURS 75% · ↻ 1h 0m\nWEEK 75% · ↻ 1h 0m",
            "two-window account summary is wrong"
        )

        expect(
            RateLimitCountdown.text(
                until: summaryNow.addingTimeInterval(2 * 86_400 + 3 * 3_600).timeIntervalSince1970,
                now: summaryNow
            ) == "2d 3h",
            "multi-day reset countdown is wrong"
        )
        expect(
            RateLimitCountdown.text(
                until: summaryNow.addingTimeInterval(30).timeIntervalSince1970,
                now: summaryNow
            ) == "<1m",
            "sub-minute reset countdown is wrong"
        )
        expect(
            RateLimitCountdown.text(until: summaryNow, now: summaryNow) == "now",
            "completed reset countdown is wrong"
        )
        expect(
            RateLimitCountdown.compactText(
                until: summaryNow.addingTimeInterval(3 * 3_600 + 20 * 60).timeIntervalSince1970,
                now: summaryNow
            ) == "3h",
            "compact hour countdown is wrong"
        )
        expect(
            RateLimitCountdown.compactText(
                until: summaryNow.addingTimeInterval(2 * 86_400 + 3_600).timeIntervalSince1970,
                now: summaryNow
            ) == "2d",
            "compact day countdown is wrong"
        )
        expect(
            HUDMetrics.edgeStripHeight == HUDMetrics.edgePanelHeight
                && HUDMetrics.edgeStripHeight == 200,
            "edge strip and quick rail heights do not match"
        )

        let exhaustedShortWindow = makeSnapshot(
            primary: makeWindow(
                minutes: 300,
                usedPercent: 100,
                resetsAt: summaryNow.addingTimeInterval(3_600).timeIntervalSince1970
            ),
            secondary: makeWindow(
                minutes: 10_080,
                resetsAt: summaryNow.addingTimeInterval(86_400).timeIntervalSince1970
            )
        )
        expect(exhaustedShortWindow.isExhausted, "exhausted window was not detected")
        expect(
            exhaustedShortWindow.nextAvailableDate(now: summaryNow)
                == summaryNow.addingTimeInterval(3_600),
            "single blocking-window reset was not selected"
        )

        let twoBlockingWindows = makeSnapshot(
            primary: makeWindow(
                minutes: 300,
                usedPercent: 100,
                resetsAt: summaryNow.addingTimeInterval(3_600).timeIntervalSince1970
            ),
            secondary: makeWindow(
                minutes: 10_080,
                usedPercent: 100,
                resetsAt: summaryNow.addingTimeInterval(7_200).timeIntervalSince1970
            )
        )
        expect(
            twoBlockingWindows.nextAvailableDate(now: summaryNow)
                == summaryNow.addingTimeInterval(7_200),
            "account was marked available before all blocking windows reset"
        )

        let serverIdentifiedWindow = makeSnapshot(
            primary: makeWindow(
                minutes: 300,
                resetsAt: summaryNow.addingTimeInterval(3_600).timeIntervalSince1970
            ),
            secondary: makeWindow(
                minutes: 10_080,
                resetsAt: summaryNow.addingTimeInterval(7_200).timeIntervalSince1970
            ),
            rateLimitReachedType: "secondary"
        )
        expect(
            serverIdentifiedWindow.nextAvailableDate(now: summaryNow)
                == summaryNow.addingTimeInterval(7_200),
            "server-identified blocking window was ignored"
        )

        let readyLow = AccountSwitchRecommendation(
            profileID: UUID(uuidString: "00000000-0000-0000-0000-000000000010")!,
            estimatedReset: nil,
            usableHeadroom: 20
        )
        let readyHigh = AccountSwitchRecommendation(
            profileID: UUID(uuidString: "00000000-0000-0000-0000-000000000020")!,
            estimatedReset: nil,
            usableHeadroom: 80
        )
        let waitingSoon = AccountSwitchRecommendation(
            profileID: UUID(uuidString: "00000000-0000-0000-0000-000000000030")!,
            estimatedReset: summaryNow.addingTimeInterval(600),
            usableHeadroom: 0
        )
        let waitingLater = AccountSwitchRecommendation(
            profileID: UUID(uuidString: "00000000-0000-0000-0000-000000000040")!,
            estimatedReset: summaryNow.addingTimeInterval(1_200),
            usableHeadroom: 0
        )
        expect(
            AccountSwitchAdvisor.best(
                from: [waitingSoon, readyLow, readyHigh],
                now: summaryNow
            ) == readyHigh,
            "best currently available account was not recommended"
        )
        expect(
            AccountSwitchAdvisor.best(
                from: [waitingLater, waitingSoon],
                now: summaryNow
            ) == waitingSoon,
            "earliest future reset was not recommended"
        )

        expect(
            AccountSwitchAdvisor.best(from: [waitingSoon], now: summaryNow.addingTimeInterval(600)) == nil,
            "elapsed countdown marked an account ready without a fresh response"
        )

        do {
            func decode(_ json: String) throws -> RateLimitSnapshot {
                let result = try JSONDecoder().decode(RateLimitsResult.self, from: Data(json.utf8))
                guard let limit = result.codexLimit else { throw CodexClientError.malformedResponse }
                return limit
            }

            let legacy = try decode(#"{"rateLimits":{"limitId":null,"primary":{"usedPercent":22}}}"#)
            expect(legacy.isReady, "older Codex responses lost percentage-based availability")
            expect(legacy.primary?.displayTitle == "Codex limit", "unknown duration was mislabeled")
            let unknown = try decode(#"{"ordinaryUsageAllowed":null,"rateLimits":{"primary":{"usedPercent":1}}}"#)
            expect(!unknown.isReady && !unknown.isExhausted, "unknown usage permission treated as definitive")
            let blocked = try decode(#"{"ordinaryUsageAllowed":false,"rateLimits":{"primary":{"usedPercent":1,"resetsAt":1800000000}}}"#)
            expect(blocked.isExhausted && !blocked.isReady, "server usage block ignored")
            expect(blocked.nextAvailableDate(now: summaryNow) == nil, "invented a reset time for a server block")
            let allowed = try decode(#"{"ordinaryUsageAllowed":true,"rateLimits":{"primary":{"usedPercent":100}}}"#)
            expect(allowed.isReady, "rounded percentage overrode explicit usage permission")
            let spend = try decode(#"{"rateLimits":{"spendControlReached":true,"primary":{"usedPercent":100,"resetsAt":1800000000}}}"#)
            expect(spend.isExhausted && spend.nextAvailableDate(now: summaryNow) == nil, "spending limit ignored")
            let partial = try decode(#"{"rateLimits":{"primary":{"usedPercent":100},"secondary":{"usedPercent":100,"resetsAt":1800000000}}}"#)
            expect(partial.nextAvailableDate(now: summaryNow) == nil, "missing reset time treated as known")
            let short = try decode(#"{"rateLimits":{"primary":{"usedPercent":8,"windowDurationMins":10080},"secondary":{"usedPercent":2,"windowDurationMins":15}}}"#)
            expect(short.preferredHUDWindow?.windowDurationMins == 15, "shorter nonstandard window hidden")
            expect(CodexPlan.displayName("promax") == "PRO MAX", "Pro Max plan label is wrong")
        } catch {
            failures.append("rate limit protocol decoding failed: \(error)")
        }

        expect(makeWindow(minutes: 1_440).displayTitle == "1 DAY", "one-day title is wrong")
        expect(makeWindow(minutes: 2_880).displayTitle == "2 DAYS", "two-day title is wrong")
        expect(makeWindow(minutes: 90).displayTitle == "90 MINUTES", "minute title is wrong")

        let launchArguments = CodexDesktopController.openArguments(
            appURL: URL(fileURLWithPath: "/Applications/ChatGPT.app"),
            codexHomeURL: URL(fileURLWithPath: "/tmp/codex profile")
        )
        expect(
            launchArguments == [
                "--env",
                "CODEX_HOME=/tmp/codex profile",
                "-a",
                "/Applications/ChatGPT.app"
            ],
            "Codex desktop launch arguments are wrong"
        )

        return failures
    }

    private static func makeWindow(
        minutes: Int,
        usedPercent: Double = 25,
        resetsAt: TimeInterval = 1_800_000_000
    ) -> RateLimitWindow {
        RateLimitWindow(
            usedPercent: usedPercent,
            windowDurationMins: minutes,
            resetsAt: resetsAt
        )
    }

    private static func makeSnapshot(
        primary: RateLimitWindow?,
        secondary: RateLimitWindow?,
        rateLimitReachedType: String? = nil
    ) -> RateLimitSnapshot {
        RateLimitSnapshot(
            limitId: "codex",
            limitName: nil,
            primary: primary,
            secondary: secondary,
            credits: nil,
            spendControlReached: nil,
            planType: "plus",
            rateLimitReachedType: rateLimitReachedType
        )
    }
}
