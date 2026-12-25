import CoreLocation
import Foundation
import UIKit

/// Keeps Reloc alive in the background purely via native CoreLocation background execution
/// (`UIBackgroundModes: location` + `CLBackgroundActivitySession` on iOS 17+) without using any
/// silent audio playback or holding `AVAudioSession`, while keeping `locationd` subscribed (`0xFFFA`)
/// to the virtual external accessory GPS.
@MainActor
public final class BackgroundKeepAlive: NSObject, CLLocationManagerDelegate {
    private final class TaskIDBox: @unchecked Sendable {
        var id: UIBackgroundTaskIdentifier = .invalid
    }

    private let locationManager = CLLocationManager()
    private var backgroundActivitySession: AnyObject?
    private var backgroundTaskID: UIBackgroundTaskIdentifier = .invalid
    private nonisolated(unsafe) var backgroundTaskBox: TaskIDBox?
    private nonisolated(unsafe) var watchdogTimer: DispatchSourceTimer?
    private var isActive = false
    private var locationSubscriptionActive = false
    private var isLocationUpdating = false
    private var keepTransientTaskActive = false
    private var needsForegroundActivitySessionRebuild = false
    private var observersInstalled = false
    private var hasRequestedAlwaysUpgrade = false
    private var lastAuthStatus: CLAuthorizationStatus?
    private var lastRefreshToggleAt: TimeInterval = 0
    private var lastLocationCallbackAt: TimeInterval = 0
    private var subscriptionActivatedAt: TimeInterval = 0
    private var accuracyPulseGeneration: UInt64 = 0
    public private(set) var showsBackgroundIndicator: Bool = true
    public private(set) var airborneAntiScreeningEnabled: Bool = true

    public var onDiagnostic: ((String, [String: Any]) -> Void)?
    public var onLocationUpdate: ((CLLocation) -> Void)?
    public var onAuthorizationChange: ((CLAuthorizationStatus, CLAccuracyAuthorization) -> Void)?
    public var onForegroundResume: (() -> Void)?

    public var authorizationStatus: CLAuthorizationStatus {
        locationManager.authorizationStatus
    }

    public var accuracyAuthorization: CLAccuracyAuthorization {
        locationManager.accuracyAuthorization
    }

    public override init() {
        super.init()
        locationManager.delegate = self
        locationManager.desiredAccuracy = kCLLocationAccuracyBestForNavigation
        locationManager.distanceFilter = kCLDistanceFilterNone
        locationManager.activityType = .otherNavigation
        locationManager.pausesLocationUpdatesAutomatically = false
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        watchdogTimer?.cancel()
        if let box = backgroundTaskBox, box.id != .invalid {
            let oldID = box.id
            box.id = .invalid
            DispatchQueue.main.async {
                UIApplication.shared.endBackgroundTask(oldID)
            }
        }
    }

    private static var monotonicNow: TimeInterval {
        ProcessInfo.processInfo.systemUptime
    }

    /// Arms a short-lived OS background task before iAP2 auth completes so we don't wake internal GPS
    /// early and poison `locationd`'s fusion cache, while still surviving an immediate app switch.
    public func prepareForSession() {
        isActive = true
        locationSubscriptionActive = false
        keepTransientTaskActive = true
        needsForegroundActivitySessionRebuild = false
        lastAuthStatus = locationManager.authorizationStatus
        lastLocationCallbackAt = 0
        subscriptionActivatedAt = 0
        installObserversIfNeeded()

        renewBackgroundTask(name: "Reloc.SessionStartup")
        startWatchdog()
        emitStatus("keepalive_prepared")
    }

    /// Activates the navigation-grade CoreLocation subscription to trigger iAP2 `0xFFFA` immediately
    /// and sustain multi-hour background execution without any audio playback.
    public func activateLocationSubscription(forceRestart: Bool = true) {
        guard isActive else { return }
        locationSubscriptionActive = true
        if subscriptionActivatedAt == 0 {
            subscriptionActivatedAt = Self.monotonicNow
        }
        let inBackground = UIApplication.shared.applicationState == .background
        // Never tear down an active CoreLocation assertion while in the background;
        // dropping it surrenders our only background execution grant and causes OS suspension.
        let safeForceRestart = forceRestart && !inBackground
        if inBackground && isLocationUpdating {
            nudgeLocationSubscription()
        } else {
            startBackgroundLocation(forceRestart: safeForceRestart)
        }
        emitStatus("keepalive_location_activated")
    }

