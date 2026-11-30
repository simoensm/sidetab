import AppKit
import ApplicationServices
import CoreGraphics
import ScreenCaptureKit
import ServiceManagement

/// The app's state. The extra display exists only while SideTab is switched on
/// and a tablet is plugged in, the way a real monitor appears when you connect it.
/// Use on the main thread.
final class AppModel: ObservableObject {
    enum Problem: Equatable {
        case screenRecording
        case message(String)
    }

    static let port: UInt16 = 8080
    private static let defaults = UserDefaults.standard

    @Published var isEnabled: Bool {
        didSet {
            AppModel.defaults.set(isEnabled, forKey: "enabled")
            problem = nil
            update()
        }
    }

    @Published var resolution: ResolutionChoice {
        didSet {
            AppModel.defaults.set(resolution.rawValue, forKey: "resolution")
            problem = nil
            update()
        }
    }

    @Published var frameRate: FrameRate {
        didSet {
            AppModel.defaults.set(frameRate.rawValue, forKey: "frameRate")
            update()
        }
    }

    @Published var quality: VideoQuality {
        didSet {
            AppModel.defaults.set(quality.rawValue, forKey: "quality")
            update()
        }
    }

    @Published var touchInput: Bool {
        didSet {
            AppModel.defaults.set(touchInput, forKey: "touchInput")
            injector.reset()
            if touchInput { requestAccessibilityIfNeeded() }
        }
    }

    @Published var syncBrightness: Bool {
        didSet {
            AppModel.defaults.set(syncBrightness, forKey: "syncBrightness")
            lastBrightness = nil
            if syncBrightness {
                syncBrightnessNow()
            } else {
                link.restoreBrightness()
            }
        }
    }

    @Published private(set) var accessibilityTrusted = AXIsProcessTrusted()
    @Published private(set) var battery: AndroidLink.Battery?
    @Published private(set) var tablet = AndroidLink.State.searching
    @Published private(set) var viewerCount = 0
    @Published private(set) var activeGeometry: DisplayGeometry?
    @Published private(set) var problem: Problem?
    @Published private(set) var launchAtLogin = false

    private let server = StreamServer()
    private let link = AndroidLink()
    private let injector = InputInjector()
    private var askedForAccessibility = false
    private var trustTimer: Timer?
    private var brightnessTimer: Timer?
    private var inputCounts: [String: Int] = [:]
    private var inputStatsTimer: Timer?
    private var lastBrightness: Double?
    private var session: Session?
    private var transitioning = false
    private var pendingStop: DispatchWorkItem?
    private var lastViewerOpen = Date.distantPast
    private var tabletPixels: CGSize
    /// The Mac's own screen. Only re-read while SideTab's display is absent,
    /// because adding it makes macOS report changes that mislead the lookup.
    private var macGeometry: DisplayGeometry?
    private var screenObserver: NSObjectProtocol?
    private var wakeObservers: [NSObjectProtocol] = []
    private var retryCount = 0
    private var holdUntil: Date?
    private var lastWakeRefresh = Date.distantPast

    init() {
        let logs = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs")
        try? FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        Log.start(file: logs.appendingPathComponent("SideTab.log"))

        isEnabled = AppModel.defaults.object(forKey: "enabled") as? Bool ?? true
        resolution = ResolutionChoice(rawValue: AppModel.defaults.string(forKey: "resolution") ?? "") ?? .sameAsMac
        touchInput = AppModel.defaults.object(forKey: "touchInput") as? Bool ?? true
        syncBrightness = AppModel.defaults.bool(forKey: "syncBrightness")
        frameRate = FrameRate(rawValue: AppModel.defaults.integer(forKey: "frameRate")) ?? .oneTwenty
        quality = VideoQuality(rawValue: AppModel.defaults.string(forKey: "quality") ?? "") ?? .high
        let width = AppModel.defaults.double(forKey: "tabletWidth")
        let height = AppModel.defaults.double(forKey: "tabletHeight")
        tabletPixels = width > 0 && height > 0 ? CGSize(width: width, height: height) : CGSize(width: 2560, height: 1600)
        launchAtLogin = SMAppService.mainApp.status == .enabled
        macGeometry = ResolutionChoice.macGeometry(excluding: nil)

        connect()
    }

    // MARK: What the menu shows

    var isConnected: Bool { activeGeometry != nil && viewerCount > 0 }

