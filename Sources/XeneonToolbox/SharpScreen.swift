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
    private var settlePoll: Timer?
    /// The virtual screen being left, while the panel comes back to its own picture.
    private var leavingID: CGDirectDisplayID?
    private static let settleDeadline: TimeInterval = 4

    /// Start a transition (entering or leaving) with its own deadline. The end
    /// is found by polling `transitionDone()`: display notifications can come
    /// before CoreGraphics and AppKit agree, or not at all.
    private func beginSettling() {
        settleTimeout?.cancel()
        let timeout = DispatchWorkItem { [weak self] in self?.settleTimedOut() }
        settleTimeout = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.settleDeadline, execute: timeout)
        guard !isSettling else { return }
        isSettling = true
        let poll = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.checkSettled() }
        }
        RunLoop.main.add(poll, forMode: .common)
        settlePoll = poll
        onSettlingChanged()
    }

    private func endSettling() {
        settleTimeout?.cancel(); settleTimeout = nil
        settlePoll?.invalidate(); settlePoll = nil
        leavingID = nil
        guard isSettling else { return }
        isSettling = false
        onSettlingChanged()
    }

    private func checkSettled() {
        if isSettling, transitionDone() { endSettling() }
    }

    /// Entering: the panel mirrors our screen, that screen is 2560×720 points at
    /// 2× and AppKit has an NSScreen for it. Leaving: the panel no longer mirrors
    /// the old screen and AppKit has a screen to put the kiosk on.
    private func transitionDone() -> Bool {
        guard let panel = EdgeDisplayLocator.onlinePanel() else { return true }   // unplugged: nothing to wait for
        if let screen {
            guard CGDisplayMirrorsDisplay(panel) == screen.displayID,
                  let mode = CGDisplayCopyDisplayMode(screen.displayID),
                  mode.width == EdgeModeChooser.nativeWidth, mode.height == EdgeModeChooser.nativeHeight,
                  mode.pixelWidth == EdgeModeChooser.nativeWidth * 2 else { return false }
            return Self.hasNSScreen(screen.displayID)
        }
        if let leavingID, CGDisplayMirrorsDisplay(panel) == leavingID { return false }
        return EdgeScreen.nsScreen() != nil
    }

    private static func hasNSScreen(_ id: CGDirectDisplayID) -> Bool {
        NSScreen.screens.contains {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID) == id
        }
    }

    /// Never stay hidden. Entering that isn't done by now has failed: drop the
    /// virtual screen, which starts the leaving transition with a fresh deadline.
    /// Leaving that isn't done by now shows the kiosk wherever macOS has the panel.
    private func settleTimedOut() {
        settleTimeout = nil
        if transitionDone() { endSettling(); return }
        if screen != nil { fail("the HiDPI screen wasn't ready in time"); return }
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
            if screen != nil { tearDown(); return }
            checkSettled()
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
            checkSettled()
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
                checkSettled()
                return
            }
            self.screen = created
            beginSettling()
            AppLog.info("display", "sharp text: virtual screen \(created.displayID) created")
            scheduleRetry()   // the new display comes online a beat later; mirror it then
            return
        }

        if mirrored == screen.displayID {
            checkSettled()   // done once the source is really 2× and AppKit sees it (polled until then)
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
        // The poll ends the transition once it's really usable; the deadline catches one that never is.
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
        let mirrored = EdgeDisplayLocator.onlinePanel().map { CGDisplayMirrorsDisplay($0) == screen.displayID } ?? false
        self.screen = nil
        // Leaving gets its own deadline, even when it interrupts an entry.
        if mirrored || isSettling {
            leavingID = screen.displayID
            beginSettling()
        }
    }
}