    /// Gently nudges `locationd` to re-evaluate the external MFi GPS provider without stopping
    /// updates or invalidating `CLBackgroundActivitySession` (prevents spurious `0xFFFC` drops).
    public func nudgeLocationSubscription() {
        guard isActive else { return }
        locationSubscriptionActive = true
        let status = locationManager.authorizationStatus
        guard status == .authorizedAlways || status == .authorizedWhenInUse else {
            startBackgroundLocation(forceRestart: false)
            return
        }
        startBackgroundActivitySessionIfAvailable()
        locationManager.allowsBackgroundLocationUpdates = true
        locationManager.pausesLocationUpdatesAutomatically = false
        locationManager.showsBackgroundLocationIndicator = showsBackgroundIndicator
        accuracyPulseGeneration &+= 1
        let pulseGen = accuracyPulseGeneration
        locationManager.desiredAccuracy = kCLLocationAccuracyBest
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            guard let self,
                  self.isActive,
                  self.locationSubscriptionActive,
                  self.accuracyPulseGeneration == pulseGen else { return }
            let currentStatus = self.locationManager.authorizationStatus
            guard currentStatus == .authorizedAlways || currentStatus == .authorizedWhenInUse else { return }
            self.applyEffectiveActivityType(pulseIfAirborne: true)
            self.locationManager.desiredAccuracy = kCLLocationAccuracyBestForNavigation
            self.locationManager.startUpdatingLocation()
            self.isLocationUpdating = true
            self.emitStatus("keepalive_location_nudged")
        }
    }

    /// Forces a hard restart of CoreLocation subscription in the foreground only.
    /// While in the background, degrades to a non-destructive accuracy nudge so iOS never
    /// suspends the process for dropping its sole background location assertion.
    public func pulseLocationSubscription() {
        guard isActive else { return }
        locationSubscriptionActive = true
        if UIApplication.shared.applicationState == .background {
            nudgeLocationSubscription()
            return
        }
        renewBackgroundTask(name: "Reloc.LocationPulse")
        locationManager.stopUpdatingLocation()
        isLocationUpdating = false
        invalidateBackgroundActivitySession()

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            guard let self, self.isActive, self.locationSubscriptionActive else { return }
            self.startBackgroundLocation(forceRestart: false)
            self.emitStatus("keepalive_location_pulsed")
        }
    }

    /// Acquires a bounded OS background task (~25–30s) before jumping to iOS Settings to toggle
    /// global Location Services OFF for 7 seconds (coupled with active PiP, this bridges the brief
    /// window where Location Services is disabled without ever playing silent audio).
    public func beginTransientBackgroundBridge(reason: String = "Reloc.LocationRefresh") {
        guard isActive else { return }
        keepTransientTaskActive = true
        renewBackgroundTask(name: reason)
        emitStatus("keepalive_bridge_armed")
    }

    /// Releases any temporary background task bridge once Location Services & accessory lock recover.
    public func endTransientBackgroundBridge() {
        keepTransientTaskActive = false
        if isLocationUpdating {
            endBackgroundTask()
        }
    }

    public func stop() {
        isActive = false
        locationSubscriptionActive = false
        isLocationUpdating = false
        keepTransientTaskActive = false
        needsForegroundActivitySessionRebuild = false
        lastLocationCallbackAt = 0
        subscriptionActivatedAt = 0
        accuracyPulseGeneration &+= 1
        stopWatchdog()

        // Reset activityType BEFORE stopUpdatingLocation() so locationd immediately
        // unregisters Notification 0x1d (hasAirborneClient = 0) for instant real-location recovery.
        locationManager.activityType = .otherNavigation
        locationManager.stopUpdatingLocation()
        locationManager.allowsBackgroundLocationUpdates = false
        locationManager.showsBackgroundLocationIndicator = false

        invalidateBackgroundActivitySession()
        endBackgroundTask()
    }

    /// Call after global Location Services is toggled OFF -> ON (e.g. `0xFFFC` -> `0xFFFA`),
    /// because turning Location Services off invalidates the previous `CLBackgroundActivitySession`.
    /// Returns `true` when the refresh executed, or `false` if skipped/throttled by cooldown.
    @discardableResult
    public func refreshAfterLocationToggle(force: Bool = false) -> Bool {
        guard isActive else { return false }
        let status = locationManager.authorizationStatus
        // Ignore early 0xFFFA callbacks while CoreLocation still reports denied/restricted;
        // restarting CLBackgroundActivitySession before authorization recovers causes a 0xFFFC/0xFFFA bounce loop.
        guard status == .authorizedAlways || status == .authorizedWhenInUse else { return false }
        let now = Self.monotonicNow
        let minCooldown: TimeInterval = force ? 0.15 : 1.5
        guard now - lastRefreshToggleAt >= minCooldown else { return false }
        lastRefreshToggleAt = now
        locationSubscriptionActive = true

        if #available(iOS 17.0, *), shouldHoldBackgroundActivitySession {
            if backgroundActivitySession != nil {
                // Overlap replacement (1 -> 2 -> 1) so active session count never drops to 0.
                let previous = backgroundActivitySession as? CLBackgroundActivitySession
                let replacement = CLBackgroundActivitySession()
                backgroundActivitySession = replacement
                needsForegroundActivitySessionRebuild = (UIApplication.shared.applicationState != .active)
                previous?.invalidate()
            } else {
                startBackgroundActivitySessionIfAvailable()
            }
        } else {
            startBackgroundActivitySessionIfAvailable()
        }

        startBackgroundLocation(forceRestart: false)
        accuracyPulseGeneration &+= 1
        let pulseGen = accuracyPulseGeneration
        locationManager.desiredAccuracy = kCLLocationAccuracyBest
        locationManager.startUpdatingLocation()
        isLocationUpdating = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.10) { [weak self] in
            guard let self,
                  self.isActive,
                  self.locationSubscriptionActive,
                  self.accuracyPulseGeneration == pulseGen else { return }
            let currentStatus = self.locationManager.authorizationStatus
            guard currentStatus == .authorizedAlways || currentStatus == .authorizedWhenInUse else { return }
            self.applyEffectiveActivityType(pulseIfAirborne: true)
            self.locationManager.desiredAccuracy = kCLLocationAccuracyBestForNavigation
            self.locationManager.startUpdatingLocation()
            self.isLocationUpdating = true
        }
        emitStatus("keepalive_refreshed")
        return true
    }

    /// Enables or disables the system Dynamic Island / status bar background location indicator.
    /// When disabled, avoids holding `CLBackgroundActivitySession` (which forces the blue pill on iOS 17+)
    /// and sets `showsBackgroundLocationIndicator = false` (fully hidden when Always permission is granted).
    public func setBackgroundIndicatorEnabled(_ enabled: Bool) {
        guard showsBackgroundIndicator != enabled else { return }
        showsBackgroundIndicator = enabled
        guard isActive, locationSubscriptionActive else {
            if !enabled {
                locationManager.showsBackgroundLocationIndicator = false
                invalidateBackgroundActivitySession()
            }
            return
        }
        locationManager.showsBackgroundLocationIndicator = enabled
        if shouldHoldBackgroundActivitySession {
            startBackgroundActivitySessionIfAvailable()
        } else {
            invalidateBackgroundActivitySession()
            let status = locationManager.authorizationStatus
            if status == .authorizedAlways || status == .authorizedWhenInUse {
                locationManager.allowsBackgroundLocationUpdates = true
                locationManager.pausesLocationUpdatesAutomatically = false
                locationManager.showsBackgroundLocationIndicator = false
                locationManager.startUpdatingLocation()
                isLocationUpdating = true
            }
        }
        emitStatus("keepalive_indicator_updated")
    }

    /// Enables or disables `.airborne` activityType anti-screening registration with `locationd`.
    public func setAirborneAntiScreeningEnabled(_ enabled: Bool) {
        guard airborneAntiScreeningEnabled != enabled else { return }
        airborneAntiScreeningEnabled = enabled
        if isActive && locationSubscriptionActive {
            applyEffectiveActivityType(pulseIfAirborne: true)
            emitStatus("keepalive_activity_type_updated")
        } else if !enabled {
            locationManager.activityType = .otherNavigation
        }
    }

    /// Applies `.airborne` when active, enabled, authorized, and at full accuracy; otherwise
    /// `.otherNavigation`. Pulsing `.otherNavigation` -> `.airborne` forces CoreLocation to emit
    /// `kCLConnectionMessageActivityType = 5` XPC so `locationd` re-registers `Notification 0x1d`
    /// even after global Location Services toggles.
    private func applyEffectiveActivityType(pulseIfAirborne: Bool) {
        let status = locationManager.authorizationStatus
        let authorized = (status == .authorizedAlways || status == .authorizedWhenInUse)
        let fullAccuracy = (locationManager.accuracyAuthorization == .fullAccuracy)
        let wantAirborne = isActive && airborneAntiScreeningEnabled && authorized && fullAccuracy

        if wantAirborne {
            if pulseIfAirborne || locationManager.activityType != .airborne {
                locationManager.activityType = .otherNavigation
                locationManager.activityType = .airborne
            }
        } else if locationManager.activityType != .otherNavigation {
            locationManager.activityType = .otherNavigation
        }
    }

    // MARK: - Background Location Keep-Alive

    /// Holds `CLBackgroundActivitySession` whenever the user enables the indicator OR has not yet
    /// granted Always authorization, preventing OS background suspension under WhenInUse.
    private var shouldHoldBackgroundActivitySession: Bool {
        showsBackgroundIndicator || locationManager.authorizationStatus != .authorizedAlways
    }

    private func startBackgroundActivitySessionIfAvailable() {
        let status = locationManager.authorizationStatus
        guard status == .authorizedAlways || status == .authorizedWhenInUse else {
            needsForegroundActivitySessionRebuild = false
            invalidateBackgroundActivitySession()
            return
        }
        guard shouldHoldBackgroundActivitySession else {
            needsForegroundActivitySessionRebuild = false
            invalidateBackgroundActivitySession()
            return
        }
        if #available(iOS 17.0, *), backgroundActivitySession == nil {
            backgroundActivitySession = CLBackgroundActivitySession()
            needsForegroundActivitySessionRebuild = (UIApplication.shared.applicationState != .active)
        }
    }

    private func invalidateBackgroundActivitySession() {
        let hadSession = (backgroundActivitySession != nil)
        if #available(iOS 17.0, *) {
            (backgroundActivitySession as? CLBackgroundActivitySession)?.invalidate()
        }
        backgroundActivitySession = nil
        needsForegroundActivitySessionRebuild = false
        if hadSession && isActive && isLocationUpdating {
            let status = locationManager.authorizationStatus
            if status == .authorizedAlways || status == .authorizedWhenInUse {
                locationManager.showsBackgroundLocationIndicator = showsBackgroundIndicator
                locationManager.startUpdatingLocation()
            }
        }
    }

    private func startBackgroundLocation(forceRestart: Bool = false) {
        let status = locationManager.authorizationStatus
        if status == .notDetermined {
            locationManager.requestAlwaysAuthorization()
        } else if status == .authorizedWhenInUse, !hasRequestedAlwaysUpgrade {
            hasRequestedAlwaysUpgrade = true
            locationManager.requestAlwaysAuthorization()
        }

        if forceRestart {
            locationManager.stopUpdatingLocation()
            isLocationUpdating = false
            invalidateBackgroundActivitySession()
        }

        guard status == .authorizedWhenInUse || status == .authorizedAlways else {
            return
        }

        startBackgroundActivitySessionIfAvailable()
        accuracyPulseGeneration &+= 1
        locationManager.desiredAccuracy = kCLLocationAccuracyBestForNavigation
        locationManager.distanceFilter = kCLDistanceFilterNone
        applyEffectiveActivityType(pulseIfAirborne: true)
        locationManager.allowsBackgroundLocationUpdates = true
        locationManager.pausesLocationUpdatesAutomatically = false
        locationManager.showsBackgroundLocationIndicator = showsBackgroundIndicator
        if !isLocationUpdating {
            locationManager.startUpdatingLocation()
            isLocationUpdating = true
            if subscriptionActivatedAt == 0 {
                subscriptionActivatedAt = Self.monotonicNow
            }
        }
    }

    private func emitStatus(_ event: String, appStateOverride: String? = nil) {
        let statusName: String
        switch locationManager.authorizationStatus {
        case .authorizedAlways: statusName = "always"
        case .authorizedWhenInUse: statusName = "when_in_use"
        case .denied: statusName = "denied"
        case .restricted: statusName = "restricted"
        case .notDetermined: statusName = "not_determined"
        @unknown default: statusName = "unknown"
        }
        let activityTypeName: String
        switch locationManager.activityType {
        case .airborne: activityTypeName = "airborne"
        case .otherNavigation: activityTypeName = "other_navigation"
        default: activityTypeName = "other"
        }
        let appState = appStateOverride ?? (UIApplication.shared.applicationState == .background ? "background" : "foreground")
        onDiagnostic?(event, [
            "auth": statusName,
            "accuracy": locationManager.accuracyAuthorization == .fullAccuracy ? "full" : "reduced",
            "mode": "location_only",
            "activity_type": activityTypeName,
            "indicator": showsBackgroundIndicator,
            "app_state": appState,
        ])
    }

    // MARK: - Transient Background Task & Low-Wakeup Health Watchdog

    private func renewBackgroundTask(name: String) {
        let previousBox = backgroundTaskBox
        let newBox = TaskIDBox()
        let newID = UIApplication.shared.beginBackgroundTask(withName: name) { [weak self] in
            // UIKit invokes the expiration handler synchronously on the main thread.
            MainActor.assumeIsolated {
                let expiredID = newBox.id
                guard expiredID != .invalid else { return }
                newBox.id = .invalid
                UIApplication.shared.endBackgroundTask(expiredID)
                if self?.backgroundTaskID == expiredID {
                    self?.backgroundTaskID = .invalid
                    self?.backgroundTaskBox = nil
                }
            }
        }
        if newID != .invalid {
            newBox.id = newID
            backgroundTaskID = newID
            backgroundTaskBox = newBox
            if let previousBox, previousBox.id != .invalid {
                let oldID = previousBox.id
                previousBox.id = .invalid
                if oldID != newID {
                    UIApplication.shared.endBackgroundTask(oldID)
                }
            }
        }
    }

    private func endBackgroundTask() {
        if let box = backgroundTaskBox, box.id != .invalid {
            let oldID = box.id
            box.id = .invalid
            UIApplication.shared.endBackgroundTask(oldID)
        } else if backgroundTaskID != .invalid {
            UIApplication.shared.endBackgroundTask(backgroundTaskID)
        }
        backgroundTaskBox = nil
        backgroundTaskID = .invalid
    }

    /// Low-wakeup 30s health check with generous 5s timer leeway so iOS coalesces CPU wakeups.
    /// Only touches `CLLocationManager` if updates genuinely stalled for > 25s or stopped.
    private func startWatchdog() {
        stopWatchdog()
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + 30.0, repeating: 30.0, leeway: .seconds(5))
        timer.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.isActive, self.locationSubscriptionActive else { return }
                let status = self.locationManager.authorizationStatus
                guard status == .authorizedAlways || status == .authorizedWhenInUse else { return }

                let referenceTime = self.lastLocationCallbackAt > 0
                    ? self.lastLocationCallbackAt
                    : self.subscriptionActivatedAt
                let stalled = referenceTime > 0
                    && (Self.monotonicNow - referenceTime) >= 25.0
                if !self.isLocationUpdating {
                    self.startBackgroundLocation(forceRestart: false)
                    self.emitStatus("keepalive_location_restarted")
                } else if stalled {
                    self.nudgeLocationSubscription()
                    self.emitStatus("keepalive_location_stalled_nudged")
                }
            }
        }
        timer.resume()
        watchdogTimer = timer
    }

    private func stopWatchdog() {
        watchdogTimer?.cancel()
        watchdogTimer = nil
    }

    private func installObserversIfNeeded() {
        guard !observersInstalled else { return }
        observersInstalled = true

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleDidEnterBackground),
            name: UIApplication.didEnterBackgroundNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleWillEnterForeground),
            name: UIApplication.willEnterForegroundNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleDidBecomeActive),
            name: UIApplication.didBecomeActiveNotification,
            object: nil
        )
    }

    @objc private func handleDidEnterBackground() {
        guard isActive else { return }
        if locationSubscriptionActive {
            startBackgroundLocation(forceRestart: false)
        } else {
            renewBackgroundTask(name: "Reloc.BackgroundTransition")
        }
        emitStatus("app_background", appStateOverride: "background")
    }

    private func rebuildBackgroundActivitySessionIfNeededInForeground() {
        guard needsForegroundActivitySessionRebuild else { return }
        guard UIApplication.shared.applicationState == .active else { return }
        let status = locationManager.authorizationStatus
        guard status == .authorizedAlways || status == .authorizedWhenInUse else {
            needsForegroundActivitySessionRebuild = false
            invalidateBackgroundActivitySession()
            return
        }
        guard shouldHoldBackgroundActivitySession else {
            needsForegroundActivitySessionRebuild = false
            invalidateBackgroundActivitySession()
            return
        }
        if #available(iOS 17.0, *) {
            // Overlap replacement (1 -> 2 -> 1) before invalidating the old session so active count never drops to 0.
            let previous = backgroundActivitySession as? CLBackgroundActivitySession
            let replacement = CLBackgroundActivitySession()
            backgroundActivitySession = replacement
            needsForegroundActivitySessionRebuild = false
            previous?.invalidate()
        } else {
            needsForegroundActivitySessionRebuild = false
        }
    }

    @objc private func handleWillEnterForeground() {
        guard isActive else { return }
        if locationSubscriptionActive {
            rebuildBackgroundActivitySessionIfNeededInForeground()
            startBackgroundLocation(forceRestart: false)
            if !keepTransientTaskActive {
                endBackgroundTask()
            }
        }
        emitStatus("app_foreground", appStateOverride: "foreground")
        onForegroundResume?()
    }

    @objc private func handleDidBecomeActive() {
        guard isActive, locationSubscriptionActive else { return }
        rebuildBackgroundActivitySessionIfNeededInForeground()
    }

    // MARK: - CLLocationManagerDelegate

    public nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let newStatus = manager.authorizationStatus
        let newAccuracy = manager.accuracyAuthorization
        Task { @MainActor in
            self.onAuthorizationChange?(newStatus, newAccuracy)
            guard self.isActive else { return }
            let recovered = (self.lastAuthStatus == .denied || self.lastAuthStatus == .restricted)
                && (newStatus == .authorizedAlways || newStatus == .authorizedWhenInUse)
            self.lastAuthStatus = newStatus
            if newStatus == .denied || newStatus == .restricted {
                self.accuracyPulseGeneration &+= 1
                self.locationManager.activityType = .otherNavigation
                self.locationManager.stopUpdatingLocation()
                self.isLocationUpdating = false
                self.lastRefreshToggleAt = 0
                self.invalidateBackgroundActivitySession()
            } else if recovered {
                if !self.refreshAfterLocationToggle(force: false) {
                    self.applyEffectiveActivityType(pulseIfAirborne: newAccuracy == .fullAccuracy)
                }
            } else if self.locationSubscriptionActive {
                self.startBackgroundLocation(forceRestart: false)
                if newStatus != .authorizedAlways && newStatus != .authorizedWhenInUse {
                    self.applyEffectiveActivityType(pulseIfAirborne: false)
                }
            }
        }
    }

    public nonisolated func locationManagerDidPauseLocationUpdates(_ manager: CLLocationManager) {
        Task { @MainActor in
            guard self.isActive, self.locationSubscriptionActive else { return }
            self.isLocationUpdating = false
            self.startBackgroundLocation(forceRestart: false)
            self.emitStatus("keepalive_location_resumed_after_pause")
        }
    }

    public nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let loc = locations.last else { return }
        Task { @MainActor in
            self.lastLocationCallbackAt = Self.monotonicNow
            if !self.keepTransientTaskActive && self.backgroundTaskID != .invalid {
                self.endBackgroundTask()
            }
            self.onLocationUpdate?(loc)
        }
    }

    public nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        // Ignore transient CoreLocation errors while background location keep-alive runs.
    }
}
