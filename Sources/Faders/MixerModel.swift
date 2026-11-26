import AppKit
import CoreAudio
import Observation
import ServiceManagement
import os

/// The brain of the app: knows which apps are playing, what volume each one
/// should have, and keeps the audio taps in sync with the sliders.
///
/// Everything here runs on the main thread. The only code that runs on the
/// audio thread lives in `AppVolumeTap`.
///
/// **About the purple dot.** While Faders reads an app's audio tap, macOS shows a
/// purple privacy dot in the menu bar. What we measured on macOS 27 (Oct 2026):
///
///   • The dot follows *reading* the tap. A tap that exists but isn't being read
///     shows no dot.
///   • A tap made "muted when tapped" lets the app play at full volume whenever
///     it isn't read. A "muted" tap keeps the app silent.
///   • Creating a tap and its aggregate device takes ~50 ms on built-in speakers
///     and ~400 ms on AirPods. Faders 1.1 destroyed taps after 3 s of silence and
///     re-created them on resume, so that much audio played at full volume.
///
/// So every app with a custom level keeps a muted tap for as long as it runs, and
/// we only *read* it while the app is playing (and for a few seconds after):
///
///   • idle                      → muted tap, not read: no dot, no sound
///   • starts playing            → start reading: the first moments are silent
///                                 instead of loud (~150 ms on Bluetooth)
///   • quiet for a few seconds   → stop reading: the dot turns off
///   • turned all the way down   → never read at all
///
/// **If we're not allowed to listen.** Without the audio-recording permission,
/// macOS reports no error: every call succeeds and the tap simply delivers
/// silence. A muted tap would then keep its app quiet for good. So until some
/// tap has delivered real sound, we check: if an app plays for several seconds
/// and its tap hears nothing, we let the app go (it plays normally again) and
/// show the permission hint. See `checkAccess`.
///
/// **If a tap stops running.** Bluetooth headphones that switch to call quality
/// and back stay the same device; only their sample rate changes, and a running
/// tap can't follow that. So every tap is rebuilt when the output's rate
/// changes (see `RateChangeGuard`). And a tap whose render callback stops
/// coming while its app plays is rebuilt once, then let go (see `TapWatchdog`).
@MainActor
@Observable
final class MixerModel {

    // MARK: State the UI shows

    /// The current speakers/headphones, or nil if there are none.
    private(set) var output: OutputDevice?
    private(set) var outputVolume: Float = 0
    private(set) var outputMuted = false

    /// Every output you can switch to, for the menu on the output row.
    private(set) var outputDevices: [OutputDevice] = []

    /// Apps listed in the mixer.
    private(set) var apps: [AudioApp] = []

    /// How many apps would be listed but are hidden (right-click → Hide).
    private(set) var hiddenAppCount = 0

    /// Whether any app is hidden, listed right now or not.
    var hasHiddenApps: Bool { !hiddenAppIDs.isEmpty }

    /// True when macOS refused to let us control an app — almost always because
    /// the audio-recording permission is off. The UI shows a hint.
    var permissionProblem: Bool { failedApps.values.contains(.refused) }

    /// True if any app is set to something other than 100% (enables "Reset All").
    var hasCustomLevels: Bool { settings.values.contains { $0.isCustom } }

    /// Whether Faders starts when you log in (System Settings → General → Login Items).
    private(set) var opensAtLogin = SMAppService.mainApp.status == .enabled

    /// Set by the panel while it's on screen. Rows then stay put when their app
    /// goes quiet (see `refresh`), and drop out once the panel closes.
    @ObservationIgnored var isPanelOpen = false {
        didSet {
            if isPanelOpen {
                readOpensAtLogin()   // it may have changed in System Settings
            } else {
                refresh()
            }
        }
    }

    // MARK: Tuning

    /// How long we keep reading a tap after its app goes quiet. Long enough that
    /// skipping a track doesn't flicker the purple dot.
    private let stopReadingAfterSilence: TimeInterval = 3

