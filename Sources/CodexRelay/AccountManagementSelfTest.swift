import Foundation

@MainActor
enum AccountManagementSelfTest {
    static func run() -> [String] {
        var failures: [String] = []
        let fileManager = FileManager.default
        let testRoot = fileManager.temporaryDirectory
            .appendingPathComponent("codex-relay-self-test-\(UUID().uuidString)", isDirectory: true)

        func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
            if !condition() { failures.append(message) }
        }

        let hoverState = HUDPresentationState(style: .edgeStrip)
        for _ in 0..<100 {
            hoverState.setEdgeHover(strip: true, panel: false)
            expect(hoverState.isExpanded, "strip entry did not open immediately")
            hoverState.setEdgeHover(strip: false, panel: true)
            expect(hoverState.isExpanded, "crossing into controls closed the HUD")
            hoverState.setPopoverPresented(true)
            hoverState.setEdgeHover(strip: false, panel: false)
            expect(hoverState.isExpanded, "popover lost its anchor on pointer exit")
            hoverState.setPopoverPresented(false)
            expect(!hoverState.isExpanded, "HUD stayed open after popover dismissal")
            hoverState.setEdgeHover(strip: true, panel: false)
            hoverState.setEdgeHover(strip: false, panel: false)
            expect(!hoverState.isExpanded, "fast strip exit left HUD expanded")
        }

        expect(
            HUDMetrics.expandedBaseWidth(windowCount: 1) < HUDMetrics.baseWidth,
            "single-window HUD was not narrowed"
        )
        expect(
            HUDMetrics.expandedBaseWidth(windowCount: 2) == HUDMetrics.baseWidth,
            "two-window HUD width changed"
        )
        expect(
            HUDMetrics.expandedBaseWidth(windowCount: 1) == 236,
            "single-window HUD sections are not balanced"
        )

