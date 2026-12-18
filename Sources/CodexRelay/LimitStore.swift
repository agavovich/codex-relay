import AppKit
import Combine
import Foundation

struct ProfileLimitState: Equatable {
    var snapshot: RateLimitSnapshot?
    var resetCreditCount = 0
    var subscriptionPeriod: SubscriptionPeriod? = nil
    var account: CodexAccountInfo?
    var planType: String?
    var errorMessage: String?
    var lastUpdated: Date?
    var availability: AccountAvailability?

    var staleLabel: String? {
        guard availability == .unavailable, snapshot != nil, let lastUpdated else { return nil }
        let time = lastUpdated.formatted(Date.FormatStyle(date: .omitted, time: .shortened).locale(L10n.locale))
        return L10n.tr("Temporarily unavailable") + " · ◷ " + time
    }

    var currentSnapshot: RateLimitSnapshot? { availability == nil ? snapshot : nil }

    mutating func recordFailure(_ error: Error, now: Date = Date()) {
        let status = AccountAvailability.classify(error)
        availability = status
        errorMessage = status.message
        if status == .unavailable, snapshot != nil, lastUpdated != nil {
            expireStaleData(now: now)
            return
        }
        clearUsage()
        if status.requiresSignIn { account = nil }
    }

    @discardableResult
    mutating func expireStaleData(now: Date) -> Bool {
        guard availability == .unavailable, let snapshot, let lastUpdated else { return false }
        let age = now.timeIntervalSince(lastUpdated)
        let reset = snapshot.displayWindows.compactMap(\.resetsAt).min()
        guard age < 0 || age >= 600 || (reset.map { $0 <= now.timeIntervalSince1970 } ?? false) else {
            return false
        }
        clearUsage()
        return true
    }

    private mutating func clearUsage() {
        snapshot = nil
        resetCreditCount = 0
        subscriptionPeriod = nil
        lastUpdated = nil
    }

    static func shouldRetry(_ error: Error) -> Bool {
        guard AccountAvailability.classify(error) == .unavailable,
              let error = error as? CodexClientError else { return false }
        switch error {
        case .timedOut: return true
        case .exited(let message), .server(let message):
            let text = message.lowercased()
            if ["401", "403", "429", "rate limit", "too many requests"].contains(where: text.contains) {
                return false
            }
            return ["timeout", "timed out", "connection", "error sending request", "network", "502", "503", "504"]
                .contains(where: text.contains)
        default: return false
        }
    }

    func compactSummary(now: Date) -> String? {
        guard let snapshot else { return nil }
        let windows = snapshot.displayWindows.map { window in
            let reset = RateLimitCountdown.text(until: window.resetsAt, now: now)
            return "\(window.displayTitle) \(Int(window.remainingPercent.rounded()))% · ↻ \(reset)"
        }
        return windows.isEmpty ? nil : windows.joined(separator: "\n")
    }
}

struct AccountSwitchRecommendation: Equatable, Identifiable {
    let profileID: UUID
    // Only a fresh usage read can replace an estimate with a ready recommendation.
    let estimatedReset: Date?
    let usableHeadroom: Double

    var id: UUID { profileID }

    var isReady: Bool { estimatedReset == nil }
}

struct HUDPopoverRequest: Equatable {
    let id = UUID()
    let destination: HUDPopoverDestination
}

enum AccountSwitchAdvisor {
    static func best(
        from candidates: [AccountSwitchRecommendation],
        now: Date
    ) -> AccountSwitchRecommendation? {
        candidates.filter { candidate in
            candidate.estimatedReset.map { $0 > now } ?? true
        }.sorted { lhs, rhs in
            if lhs.isReady != rhs.isReady {
                return lhs.isReady
            }
            if let left = lhs.estimatedReset, let right = rhs.estimatedReset, left != right {
                return left < right
            }

            if lhs.usableHeadroom != rhs.usableHeadroom {
                return lhs.usableHeadroom > rhs.usableHeadroom
            }
            return lhs.profileID.uuidString < rhs.profileID.uuidString
        }.first
    }
}

private struct RecommendationPromptKey: Equatable {
    let activeProfileID: UUID
    let recommendedProfileID: UUID
    let isReady: Bool
}

private enum AccountSwitchError: LocalizedError {
    case limitUnavailable