    /// How long an app must play into a silent tap before we decide macOS isn't
    /// letting us hear it. Generous, so a quiet intro isn't mistaken for a
    /// refusal. (The clock starts once reading has really begun, which is after
    /// the user answers the permission prompt; see `AppVolumeTap`.)
    private let silenceMeansNoAccess: TimeInterval = 8

    /// How long the output's sample rate must stay put before we act on it.
    /// Core Audio sends several notifications while Bluetooth settles into
    /// call quality or back.
    private let rateSettleTime: TimeInterval = 0.15

    /// How often the watchdog looks at the taps being read (see `TapWatchdog`).
    private let watchdogInterval: TimeInterval = 1

    // MARK: Private state

    /// Per-app settings, remembered between launches (keyed by `AudioApp.id`).
    private var settings: [String: AppSetting] = AppSetting.loadAll()

    /// Apps the user hid, remembered between launches. A hidden app keeps its
    /// level: hiding only takes its row out of the list.
    private var hiddenAppIDs: Set<String> = HiddenApps.load()

    /// Taps, keyed by `AudioApp.id`: one for every running app with a custom level.
    @ObservationIgnored private var taps: [String: AppVolumeTap] = [:]

    /// When we last heard each app play.
    @ObservationIgnored private var lastPlayed: [String: Date] = [:]

    /// Apps we failed to control, and why; we don't retry them until the user does.
    private var failedApps: [String: Failure] = [:]

    private enum Failure {
        /// macOS refused, or let us hear only silence: almost always the
        /// audio-recording permission, so the panel shows the hint.
        case refused
        /// The tap stopped working, and a new one couldn't take over. Not
        /// something the permission setting can fix, so no hint.
        case stopped
    }

    /// True once any tap has delivered real sound: proof that macOS lets us
    /// hear app audio, so silence from then on is just silence.
    @ObservationIgnored private var hasAudioAccess = false

    /// Apps whose tap we're currently checking for sound (see `checkAccess`).
    @ObservationIgnored private var accessChecks: Set<String> = []

    private static let log = Logger(subsystem: "Faders", category: "Mixer")

    /// Tells us the moment an app starts or stops playing (see `ProcessMonitor`).
    @ObservationIgnored private var processMonitor: ProcessMonitor?

    /// Tells us when the default output device changes (AirPods connected…).
    @ObservationIgnored private var outputDeviceListener: PropertyListener?

    /// Tells us when outputs come and go, for the output menu.
    @ObservationIgnored private var deviceListListener: PropertyListener?

    /// Tell us when the current device's volume or mute changes — from the volume
    /// keys, Control Center, or another app. Replaced whenever the device changes.
    @ObservationIgnored private var outputLevelListeners: [PropertyListener] = []

    /// Tells us when the current device's sample rate changes (AirPods switching
    /// to call quality and back). Replaced whenever the device changes.
    @ObservationIgnored private var outputRateListener: PropertyListener?

    /// Decides which rate changes rebuild the taps. A new one for every device.
    @ObservationIgnored private var rateChanges = RateChangeGuard(rate: 0)

    /// Counts sample-rate notifications, so that of a quick burst only the
    /// last one is acted on.
    @ObservationIgnored private var rateNotifications = 0

    /// Notices taps whose render callback stopped coming (see `TapWatchdog`).
    @ObservationIgnored private var watchdog = TapWatchdog()

    /// True while the watchdog's next look is scheduled.
    @ObservationIgnored private var isWatchdogRunning = false

    /// True while the user drags the output slider. The device reports every
    /// change we make back to us; applying those echoes mid-drag would make the
    /// knob stutter, so we hold them until the drag ends.
    @ObservationIgnored private var isAdjustingOutputVolume = false

    init() {
        outputDeviceListener = PropertyListener(.system, kAudioHardwarePropertyDefaultOutputDevice) { [weak self] in
            self?.outputDeviceChanged()
        }
        deviceListListener = PropertyListener(.system, kAudioHardwarePropertyDevices) { [weak self] in
            self?.readOutputDevices()
        }
        processMonitor = ProcessMonitor { [weak self] in self?.refresh() }
        readOutputDevices()
        outputDeviceChanged()   // also does the first refresh
    }

