import SwiftUI
import Combine
import XeneonTouchDriver
import XeneonTouchCore
import ToolboxKit

enum DisplayMode { case full, minimal, sleep }

enum AppRoute: String, CaseIterable, Identifiable {
    case dashboard, deck, surfaces, clock, tasks, web, chat
    var id: String { rawValue }
    var title: String {
        switch self {
        case .dashboard: return "Dashboard"
        case .deck: return "Deck"
        case .surfaces: return "Surfaces"
        case .clock: return "Clock"
        case .tasks: return "Tasks"
        case .web: return "Web"
        case .chat: return "Assistant"
        }
    }
    var icon: String {
        switch self {
        case .dashboard: return "gauge.with.dots.needle.67percent"
        case .deck: return "square.grid.3x3.fill"
        case .surfaces: return "slider.horizontal.3"
        case .clock: return "clock.fill"
        case .tasks: return "checklist"
        case .web: return "globe"
        case .chat: return "sparkles"
        }
    }
    /// Per-destination accent so the active app lights up in its own hue.
    var accent: Color {
        switch self {
        case .dashboard: return Theme.accent
        case .deck: return Theme.battery
        case .surfaces: return Theme.ice
        case .clock: return Theme.time
        case .tasks: return Theme.netUp
        case .web: return Theme.disk
        case .chat: return Theme.memory
        }
    }

    /// Routes shown as nav tabs and reachable by side-swipe. The browser (`.web`) is
    /// no longer its own tab — it's opened by tapping a website tile on the Deck — so
    /// it's excluded here, which also gives the remaining tabs more room.
    /// Surfaces stays off the rail until its surfaces are built (XENEON_SURFACE still opens it).
    static var tabs: [AppRoute] { allCases.filter { $0 != .web && $0 != .surfaces } }
}

/// Owns the embedded touch driver, the metrics engine, and app navigation.
/// Touch works while the app runs; toggling it is just start/stop — no system
/// changes.
@MainActor
final class ToolboxModel: ObservableObject {
    let metrics = SystemMetrics()
    let weather = WeatherService()
    let todos = TodoStore()
    let worldClocks = WorldClockStore()
    let webApps = WebAppStore()
    let media = MediaController()
    let dashboardLayout = DashboardLayout()
    let deck = DeckStore()
    let calendar = CalendarService()
    let systemToggles = SystemToggles()
    let audioOutput = AudioOutput()
    let keepAwake = KeepAwake()
    let focusTimer = FocusTimer()
    let bluetooth = BluetoothDevices()
    let runningApps = RunningAppsMonitor()
    let clipboard = ClipboardStore()
    let dashboardCommands = DashboardCommands()
    let canControlBacklight = Backlight.isAvailable
    @Published var brightness: Int = 90          // Edge backlight 0–100 (DDC)
    private var preDimBrightness = 90             // restored when waking from sleep
    lazy var agent = AgentController(config: ChatConfig.loadSaved() ?? ChatConfig.presets[0].config, app: self)
    lazy var remote = RemoteServer(model: self)
    lazy var web = WebController()   // persists the Web tab's page/history across tab switches
    lazy var updater = UpdateChecker()
    private let launchedAt = Date()
    @Published var remoteEnabled = (AppDefaults.shared.object(forKey: "remote.enabled") as? Bool) ?? true
    /// How the page change should animate: swipes slide directionally (the page
    /// follows the finger); tab taps and programmatic jumps cross-fade with a
    /// gentle settle — a slide there reads as a phantom swipe.
    enum PageTransition { case slideForward, slideBackward, fade }
    @Published var route: AppRoute = .dashboard {
        didSet {
            guard oldValue != route else { return }
            if let d = swipeDirection {
                pageTransition = d > 0 ? .slideForward : .slideBackward
                swipeDirection = nil
            } else {
                pageTransition = .fade
            }
            updateMetricsCadence()
        }
    }

    /// Fast telemetry only while the dashboard is actually on screen.
    private func updateMetricsCadence() {
        metrics.setCadence(displayMode == .full && route == .dashboard ? .fast : .slow)
    }
    private(set) var pageTransition: PageTransition = .fade   // read in the same render pass
    private var swipeDirection: Int?
    @Published var displayMode: DisplayMode = .minimal   // ambient default; tap to wake to full
    @Published var fullscreen = false {                  // hide the nav rail; page fills the panel
        didSet {
            if fullscreen, !oldValue, !fsTutorialSeen { showFsTutorial = true }
        }
    }
    @Published var showFsTutorial = false                // first-run fullscreen gesture coach marks
    private var fsTutorialSeen = AppDefaults.shared.bool(forKey: "tutorial.fullscreen.seen")