    var errorDescription: String? {
        L10n.tr("This account is still out of limits. Wait for its blocking window to reset.")
    }
}

@MainActor
final class LimitStore: ObservableObject {
    @Published private(set) var snapshot: RateLimitSnapshot?
    @Published private(set) var resetCreditCount = 0
    @Published private(set) var activeProfile: AccountProfile
    @Published private(set) var account: CodexAccountInfo?
    @Published private(set) var planType: String?
    @Published private(set) var isRefreshing = false
    @Published private(set) var errorMessage: String?
    @Published private(set) var lastUpdated: Date?
    @Published private(set) var now = Date()
    @Published private(set) var profileStates: [UUID: ProfileLimitState] = [:]
    @Published private(set) var loginProfileID: UUID?
    @Published private(set) var loginErrorMessage: String?
    @Published private(set) var switchingProfileID: UUID?
    @Published private(set) var signingOutProfileID: UUID?
    @Published private(set) var switchErrorMessage: String?
    @Published private(set) var hudPopoverRequest: HUDPopoverRequest?
    @Published private(set) var switchRecommendation: AccountSwitchRecommendation?
    @Published private(set) var managementErrorMessage: String?
    @Published private(set) var reauthenticatedProfileID: UUID?

    var onNotificationOpen: ((HUDPopoverDestination) -> Void)?
    let updateChecker: UpdateChecker

    private let client: CodexAppServerClient
    private let profileStore: AccountProfileStore
    private let desktopController: CodexDesktopController
    var settings: AppSettings
    private let notificationService: LimitNotificationService
    private let activityDetector: CodexActivityDetector
    private var clockTimer: Timer?
    private var settingsCancellable: AnyCancellable?
    private var recommendationPromptKey: RecommendationPromptKey?
    private var notifiedLowLimitKeys: Set<String> = []
    private var nextRefreshAt = Date.distantPast
    private var refreshIDs: [UUID: UUID] = [:]