    // MARK: - Reading per-app settings

    func volume(for app: AudioApp) -> Float { settings[app.id]?.volume ?? 1 }
    func isMuted(_ app: AudioApp) -> Bool { settings[app.id]?.isMuted ?? false }
    /// Anything other than 100% and not muted.
    func hasCustomLevel(_ app: AudioApp) -> Bool { settings[app.id]?.isCustom ?? false }

    // MARK: - User actions

    func setVolume(_ volume: Float, for app: AudioApp) {
        settings[app.id, default: AppSetting()].volume = volume
        // Moving the slider up un-mutes, just like on Windows.
        if volume > 0 { settings[app.id]?.isMuted = false }
        userChangedSetting(of: app)
    }

    func toggleMute(_ app: AudioApp) {
        settings[app.id, default: AppSetting()].isMuted.toggle()
        userChangedSetting(of: app)
    }

    /// Puts one app back to 100%, not muted.
    func reset(_ app: AudioApp) {
        settings[app.id] = nil
        userChangedSetting(of: app)
    }

    /// Takes an app's row out of the list. Its level still applies.
    func hide(_ app: AudioApp) {
        hiddenAppIDs.insert(app.id)
        HiddenApps.save(hiddenAppIDs)
        refresh()
    }

    func showHiddenApps() {
        hiddenAppIDs.removeAll()
        HiddenApps.save(hiddenAppIDs)
        refresh()
    }

    /// Switches macOS to another output, like choosing it in Control Center.
    func selectOutput(_ device: OutputDevice) {
        device.makeDefault()   // `outputDeviceChanged` follows from the listener
    }

    func setOutputVolume(_ volume: Float) {
        output?.volume = volume
        outputVolume = volume
        if volume > 0, outputMuted { setOutputMuted(false) }
    }

    func setOutputMuted(_ muted: Bool) {
        output?.isMuted = muted
        outputMuted = muted
    }

    /// Called when a drag on the output slider starts and ends.
    func setAdjustingOutputVolume(_ adjusting: Bool) {
        isAdjustingOutputVolume = adjusting
        if !adjusting { readOutputLevels() }   // settle on what the device actually chose
    }

