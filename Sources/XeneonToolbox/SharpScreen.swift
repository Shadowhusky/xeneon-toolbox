import AppKit
import VirtualScreen
import XeneonTouchCore
import XeneonTouchDriver

/// Sharp text on the Edge without third-party tools. At 2560×720 @1× macOS
/// draws text with no Retina smoothing, and the panel's own 1280×360 @2× mode is
/// listed but refused. So the Toolbox creates a 2560×720-point virtual screen
/// rendered at 5120×1440 and has the panel mirror it: same space, text drawn at
/// 2× and scaled down. The panel's timing is kept native by
/// `DisplayModeAdvisor.healMirroredTiming()`.
///
/// The virtual screen lives only as long as this process: quit or crash and the
/// panel falls back to its normal mode, with nothing to clean up.
@MainActor
final class SharpScreen {
    private var screen: XTVirtualScreen?
    private var enabled = false
    private var warnedForeignMirror = false
    /// Set after a failed setup, so a broken mirror isn't retried in a loop.
    /// Cleared when the setting is turned on again or the panel is replugged.
    private var gaveUp = false
    private var pendingRetry: DispatchWorkItem?

    var isActive: Bool { screen != nil }

    /// True while the panel switches into or out of the mirror. Windows on the
    /// panel get thrown onto the main display for a moment then, so the kiosk
    /// stays hidden; `onSettlingChanged` fires on both edges so the window can be
    /// hidden at the start and re-placed at the end.
    private(set) var isSettling = false
    var onSettlingChanged: () -> Void = {}
    private var settleTimeout: DispatchWorkItem?

    private func beginSettling() {
        guard !isSettling else { return }   // one deadline per transition
        let timeout = DispatchWorkItem { [weak self] in self?.settleTimedOut() }
        settleTimeout = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + 4, execute: timeout)
        isSettling = true
        onSettlingChanged()
    }

    private func endSettling() {
        settleTimeout?.cancel(); settleTimeout = nil
        guard isSettling else { return }
        isSettling = false
        onSettlingChanged()
    }

    /// Never stay hidden. A mirror that still isn't in place by now has failed.
    private func settleTimedOut() {
        settleTimeout = nil
        if let screen, let panel = EdgeDisplayLocator.onlinePanel(), CGDisplayMirrorsDisplay(panel) != screen.displayID {
            fail("the mirror didn't come up")
        }
        endSettling()
    }

    private func fail(_ reason: String) {
        AppLog.error("display", "sharp text: \(reason) — staying on the normal mode")
        gaveUp = true
        tearDown()
    }

    /// Bring the setup in line with the setting and the panel's presence. Called
    /// at launch, on every screen-parameters change, and when the setting flips;
    /// each step is idempotent, so the changes it causes settle on the next pass.
    func reconcile(enabled: Bool) {
        if enabled && !self.enabled { gaveUp = false }   // turning it on is a fresh try
        self.enabled = enabled
        reconcile()
    }

    private func reconcile() {
        pendingRetry?.cancel(); pendingRetry = nil
        let panel = EdgeDisplayLocator.onlinePanel()
        if panel == nil { gaveUp = false }   // a replug is a fresh try

        guard enabled, !gaveUp, let panel else {
            if screen != nil { tearDown(); return }   // the screen change it causes comes back here
            // Leaving the mirror is done once the panel shows its own picture again.
            if panel.map({ CGDisplayMirrorsDisplay($0) == kCGNullDirectDisplay }) ?? true { endSettling() }
            return
        }

        let mirrored = CGDisplayMirrorsDisplay(panel)
        if mirrored != kCGNullDirectDisplay, mirrored != screen?.displayID {
            // Another tool (e.g. BetterDisplay) already mirrors the panel: leave it be.
            if !warnedForeignMirror {
                AppLog.info("display", "sharp text: the Edge already mirrors display \(mirrored) — leaving it")
                warnedForeignMirror = true
            }
            tearDown()
            endSettling()
            return
        }
        warnedForeignMirror = false

        guard let screen else {
            let size = CGDisplayScreenSize(panel)
            guard let created = XTVirtualScreen(
                name: "Xeneon Edge (HiDPI)",
                width: UInt32(EdgeModeChooser.nativeWidth), height: UInt32(EdgeModeChooser.nativeHeight),
                sizeInMillimeters: size.width > 0 ? size : CGSize(width: 340, height: 96),
                vendorID: EdgeDisplayLocator.virtualVendorNumber,
                productID: EdgeDisplayLocator.virtualModelNumber) else {
                AppLog.error("display", "sharp text: could not create the virtual screen")
                gaveUp = true
                endSettling()
                return
            }
            self.screen = created
            beginSettling()
            AppLog.info("display", "sharp text: virtual screen \(created.displayID) created")
            scheduleRetry()   // the new display comes online a beat later; mirror it then
            return
        }

        if mirrored == screen.displayID {
            // Done once the mirror source is really 2× and AppKit can place the kiosk on it.
            if let mode = CGDisplayCopyDisplayMode(screen.displayID), mode.pixelWidth <= mode.width {
                fail("the virtual screen didn't get its HiDPI mode")
                return   // stay hidden until the panel leaves the mirror (next pass)
            } else if EdgeScreen.nsScreen() == nil {
                scheduleRetry()   // AppKit hasn't caught up yet
                return
            }
            endSettling()
            return
        }
        guard onlineDisplays().contains(screen.displayID) else { scheduleRetry(); return }
        beginSettling()
        // Mirror the panel onto the virtual screen, placed where the panel was so
        // the display arrangement doesn't move.
        let origin = CGDisplayBounds(panel).origin
        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success, let config else {
            fail("couldn't start a display configuration")
            return
        }
        guard CGConfigureDisplayOrigin(config, screen.displayID, Int32(origin.x), Int32(origin.y)) == .success,
              CGConfigureDisplayMirrorOfDisplay(config, panel, screen.displayID) == .success else {
            CGCancelDisplayConfiguration(config)
            fail("the mirror request was refused")
            return
        }
        let result = CGCompleteDisplayConfiguration(config, .forSession)
        guard result == .success else {
            fail("mirroring failed (\(result.rawValue))")
            return
        }
        AppLog.info("display", "sharp text: the Edge now mirrors virtual screen \(screen.displayID)")
        // The screen-parameters change confirms it; the settle timeout catches a mirror that never shows up.
    }

    private func scheduleRetry() {
        let work = DispatchWorkItem { [weak self] in self?.reconcile() }
        pendingRetry = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: work)
    }

    /// Remove the virtual screen; macOS drops the mirror and the panel keeps its place.
    func tearDown() {
        pendingRetry?.cancel(); pendingRetry = nil
        guard let screen else { return }
        AppLog.info("display", "sharp text: removing virtual screen \(screen.displayID)")
        if let panel = EdgeDisplayLocator.onlinePanel(), CGDisplayMirrorsDisplay(panel) == screen.displayID { beginSettling() }
        self.screen = nil
    }
}