    func dismissFsTutorial() {
        showFsTutorial = false
        fsTutorialSeen = true
        AppDefaults.shared.set(true, forKey: "tutorial.fullscreen.seen")
    }
    /// Touch-rate values (shade pull, control-centre pull, long-press) live apart
    /// so only the overlays drawing them re-render — not the whole panel.
    let gestures = PanelGestures()
    @Published var pendingWebURL: String?                // a URL the Web tab should open (agent/remote)
    @Published var showNowPlaying = (AppDefaults.shared.object(forKey: "ui.showNowPlaying") as? Bool) ?? true {
        didSet { AppDefaults.shared.set(showNowPlaying, forKey: "ui.showNowPlaying") }
    }
    @Published var showSettings = false
    @Published var showRailMenu = false         // the rail's "⋯" menu
    @Published var showAgenda = false           // today's calendar schedule overlay
    @Published var showNowPlayingFull = false   // full-screen media view
    @Published var showBoost = false            // quit heavy apps you're not using
    @Published var edgeSlidersEnabled = (AppDefaults.shared.object(forKey: "ui.edgeSliders") as? Bool) ?? true {
        didSet { AppDefaults.shared.set(edgeSlidersEnabled, forKey: "ui.edgeSliders") }
    }
    @Published var surface: Surface?            // the open surface on the Surfaces page (nil = the grid)
    let rawTouch = RawTouchHub()
    let boost = BoostScanner()
    @Published var crashPrompt: CrashReport?   // last session's crash — offer to report it
    var exportMode = false   // static input bar etc. for off-screen mockup renders

    /// Whether the kiosk has a panel to live on; false shows the connect screen.
    @Published var edgePresent = true
    /// A scaled Edge mode the user should fix (nil = native or dismissed).
    @Published var displayIssue: DisplayIssue?
    @Published var displayFixAppliedAt: Date?
    @Published var displayFixFailed = false

    /// Re-check the Edge's mode (launch, every screen-parameters change). While
    /// an Undo window is open the issue stays visible even though the mode is now
    /// native, so the user can still back out.
    func refreshDisplayIssue() {
        DisplayModeAdvisor.healMirroredTiming()
        // A mirrored panel has no banner; drop a pending Undo too, so it can't
        // put back a mode from before the mirror.
        if EdgeScreen.current()?.isMirroring == true {
            displayFixAppliedAt = nil
            displayIssue = nil
            return
        }
        if let fresh = DisplayModeAdvisor.check() {
            if displayFixAppliedAt == nil { displayFixFailed = false }
            displayIssue = fresh
        } else if displayFixAppliedAt == nil {
            displayIssue = nil
        }
    }

    func applyDisplayFix() {
        guard let issue = displayIssue else { return }
        if DisplayModeAdvisor.apply(issue) { displayFixAppliedAt = Date(); displayFixFailed = false }
        else { displayFixFailed = true }
    }

    func undoDisplayFix() {
        if let issue = displayIssue { _ = DisplayModeAdvisor.undo(issue) }
        displayFixAppliedAt = nil
    }

    func keepDisplayFix() {
        displayFixAppliedAt = nil
        displayIssue = nil
    }

    func dismissDisplayIssue() {
        if let issue = displayIssue { DisplayModeAdvisor.dismiss(issue) }
        displayIssue = nil
    }

    func sendCrashReport() {
        guard let report = crashPrompt else { return }
        if let url = CrashReporter.githubIssueURL(for: report) { NSWorkspace.shared.open(url) }
        CrashReporter.markHandled(report)
        crashPrompt = nil
    }

    func dismissCrashReport() {
        guard let report = crashPrompt else { return }
        CrashReporter.markHandled(report)
        crashPrompt = nil
    }
    /// Sharp text: the Edge mirrors a 2560×720 @2× virtual screen (see SharpScreen).
    let sharpScreen = SharpScreen()
    @Published var sharpText = AppDefaults.shared.bool(forKey: "display.sharpText") {
        didSet {
            AppDefaults.shared.set(sharpText, forKey: "display.sharpText")
            reconcileSharpScreen()
        }
    }

    func reconcileSharpScreen() {
        sharpScreen.reconcile(enabled: sharpText && !exportMode)
    }

    /// Collapsed into the floating badge: the kiosk is ordered out so other apps
    /// can use the Edge; tapping the badge restores it.
    @Published var hiddenToBadge = false

    func hideToBadge() {
        AppLog.info("ui", "hidden to floating badge")
        hiddenToBadge = true
    }

    func restoreFromBadge() {
        AppLog.info("ui", "restored from floating badge")
        hiddenToBadge = false
    }

    @Published var touchOn = false
    @Published var edgeDetected = false
    @Published var touchSeized = false          // exclusive hold; false = macOS also acts as trackpad
    private var seizeRetries = 0                 // fast seize attempts so far (policy backs off after a few)
    private var ticksSinceRetry = 0              // watchdog ticks since the last seize attempt
    @Published var lastTouchInputAt: Date?       // liveness for the Settings diagnostics row