    func setOpensAtLogin(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            Self.log.error("Open at Login: \(error.localizedDescription, privacy: .public)")
        }
        // macOS may want the user to approve the login item first.
        if enabled, SMAppService.mainApp.status == .requiresApproval {
            SMAppService.openSystemSettingsLoginItems()
        }
        readOpensAtLogin()   // show the real state, whatever happened
    }

    private func readOpensAtLogin() {
        opensAtLogin = SMAppService.mainApp.status == .enabled
    }

    /// Puts every app back to 100% and removes all taps.
    func resetAll() {
        settings.removeAll()
        AppSetting.saveAll(settings)
        failedApps.removeAll()
        releaseAllTaps()
    }

    private func userChangedSetting(of app: AudioApp) {
        AppSetting.saveAll(settings)
        failedApps[app.id] = nil    // the user is trying again
        syncTap(for: app)
    }

    // MARK: - Keeping everything in sync

    /// The default output device changed (or we just launched).
    private func outputDeviceChanged() {
        let newOutput = OutputDevice.current()
        guard newOutput != output || outputLevelListeners.isEmpty else { return }
        output = newOutput

        // Listen to the new device's volume and mute (the old listeners go away
        // with the array they're replaced in).
        outputLevelListeners = newOutput?.observeLevels { [weak self] in self?.readOutputLevels() } ?? []
        readOutputLevels()

        // And to its sample rate, starting from the rate it has now. A new
        // device also starts with a clean slate of rate-change rebuilds.
        outputRateListener = newOutput?.observeSampleRate { [weak self] in self?.outputRateChanged() }
        rateChanges = RateChangeGuard(rate: newOutput?.sampleRate ?? 0)
        rateNotifications += 1   // a check still waiting was about the old device

        refresh()   // moves every tap over to the new device
    }

    /// The output's sample rate changed: most likely Bluetooth headphones
    /// switching to call quality or back.
    private func outputRateChanged() {
        rateNotifications += 1
        let notification = rateNotifications
        DispatchQueue.main.asyncAfter(deadline: .now() + rateSettleTime) { [weak self] in
            guard let self, self.rateNotifications == notification else { return }   // another one came
            self.outputRateSettled()
        }
    }

    /// Rebuilds every tap at the output's new rate, unless that's no change
    /// or rate changes come too often (see `RateChangeGuard`).
    private func outputRateSettled() {
        guard let output else { return }
        let oldRate = rateChanges.rate
        let newRate = output.sampleRate

        switch rateChanges.check(newRate, hasTaps: !taps.isEmpty, at: Date()) {
        case .ignore:
            break
        case .rebuild:
            Self.log.notice("""
                \(output.name, privacy: .public) went from \(oldRate, format: .fixed(precision: 0)) to \
                \(newRate, format: .fixed(precision: 0)) Hz: rebuilding \(self.taps.count) tap(s)
                """)
            // `syncTap` builds each new tap before it lets go of the old one.
            taps.values.forEach { $0.isStale = true }
            refresh()
        case .stop:
            Self.log.error("""
                \(output.name, privacy: .public) changed its sample rate again (\(newRate, format: .fixed(precision: 0)) Hz) after \
                \(RateChangeGuard.maxRebuilds) rebuilds in \(Int(RateChangeGuard.period)) s. Building taps may \
                itself be switching it to call quality and back, so Faders ignores its rate until the output changes.
                """)
        }
    }

    private func readOutputDevices() {
        let devices = OutputDevice.all()
        if devices != outputDevices { outputDevices = devices }
    }

    private func readOutputLevels() {
        if !isAdjustingOutputVolume { outputVolume = output?.volume ?? 0 }
        outputMuted = output?.isMuted ?? false
    }

    private func refresh() {
        // Show apps that are playing, plus apps with a custom level so you can
        // still adjust them while they're paused. While the panel is open, rows
        // also stay when their app goes quiet (a pause, the gap between two
        // songs): a row shouldn't vanish from under the pointer, and the panel
        // can't animate its height, so it would jump.
        let now = Date()
        let scanned = AudioAppScanner.scan()
        for app in scanned where app.isPlaying { lastPlayed[app.id] = now }

        let listed = Set(apps.map(\.id))
        let wanted = scanned.filter {
            $0.isPlaying || settings[$0.id]?.isCustom == true || (isPanelOpen && listed.contains($0.id))
        }
        let visible = wanted.filter { !hiddenAppIDs.contains($0.id) }
        if visible != apps { apps = visible }
        hiddenAppCount = wanted.count - visible.count

        // Apps that quit take their taps with them.
        let running = Set(scanned.map(\.id))
        for id in taps.keys where !running.contains(id) { releaseTap(for: id) }

        for app in scanned { syncTap(for: app) }
    }

    /// Makes an app's tap match its setting and whether it's playing.
    private func syncTap(for app: AudioApp) {
        let setting = settings[app.id] ?? AppSetting()
        guard setting.isCustom, let output else {
            releaseTap(for: app.id)   // back to 100% (or no output): leave the app alone
            return
        }

        // A tap covers a fixed set of processes on one device. If the app started
        // a new helper, the output changed or the tap went stale (see `isStale`),
        // build a new tap *before* letting go of the old one, so the app never
        // slips out at full volume in between.
        var replacedTap: AppVolumeTap?
        if let tap = taps[app.id], !tap.isStale,
           tap.processObjectIDs == app.processObjectIDs, tap.outputUID == output.uid {
            // Up to date.
        } else {
            guard failedApps[app.id] == nil else { return }
            guard let newTap = AppVolumeTap(
                appName: app.name,
                processObjectIDs: app.processObjectIDs,
                output: output,
                volume: setting.effectiveVolume
            ) else {
                // If a stale tap can't be replaced, the device is the likely
                // cause (Bluetooth mid-switch, say), not the permission.
                giveUp(on: app.id, because: taps[app.id]?.isStale == true ? .stopped : .refused)
                return
            }
            // The tap starts reading in the background; these tell us how it went.
            newTap.onStartedReading = { [weak self, weak newTap] in
                guard let self, let newTap, self.taps[app.id] === newTap else { return }
                // From now on its callback should come whenever the app plays.
                self.watchdog.restart(app.id)
                self.startWatchdog()
                // Not "if it's playing": a new tap can make the app restart its
                // output, so right now it may briefly report that it isn't. The
                // check looks again when it ends and only acts if it's playing then.
                self.checkAccess(app, tap: newTap)
            }
            newTap.onFailure = { [weak self, weak newTap] in
                guard let self, let newTap, self.taps[app.id] === newTap else { return }
                self.giveUp(on: app.id)   // better to hear the app at 100% than not at all
            }
            replacedTap = taps[app.id]
            taps[app.id] = newTap
        }
        guard let tap = taps[app.id] else { return }
        defer { replacedTap?.destroy() }

        tap.volume = setting.effectiveVolume

        // Read the tap only while there's something to hear.
        let silentFor = Date().timeIntervalSince(lastPlayed[app.id] ?? .distantPast)
        let shouldRead = setting.effectiveVolume > 0 && silentFor < stopReadingAfterSilence
        if shouldRead {
            tap.startIO()
            if app.isPlaying, tap.isReading { checkAccess(app, tap: tap) }
        } else {
            tap.stopIO()
        }

        if shouldRead && !app.isPlaying {
            // Nothing will tell us when the silence has lasted long enough, so
            // come back then. (The main queue keeps running during slider drags,
            // unlike a default-mode Timer.)
            DispatchQueue.main.asyncAfter(deadline: .now() + stopReadingAfterSilence - silentFor + 0.1) { [weak self] in
                self?.refresh()
            }
        }
    }

    /// Makes sure the tap actually hears the app (see "If we're not allowed to
    /// listen" above). Runs until the first sound arrives, then never again.
    private func checkAccess(_ app: AudioApp, tap: AppVolumeTap) {
        guard !hasAudioAccess, !accessChecks.contains(app.id) else { return }
        accessChecks.insert(app.id)

        DispatchQueue.main.asyncAfter(deadline: .now() + silenceMeansNoAccess) { [weak self, weak tap] in
            guard let self else { return }
            self.accessChecks.remove(app.id)
            guard let tap, self.taps[app.id] === tap else { return }   // replaced or released meanwhile

            if tap.hasHeardSound {
                self.hasAudioAccess = true
                Self.log.notice("Heard \(app.name, privacy: .public): Faders is allowed to hear app audio")
            } else if tap.isReading, AudioAppScanner.isPlaying(tap.processObjectIDs) {
                Self.log.error("\(app.name, privacy: .public) played for \(Int(self.silenceMeansNoAccess)) s and Faders heard only silence: no permission to hear app audio?")
                self.giveUp(on: app.id)   // the app plays normally again; the panel shows the hint
            }
            // Otherwise the app stopped playing before we could tell; we check
            // again the next time it plays.
        }
    }

    /// Starts the watchdog's look at the taps being read, once a second,
    /// unless it's running already. It stops by itself once no tap is read.
    private func startWatchdog() {
        guard !isWatchdogRunning else { return }
        isWatchdogRunning = true
        scheduleWatchdog()
    }

    private func scheduleWatchdog() {
        DispatchQueue.main.asyncAfter(deadline: .now() + watchdogInterval) { [weak self] in
            self?.watchTaps()
        }
    }

    /// Makes sure every tap being read really runs while its app plays. One
    /// that stopped is rebuilt; if the new one doesn't run either, the app is
    /// let go and plays at its own level (see `TapWatchdog`).
    private func watchTaps() {
        let reading = taps.filter { $0.value.isReading }
        guard !reading.isEmpty else {
            isWatchdogRunning = false   // until a tap starts reading again
            return
        }

        let now = Date()
        var stalled: [String] = []
        var dead: [String] = []
        for (id, tap) in reading {
            let isPlaying = AudioAppScanner.isPlaying(tap.processObjectIDs)
            switch watchdog.check(id, callbacks: tap.callbackCount, isPlaying: isPlaying, at: now) {
            case .wait: break
            case .rebuild: stalled.append(id)
            case .giveUp: dead.append(id)
            }
        }

        for id in stalled {
            guard let tap = taps[id] else { continue }
            Self.log.error("\(tap.appName, privacy: .public) is playing, but its tap's callback stopped coming: rebuilding the tap")
            tap.isStale = true
        }
        for id in dead {
            guard let tap = taps[id] else { continue }
            Self.log.error("\(tap.appName, privacy: .public)'s rebuilt tap didn't run either: letting the app play at its own level")
            giveUp(on: id, because: .stopped)
        }
        if !stalled.isEmpty { refresh() }   // `syncTap` builds the new taps before letting go of the old

        scheduleWatchdog()
    }

    /// Stops trying to control an app until the user touches its slider again.
    private func giveUp(on id: String, because failure: Failure = .refused) {
        releaseTap(for: id)
        failedApps[id] = failure
    }

    private func releaseTap(for id: String) {
        taps[id]?.destroy()
        taps[id] = nil
        watchdog.forget(id)
    }

    private func releaseAllTaps() {
        taps.values.forEach { $0.destroy() }
        taps.removeAll()
        watchdog = TapWatchdog()
    }
}

