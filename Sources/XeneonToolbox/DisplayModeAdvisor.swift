import AppKit
import XeneonTouchCore
import XeneonTouchDriver

/// A wrong Edge mode the user should know about, with what we can do about it.
struct DisplayIssue: Equatable {
    let displayID: CGDirectDisplayID
    let currentLabel: String                    // e.g. "1920 × 1080"
    let recommended: DisplayModeCandidate?      // nil → only the manual path is possible
    let previousModeNumber: Int32?              // for Undo after we switched
}

/// macOS treats 1920×1080 as the Edge's default mode, so a fresh panel comes up
/// scaled and the Toolbox can't fit the strip. Detect that, and switch to the
/// native timing on request — through the same window-server call the Displays
/// pane uses, since the public mode list hides the native mode on some Macs.
@MainActor
enum DisplayModeAdvisor {
    private static let dismissedKey = "display.guide.dismissedMode"

    /// The issue to surface, or nil: no Edge, already native, or already dismissed
    /// for this exact mode (it comes back if the mode changes again).
    static func check(ignoringDismissal: Bool = false) -> DisplayIssue? {
        if ProcessInfo.processInfo.environment["XENEON_RESOLUTION_DEMO"] != nil {
            return DisplayIssue(displayID: 0, currentLabel: "1920 × 1080",
                                recommended: DisplayModeCandidate(number: 28, width: 2560, height: 720, density: 1, flags: 0x3),
                                previousModeNumber: 26)
        }
        // A mirrored HiDPI screen is a deliberate setup; its timing heals on its own.
        guard let edge = EdgeScreen.current(), !edge.isMirroring, !edge.isNativeMode else { return nil }
        if !ignoringDismissal, AppDefaults.shared.string(forKey: dismissedKey) == edge.modeLabel { return nil }
        let modes = CGSDisplayModes.all(for: edge.panelID)
        return DisplayIssue(displayID: edge.panelID, currentLabel: edge.modeLabel,
                            recommended: EdgeModeChooser.best(from: modes),
                            previousModeNumber: CGSDisplayModes.current(for: edge.panelID))
    }

    private static var lastHealAt: Date?
    private static var pendingHeal: DispatchWorkItem?
    private static let healCooldown: TimeInterval = 10

    /// The Edge mirrors a 2560×720 HiDPI screen (the Toolbox's sharp-text screen,
    /// or one from a tool like BetterDisplay), but macOS drives the panel at
    /// 1920×1080 behind the mirror — the strip shows letterboxed. Put the panel
    /// back on its 2560×720 timing each time it drifts (reboot, replug, mirror
    /// re-created). Only the panel's timing changes; the mirror stays untouched.
    static func healMirroredTiming(force: Bool = false) {
        guard let edge = EdgeScreen.current(), edge.isMirroring, !edge.panelTimingNative,
              let native = EdgeModeChooser.best(from: CGSDisplayModes.all(for: edge.panelID)) else {
            failedHeals = 0   // healthy (or nothing to heal): a later drift gets a full set of attempts
            return
        }
        if force { failedHeals = 0 }
        // Each switch fires a screen-parameters change that calls back here; if
        // macOS keeps undoing it, don't fight it in a tight loop — try again once
        // the cooldown is over (a quick replug must still end up healed).
        if !force, let last = lastHealAt, Date().timeIntervalSince(last) < healCooldown {
            scheduleHeal(in: healCooldown - Date().timeIntervalSince(last))
            return
        }
        // macOS keeps refusing or reverting: stop until a forced Fix or a healthy pass.
        guard failedHeals < maxHealAttempts else { return }
        failedHeals += 1
        lastHealAt = Date()
        AppLog.info("display", "Edge mirrors \(edge.modeLabel) HiDPI on a scaled timing — switching panel to mode \(native.number)")
        if !CGSDisplayModes.apply(native.number, to: edge.panelID, option: .forSession) {
            AppLog.error("display", "panel timing switch to \(native.number) failed")
        }
        // A refused or reverted switch may send no notification: check it took.
        scheduleHeal(in: healCooldown)
    }

    private static var failedHeals = 0
    private static let maxHealAttempts = 3

    private static func scheduleHeal(in delay: TimeInterval) {
        guard pendingHeal == nil else { return }
        let work = DispatchWorkItem { pendingHeal = nil; healMirroredTiming() }
        pendingHeal = work
        DispatchQueue.main.asyncAfter(deadline: .now() + max(delay, 0), execute: work)
    }

    static func apply(_ issue: DisplayIssue) -> Bool {
        guard let m = issue.recommended else { return false }
        AppLog.info("display", "switching Edge to mode \(m.number) (\(m.label))")
        let ok = CGSDisplayModes.apply(m.number, to: issue.displayID)
        if !ok { AppLog.error("display", "mode switch to \(m.number) failed") }
        return ok
    }

    static func undo(_ issue: DisplayIssue) -> Bool {
        guard let prev = issue.previousModeNumber else { return false }
        AppLog.info("display", "restoring Edge mode \(prev)")
        return CGSDisplayModes.apply(prev, to: issue.displayID)
    }

    static func dismiss(_ issue: DisplayIssue) {
        AppDefaults.shared.set(issue.currentLabel, forKey: dismissedKey)
    }

    static func openDisplaySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.Displays-Settings.extension") {
            NSWorkspace.shared.open(url)
        }
    }
}