    // Touch calibration — flips persist and rebuild the driver when changed.
    @Published var flipX = AppDefaults.shared.bool(forKey: "touch.flipX") { didSet { applyCalibration() } }
    @Published var flipY = AppDefaults.shared.bool(forKey: "touch.flipY") { didSet { applyCalibration() } }
    @Published var swapXY = AppDefaults.shared.bool(forKey: "touch.swapXY") { didSet { applyCalibration() } }

    /// Sleep stops monitoring (saves battery, avoids burn-in); minimal keeps
    /// light stats; full is the normal UI.
    func setDisplay(_ mode: DisplayMode) {
        let wasSleep = (displayMode == .sleep)
        if mode == .sleep {
            metrics.stop(); weather.stop(); media.stop(); clipboard.stop()
            dimBacklightForSleep()              // LCD: actually cut the backlight to save power
        } else {
            metrics.start(); weather.start(); media.start(); clipboard.start()
            if wasSleep { restoreBacklight() }
        }
        if mode != .full { fullscreen = false }   // don't wake straight back into immersive mode
        displayMode = mode
        updateMetricsCadence()
    }

    /// Move the screen to sleep with the backlight off (the real power-saving "off").
    func turnScreenOff() { setDisplay(.sleep) }

    /// Run a deck tile: launch an app, open a URL in the default browser, control
    /// media, or fire an in-app system action.
    func runDeck(_ action: DeckAction) {
        AppLog.info("deck", "run \(action.kind.rawValue): \(action.label)")
        switch action.kind {
        case .app:
            // Open on the tile's pinned display if it set one and that display is
            // connected; otherwise on the main monitor. A tile pinned to the Edge
            // hands the screen over (panel → badge) and opens the app in its
            // place. Long-press the tile to pick or change its display.
            if let name = action.preferredDisplay,
               let d = WindowMover.displays().first(where: { $0.name == name }) {
                if d.isEdge { hideToBadge() }
                WindowMover.open(appPath: action.target, on: d)
            } else {
                WindowMover.openOffEdge(appPath: action.target)
            }
        case .url:
            openWeb(action.target)   // open in the in-app browser (merged with the old saved-sites)
        case .media:
            switch DeckMediaAction(rawValue: action.target) {
            case .playPause: media.togglePlayPause()
            case .next: media.next()
            case .previous: media.previous()
            case nil: break
            }
        case .system:
            runSystemAction(DeckSystemAction(rawValue: action.target))
        case .command:
            shell("/bin/sh", ["-c", action.target])
        case .webhook:
            var s = action.target
            if !s.contains("://") { s = "https://" + s }
            guard let u = URL(string: s) else { return }
            var req = URLRequest(url: u)
            req.httpMethod = action.httpMethod ?? "GET"
            if let body = action.httpBody, !body.isEmpty {
                req.httpBody = body.data(using: .utf8)
                req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            }
            URLSession.shared.dataTask(with: req).resume()
        case .keystroke:
            guard let code = action.keyCode else { return }
            KeyCombo.post(keyCode: CGKeyCode(code), modifiers: action.modifiers ?? 0)
        case .multi:
            // Run the sequence with a beat between steps so each lands (apps
            // need a moment to activate before hotkeys/media hit them).
            let steps = (action.steps ?? []).filter { $0.kind != .multi }
            Task { @MainActor in
                for step in steps {
                    runDeck(step)
                    try? await Task.sleep(nanoseconds: 350_000_000)
                }
            }
        }
    }

    private func runSystemAction(_ action: DeckSystemAction?) {
        switch action {
        case .minimal: setDisplay(.minimal)
        case .sleepDisplay: shell("/usr/bin/pmset", ["displaysleepnow"])
        case .missionControl: NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Applications/Mission Control.app"))
        case .launchpad: shell("/usr/bin/open", ["-a", "Launchpad"])
        case .screenshot: shell("/usr/sbin/screencapture", ["-i", "-c"])   // interactive → clipboard
        case .lockScreen:
            shell("/usr/bin/osascript", ["-e", "tell application \"System Events\" to keystroke \"q\" using {control down, command down}"])
        case .emptyTrash:
            shell("/usr/bin/osascript", ["-e", "tell application \"Finder\" to empty trash"])
        case .screensaver:
            shell("/usr/bin/open", ["-a", "/System/Library/CoreServices/ScreenSaverEngine.app"])
        case .darkMode:
            let isDark = (CFPreferencesCopyValue("AppleInterfaceStyle" as CFString, kCFPreferencesAnyApplication,
                                                 kCFPreferencesCurrentUser, kCFPreferencesAnyHost) as? String) == "Dark"
            systemToggles.setDarkMode(!isDark)
        case .keepAwake:
            keepAwake.toggle()
        case .boost:
            showBoost = true
        case nil: break
        }
    }

