import AppKit
import Combine
import IOKit.ps
import IOKit.pwr_mgt
import ServiceManagement

@MainActor
final class SleepManager: ObservableObject {
    enum Phase { case off, starting, active, stopping }
    enum Duration: Int, CaseIterable {
        case unlimited = 0, oneHour = 1, twoHours = 2, fourHours = 4

        var label: String { self == .unlimited ? "∞" : "\(rawValue) ч" }
        var spokenLabel: String { self == .unlimited ? "Бессрочно" : label }
    }

    struct Battery: Equatable {
        enum Power { case ac, battery, unknown }

        let percent: Int?
        let power: Power

        static func read() -> Battery {
            guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
                  let sources = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef]
            else { return Battery(percent: nil, power: .unknown) }

            for source in sources {
                guard let details = IOPSGetPowerSourceDescription(info, source)?
                    .takeUnretainedValue() as? [String: Any],
                    details[kIOPSTypeKey] as? String == kIOPSInternalBatteryType
                else { continue }

                let power: Power = switch details[kIOPSPowerSourceStateKey] as? String {
                case kIOPSACPowerValue: .ac
                case kIOPSBatteryPowerValue: .battery
                default: .unknown
                }
                let current = details[kIOPSCurrentCapacityKey] as? Int ?? -1
                let maximum = details[kIOPSMaxCapacityKey] as? Int ?? 0
                let percent = current >= 0 && maximum > 0
                    ? min(100, Int((100 * Double(current) / Double(maximum)).rounded()))
                    : nil
                return Battery(percent: percent, power: power)
            }