        do {
            let primaryVault = testRoot
                .appendingPathComponent("Profiles", isDirectory: true)
                .appendingPathComponent(AccountProfile.current.id.uuidString, isDirectory: true)
            try fileManager.createDirectory(
                at: primaryVault,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            try credentialData(
                accountID: "self-test-primary",
                refreshedAt: "2026-01-01T00:00:00Z",
                refreshToken: "old-refresh"
            ).write(
                to: primaryVault.appendingPathComponent("auth.json"),
                options: .atomic
            )

            let store = AccountProfileStore(storageDirectory: testRoot, fileManager: fileManager)
            store.rename(AccountProfile.current.id, to: "Work")
            expect(store.selectedProfile.displayName == "Work", "primary profile was not renamed")

            let backup = try store.createIsolatedProfile(named: "Backup")
            expect(store.profiles.contains(where: { $0.id == backup.id }), "account was not created")
            try store.remove(backup.id)
            expect(!store.profiles.contains(where: { $0.id == backup.id }), "account was not removed")
            expect(
                !fileManager.fileExists(atPath: backup.codexHomePath ?? ""),
                "removed account vault still exists"
            )

            do {
                try store.remove(AccountProfile.current.id)
                failures.append("primary profile removal was allowed")
            } catch AccountProfileStoreError.cannotRemovePrimary {
                // Expected.
            } catch {
                failures.append("primary profile removal returned the wrong error")
            }

            let active = try store.createIsolatedProfile(named: "Active")
            store.markDesktopProfile(active.id)
            do {
                try store.remove(active.id)
                failures.append("active profile removal was allowed")
            } catch AccountProfileStoreError.cannotRemoveActive {
                // Expected.
            } catch {
                failures.append("active profile removal returned the wrong error")
            }

            let duplicate = try store.createIsolatedProfile(named: "Duplicate")
            let duplicateCredentialURL = URL(
                fileURLWithPath: duplicate.codexHomePath!,
                isDirectory: true
            ).appendingPathComponent("auth.json")
            try credentialData(
                accountID: "self-test-primary",
                refreshedAt: "2026-02-01T00:00:00Z",
                refreshToken: "new-refresh"
            ).write(to: duplicateCredentialURL, options: .atomic)
            _ = store.updateIdentity(
                for: duplicate.id,
                email: "person@example.com",
                planType: "prolite",
                lastUpdated: Date()
            )
            store.select(duplicate.id)
            store.markDesktopProfile(duplicate.id)

            let reconciliation = store.reconcileCredentialIdentity(for: duplicate.id)
            expect(
                reconciliation.canonicalProfileID == AccountProfile.current.id,
                "duplicate account did not merge into primary profile"
            )
            expect(
                reconciliation.removedProfileIDs == [duplicate.id],
                "duplicate reconciliation reported the wrong removed profile"
            )
            expect(
                !store.profiles.contains(where: { $0.id == duplicate.id }),
                "duplicate account remained in the profile list"
            )
            expect(
                store.selectedProfileID == AccountProfile.current.id,
                "selected duplicate was not remapped to primary"
            )
            expect(
                store.desktopProfileID == AccountProfile.current.id,
                "desktop duplicate was not remapped to primary"
            )
            let mergedCredential = try Data(
                contentsOf: store.credentialURL(for: AccountProfile.current.id)!
            )
            expect(
                String(decoding: mergedCredential, as: UTF8.self).contains("new-refresh"),
                "newest credential did not survive duplicate merge"
            )
            expect(
                store.selectedProfile.planType == "prolite",
                "newest account metadata did not survive duplicate merge"
            )

            try store.signOut(AccountProfile.current.id)
            expect(
                !store.hasCredential(for: AccountProfile.current.id),
                "sign out left the account credential in its vault"
            )
            expect(
                store.profiles.contains(where: { $0.id == AccountProfile.current.id }),
                "sign out removed the profile itself"
            )
            expect(store.desktopProfileID == nil, "sign out kept a desktop account marker")
        } catch {
            failures.append("account management self-test failed: \(error.localizedDescription)")
        }

        try? fileManager.removeItem(at: testRoot)

        let suiteName = "local.codex.limit-hud.self-test.\(UUID().uuidString)"
        if let defaults = UserDefaults(suiteName: suiteName) {
            let settings = AppSettings(defaults: defaults)
            expect(settings.hudStyle == .edgeStrip, "Edge Strip should be enabled by default")
            expect(
                settings.hudPlacement == .rightEdge,
                "the default Edge Strip should use right-edge placement"
            )
            settings.setHUDStyle(.expanded)
            settings.setHUDPlacement(.free)
            settings.saveDetachedHUDOrigin(CGPoint(x: 120, y: 80))
            settings.saveEdgeHUDCenterY(440)
            settings.maskEmails = true
            expect(
                settings.displayEmail("person@example.com") == "p•••@example.com",
                "email masking is wrong"
            )
            expect(
                AppSettings(defaults: defaults).hudStyle == .expanded,
                "HUD layout preference was not persisted"
            )
            let restoredSettings = AppSettings(defaults: defaults)
            expect(
                restoredSettings.hudPlacement == .free,
                "HUD attachment preference was not persisted"
            )
            expect(
                restoredSettings.detachedHUDOrigin == CGPoint(x: 120, y: 80),
                "detached HUD position was not persisted"
            )
            expect(
                restoredSettings.edgeHUDCenterY == 440,
                "right-edge HUD position was not persisted"
            )

            restoredSettings.setHUDStyle(.edgeStrip)
            expect(
                restoredSettings.hudPlacement == .rightEdge,
                "Edge Strip should force right-edge placement"
            )
            restoredSettings.setHUDStyle(.compact)
            expect(
                restoredSettings.hudPlacement == .dock,
                "leaving Edge Strip should place Compact beside the Dock"
            )
            restoredSettings.setHUDPlacement(.rightEdge)
            restoredSettings.setHUDStyle(.edgeStrip)
            let reloadedEdgeSettings = AppSettings(defaults: defaults)
            reloadedEdgeSettings.setHUDStyle(.expanded)
            expect(
                reloadedEdgeSettings.hudPlacement == .dock,
                "Expanded inherited the strip placement after restart"
            )
            expect(
                reloadedEdgeSettings.edgeHUDCenterY == 440,
                "switching to Dock discarded the strip's vertical position"
            )
            defaults.removePersistentDomain(forName: suiteName)
        } else {
            failures.append("settings self-test suite could not be created")
        }

        expect(CodexPlan.displayName("prolite") == "PRO ×5", "Pro 5x tier is missing")
        expect(CodexPlan.displayName("pro") == "PRO ×20", "Pro 20x tier is missing")
        expect(CodexPlan.displayName(" Pro_Lite ") == "PRO ×5", "Pro Lite normalization failed")
        expect(CodexPlan.displayName(nil) == nil, "missing plan must remain unknown")
        expect(CodexPlan.displayName("future") == "FUTURE", "unknown plan must not invent a multiplier")
        expect(CodexPlan.displayName("plus") == "PLUS", "plus plan label is wrong")
        expect(AccountAvailability.classify(CodexClientError.signedOut) == .signedOut, "logout not detected")
        expect(AccountAvailability.classify(CodexClientError.server("refresh_token_reused")) == .sessionExpired, "revoked session not detected")
        expect(AccountAvailability.classify(CodexClientError.server("Not logged in")) == .signedOut, "server logout not detected")
        expect(AccountAvailability.classify(CodexClientError.timedOut) == .unavailable, "timeout must not sign out")
        expect(AccountAvailability.classify(CodexClientError.server("429 rate limit exceeded")) == .unavailable, "rate limit must not sign out")
        expect(AccountAvailability.classify(CodexClientError.server("403 forbidden")) == .unavailable, "403 alone does not establish expired authorization")
        var failedState = ProfileLimitState(resetCreditCount: 2, lastUpdated: Date())
        failedState.recordFailure(CodexClientError.server("refresh_token_expired"))
        expect(failedState.snapshot == nil && failedState.resetCreditCount == 0 && failedState.lastUpdated == nil, "failed refresh retained current-looking data")
        expect(failedState.availability?.requiresSignIn == true, "expired account needs sign-in")
        expect(ProfileLimitState().availability == nil, "fresh success must clear failure status")

        expect(!AccountAvailability.codexNotFound.requiresSignIn, "missing executable must not require login")
        expect(AccountAvailability.classify(CodexClientError.executableNotFound) == .codexNotFound, "missing executable status lost")
        let executablePaths = CodexExecutableLocator.candidates(environment: [:], userHome: "/test")
        for path in executablePaths {
            let resolved = try? CodexExecutableLocator.locate(environment: [:], userHome: "/test", isExecutable: { $0 == path })
            expect(resolved?.path == path, "executable fallback failed: \(path)")
        }
        let custom = try? CodexExecutableLocator.locate(environment: ["CODEX_BINARY_PATH": "/custom/codex"], userHome: "/test", isExecutable: { _ in true })
        expect(custom?.path == "/custom/codex", "explicit executable override lost priority")
        let missing = try? CodexExecutableLocator.locate(environment: [:], userHome: "/test", isExecutable: { _ in false })
        expect(missing == nil, "missing executable resolved unexpectedly")
        return failures
    }

    private static func credentialData(
        accountID: String,
        refreshedAt: String,
        refreshToken: String
    ) throws -> Data {
        try JSONSerialization.data(withJSONObject: [
            "auth_mode": "chatgpt",
            "last_refresh": refreshedAt,
            "tokens": [
                "account_id": accountID,
                "access_token": "self-test-access",
                "id_token": "self-test-id",
                "refresh_token": refreshToken
            ]
        ], options: [.sortedKeys])
    }
}