    private func shell(_ launchPath: String, _ args: [String]) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: launchPath)
        p.arguments = args
        try? p.run()
    }

    func applyBrightness(_ value: Int) {
        let v = max(0, min(100, value))
        brightness = v
        preDimBrightness = v
        guard canControlBacklight else { return }
        DispatchQueue.global(qos: .utility).async { Backlight.setBrightness(v) }
    }

    private func dimBacklightForSleep() {
        guard canControlBacklight else { return }
        let keep = brightness
        DispatchQueue.global(qos: .utility).async {
            let cur = Backlight.getBrightness() ?? keep
            DispatchQueue.main.async { self.preDimBrightness = cur }
            Backlight.setBrightness(0)
        }
    }

    private func restoreBacklight() {
        guard canControlBacklight else { return }
        let target = preDimBrightness > 0 ? preDimBrightness : 90
        DispatchQueue.global(qos: .utility).async { Backlight.setBrightness(target) }
    }

    /// Don't leave the panel dark if the app quits while asleep.
    func restoreBacklightOnQuit() {
        guard canControlBacklight, displayMode == .sleep else { return }
        Backlight.setBrightness(preDimBrightness > 0 ? preDimBrightness : 90)
    }

    private lazy var touch: TouchService = makeTouch()
    private let cursor = CursorController()
    private var retryTimer: Timer?
    private var healthTimer: Timer?
    private var wakeObservers: [NSObjectProtocol] = []

    /// Locking the Mac silently invalidates the HID seize: after unlock the
    /// manager is open but dead and touch sits in "Searching" forever. The app
    /// never activates (by design), so the old did-become-active reacquire can't
    /// save it — listen for unlock/wake directly, and back it with a watchdog
    /// that reacquires whenever touch stays wanted-but-missing.
    private func startTouchRecovery() {
        guard wakeObservers.isEmpty else { return }
        let unlockName = Notification.Name("com.apple.screenIsUnlocked")
        wakeObservers.append(DistributedNotificationCenter.default().addObserver(
            forName: unlockName, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                AppLog.info("touch", "screen unlocked — reacquiring digitizer")
                self?.reacquireSoon()
            }
        })
        wakeObservers.append(NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                AppLog.info("touch", "displays woke — reacquiring digitizer")
                self?.reacquireSoon()
            }
        })
        // Full system wake — fires even when the display-wake notification doesn't
        // (USB re-enumerates on system wake, which is when the digitizer drops).
        wakeObservers.append(NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                AppLog.info("touch", "system woke — reacquiring digitizer")
                self?.reacquireSoon()
            }
        })
        let t = Timer(timeInterval: 6, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                let seen = self.touch.lastReportAt
                if seen != self.lastTouchInputAt { self.lastTouchInputAt = seen }
                if self.edgeDetected && self.touch.isSeized {
                    self.seizeRetries = 0
                    // A healthy driver still needs the panel's current rect — the
                    // arrangement can change without any HID event.
                    self.touch.refreshDisplay()
                }
                self.ticksSinceRetry += 1
                // Decision order lives in the tested policy — presence before the
                // seize flag, which goes stale-true when the device vanishes (the
                // "touch dead until wake, mouse fine" bug).
                guard TouchRecoveryPolicy.shouldReacquire(
                    touchOn: self.touchOn, deviceDetected: self.edgeDetected,
                    displayPresent: Self.edgeDisplayActive(),
                    seized: self.touch.isSeized, seizeRetries: self.seizeRetries,
                    ticksSinceRetry: self.ticksSinceRetry) else { return }
                AppLog.info("touch", self.edgeDetected
                    ? "watchdog: present but not seized — retrying exclusive seize"
                    : "watchdog: digitizer missing — reacquiring")
                self.ticksSinceRetry = 0
                self.reacquireTouch()
            }
        }
        t.tolerance = 3
        RunLoop.main.add(t, forMode: .common)
        healthTimer = t
    }

    /// Give USB a beat to settle after wake before reopening the device.
    /// Coalesced: wake/unlock/display-change often fire together, and stacked
    /// reacquires would needlessly bounce a just-recovered connection.
    private var pendingReacquire: DispatchWorkItem?
    func reacquireSoon() {
        seizeRetries = 0   // a wake/replug is a fresh chance — restore the retry budget
        pendingReacquire?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.pendingReacquire = nil
            self?.forceReacquire(reason: "wake / display event")
        }
        pendingReacquire = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2, execute: work)
    }

    /// Rebuild the driver even when its flags look healthy. Every "touch is dead
    /// until I re-toggle it" report was cured by exactly this rebuild, and the
    /// events that call it (system wake, unlock, the Edge (re)appearing) are rare
    /// moments when nobody is mid-touch — so skipping it to save ~100 ms was the
    /// wrong trade.
    func forceReacquire(reason: String) {
        guard touchOn else { return }
        AppLog.info("touch", "rebuilding driver (\(reason))")
        touch.stop()
        edgeDetected = false
        attemptAcquire()
    }

    /// Push the panel's current global rect into the driver (display arrangement
    /// or mode changed) without a rebuild.
    func refreshTouchDisplay() { touch.refreshDisplay(); rawTouch.refresh() }

    /// Raw-touch canvases only get fingers while nothing is drawn over them.
    private func wireRawTouch() {
        rawTouch.origin = { Self.edgeOrigin() }
        rawTouch.apply = { [weak self] regions in self?.touch.setRawRegions(regions) }
        let gate = { [weak self] in
            guard let self else { return }
            rawTouch.enabled = displayMode == .full && route == .surfaces && !hiddenToBadge
                && !(showSettings || showRailMenu || showAgenda || showNowPlayingFull || showBoost || showFsTutorial)
                && crashPrompt == nil && displayIssue == nil && gestures.controlExt == 0 && gestures.pullFrac == nil
        }
        objectWillChange.receive(on: RunLoop.main).sink { _ in gate() }.store(in: &rawTouchGate)
        gestures.objectWillChange.receive(on: RunLoop.main).sink { _ in gate() }.store(in: &rawTouchGate)
        gate()
    }
    private var rawTouchGate = Set<AnyCancellable>()

    /// The one-tap equivalent of toggling touch off and on.
    func restartTouch() {
        AppLog.info("touch", "manual restart")
        stopTouch()
        startTouch()
    }

    private func makeTouch() -> TouchService {
        let t = TouchService(config: TouchServiceConfig(flipX: flipX, flipY: flipY, swapXY: swapXY, preferSeize: true))
        t.onPresenceChanged = { [weak self] present in Task { @MainActor in
            if self?.edgeDetected != present { AppLog.info("touch", present ? "digitizer connected" : "digitizer lost") }
            self?.edgeDetected = present
        } }
        // Per-device seize truth, refreshed on every (re)connect — the log line
        // that diagnoses "touch reverted to a trackpad" definitively.
        t.onSeizeState = { [weak self] s in Task { @MainActor in
            guard let self else { return }
            if let s {
                AppLog.info("touch", "device seize on connect: \(s ? "OK (exclusive)" : "FAILED — macOS may co-drive as trackpad; watchdog will retry")")
                self.touchSeized = s
                if s { self.seizeRetries = 0 }
            }
        } }
        t.onShadePull = { [weak self] frac, phase in Task { @MainActor in self?.handleShadePull(frac, phase) } }
        t.onControlPull = { [weak self] frac, phase in Task { @MainActor in self?.handleControlPull(frac, phase) } }
        t.onBottomPull = { [weak self] frac, phase in Task { @MainActor in self?.handleBottomPull(frac, phase) } }
        t.onSwipeApp = { [weak self] next in Task { @MainActor in self?.handleSwipeApp(next) } }
        t.onLongPress = { [weak self] p in Task { @MainActor in self?.handleLongPress((x: p.x, y: p.y)) } }
        t.onRawTouches = { [weak self] touches in Task { @MainActor in self?.rawTouch.ingest(touches) } }
        t.onEdgeSlide = { [weak self] side, travel, phase in Task { @MainActor in self?.handleEdgeSlide(side, travel, phase) } }
        t.sideSwipeEnabled = true   // side swipes work in the full UI too (auto-enter fullscreen)
        return t
    }

    // MARK: Edge sliders — volume along the bottom edge, the Edge's brightness along the top

    private var edgeSlideStart: Double?
    private var edgeSlideApplied = Date.distantPast
    private var edgeLevelHide: DispatchWorkItem?

    private func handleEdgeSlide(_ side: EdgeSide, _ travel: Double, _ phase: EdgePhase) {
        guard edgeSlidersEnabled, !hiddenToBadge else { return }
        let kind: PanelGestures.EdgeLevel.Kind = side == .bottom ? .volume : .brightness
        if kind == .brightness && !canControlBacklight { return }
        switch phase {
        case .began:
            edgeLevelHide?.cancel()
            edgeSlideStart = nil
            if kind == .brightness {
                edgeSlideStart = Double(brightness) / 100
                gestures.edgeLevel = .init(kind: kind, value: Double(brightness) / 100)
            } else {
                DispatchQueue.global(qos: .userInitiated).async {
                    let level = SystemVolume.level()
                    DispatchQueue.main.async { [weak self] in
                        guard let self, let level else { return }
                        edgeSlideStart = Double(level) / 100
                        gestures.edgeLevel = .init(kind: kind, value: Double(level) / 100)
                    }
                }
            }
        case .changed, .ended:
            guard let start = edgeSlideStart else { return }
            let value = EdgeSlide.value(start: start, travel: travel)
            gestures.edgeLevel = .init(kind: kind, value: value)
            // Both setters are slow (AppleScript, DDC): a few times a second while sliding, always on release.
            if phase == .ended || Date().timeIntervalSince(edgeSlideApplied) > (kind == .volume ? 0.08 : 0.25) {
                edgeSlideApplied = Date()
                let percent = Int((value * 100).rounded())
                if kind == .volume { DispatchQueue.global(qos: .userInitiated).async { SystemVolume.set(percent) } }
                else { applyBrightness(percent) }
            }
            if phase == .ended {
                edgeSlideStart = nil
                let hide = DispatchWorkItem { [weak self] in self?.gestures.edgeLevel = nil }
                edgeLevelHide = hide
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.9, execute: hide)
            }
        }
    }

    /// Swipe in from a side edge to flip to the previous/next app. From the
    /// normal full UI this also enters fullscreen — the swipe reads as "give me
    /// the immersive app view", matching the fullscreen gesture language.
    private func handleSwipeApp(_ next: Bool) {
        guard !hiddenToBadge, displayMode == .full else { return }
        let all = AppRoute.tabs
        guard let i = all.firstIndex(of: route) else { return }
        let j = next ? (i + 1) % all.count : (i - 1 + all.count) % all.count
        swipeDirection = next ? 1 : -1   // page follows the finger, even on wrap-around
        withAnimation(.easeInOut(duration: 0.28)) {
            if !fullscreen { fullscreen = true }
            route = all[j]
        }
    }

    private var dismissing = false
    private var closingControl = false
    private func controlExtent(_ frac: Double) -> Double { min(1, frac / 0.68) }

    /// Pull down from the top edge (in full) to drag the minimal screen into view —
    /// its bottom tracks the finger. Release past the threshold drops to it.
    private func handleShadePull(_ fraction: Double, _ phase: EdgePhase) {
        guard !hiddenToBadge, displayMode == .full, !dismissing else { return }
        switch phase {
        case .began, .changed: gestures.pullFrac = fraction
        case .ended: commit(to: fraction > 0.32 ? .minimal : .full, settle: fraction > 0.32 ? 1 : 0)
        }
    }

    /// Pull down from the top-right edge to bring the control centre down; release
    /// past the threshold latches it open, otherwise it retracts.
    private func handleControlPull(_ fraction: Double, _ phase: EdgePhase) {
        guard !hiddenToBadge, displayMode != .sleep else { return }
        switch phase {
        case .began, .changed: gestures.controlExt = controlExtent(fraction)
        case .ended: withAnimation(.spring(response: 0.32, dampingFraction: 0.85)) { gestures.controlExt = fraction > 0.3 ? 1 : 0 }
        }
    }

    func closeControlCenter() {
        withAnimation(.spring(response: 0.32, dampingFraction: 0.85)) { gestures.controlExt = 0 }
    }

    /// Pull up from the bottom edge. Closes the control centre if it's open; else in
    /// minimal it drags the minimal screen up to the full UI; in fullscreen it exits.
    private func handleBottomPull(_ fraction: Double, _ phase: EdgePhase) {
        guard !hiddenToBadge else { return }   // gestures belong to the app on the Edge
        switch phase {
        case .began:
            if gestures.controlExt > 0.5 {
                closingControl = true
                gestures.controlExt = controlExtent(fraction)
            } else if displayMode == .minimal {
                dismissing = true
                var t = Transaction(); t.disablesAnimations = true
                withTransaction(t) { setDisplay(.full) }
                gestures.pullFrac = fraction
            }
        case .changed:
            if closingControl { gestures.controlExt = controlExtent(fraction) }
            else if dismissing { gestures.pullFrac = fraction }
        case .ended:
            if closingControl {
                closingControl = false
                withAnimation(.spring(response: 0.32, dampingFraction: 0.85)) { gestures.controlExt = fraction < 0.45 ? 0 : 1 }
            } else if dismissing {
                dismissing = false
                commit(to: fraction < 0.6 ? .full : .minimal, settle: fraction < 0.6 ? 0 : 1)
            } else if fullscreen, fraction < 0.62 {
                withAnimation(.easeInOut(duration: 0.3)) { fullscreen = false }
            }
        }
    }

    /// Settle the pull to its end, then switch display mode with animation off and
    /// clear the overlay in the same step — the destination is already shown when
    /// the overlay goes, so neither screen flashes.
    private func commit(to mode: DisplayMode, settle: Double) {
        withAnimation(.easeOut(duration: 0.16)) { gestures.pullFrac = settle } completion: {
            var t = Transaction(); t.disablesAnimations = true
            withTransaction(t) {
                self.setDisplay(mode)
                self.gestures.pullFrac = nil
            }
        }
    }

    private func applyCalibration() {
        AppDefaults.shared.set(flipX, forKey: "touch.flipX")
        AppDefaults.shared.set(flipY, forKey: "touch.flipY")
        AppDefaults.shared.set(swapXY, forKey: "touch.swapXY")
        let wasOn = touchOn
        touch.stop()
        edgeDetected = false
        touch = makeTouch()
        if wasOn { startTouch() }
    }

    /// What the touch control shows: Active (driving the panel), Searching
    /// (wants touch but hasn't acquired the digitizer yet), or Off.
    enum TouchStatus { case active, searching, off }
    var touchStatus: TouchStatus { !touchOn ? .off : (edgeDetected ? .active : .searching) }

    init() {
        if let r = ProcessInfo.processInfo.environment["XENEON_ROUTE"],
           let route = AppRoute(rawValue: r) {
            self.route = route
        }
        switch ProcessInfo.processInfo.environment["XENEON_DISPLAY"] {
        case "minimal": displayMode = .minimal
        case "sleep": displayMode = .sleep
        case "full": displayMode = .full   // override the minimal default (e.g. for testing)
        default: break
        }
        if ProcessInfo.processInfo.environment["XENEON_SETTINGS"] != nil { showSettings = true }
        if ProcessInfo.processInfo.environment["XENEON_FULLSCREEN"] != nil { fullscreen = true }
        if let u = ProcessInfo.processInfo.environment["XENEON_OPEN_URL"] { route = .web; pendingWebURL = u }
        if let s = ProcessInfo.processInfo.environment["XENEON_SHADE"], let v = Double(s) { gestures.pullFrac = v }
        if ProcessInfo.processInfo.environment["XENEON_CONTROL"] != nil { gestures.controlExt = 1 }
        if let demo = ProcessInfo.processInfo.environment["XENEON_EDGE_LEVEL"] {
            gestures.edgeLevel = .init(kind: demo == "brightness" ? .brightness : .volume, value: 0.62)
        }
        if ProcessInfo.processInfo.environment["XENEON_TUTORIAL"] != nil {
            displayMode = .full; fullscreen = true; showFsTutorial = true
        }
        if ProcessInfo.processInfo.environment["XENEON_AGENDA"] != nil { showAgenda = true }
        if let name = ProcessInfo.processInfo.environment["XENEON_SURFACE"] {
            displayMode = .full; route = .surfaces; surface = Surface(rawValue: name)
        }
        if ProcessInfo.processInfo.environment["XENEON_RESOLUTION_DEMO"] != nil { displayIssue = DisplayModeAdvisor.check() }
        migrateWebAppsToDeck()
        wireRawTouch()
    }

    /// One-time: fold the old "Saved sites" bookmarks into the Deck as website tiles,
    /// so websites live in a single place. Runs once; deduped by canonical URL.
    private func migrateWebAppsToDeck() {
        let flag = "deck.webAppsMigrated.v1"
        guard !AppDefaults.shared.bool(forKey: flag) else { return }
        for app in webApps.apps {
            let key = WebAppStore.canonicalKey(app.urlString)
            if !deck.actions.contains(where: { $0.kind == .url && WebAppStore.canonicalKey($0.target) == key }) {
                deck.add(.url(app.urlString, label: app.title))
            }
        }
        AppDefaults.shared.set(true, forKey: flag)
    }

    func onAppear() {
        crashPrompt = CrashReporter.pendingReport()
        metrics.start()
        updateMetricsCadence()
        weather.start()
        todos.start()
        calendar.start()
        startTouchRecovery()
        media.start()
        runningApps.start()
        clipboard.start()
        // Dev hooks: leave the digitizer alone (another instance may hold it), or
        // just look active for screenshots.
        let env = ProcessInfo.processInfo.environment
        if env["XENEON_DEMO_TOUCH"] != nil { touchOn = true; edgeDetected = true }
        else if env["XENEON_NO_TOUCH"] == nil { startTouch() }
        if remoteEnabled { remote.start() }
        updater.isQuiet = { [weak self] in
            guard let self else { return false }
            let idle = Date().timeIntervalSince(lastTouchInputAt ?? launchedAt)
            let interacting = showSettings || showRailMenu || showAgenda || showNowPlayingFull || crashPrompt != nil
                || dashboardCommands.editing || agent.busy
            return UpdateStrategy.isQuietMoment(idleSeconds: idle, interacting: interacting, fullUI: displayMode == .full)
        }
        if let demo = ProcessInfo.processInfo.environment["XENEON_UPDATE_DEMO"] { updater.demo(demo) } else { updater.start() }
        if ProcessInfo.processInfo.environment["XENEON_BOOST"] != nil { showBoost = true }
        if canControlBacklight {
            DispatchQueue.global(qos: .utility).async {
                if let b = Backlight.getBrightness() {
                    DispatchQueue.main.async { self.brightness = b; self.preDimBrightness = b }
                }
            }
        }
    }

    func startTouch() {
        touchOn = true
        cursor.onRealPointerInput = { [weak self] in self?.touch.realPointerMoved() }
        cursor.start()   // hide the pointer while touching; shows again on real mouse use
        attemptAcquire()
    }

    /// Open + seize the digitizer once. If the manager can't open yet (e.g. the
    /// `xeneon-touch` CLI holds it), retry every few seconds until it can. Once
    /// open, the IOHIDManager matches the panel on its own and re-matches if it's
    /// reconnected — no need to keep tearing it down (that thrash kept touch stuck
    /// "searching" and let macOS grab the panel as a trackpad in the gaps).
    private func attemptAcquire() {
        guard touchOn else { return }
        if touch.start() {
            touchSeized = touch.isSeized
            AppLog.info("touch", "driver started (seized=\(touchSeized))\(touchSeized ? "" : " — macOS holds the digitizer; panel acts as a trackpad until re-seized")")
            retryTimer?.invalidate(); retryTimer = nil
        } else if retryTimer == nil {
            AppLog.error("touch", "driver couldn't open the digitizer — retrying every 3s")
            let t = Timer(timeInterval: 3, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.attemptAcquire() }
            }
            RunLoop.main.add(t, forMode: .common)
            retryTimer = t
        }
    }

    /// Re-seize the digitizer. Fires when it's not detected (searching) OR when
    /// it's present but we only hold it non-exclusively (macOS is also driving it
    /// as a trackpad — "the panel reverted to a touchpad"). A full session that's
    /// detected AND seized is never interrupted.
    func reacquireTouch() {
        guard touchOn, !edgeDetected || !touch.isSeized else { return }
        if edgeDetected && !touch.isSeized {
            AppLog.info("touch", "present but not seized — retrying exclusive seize (\(seizeRetries + 1))")
            seizeRetries += 1
        }
        touch.stop()
        attemptAcquire()
    }

    func stopTouch() {
        touchOn = false
        edgeDetected = false
        retryTimer?.invalidate(); retryTimer = nil
        touch.stop()
        cursor.stop()
    }

    func toggleTouch() { touchOn ? stopTouch() : startTouch() }

    /// While a grid is in edit mode, the driver must treat ANY single-finger move
    /// as a mouse drag — its default classification turns vertical/diagonal moves
    /// into scroll events with no press, which makes 2-D drag-to-reorder
    /// impossible. Views enable this for exactly as long as they're editing.
    /// Mode changes also flush any held press so a missed touch-up can never
    /// leave the panel with a phantom button down (everything reads as dead).
    func setReorderDragging(_ on: Bool) {
        touch.dragAnywhereEnabled = on
        touch.flushPointer()
    }

    /// Long-press is detected only while a page with long-pressable content is
    /// showing (deck tiles, the dashboard board).
    func setLongPressEnabled(_ on: Bool) { touch.longPressEnabled = on }

    /// A long-press landed, at a point in Edge-local (window) coordinates. The
    /// page on screen hit-tests its frames against `gestures.longPressAt`.
    private func handleLongPress(_ screenPoint: (x: Double, y: Double)) {
        // Driver point is top-left global; the borderless window fills the Edge,
        // so window-local = point − Edge origin, which matches SwiftUI `.global`.
        let origin = Self.edgeOrigin()
        gestures.longPressAt = CGPoint(x: screenPoint.x - origin.x, y: screenPoint.y - origin.y)
    }

    private static func edgeOrigin() -> CGPoint { EdgeScreen.origin }

    /// Is the Edge an active display right now? While it's asleep/unplugged its
    /// touch controller is unpowered, so digitizer recovery waits for its return.
    static func edgeDisplayActive() -> Bool { EdgeScreen.isPresent }

    func toggleFullscreen() { fullscreen.toggle() }

    /// Open a web page in the Web tab — used by the assistant and the remote.
    /// Wakes the panel and switches to the tab; the BrowserView picks up the URL.
    func openWeb(_ urlString: String) {
        if displayMode != .full { setDisplay(.full) }
        route = .web
        pendingWebURL = urlString
    }

    func setRemote(_ enabled: Bool) {
        remoteEnabled = enabled
        AppDefaults.shared.set(enabled, forKey: "remote.enabled")
        if enabled { remote.start() } else { remote.stop() }
    }
}