            return Battery(percent: nil, power: .unknown)
        }
    }

    @Published private(set) var phase: Phase = .off
    @Published private(set) var battery = Battery.read()
    @Published private(set) var remaining: TimeInterval?
    @Published private(set) var message: String?
    @Published private(set) var messageIsError = false
    @Published private(set) var loginStatus = SMAppService.mainApp.status
    @Published private(set) var configuring = false
    @Published private(set) var passwordlessReady = false

    @Published var duration = Duration(rawValue: UserDefaults.standard.integer(forKey: "duration")) ?? .unlimited {
        didSet {
            UserDefaults.standard.set(duration.rawValue, forKey: "duration")
            if phase == .active { startDeadline() }
        }
    }
    @Published var batteryGuard = UserDefaults.standard.object(forKey: "batteryGuard") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(batteryGuard, forKey: "batteryGuard")
            checkBattery()
        }
    }
    @Published var threshold = min(100, max(5, UserDefaults.standard.object(forKey: "batteryThreshold") as? Int ?? 20)) {
        didSet {
            let clamped = min(100, max(5, threshold))
            if threshold != clamped { threshold = clamped; return }
            UserDefaults.standard.set(threshold, forKey: "batteryThreshold")
            checkBattery()
        }
    }

    private let clock = ContinuousClock()
    private var deadline: ContinuousClock.Instant?
    private var lease: URL?
    private var displayTimer: Timer?
    private var deadlineTimer: Timer?
    private var stopWatchdogTimer: Timer?
    private var powerSourceRunLoopSource: CFRunLoopSource?
    private var assertion: IOPMAssertionID = 0
    private var readySignal: DispatchSourceSignal?
    private var panelVisible = false
    private var terminationReply: ((Bool) -> Void)?
    private var initialAuthorizationCheck: Task<Void, Never>?

    init() {
        signal(SIGUSR1, SIG_IGN)
        let readySignal = DispatchSource.makeSignalSource(signal: SIGUSR1, queue: .main)
        readySignal.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.guardianIsReady() }
        }
        readySignal.resume()
        self.readySignal = readySignal

        initialAuthorizationCheck = Task {
            let ready = await Task.detached(priority: .utility) { SleepCommand.passwordlessAvailable() }.value
            if !Task.isCancelled { passwordlessReady = ready }
        }
    }

    deinit {
        displayTimer?.invalidate()
        deadlineTimer?.invalidate()
        stopWatchdogTimer?.invalidate()
        readySignal?.cancel()
        if let source = powerSourceRunLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            CFRunLoopSourceInvalidate(source)
        }
    }

    func setPanelVisible(_ visible: Bool) {
        panelVisible = visible
        if visible {
            updateRemaining()
        }
        updateMonitors()
    }

    private func updateMonitors() {
        let needsPowerMonitor = panelVisible || phase != .off
        if needsPowerMonitor {
            startPowerSourceMonitor()
        } else {
            stopPowerSourceMonitor()
        }

        let needsDisplayTimer = panelVisible && phase == .active && deadline != nil
        if needsDisplayTimer {
            if displayTimer == nil {
                let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
                    MainActor.assumeIsolated { self?.updateRemaining() }
                }
                timer.tolerance = 0.15
                displayTimer = timer
                RunLoop.main.add(timer, forMode: .common)
            }
        } else {
            displayTimer?.invalidate()
            displayTimer = nil
        }
    }

    private func startPowerSourceMonitor() {
        guard powerSourceRunLoopSource == nil else { return }
        let context = Unmanaged.passUnretained(self).toOpaque()
        guard let source = IOPSNotificationCreateRunLoopSource({ context in
            guard let context else { return }
            let manager = Unmanaged<SleepManager>.fromOpaque(context).takeUnretainedValue()
            Task { @MainActor [weak manager] in
                manager?.refreshBattery()
            }
        }, context)?.takeRetainedValue() else { return }
        powerSourceRunLoopSource = source
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
    }

    private func stopPowerSourceMonitor() {
        guard let source = powerSourceRunLoopSource else { return }
        CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
        CFRunLoopSourceInvalidate(source)
        powerSourceRunLoopSource = nil
    }

    func refresh() {
        refreshBattery()
        updateRemaining()
        let currentLoginStatus = SMAppService.mainApp.status
        if loginStatus != currentLoginStatus { loginStatus = currentLoginStatus }
    }

    private func refreshBattery() {
        let current = Battery.read()
        if battery != current { battery = current }
        checkBattery()
    }

    func toggle() {
        switch phase {
        case .off: prepareAuthorization(startAfterSetup: true)
        case .active: stop()
        case .starting, .stopping: break
        }
    }

    func prepareToQuit(reply: @escaping (Bool) -> Void) -> NSApplication.TerminateReply {
        guard phase != .off else {
            stopPowerSourceMonitor()
            return .terminateNow
        }
        terminationReply = reply
        if phase != .stopping { stop() }
        else if stopWatchdogTimer == nil { startStopWatchdog() }
        return .terminateLater
    }

    func setOpenAtLogin(_ enabled: Bool) {
        do {
            if enabled { try SMAppService.mainApp.register() }
            else { try SMAppService.mainApp.unregister() }
            loginStatus = SMAppService.mainApp.status
            show(loginStatus == .requiresApproval ? "Разреши запуск Nocturne в настройках macOS." : nil)
        } catch {
            loginStatus = SMAppService.mainApp.status
            show("Не удалось изменить автозапуск. \(error.localizedDescription)", error: true)
        }
    }

    func configurePasswordless() {
        prepareAuthorization(startAfterSetup: false)
    }

    private func prepareAuthorization(startAfterSetup: Bool) {
        guard !configuring, phase == .off else { return }
        refreshBattery()
        if startAfterSetup, lowBattery {
            show("Заряд от батареи достиг порога \(threshold)%.", error: true)
            return
        }
        initialAuthorizationCheck?.cancel()
        configuring = true
        show(nil)
        Task {
            do {
                try await Task.detached(priority: .userInitiated) {
                    if !SleepCommand.passwordlessAvailable() {
                        try SleepCommand.installPasswordlessRule()
                    }
                }.value
                passwordlessReady = true
                configuring = false
                if startAfterSetup { start() }
                else { show("Управление сном без пароля настроено.") }
            } catch {
                configuring = false
                passwordlessReady = false
                if !(error is CancellationError) {
                    show("Не удалось настроить управление сном. \(error.localizedDescription)", error: true)
                }
            }
        }
    }

    private var lowBattery: Bool {
        batteryGuard && battery.power == .battery && (battery.percent ?? 101) <= threshold
    }

    private func start() {
        guard !configuring else { return }
        refresh()
        guard !lowBattery else {
            show("Заряд от батареи достиг порога \(threshold)%.", error: true)
            return
        }

        do {
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("nocturne-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            lease = url
            show(nil)
            phase = .starting
            updateMonitors()
            launchGuardian(lease: url)
        } catch {
            show("Не удалось начать сеанс. \(error.localizedDescription)", error: true)
        }
    }

    private func launchGuardian(lease url: URL) {
        let owner = ProcessInfo.processInfo.processIdentifier
        Task {
            let result = await Task.detached(priority: .userInitiated) { () -> Result<Void, Error> in
                Result { try SleepCommand.runGuardian(lease: url, owner: owner) }
            }.value
            guard lease == url else { return }
            if case .failure(let error) = result, phase != .stopping {
                show("Не удалось включить режим. \(error.localizedDescription)", error: true)
            } else if phase != .stopping {
                show("Сеанс завершён.", error: true)
            }
            finish()
        }
    }

    private func guardianIsReady() {
        guard phase == .starting, let lease,
              FileManager.default.fileExists(atPath: lease.appendingPathComponent("ready").path)
        else { return }
        var id: IOPMAssertionID = 0
        let result = IOPMAssertionCreateWithName(
            kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
            IOPMAssertionLevel(kIOPMAssertionLevelOn),
            "Nocturne" as CFString, &id
        )
        guard result == kIOReturnSuccess else {
            stop("Не удалось создать системное утверждение питания.", error: true)
            return
        }
        assertion = id
        let seconds = duration.rawValue * 3600
        deadline = seconds == 0 ? nil : clock.now.advanced(by: .seconds(seconds))
        remaining = seconds == 0 ? nil : Double(seconds)
        phase = .active
        scheduleDeadlineTimer()
        updateMonitors()
    }

    private func updateRemaining() {
        guard phase == .active, let deadline else { return }
        let left = clock.now.duration(to: deadline)
        let seconds = max(0, Double(left.components.seconds) + Double(left.components.attoseconds) / 1e18)
        remaining = seconds
        if left <= .zero { stop("Таймер завершён.") }
    }

    private func scheduleDeadlineTimer() {
        deadlineTimer?.invalidate()
        deadlineTimer = nil
        guard phase == .active, let deadline else { return }
        let left = clock.now.duration(to: deadline)
        let seconds = Double(left.components.seconds) + Double(left.components.attoseconds) / 1e18
        guard seconds > 0 else {
            stop("Таймер завершён.")
            return
        }
        let timer = Timer(timeInterval: seconds, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.handleDeadlineFired() }
        }
        timer.tolerance = min(1.0, max(0.05, seconds * 0.01))
        deadlineTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func handleDeadlineFired() {
        deadlineTimer = nil
        guard phase == .active, let deadline else { return }
        if clock.now >= deadline {
            remaining = 0
            stop("Таймер завершён.")
        } else {
            scheduleDeadlineTimer()
        }
    }

    private func startStopWatchdog() {
        stopWatchdogTimer?.invalidate()
        let timer = Timer(timeInterval: 12, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.phase == .stopping else { return }
                self.stopWatchdogTimer = nil
                self.show("macOS ещё не подтвердила завершение сеанса. Nocturne продолжает восстановление сна.", error: true)
                self.replyToTermination(false)
            }
        }
        timer.tolerance = 0.5
        stopWatchdogTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func checkBattery() {
        if lowBattery, phase == .active || phase == .starting {
            stop("Достигнут порог заряда \(battery.percent ?? threshold)%.")
        }
    }

    private func startDeadline() {
        let seconds = duration.rawValue * 3600
        deadline = seconds == 0 ? nil : clock.now.advanced(by: .seconds(seconds))
        remaining = seconds == 0 ? nil : Double(seconds)
        scheduleDeadlineTimer()
        updateMonitors()
    }

    private func stop(_ message: String? = nil, error: Bool = false) {
        guard let lease else { return }
        do {
            try FileManager.default.removeItem(at: lease)
        } catch let removal as NSError where removal.domain == NSCocoaErrorDomain
            && removal.code == NSFileNoSuchFileError {
            // The guardian also treats a missing lease as a stop request.
        } catch {
            show("Не удалось завершить сеанс. \(error.localizedDescription)", error: true)
            replyToTermination(false)
            return
        }
        deadlineTimer?.invalidate()
        deadlineTimer = nil
        phase = .stopping
        startStopWatchdog()
        updateMonitors()
        show(message, error: error)
    }

    private func finish() {
        if let lease { try? FileManager.default.removeItem(at: lease) }
        lease = nil
        deadlineTimer?.invalidate()
        deadlineTimer = nil
        stopWatchdogTimer?.invalidate()
        stopWatchdogTimer = nil
        deadline = nil
        remaining = nil
        if assertion != 0 {
            IOPMAssertionRelease(assertion)
            assertion = 0
        }
        phase = .off
        updateMonitors()
        replyToTermination(true)
    }

    private func replyToTermination(_ allowed: Bool) {
        let reply = terminationReply
        terminationReply = nil
        reply?(allowed)
    }

    private func show(_ message: String?, error: Bool = false) {
        self.message = message
        messageIsError = error
    }
}