// MARK: - Keeping taps running

/// Decides which changes of the output's sample rate rebuild the taps.
///
/// Bluetooth headphones switch between music quality (A2DP, 44.1 or 48 kHz)
/// and call quality (HFP, 16 or 24 kHz) without becoming another device: only
/// their sample rate changes. A running aggregate device can't follow that,
/// and its app can go silent, so every tap is rebuilt at the new rate.
///
/// But building an aggregate device around AirPods can itself switch them to
/// call quality, so rebuilding on every change could go round in circles:
/// build, call quality, rebuild, music quality, rebuild… So after
/// `maxRebuilds` rebuilds within `period`, the next change stops it: rate
/// changes are then ignored until the output changes (and gets a new guard).
struct RateChangeGuard {
    static let maxRebuilds = 3
    static let period: TimeInterval = 60

    enum Decision: Equatable {
        /// Nothing to do: the same rate, a failed reading, no taps to rebuild,
        /// or rate changes are being ignored.
        case ignore
        /// Rebuild every tap.
        case rebuild
        /// One change too many: ignore rate changes from now on, and log why.
        case stop
    }

    /// The rate the taps are built for. 0 if it couldn't be read, so that
    /// any real reading counts as a change.
    private(set) var rate: Double

    /// When rate changes rebuilt the taps, within the last `period`.
    private var rebuilds: [Date] = []

