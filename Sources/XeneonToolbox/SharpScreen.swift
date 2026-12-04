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
    private var warnedForeignMirror = false

    var isActive: Bool { screen != nil }

    /// True while the panel switches into or out of the mirror. Windows on the
    /// panel get thrown onto the main display for a moment then, so the kiosk
    /// stays hidden until this clears (`onSettled` re-places it).
    private(set) var isSettling = false
    var onSettled: () -> Void = {}
    private var settleTimeout: DispatchWorkItem?

    private func beginSettling() {
        settleTimeout?.cancel()
        let timeout = DispatchWorkItem { [weak self] in self?.endSettling() }   // never stay hidden
        settleTimeout = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + 4, execute: timeout)
        isSettling = true
    }

    private func endSettling() {
        settleTimeout?.cancel(); settleTimeout = nil
        guard isSettling else { return }
        isSettling = false
        onSettled()
    }

    /// Bring the setup in line with `enabled` and the panel's presence. Called at
    /// launch, on every screen-parameters change, and when the setting flips;
    /// each step is idempotent, so the changes it causes settle on the next pass.
    func reconcile(enabled: Bool) {
        guard enabled, let panel = EdgeDisplayLocator.onlinePanel() else {
            if screen != nil { tearDown(); return }   // the screen change it causes comes back here
            // Leaving the mirror is done once the panel shows its own picture again.
            let panel = EdgeDisplayLocator.onlinePanel()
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

        if screen == nil {
            let size = CGDisplayScreenSize(panel)
            guard let created = XTVirtualScreen(
                name: "Xeneon Edge (HiDPI)",
                width: UInt32(EdgeModeChooser.nativeWidth), height: UInt32(EdgeModeChooser.nativeHeight),
                sizeInMillimeters: size.width > 0 ? size : CGSize(width: 340, height: 96),
                vendorID: EdgeDisplayLocator.virtualVendorNumber,
                productID: EdgeDisplayLocator.virtualModelNumber) else {
                AppLog.error("display", "sharp text: could not create the virtual screen")
                endSettling()
                return
            }
            screen = created
            beginSettling()
            AppLog.info("display", "sharp text: virtual screen \(created.displayID) created")
            // The new display comes online a beat later; mirror it then.
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.reconcile(enabled: enabled) }
            return
        }

        guard let screen, mirrored != screen.displayID else { endSettling(); return }
        guard onlineDisplays().contains(screen.displayID) else { return }   // not online yet
        // Mirror the panel onto the virtual screen, placed where the panel was so
        // the display arrangement doesn't move.
        let origin = CGDisplayBounds(panel).origin
        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success, let config else { return }
        CGConfigureDisplayOrigin(config, screen.displayID, Int32(origin.x), Int32(origin.y))
        CGConfigureDisplayMirrorOfDisplay(config, panel, screen.displayID)
        let result = CGCompleteDisplayConfiguration(config, .forSession)
        if result == .success {
            AppLog.info("display", "sharp text: the Edge now mirrors virtual screen \(screen.displayID)")
        } else {
            AppLog.error("display", "sharp text: mirroring failed (\(result.rawValue))")
            endSettling()
        }
    }

    /// Remove the virtual screen; macOS drops the mirror and the panel keeps its place.
    func tearDown() {
        guard let screen else { return }
        AppLog.info("display", "sharp text: removing virtual screen \(screen.displayID)")
        if let panel = EdgeDisplayLocator.onlinePanel(), CGDisplayMirrorsDisplay(panel) == screen.displayID { beginSettling() }
        self.screen = nil
    }
}
