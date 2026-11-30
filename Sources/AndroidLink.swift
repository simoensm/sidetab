import Foundation

/// Watches the USB cable for an Android tablet. When one is there it points the
/// tablet's localhost ports back at this Mac (adb reverse), so the viewer page
/// reaches SideTab through the cable. Needs USB debugging on the tablet.
final class AndroidLink {
    enum State: Equatable {
        case searching
        case missingADB
        case noDevice
        case unauthorized
        case several
        case ready(name: String)

        var isReady: Bool {
            if case .ready = self { return true }
            return false
        }
    }

    struct Battery: Equatable {
        var level: Int
        var isCharging: Bool
        var isFull: Bool
        var isPowered: Bool
    }

    /// Called on the link's own queue.
    var onStateChange: ((State) -> Void)?
    var onBatteryChange: ((Battery?) -> Void)?

    private var battery: Battery?
    private var pollCount = 0
    private var lastChargeAttempt = Date.distantPast
    /// The tablet's own brightness settings, saved while SideTab controls them.
    private var savedBrightness: (mode: String, level: String)?

    private let queue = DispatchQueue(label: "sidetab.adb")
    private var timer: DispatchSourceTimer?
    private var adb: String?
    private var port: UInt16 = 8080
    private var state = State.searching

    func start(port: UInt16) {
        self.port = port
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: .seconds(2))
        timer.setEventHandler { [weak self] in
            self?.poll()
        }
        timer.resume()
        self.timer = timer
    }

    /// Sets the tablet's screen brightness (0...1, as on the Mac). The first call
    /// saves the tablet's own setting and turns off its auto-brightness.
    func setBrightness(_ level: Double) {
        queue.async { [weak self] in
            guard let self, self.state.isReady, let adb = self.adb else { return }
            if self.savedBrightness == nil {
                let mode = AndroidLink.run(adb, ["shell", "settings", "get", "system", "screen_brightness_mode"])
                    .output.trimmingCharacters(in: .whitespacesAndNewlines)
                let value = AndroidLink.run(adb, ["shell", "settings", "get", "system", "screen_brightness"])
                    .output.trimmingCharacters(in: .whitespacesAndNewlines)
                self.savedBrightness = (mode, value)
                _ = AndroidLink.run(adb, ["shell", "settings", "put", "system", "screen_brightness_mode", "0"])
                Log.info("Brightness: matching the Mac (tablet was mode \(mode), level \(value))")
            }
            // Android's brightness value (0-255) is roughly linear light; the Mac's
            // slider is perceptual, so square it to make the two look alike.
            let android = Int((pow(level, 2) * 255).rounded())
            _ = AndroidLink.run(adb, ["shell", "settings", "put", "system", "screen_brightness", String(max(3, min(255, android)))])
        }
    }

    /// Gives the tablet back its own brightness and auto-brightness.
    func restoreBrightness() {
        queue.async { [weak self] in
            guard let self, let saved = self.savedBrightness else { return }
            self.savedBrightness = nil
            guard self.state.isReady, let adb = self.adb else { return }
            if Int(saved.level) != nil {
                _ = AndroidLink.run(adb, ["shell", "settings", "put", "system", "screen_brightness", saved.level])
            }
            if saved.mode == "0" || saved.mode == "1" {
                _ = AndroidLink.run(adb, ["shell", "settings", "put", "system", "screen_brightness_mode", saved.mode])
            }
            Log.info("Brightness: restored the tablet's own setting")
        }
    }

    /// Opens SideTab on the tablet: the app if it's installed (full refresh rate),
    /// otherwise the viewer page in the browser.
    func openViewer() {
        queue.async { [weak self] in
            guard let self, let adb = self.adb else { return }
            if self.appInstalled {
                let result = AndroidLink.run(adb, ["shell", "am", "start", "-n", "\(AndroidLink.appPackage)/.MainActivity"])
                if result.status == 0 && !result.output.contains("Error") {
                    Log.info("Opened the SideTab app on the tablet")
                    return
                }
            }
            let result = AndroidLink.run(adb, [
                "shell", "am", "start",
                "-a", "android.intent.action.VIEW",
                "-d", "http://localhost:\(self.port)"
            ])
            Log.info(result.status == 0 ? "Opened the viewer page in the tablet's browser" : "Couldn't open the tablet's browser")
        }
    }

    // MARK: Tablet app

    static let appPackage = "com.simoens.sidetab"
    private var appInstalled = false

    /// Installs (or updates) the SideTab tablet app that ships inside SideTab.app,
    /// so the tablet gets it just by being plugged in.
    private func installAppIfNeeded(_ adb: String) {
        let packages = AndroidLink.run(adb, ["shell", "pm", "list", "packages", AndroidLink.appPackage]).output
        let installed = packages.contains("package:\(AndroidLink.appPackage)")
        appInstalled = installed

        guard let apk = Bundle.main.url(forResource: "SideTab", withExtension: "apk"),
              let attributes = try? FileManager.default.attributesOfItem(atPath: apk.path)
        else { return }
        let size = (attributes[.size] as? NSNumber)?.intValue ?? 0
        let modified = (attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let fingerprint = "\(size)-\(Int(modified))"
        let key = "installedApp-\(deviceSerial(adb))"
        if installed && UserDefaults.standard.string(forKey: key) == fingerprint { return }

        Log.info(installed ? "Updating the SideTab app on the tablet" : "Installing the SideTab app on the tablet")
        let result = AndroidLink.run(adb, ["install", "-r", "-d", apk.path])
        if result.status == 0 && result.output.contains("Success") {
            UserDefaults.standard.set(fingerprint, forKey: key)
            appInstalled = true
            Log.info("SideTab app installed")
        } else {
            Log.info("Couldn't install the SideTab app: \(result.output.trimmingCharacters(in: .whitespacesAndNewlines))")
        }
    }

    private func deviceSerial(_ adb: String) -> String {
        AndroidLink.run(adb, ["get-serialno"]).output.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func poll() {
        guard let adb = adb ?? AndroidLink.findADB() else {
            set(.missingADB)
            return
        }
        self.adb = adb

        let result = AndroidLink.run(adb, ["get-state"])
        let text = result.output.trimmingCharacters(in: .whitespacesAndNewlines)

        if result.status == 0 && text.hasSuffix("device") {
            if state.isReady {
                // A quick unplug and replug can slip between two polls and drop
                // the port mapping, so make sure it is still there.
                let mappings = AndroidLink.run(adb, ["reverse", "--list"])
                if mappings.status == 0 && !mappings.output.contains("tcp:\(port + 2) tcp:\(port + 2)") {
                    _ = reversePorts(adb)
                }
                pollCount += 1
                if pollCount % 5 == 0 {  // every 10 seconds
                    checkPower(adb)
                }
                return
            }
            guard reversePorts(adb) else {
                set(.noDevice)  // try again on the next poll
                return
            }
            installAppIfNeeded(adb)
            set(.ready(name: deviceName(adb)))
            lastChargeAttempt = .distantPast
            checkPower(adb)
        } else if text.contains("unauthorized") {
            set(.unauthorized)
        } else if text.contains("more than one") {
            set(.several)
        } else {
            set(.noDevice)
        }
    }

    private func set(_ newState: State) {
        guard newState != state else { return }
        state = newState
        if !newState.isReady {
            savedBrightness = nil
        }
        if !newState.isReady && battery != nil {
            battery = nil
            onBatteryChange?(nil)
        }
        Log.info("Tablet: \(newState)")
        onStateChange?(newState)
    }

    // MARK: Power

    private func checkPower(_ adb: String) {
        let current = readBattery(adb)
        if current != battery {
            battery = current
            onBatteryChange?(current)
        }
        // Switch again if the tablet has gone back to powering the Mac.
        guard let current, !current.isPowered,
              Date().timeIntervalSince(lastChargeAttempt) > 30
        else { return }
        applyPowerRole(adb)
    }

    private func readBattery(_ adb: String) -> Battery? {
        let output = AndroidLink.run(adb, ["shell", "dumpsys", "battery"]).output
        var values: [String: String] = [:]
        for line in output.split(separator: "\n") {
            let parts = line.split(separator: ":", maxSplits: 1)
            guard parts.count == 2 else { continue }
            let key = parts[0].trimmingCharacters(in: .whitespaces)
            if values[key] == nil {
                values[key] = parts[1].trimmingCharacters(in: .whitespaces)
            }
        }
        guard let level = values["level"].flatMap({ Int($0) }) else { return nil }
        let status = values["status"].flatMap { Int($0) } ?? 0
        let powered = ["AC powered", "USB powered", "Wireless powered", "Dock powered"].contains { values[$0] == "true" }
        // Android battery status: 2 = charging, 5 = full.
        return Battery(level: level, isCharging: status == 2, isFull: status == 5, isPowered: powered)
    }

    /// Makes the tablet take power from the Mac ("sink") and never supply it.
    /// Galaxy tablets otherwise often act as the power source and end up charging
    /// the Mac from their own battery. USB-C has no neutral mode, so sink is the
    /// only way to stop that; the tablet's battery protection (e.g. stop at 80%)
    /// still decides how full it charges. The tablet stays the data device, so
    /// adb and the display keep working.
    private func applyPowerRole(_ adb: String) {
        lastChargeAttempt = Date()
        let usb = AndroidLink.run(adb, ["shell", "dumpsys", "usb"]).output
        guard let portID = AndroidLink.firstMatch(#"\bid=(\S+)"#, in: usb) else {
            Log.info("Power: couldn't find the tablet's USB port")
            return
        }
        if AndroidLink.firstMatch(#"power_role=(\w+)"#, in: usb) == "sink" { return }
        let result = AndroidLink.run(adb, ["shell", "dumpsys", "usb", "set-port-roles", portID, "sink", "device"])
        Log.info(result.status == 0
            ? "Power: the tablet was powering the Mac; switched it to take power instead (\(portID))"
            : "Power: the tablet refused to switch power role: \(result.output)")
    }

    private static func firstMatch(_ pattern: String, in text: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              match.numberOfRanges > 1,
              let range = Range(match.range(at: 1), in: text)
        else { return nil }
        return String(text[range])
    }

    private func reversePorts(_ adb: String) -> Bool {
        for offset in 0...2 {   // page, browser video, app video
            let result = AndroidLink.run(adb, ["reverse", "tcp:\(port + UInt16(offset))", "tcp:\(port + UInt16(offset))"])
            if result.status != 0 {
                Log.info("adb reverse failed: \(result.output)")
                return false
            }
        }
        return true
    }

    /// "Galaxy Tab S9" rather than "SM-X710" when the tablet has a friendly name.
    private func deviceName(_ adb: String) -> String {
        let candidates = [
            ["shell", "settings", "get", "global", "device_name"],
            ["shell", "getprop", "ro.product.model"]
        ]
        for arguments in candidates {
            let name = AndroidLink.run(adb, arguments).output.trimmingCharacters(in: .whitespacesAndNewlines)
            if !name.isEmpty && name != "null" && !name.contains("\n") {
                return name
            }
        }
        return "Tablet"
    }

    private static func findADB() -> String? {
        // Apps launched from Finder don't get the terminal's PATH, so look in the usual places.
        var candidates = (ProcessInfo.processInfo.environment["PATH"] ?? "")
            .split(separator: ":")
            .map { "\($0)/adb" }
        candidates += [
            "/opt/homebrew/bin/adb",
            "/usr/local/bin/adb",
            NSHomeDirectory() + "/Library/Android/sdk/platform-tools/adb"
        ]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    private static func run(_ executable: String, _ arguments: [String]) -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        do {
            try process.run()
        } catch {
            return (-1, error.localizedDescription)
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(data: data, encoding: .utf8) ?? "")
    }
}