    private var hasStopped = false

    init(rate: Double) {
        self.rate = rate
    }

    /// What a new reading of the output's rate means.
    mutating func check(_ newRate: Double, hasTaps: Bool, at now: Date) -> Decision {
        // A failed reading (0) isn't a rate. Remembering it would make the
        // real change that follows look like no change at all.
        guard !hasStopped, newRate > 0, newRate != rate else { return .ignore }
        rate = newRate
        guard hasTaps else { return .ignore }   // taps built from now on get the new rate

        rebuilds.removeAll { now.timeIntervalSince($0) >= Self.period }
        guard rebuilds.count < Self.maxRebuilds else {
            hasStopped = true
            return .stop
        }
        rebuilds.append(now)
        return .rebuild
    }
}

/// Notices a tap whose render callback has stopped coming while its app plays.
///
/// macOS can leave an aggregate device dormant, typically one built while
/// Bluetooth headphones switch between music and call quality: starting it
/// reports success, but its callback never runs, and the app stays silent.
/// The device also idles on purpose while its app plays nothing, so a tap
/// only has to run while its app says it's playing.
///
/// A tap has stalled when looks `stallLimit` apart find the same callback
/// count, with the app playing at each of them. A stalled tap is rebuilt. If
/// the new one stalls too without ever running, the app is let go: its own
/// volume beats silence. Once a tap runs again, a later stall gets another
/// rebuild. The mixer looks at every tap it reads, once a second.
struct TapWatchdog {
    static let stallLimit: TimeInterval = 2