    var deviceName: String {
        if case .ready(let name) = tablet { return name }
        return "Tablet"
    }

    var statusLine: String {
        if !isEnabled { return "Off" }
        switch problem {
        case .screenRecording: return "Needs permission to record the screen"
        case .message(let message): return message
        case nil: break
        }
        switch tablet {
        case .searching: return "Looking for your tablet…"
        case .missingADB: return "Android platform tools aren't installed"
        case .noDevice: return viewerCount > 0 ? "Connected" : "Connect your tablet with a USB-C cable"
        case .unauthorized: return "Unlock your tablet and allow USB debugging"
        case .several: return "Disconnect other Android devices"
        case .ready:
            if viewerCount > 0 { return "Connected via USB" }
            return activeGeometry == nil ? "Preparing display…" : "Opening on your tablet…"
        }
    }

    var batterySymbol: String {
        guard let battery else { return "battery.0percent" }
        if battery.isCharging || battery.isFull { return "battery.100percent.bolt" }
        switch battery.level {
        case ..<13: return "battery.0percent"
        case ..<38: return "battery.25percent"
        case ..<63: return "battery.50percent"
        case ..<88: return "battery.75percent"
        default: return "battery.100percent"
        }
    }

    func label(for choice: ResolutionChoice) -> String {
        choice.geometry(tabletPixels: tabletPixels, mac: macGeometry).label
    }

    // MARK: Actions

    func openDisplaySettings() {
        open("x-apple.systempreferences:com.apple.Displays-Settings.extension")
    }

    func openScreenRecordingSettings() {
        open("x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")
    }

    func openViewerOnTablet() {
        lastViewerOpen = Date()
        link.openViewer()
    }

    var canReadMacBrightness: Bool { MacBrightness.current() != nil }

    private func syncBrightnessNow() {
        guard syncBrightness, tablet.isReady, let level = MacBrightness.current() else { return }
        if let last = lastBrightness, abs(last - level) < 0.01 { return }
        lastBrightness = level
        link.setBrightness(level)
    }