    init(
        client: CodexAppServerClient = CodexAppServerClient(),
        profileStore: AccountProfileStore? = nil,
        desktopController: CodexDesktopController? = nil,
        settings: AppSettings? = nil,
        notificationService: LimitNotificationService = LimitNotificationService(),
        activityDetector: CodexActivityDetector = CodexActivityDetector(),
        updateChecker: UpdateChecker? = nil
    ) {
        let profileStore = profileStore ?? AccountProfileStore()
        self.client = client
        self.profileStore = profileStore
        self.desktopController = desktopController ?? CodexDesktopController()
        self.settings = settings ?? AppSettings()
        self.notificationService = notificationService
        self.activityDetector = activityDetector
        self.updateChecker = updateChecker ?? UpdateChecker()
        activeProfile = profileStore.selectedProfile

        notificationService.onOpenDestination = { [weak self] destination in
            Task { @MainActor in
                self?.onNotificationOpen?(destination)
            }
        }

        settingsCancellable = self.settings.objectWillChange.sink { [weak self] _ in
            Task { @MainActor in
                self?.objectWillChange.send()
                self?.notifiedLowLimitKeys.removeAll()
                self?.nextRefreshAt = .distantPast
            }
        }

        clockTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.now = Date()
                for (id, state) in self.profileStates where state.availability == .unavailable {
                    var updated = state
                    if updated.expireStaleData(now: self.now) {
                        self.profileStates[id] = updated
                        if id == self.activeProfile.id { self.publishActiveState() }
                    }
                }
                self.reevaluateSwitchRecommendation()
                if self.now >= self.nextRefreshAt, !self.isRefreshing {
                    self.refresh()
                }
            }
        }

        refresh()
    }

    deinit {
        clockTimer?.invalidate()
        settingsCancellable?.cancel()
    }

    var profiles: [AccountProfile] {
        profileStore.profiles
    }

    var isAddingAccount: Bool {
        loginProfileID != nil
    }

    var isSwitchingCodex: Bool {
        switchingProfileID != nil || signingOutProfileID != nil
    }

    var isCodexRunning: Bool {
        desktopController.isRunning
    }

    func hasCredential(for profileID: UUID) -> Bool {
        profileStore.hasCredential(for: profileID)
    }

    func isActiveInCodex(_ profileID: UUID) -> Bool {
        profileStore.desktopProfileID == profileID
    }

    func profileState(for profileID: UUID) -> ProfileLimitState? {
        profileStates[profileID]
    }

    func profile(for profileID: UUID) -> AccountProfile? {
        profileStore.profiles.first(where: { $0.id == profileID })
    }

    func requestHUDPopover(_ destination: HUDPopoverDestination) {
        hudPopoverRequest = HUDPopoverRequest(destination: destination)
    }

    func setNotificationsEnabled(_ enabled: Bool) {
        settings.setNotificationsEnabled(enabled)
        if enabled {
            notificationService.requestAuthorization()
        }
    }

    func setActiveTaskDetection(_ enabled: Bool) {
        settings.activeTaskDetection = enabled
        if enabled {
            settings.requestAccessibilityAccess()
        }
    }

    func detectCodexActivity() async -> CodexActivityState {
        let detector = activityDetector
        let enabled = settings.activeTaskDetection
        return await Task.detached(priority: .userInitiated) {
            detector.detect(enabled: enabled)
        }.value
    }

    func refresh() {
        guard !isRefreshing, !isSwitchingCodex else { return }
        isRefreshing = true
        nextRefreshAt = Date().addingTimeInterval(settings.refreshInterval)

        let selectedID = profileStore.selectedProfileID
        let orderedProfiles = profileStore.profiles.sorted { lhs, rhs in
            if lhs.id == selectedID { return true }
            if rhs.id == selectedID { return false }
            return lhs.createdAt < rhs.createdAt
        }

        Task {
            // Keep at most two local app-servers alive, prioritizing the selected profile.
            await withTaskGroup(of: Void.self) { group in
                for (index, profile) in orderedProfiles.enumerated() {
                    if index >= 2 { await group.next() }
                    group.addTask { await self.refreshProfile(profile, background: true) }
                }
            }
            isRefreshing = false
            nextRefreshAt = max(nextRefreshAt, Date().addingTimeInterval(10))
            reevaluateSwitchRecommendation()
        }
    }

    func selectProfile(_ profileID: UUID) {
        guard let profile = profileStore.profiles.first(where: { $0.id == profileID }) else {
            return
        }

        profileStore.select(profileID)
        activeProfile = profile
        publishActiveState()
        refresh()
    }

    func activateProfileInCodex(_ profileID: UUID, forceRestart: Bool = false) {
        guard switchingProfileID == nil,
              signingOutProfileID == nil,
              loginProfileID == nil,
              let profile = profileStore.profiles.first(where: { $0.id == profileID }) else {
            return
        }

        if !forceRestart,
           profile.id == profileStore.desktopProfileID,
           desktopController.isRunning {
            switchErrorMessage = nil
            return
        }

        refreshIDs.removeValue(forKey: profile.id)
        switchingProfileID = profile.id
        switchErrorMessage = nil

        let client = self.client
        Task {
            do {
                let result = try await Task.detached(priority: .userInitiated) {
                    try client.fetchAccountUsage(for: profile)
                }.value

                guard result.account != nil else {
                    throw CodexClientError.malformedResponse
                }
                guard let targetSnapshot = result.rateLimits.codexLimit else {
                    throw CodexClientError.malformedResponse
                }
                guard !targetSnapshot.isExhausted else {
                    throw AccountSwitchError.limitUnavailable
                }

                let previousDesktopProfile = profileStore.desktopProfileID.flatMap { profileID in
                    profileStore.profiles.first(where: { $0.id == profileID })
                }
                try await desktopController.restart(
                    using: profile,
                    previousDesktopProfile: previousDesktopProfile
                )
                profileStore.select(profile.id)
                profileStore.markDesktopProfile(profile.id)
                activeProfile = profileStore.selectedProfile
                applyUsageResult(result, to: profile)
                if reauthenticatedProfileID == profile.id {
                    reauthenticatedProfileID = nil
                }
            } catch {
                switchErrorMessage = error.localizedDescription
            }

            switchingProfileID = nil
        }
    }

    func addAccount() {
        guard loginProfileID == nil, signingOutProfileID == nil else { return }

        do {
            let profile = try profileStore.createIsolatedProfile(named: "")
            startLogin(for: profile, removeProfileOnFailure: true)
        } catch {
            loginErrorMessage = error.localizedDescription
        }
    }

    func signIn(to profileID: UUID) {
        guard loginProfileID == nil,
              signingOutProfileID == nil,
              let profile = profileStore.profiles.first(where: { $0.id == profileID }),
              !profile.usesCurrentCodexHome else {
            return
        }
        startLogin(for: profile, removeProfileOnFailure: false)
    }

    func renameProfile(_ profileID: UUID, to displayName: String) {
        profileStore.rename(profileID, to: displayName)
        activeProfile = profileStore.selectedProfile
        managementErrorMessage = nil
    }

    func removeProfile(_ profileID: UUID) {
        do {
            try profileStore.remove(profileID)
            refreshIDs.removeValue(forKey: profileID)
            profileStates.removeValue(forKey: profileID)
            if reauthenticatedProfileID == profileID {
                reauthenticatedProfileID = nil
            }
            activeProfile = profileStore.selectedProfile
            publishActiveState()
            reevaluateSwitchRecommendation()
            managementErrorMessage = nil
        } catch {
            managementErrorMessage = error.localizedDescription
        }
    }

    func signOut(_ profileID: UUID) {
        guard signingOutProfileID == nil,
              switchingProfileID == nil,
              loginProfileID == nil,
              let profile = profileStore.profiles.first(where: { $0.id == profileID }) else {
            return
        }

        refreshIDs.removeValue(forKey: profileID)
        signingOutProfileID = profileID
        managementErrorMessage = nil
        Task {
            do {
                if profileStore.desktopProfileID == profileID {
                    try await desktopController.signOut(profile: profile)
                }
                try profileStore.signOut(profileID)
                profileStates[profileID] = ProfileLimitState(errorMessage: L10n.tr("Signed out"), availability: .signedOut)
                if reauthenticatedProfileID == profileID {
                    reauthenticatedProfileID = nil
                }
                activeProfile = profileStore.selectedProfile
                publishActiveState()
                reevaluateSwitchRecommendation()
            } catch {
                managementErrorMessage = error.localizedDescription
            }
            signingOutProfileID = nil
        }
    }

    func restartAfterReauthentication(_ profileID: UUID) {
        activateProfileInCodex(profileID, forceRestart: true)
    }

    private func startLogin(
        for profile: AccountProfile,
        removeProfileOnFailure: Bool
    ) {
        refreshIDs.removeValue(forKey: profile.id)
        loginProfileID = profile.id
        loginErrorMessage = nil
        profileStates[profile.id] = ProfileLimitState(
            errorMessage: L10n.tr("Waiting for ChatGPT sign-in…")
        )

        let client = self.client
        Task {
            do {
                try await Task.detached(priority: .userInitiated) {
                    try client.loginWithChatGPT(for: profile) { url in
                        DispatchQueue.main.async {
                            NSWorkspace.shared.open(url)
                        }
                    }
                }.value

                let reconciliation = profileStore.reconcileCredentialIdentity(for: profile.id)
                for removedID in reconciliation.removedProfileIDs {
                    profileStates.removeValue(forKey: removedID)
                }
                guard let resolvedProfile = profileStore.profiles.first(where: {
                    $0.id == reconciliation.canonicalProfileID
                }) else {
                    throw CodexClientError.malformedResponse
                }
                activeProfile = profileStore.selectedProfile
                await refreshProfile(resolvedProfile)
                if profileStore.desktopProfileID == resolvedProfile.id {
                    reauthenticatedProfileID = resolvedProfile.id
                }
                loginErrorMessage = nil
            } catch {
                var state = profileStates[profile.id] ?? ProfileLimitState()
                state.recordFailure(error)
                profileStates[profile.id] = state
                loginErrorMessage = state.errorMessage
                if profileStore.selectedProfileID == profile.id { publishActiveState() }
                if removeProfileOnFailure,
                   !profileStore.hasCredential(for: profile.id),
                   profileStore.profiles.contains(where: { $0.id == profile.id }) {
                    try? profileStore.remove(profile.id)
                    profileStates.removeValue(forKey: profile.id)
                    activeProfile = profileStore.selectedProfile
                    publishActiveState()
                }
            }

            loginProfileID = nil
        }
    }

    private func refreshProfile(_ profile: AccountProfile, background: Bool = false) async {
        guard !background || (loginProfileID != profile.id && !isSwitchingCodex),
              self.profile(for: profile.id) != nil else { return }
        let client = self.client
        let requestID = UUID()
        refreshIDs[profile.id] = requestID
        defer {
            if refreshIDs[profile.id] == requestID { refreshIDs.removeValue(forKey: profile.id) }
        }

        do {
            guard profileStore.hasCredential(for: profile.id) else {
                throw CodexClientError.signedOut
            }
            for attempt in 0...1 {
                do {
                    let result = try await Task.detached(priority: .utility) {
                        try client.fetchAccountUsage(for: profile, timeout: 25)
                    }.value
                    guard refreshIDs[profile.id] == requestID, self.profile(for: profile.id) != nil else { return }
                    guard result.rateLimits.codexLimit != nil else { throw CodexClientError.malformedResponse }
                    applyUsageResult(result, to: profile)
                    return
                } catch {
                    guard attempt == 0, ProfileLimitState.shouldRetry(error),
                          refreshIDs[profile.id] == requestID else { throw error }
                    try await Task.sleep(nanoseconds: 3_000_000_000)
                    guard refreshIDs[profile.id] == requestID, self.profile(for: profile.id) != nil else { return }
                }
            }
        } catch {
            guard refreshIDs[profile.id] == requestID, self.profile(for: profile.id) != nil else { return }
            var state = profileStates[profile.id] ?? ProfileLimitState()
            state.recordFailure(error)
            profileStates[profile.id] = state

            if profileStore.selectedProfileID == profile.id {
                activeProfile = profile
                publishActiveState()
            }
            reevaluateSwitchRecommendation()
        }
    }

    private func applyUsageResult(
        _ result: AccountUsageResult,
        to profile: AccountProfile
    ) {
        guard let codexLimit = result.rateLimits.codexLimit else { return }

        let updateTime = Date()
        let previousState = profileStates[profile.id]
        let resolvedPlanType = codexLimit.planType ?? result.account?.planType
        profileStates[profile.id] = ProfileLimitState(
            snapshot: codexLimit,
            resetCreditCount: result.rateLimits.rateLimitResetCredits?.availableCount ?? 0,
            subscriptionPeriod: SubscriptionPeriod.read(for: profile),
            account: result.account,
            planType: resolvedPlanType,
            errorMessage: nil,
            lastUpdated: updateTime
        )

        let updatedProfile = profileStore.updateIdentity(
            for: profile.id,
            email: result.account?.email,
            planType: resolvedPlanType,
            lastUpdated: updateTime
        )

        if profileStore.selectedProfileID == profile.id {
            activeProfile = updatedProfile ?? profile
            publishActiveState()
        }
        processLimitNotifications(
            profile: updatedProfile ?? profile,
            previousSnapshot: previousState?.snapshot,
            currentSnapshot: codexLimit
        )
        reevaluateSwitchRecommendation()
    }

    private func publishActiveState() {
        let state = profileStates[profileStore.selectedProfileID]
        snapshot = state?.snapshot
        resetCreditCount = state?.resetCreditCount ?? 0
        account = state?.account
        planType = state?.planType ?? activeProfile.planType
        errorMessage = state?.errorMessage
        lastUpdated = state?.lastUpdated
    }

    private func reevaluateSwitchRecommendation() {
        let activeProfileID = profileStore.selectedProfileID
        guard let activeSnapshot = profileStates[activeProfileID]?.currentSnapshot,
              activeSnapshot.isExhausted else {
            switchRecommendation = nil
            recommendationPromptKey = nil
            return
        }

        let candidates = profileStore.profiles.compactMap { profile -> AccountSwitchRecommendation? in
            guard profile.id != activeProfileID,
                  profileStore.hasCredential(for: profile.id),
                  let state = profileStates[profile.id],
                  let snapshot = state.currentSnapshot,
                  !snapshot.displayWindows.isEmpty else {
                return nil
            }

            let reset = snapshot.isReady ? nil : snapshot.nextAvailableDate(now: now)
            guard snapshot.isReady || reset != nil else { return nil }

            return AccountSwitchRecommendation(
                profileID: profile.id,
                estimatedReset: reset,
                usableHeadroom: snapshot.usableHeadroom
            )
        }

        let recommendation = AccountSwitchAdvisor.best(from: candidates, now: now)
        if switchRecommendation != recommendation {
            switchRecommendation = recommendation
        }

        guard let recommendation else {
            recommendationPromptKey = nil
            return
        }

        let promptKey = RecommendationPromptKey(
            activeProfileID: activeProfileID,
            recommendedProfileID: recommendation.profileID,
            isReady: recommendation.isReady
        )
        guard promptKey != recommendationPromptKey else { return }

        recommendationPromptKey = promptKey
        if settings.autoOpenRecommendations {
            requestHUDPopover(.accounts)
        }

        if promptKey.isReady, settings.notificationsEnabled {
            let profileName = profileStore.profiles
                .first(where: { $0.id == recommendation.profileID })
                .map(notificationProfileName) ?? L10n.tr("Another account")
            notificationService.send(
                identifier: "recommendation-\(activeProfileID)-\(recommendation.profileID)",
                title: L10n.tr("Codex limit exhausted"),
                body: L10n.tr("\(profileName) is available now. Open the HUD to switch."),
                destination: .accounts
            )
        }
    }

    private func processLimitNotifications(
        profile: AccountProfile,
        previousSnapshot: RateLimitSnapshot?,
        currentSnapshot: RateLimitSnapshot
    ) {
        guard settings.notificationsEnabled else { return }

        let isActiveProfile = profileStore.selectedProfileID == profile.id
        if isActiveProfile, settings.notifyLowLimit {
            for (index, window) in currentSnapshot.displayWindows.enumerated() {
                let duration = window.windowDurationMins.map(String.init) ?? "unknown-\(index)"
                let key = "\(profile.id)-\(duration)"
                let remaining = window.remainingPercent
                if remaining > Double(settings.lowLimitThreshold) {
                    notifiedLowLimitKeys.remove(key)
                } else if remaining >= 0.5, !notifiedLowLimitKeys.contains(key) {
                    notifiedLowLimitKeys.insert(key)
                    notificationService.send(
                        identifier: "low-\(key)-\(Int(window.resetsAt ?? 0))",
                        title: L10n.tr("Codex limit is running low"),
                        body: L10n.tr("\(window.displayTitle) has \(Int(remaining.rounded()))% remaining."),
                        destination: .limits
                    )
                }
            }
        }

        if isActiveProfile,
           settings.notifyLowLimit,
           previousSnapshot?.isExhausted == false,
           currentSnapshot.isExhausted,
           !hasReadyAlternativeAccount(excluding: profile.id) {
            let exhaustedWindows = currentSnapshot.displayWindows
                .filter(\.isExhausted)
                .map(\.displayTitle)
            let limitName = exhaustedWindows.isEmpty
                ? L10n.tr("The active Codex limit")
                : L10n.list(exhaustedWindows)
            let resetToken = currentSnapshot.displayWindows
                .compactMap(\.resetsAt)
                .max() ?? Date().timeIntervalSince1970
            notificationService.send(
                identifier: "exhausted-\(profile.id)-\(Int(resetToken))",
                title: L10n.tr("Codex limit exhausted"),
                body: L10n.tr("\(limitName) is exhausted. Open Accounts to choose what to use next."),
                destination: .accounts
            )
        }

        if settings.notifyOnReset,
           previousSnapshot?.isExhausted == true,
           currentSnapshot.isReady {
            notificationService.send(
                identifier: "reset-\(profile.id)-\(Int(Date().timeIntervalSince1970))",
                title: L10n.tr("Codex limit restored"),
                body: L10n.tr("\(notificationProfileName(profile)) is available again."),
                destination: .accounts
            )
        }
    }

    private func hasReadyAlternativeAccount(excluding activeProfileID: UUID) -> Bool {
        profileStore.profiles.contains { profile in
            guard profile.id != activeProfileID,
                  profileStore.hasCredential(for: profile.id),
                  let state = profileStates[profile.id],
                  let snapshot = state.currentSnapshot,
                  !snapshot.displayWindows.isEmpty else {
                return false
            }
            return snapshot.isReady
        }
    }

    private func notificationProfileName(_ profile: AccountProfile) -> String {
        if profile.displayName != AccountProfile.current.displayName,
           !profile.displayName.hasPrefix("Account ") {
            return profile.displayName
        }
        return settings.displayEmail(profile.email) ?? profile.displayName
    }
}