    enum Verdict: Equatable {
        /// Running, idle on purpose, or not stalled for long enough yet.
        case wait
        /// Stalled: rebuild the tap.
        case rebuild
        /// The rebuilt tap stalled too: let the app go.
        case giveUp
    }

    /// What the last look at an app's tap found.
    private struct Look {
        var callbacks: Int
        var time: Date
        /// Since when the app has been playing without a new callback, if it has.
        var stalledSince: Date?
    }

    private var lastLooks: [String: Look] = [:]

    /// Apps whose tap was rebuilt for stalling and hasn't run since.
    private var rebuilt: Set<String> = []

    /// One look at an app's tap, which the mixer is reading.
    mutating func check(_ app: String, callbacks: Int, isPlaying: Bool, at now: Date) -> Verdict {
        var stalledSince: Date? = isPlaying ? now : nil

        // Compare with the last look, unless this is the first, or the first
        // in a while (the Mac slept, say): then the clock starts now, so a
        // gap between looks never passes for a stall.
        if let last = lastLooks[app], now.timeIntervalSince(last.time) <= Self.stallLimit {
            if callbacks != last.callbacks {
                rebuilt.remove(app)   // it runs: a later stall gets a rebuild again
            } else if isPlaying, let earlier = last.stalledSince {
                stalledSince = earlier
            }
        }

        guard let since = stalledSince, now.timeIntervalSince(since) >= Self.stallLimit else {
            lastLooks[app] = Look(callbacks: callbacks, time: now, stalledSince: stalledSince)
            return .wait
        }
        lastLooks[app] = nil   // a new tap counts from zero
        if rebuilt.contains(app) { return .giveUp }
        rebuilt.insert(app)
        return .rebuild
    }

    /// The app's tap has just started reading: time it afresh.
    mutating func restart(_ app: String) {
        lastLooks[app] = nil
    }

    /// The app has no tap any more.
    mutating func forget(_ app: String) {
        lastLooks[app] = nil
        rebuilt.remove(app)
    }
}

// MARK: - Remembered settings

/// The apps the user hid from the list, by `AudioApp.id`.
enum HiddenApps {
    private static let defaultsKey = "hiddenApps"

    static func load(from defaults: UserDefaults = .standard) -> Set<String> {
        Set(defaults.stringArray(forKey: defaultsKey) ?? [])
    }

    static func save(_ ids: Set<String>, to defaults: UserDefaults = .standard) {
        defaults.set(ids.sorted(), forKey: defaultsKey)
    }
}

/// What the user chose for one app. Saved in UserDefaults so Spotify stays at
/// 40% tomorrow too.
struct AppSetting: Codable {
    var volume: Float = 1
    var isMuted = false

    /// The level actually applied to the audio.
    var effectiveVolume: Float { isMuted ? 0 : volume }

    /// Anything other than "100%, not muted" needs a tap to take effect.
    var isCustom: Bool { effectiveVolume < 1 }

    private static let defaultsKey = "appSettings"

    static func loadAll(from defaults: UserDefaults = .standard) -> [String: AppSetting] {
        guard let data = defaults.data(forKey: defaultsKey),
              let settings = try? JSONDecoder().decode([String: AppSetting].self, from: data)
        else { return [:] }
        return settings
    }

    /// Only levels that differ from the default are kept.
    static func saveAll(_ settings: [String: AppSetting], to defaults: UserDefaults = .standard) {
        let custom = settings.filter { $0.value.isCustom }
        if let data = try? JSONEncoder().encode(custom) {
            defaults.set(data, forKey: defaultsKey)
        }
    }
}