    func openAccessibilitySettings() {
        open("x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
    }

    /// macOS only lets an app move the pointer and click once it is allowed in
    /// Privacy & Security > Accessibility. Ask once, then watch for the answer.
    private func requestAccessibilityIfNeeded() {
        accessibilityTrusted = AXIsProcessTrusted()
        guard !accessibilityTrusted else { return }
        if !askedForAccessibility {
            askedForAccessibility = true
            let prompt = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
            _ = AXIsProcessTrustedWithOptions([prompt: true] as CFDictionary)
        }
        guard trustTimer == nil else { return }
        trustTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] timer in
            guard let self else { timer.invalidate(); return }
            self.accessibilityTrusted = AXIsProcessTrusted()
            if self.accessibilityTrusted || !self.touchInput {
                timer.invalidate()
                self.trustTimer = nil
            }
        }
    }

    func setLaunchAtLogin(_ on: Bool) {
        do {
            if on {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            Log.info("Launch at login: \(error.localizedDescription)")
        }
        launchAtLogin = SMAppService.mainApp.status == .enabled
    }

    /// Screen recording permission only takes effect after a relaunch.
    func relaunch() {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "sleep 0.7; /usr/bin/open \"$0\"", Bundle.main.bundlePath]
        try? process.run()
        NSApp.terminate(nil)
    }

    func quit() {
        NSApp.terminate(nil)
    }

    private func open(_ address: String) {
        if let url = URL(string: address) {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: Wiring

    private func connect() {
        server.onViewerCountChanged = { [weak self] count in
            DispatchQueue.main.async {
                self?.viewerCount = count
                self?.update()
            }
        }
        server.onKeyframeNeeded = { [weak self] in
            DispatchQueue.main.async {
                self?.session?.requestKeyframe()
            }
        }
        server.onTextMessage = { [weak self] text in
            DispatchQueue.main.async {
                self?.handleViewerMessage(text)
            }
        }
        server.onFailure = { [weak self] message in
            DispatchQueue.main.async {
                self?.problem = .message(message)
                self?.update()
            }
        }
        let web = Bundle.main.resourceURL?.appendingPathComponent("web") ?? URL(fileURLWithPath: "web")
        do {
            try server.start(port: AppModel.port, webDirectory: web)
        } catch {
            problem = .message(error.localizedDescription)
        }

        link.onStateChange = { [weak self] state in
            DispatchQueue.main.async {
                self?.tabletChanged(state)
            }
        }
        link.onBatteryChange = { [weak self] battery in
            DispatchQueue.main.async {
                self?.battery = battery
            }
        }
        link.start(port: AppModel.port)

        // "Same as Mac" follows the Mac's screen when its resolution changes.
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            self?.refreshMacGeometry()
            self?.update()
        }

        // Rebuild the display after sleep and when the Mac is unlocked.
        let workspace = NSWorkspace.shared.notificationCenter
        for (name, reason) in [(NSWorkspace.didWakeNotification, "woke up"),
                               (NSWorkspace.screensDidWakeNotification, "screens woke up"),
                               (NSWorkspace.sessionDidBecomeActiveNotification, "session became active")] {
            wakeObservers.append(workspace.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.macWoke(reason)
            })
        }
        wakeObservers.append(DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("com.apple.screenIsUnlocked"), object: nil, queue: .main
        ) { [weak self] _ in
            self?.macWoke("was unlocked")
        })

        // Log how many touch events arrive, to tune smoothness.
        inputStatsTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            guard let self, !self.inputCounts.isEmpty else { return }
            let summary = self.inputCounts.sorted { $0.key < $1.key }
                .map { "\($0.key) \(String(format: "%.0f", Double($0.value) / 5))/s" }
                .joined(separator: ", ")
            Log.info("Input: \(summary)")
            self.inputCounts.removeAll()
        }

        // Follow the Mac's brightness about once a second.
        brightnessTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            self?.syncBrightnessNow()
        }

        DispatchQueue.main.async {
            self.update()
            if self.touchInput { self.requestAccessibilityIfNeeded() }
        }
    }

    // MARK: Running the display

    /// The browser viewer can't show more than 60 fps; only the app gets 120.
    private var effectiveFrameRate: Int {
        server.hasNativeViewers ? frameRate.rawValue : min(frameRate.rawValue, 60)
    }

    var usingTabletApp: Bool { server.hasNativeViewers }

    private var wantsDisplay: Bool {
        isEnabled && problem == nil && (tablet.isReady || viewerCount > 0)
            && (holdUntil.map { Date() >= $0 } ?? true)
    }

    /// Brings the display in line with the current state. Safe to call any time.
    private func update() {
        server.setStatus(isEnabled ? "on" : "off")
        guard !transitioning else { return }

        if wantsDisplay {
            pendingStop?.cancel()
            pendingStop = nil
            let desired = resolution.geometry(tabletPixels: tabletPixels, mac: macGeometry)
            if let session {
                if session.geometry != desired || session.fps != effectiveFrameRate || session.quality != quality {
                    stopSession()  // starts again at the new size once it is gone
                }
            } else {
                startSession(desired)
            }
        } else if session != nil && pendingStop == nil {
            // Wait a moment before removing the display, so a reloading page or a
            // wobbly cable doesn't throw every window back onto the Mac.
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.pendingStop = nil
                if !self.wantsDisplay && !self.transitioning {
                    self.stopSession()
                }
            }
            pendingStop = work
            let delay: Double = isEnabled && problem == nil ? 2.5 : 0
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        }
    }

    private func refreshMacGeometry() {
        guard session == nil, !transitioning,
              let current = ResolutionChoice.macGeometry(excluding: nil),
              current != macGeometry
        else { return }
        Log.info("Mac screen is \(current.label) points at \(current.scale)x")
        macGeometry = current
    }

    private func startSession(_ geometry: DisplayGeometry) {
        if !CGPreflightScreenCaptureAccess() {
            _ = CGRequestScreenCaptureAccess()
        }
        Log.info("Adding display: \(geometry.label) points at \(geometry.scale)x, "
            + "\(effectiveFrameRate) fps, \(quality.title) quality")
        let session = Session(geometry: geometry, fps: effectiveFrameRate, quality: quality, server: server)
        self.session = session
        transitioning = true
        session.start(
            onFailure: { [weak self, weak session] failure in
                guard let self, let session, self.session === session else { return }
                self.fail(failure)
            },
            completion: { [weak self, weak session] failure in
                guard let self, let session, self.session === session else { return }
                self.transitioning = false
                if let failure {
                    self.fail(failure)
                    return
                }
                self.activeGeometry = geometry
                self.retryCount = 0
                self.holdUntil = nil
                self.openViewerSoon()
                self.update()
            })
    }

    private func stopSession() {
        guard let session else { return }
        injector.reset()
        Log.info("Removing display")
        self.session = nil
        activeGeometry = nil
        transitioning = true
        session.stop { [weak self] in
            self?.transitioning = false
            self?.refreshMacGeometry()
            self?.update()
        }
    }

    private func fail(_ failure: Session.Failure) {
        Log.info("Display problem: \(failure.localizedDescription)")
        transitioning = false
        if case .capture = failure, !CGPreflightScreenCaptureAccess() {
            problem = .screenRecording   // needs the person; don't retry
            stopSession()
            return
        }
        // Anything else is usually temporary: the Mac went to sleep or locked, or
        // macOS rearranged its displays. Rebuild the display after a short pause,
        // waiting longer each time, and only give up after several tries.
        retryCount += 1
        guard retryCount <= 6 else {
            problem = .message("The display keeps stopping. Switch SideTab off and on to try again.")
            stopSession()
            return
        }
        let delay = min(30, pow(2, Double(retryCount - 1)))   // 1, 2, 4, 8, 16, 30 s
        Log.info("Trying again in \(Int(delay)) s")
        holdUntil = Date().addingTimeInterval(delay)
        stopSession()
        DispatchQueue.main.asyncAfter(deadline: .now() + delay + 0.1) { [weak self] in
            self?.update()
        }
    }

    /// The Mac woke from sleep or was unlocked. The old display usually no longer
    /// captures, so rebuild it straight away instead of leaving the tablet frozen.
    private func macWoke(_ reason: String) {
        guard Date().timeIntervalSince(lastWakeRefresh) > 3 else { return }   // several notices per wake
        lastWakeRefresh = Date()
        Log.info("Mac \(reason): refreshing the display")
        if case .message = problem { problem = nil }
        retryCount = 0
        // Give the window server a moment to bring the screens back first.
        holdUntil = Date().addingTimeInterval(1.5)
        if session != nil && !transitioning {
            stopSession()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { [weak self] in
            self?.update()
        }
    }

    // MARK: Tablet

    private func tabletChanged(_ state: AndroidLink.State) {
        let wasReady = tablet.isReady
        tablet = state
        if state.isReady != wasReady { lastBrightness = nil }
        if state.isReady && !wasReady {
            openViewerSoon()
        }
        update()
    }

    /// A viewer page that is already open on the tablet reconnects by itself;
    /// open a new one only if nothing shows up.
    private func openViewerSoon() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            guard let self, self.isEnabled, self.tablet.isReady, self.activeGeometry != nil,
                  self.viewerCount == 0, Date().timeIntervalSince(self.lastViewerOpen) > 10
            else { return }
            self.openViewerOnTablet()
        }
    }

    /// The viewer reports the tablet's screen size so the other resolutions fit it exactly.
    private func handleViewerMessage(_ text: String) {
        if text.hasPrefix("{\"type\":\"debug\"") {
            Log.info("Tablet input: \(text)")
            return
        }
        if text.hasPrefix("{\"type\":\"input\"") {
            guard touchInput, activeGeometry != nil, let displayID = session?.displayID else { return }
            guard accessibilityTrusted else {
                requestAccessibilityIfNeeded()
                return
            }
            if let data = text.data(using: .utf8),
               let message = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
                injector.handle(message, displayID: displayID)
                inputCounts[message["e"] as? String ?? "?", default: 0] += 1
            }
            return
        }
        if text.hasPrefix("{\"type\":\"stats\"") {
            Log.info("Tablet: \(text)")
            return
        }
        guard let data = text.data(using: .utf8),
              let hello = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              hello["type"] as? String == "hello",
              let width = (hello["w"] as? NSNumber)?.intValue,
              let height = (hello["h"] as? NSNumber)?.intValue,
              width > 0, height > 0
        else { return }

        func roundToEight(_ value: Int) -> Double { Double((value + 4) / 8 * 8) }
        let size = CGSize(width: roundToEight(max(width, height)), height: roundToEight(min(width, height)))
        guard abs(size.width - tabletPixels.width) > 8 || abs(size.height - tabletPixels.height) > 8 else { return }

        Log.info("Tablet screen is \(Int(size.width))x\(Int(size.height)) pixels")
        tabletPixels = size
        AppModel.defaults.set(size.width, forKey: "tabletWidth")
        AppModel.defaults.set(size.height, forKey: "tabletHeight")
        update()
    }
}
