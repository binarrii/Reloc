import Combine
import CoreLocation
import Foundation
import MapKit
import SwiftUI
import UIKit

public enum InjectionPhase: Equatable, Sendable {
    case idle
    case connecting
    case waitingSubscription
    case injectingPendingLock
    case activeConfirmed
}

@MainActor
public final class RelocViewModel: ObservableObject {
    public static let shared = RelocViewModel()

    public let store = CredentialStore()
    public let coreLocation = LiveCoreLocationMonitor()
    private let keepAlive = BackgroundKeepAlive()
    private let geocoder = CLGeocoder()
    private var cancellables = Set<AnyCancellable>()

    @Published public var selectedTab: Int = 0

    @Published public var intervalSeconds: Double {
        didSet { store.intervalSeconds = intervalSeconds }
    }
    @Published public var durationSeconds: Double {
        didSet { store.durationSeconds = durationSeconds }
    }
    @Published public var gcj02CorrectionEnabled: Bool {
        didSet {
            store.gcj02CorrectionEnabled = gcj02CorrectionEnabled
            rebuildCachedRouteMapCoordinates()
        }
    }
    @Published public var microJitterEnabled: Bool {
        didSet {
            store.microJitterEnabled = microJitterEnabled
            session?.setMicroJitterEnabled(microJitterEnabled)
        }
    }
    @Published public var airborneAntiScreeningEnabled: Bool {
        didSet {
            store.airborneAntiScreeningEnabled = airborneAntiScreeningEnabled
            keepAlive.setAirborneAntiScreeningEnabled(airborneAntiScreeningEnabled)
        }
    }
    @Published public var backgroundLocationIndicatorEnabled: Bool {
        didSet {
            store.backgroundLocationIndicatorEnabled = backgroundLocationIndicatorEnabled
            keepAlive.setBackgroundIndicatorEnabled(backgroundLocationIndicatorEnabled)
        }
    }
    @Published public var appearanceMode: AppAppearanceMode {
        didSet { store.appearanceMode = appearanceMode }
    }
    @Published public var appLanguage: AppLanguage {
        didSet {
            store.appLanguage = appLanguage
            Self.applyLayoutDirection(isRTL: appLanguage.isRTL)
            if !isCurrentInspectedFavorite {
                reverseGeocode(wgsLocation: inspectedLocation)
            }
        }
    }

    public static func applyLayoutDirection(isRTL: Bool) {
        let semantic: UISemanticContentAttribute = isRTL ? .forceRightToLeft : .forceLeftToRight
        UIView.appearance().semanticContentAttribute = semantic
        UINavigationBar.appearance().semanticContentAttribute = semantic
        UITabBar.appearance().semanticContentAttribute = semantic
        for scene in UIApplication.shared.connectedScenes {
            guard let windowScene = scene as? UIWindowScene else { continue }
            for window in windowScene.windows {
                window.semanticContentAttribute = semantic
                window.rootViewController?.view.semanticContentAttribute = semantic
            }
        }
    }
    @Published public var mapStyle: MapDisplayStyle {
        didSet { store.mapStyle = mapStyle }
    }
    @Published public var mapSource: MapSource {
        didSet {
            store.mapSource = mapSource
            rebuildCachedRouteMapCoordinates()
        }
    }
    @Published public var refreshCountdownPreset: RefreshCountdownPreset {
        didSet { store.refreshCountdownPreset = refreshCountdownPreset }
    }
    @Published public var locationServicesShortcutName: String {
        didSet { store.locationServicesShortcutName = locationServicesShortcutName }
    }

    // MARK: - Target & Selected Location (WGS-84)
    /// The location currently being sent to the iPhone (or ready to send).
    @Published public var targetLocation: TargetLocation {
        didSet {
            store.lastTargetLocation = targetLocation
            pushLocationToSession()
        }
    }
    /// Candidate pin dropped on the map while a session is already active (allows browsing before tapping Update).
    @Published public var pendingLocation: TargetLocation?
    @Published public var selectedPlaceName: String = L10n.tr("map.selected_place") {
        didSet { persistActiveTargetNameIfApplicable() }
    }
    @Published public var selectedPlaceAddress: String = "" {
        didSet { persistActiveTargetAddressIfApplicable() }
    }
    @Published public private(set) var isResolvingAddress: Bool = false

    // MARK: - Favorites, Recents (30), Saved Routes, & Recovery
    @Published public var favorites: [FavoriteLocation] = []
    @Published public var recents: [RecentLocation] = []
    @Published public var savedRoutes: [SavedRoute] = []
    @Published public var interruptedSession: InterruptedSessionRecord?

    // MARK: - Trajectory / Route Simulation State
    @Published public var controlMode: LocationControlMode = .fixed {
        didSet {
            if controlMode != .route {
                isFreehandDrawing = false
            }
        }
    }
    @Published public var routeCreationMode: RouteCreationMode = .road {
        didSet {
            if routeCreationMode == .road {
                isFreehandDrawing = false
            } else if routeCreationMode == .freehand && !isRouteSessionActive && plannedRoutePoints.count < 2 {
                isFreehandDrawing = true
            }
        }
    }
    @Published public var isFreehandDrawing = false {
        didSet {
            if !isFreehandDrawing {
                isFreehandAppending = false
            }
        }
    }
    @Published public var isFreehandAppending = false
    @Published public var activeSavedRouteID: UUID? = nil
    @Published public var routeWaypoints: [RouteWaypoint] = [] {
        didSet { rebuildCachedRouteMapCoordinates() }
    }
    @Published public var plannedRoutePoints: [RoutePoint] = [] {
        didSet { rebuildCachedRouteMapCoordinates() }
    }
    @Published public var plannedRouteDistanceMeters: Double = 0
    @Published public var isPlanningRoute = false
    @Published public var routePlanningNotice: String?
    @Published public var importedRouteTitle: String?
    @Published public var pendingCameraFocus: CLLocationCoordinate2D?
    private var freehandBasePoints: [RoutePoint] = []
    private var freehandUndoStack: [[RoutePoint]] = []
    private var isCurrentRouteImportedGPX = false
    private var importedGPXWaypoints: [RouteWaypoint] = []
    private var cachedRouteMapPolyline: [CLLocationCoordinate2D] = []
    private var cachedRouteMapWaypoints: [CLLocationCoordinate2D] = []
    public var isCurrentRouteFreehand: Bool {
        routeCreationMode == .freehand || !freehandBasePoints.isEmpty
    }
    public var canUndoFreehandRoute: Bool {
        !freehandBasePoints.isEmpty || !freehandUndoStack.isEmpty
    }
    public var canContinueFreehandRoute: Bool {
        !isRouteSessionActive && !freehandBasePoints.isEmpty
    }
    public var freehandContinuationHeadMapCoordinate: CLLocationCoordinate2D? {
        guard isFreehandDrawing, isFreehandAppending, let first = freehandBasePoints.first else {
            return nil
        }
        return toMapCoordinate(first.coordinate)
    }
    public var freehandContinuationTailMapCoordinate: CLLocationCoordinate2D? {
        guard isFreehandDrawing, isFreehandAppending, freehandBasePoints.count >= 2 else {
            return nil
        }
        if freehandBasePoints.count >= 3,
           let first = freehandBasePoints.first,
           let last = freehandBasePoints.last,
           RouteGeometry.distanceMeters(from: first, to: last) < 2.5 {
            return toMapCoordinate(freehandBasePoints[freehandBasePoints.count - 2].coordinate)
        }
        return freehandBasePoints.last.map { toMapCoordinate($0.coordinate) }
    }
    @Published public var routePreset: RouteTransportPreset {
        didSet {
            store.routePreset = routePreset
            if oldValue != routePreset {
                if !suppressRouteReplan {
                    routeSpeedMps = routePreset.defaultSpeedMps
                }
                session?.setTrajectoryPreset(routePreset)
                if !suppressRouteReplan && !isRouteSessionActive && freehandBasePoints.isEmpty && routeWaypoints.count >= 2 && !oldValue.hasSameRoadTopology(as: routePreset) {
                    replanCurrentRoute()
                }
            }
        }
    }
    @Published public var routeSpeedMps: Double {
        didSet {
            scheduleSpeedPersistence()
            session?.setTrajectorySpeed(routeSpeedMps)
        }
    }
    @Published public var routeLoopMode: RouteLoopMode {
        didSet {
            store.routeLoopMode = routeLoopMode
            session?.setTrajectoryLoopMode(routeLoopMode)
            if !suppressRouteReplan && !isRouteSessionActive {
                if !freehandBasePoints.isEmpty {
                    rebuildFreehandRouteForLoopMode()
                } else if routeWaypoints.count >= 3 && (oldValue == .loop || routeLoopMode == .loop) {
                    replanCurrentRoute()
                }
            }
        }
    }
    @Published public var routeRealisticMotionEnabled: Bool {
        didSet {
            store.routeRealisticMotionEnabled = routeRealisticMotionEnabled
            session?.setTrajectoryRealisticMotion(routeRealisticMotionEnabled)
        }
    }
    @Published public var routeStopGoalKind: RouteStopGoalKind {
        didSet { store.routeStopGoalKind = routeStopGoalKind }
    }
    @Published public var routeTargetDistanceKm: Double {
        didSet { store.routeTargetDistanceKm = routeTargetDistanceKm }
    }
    @Published public var routeTargetLaps: Int {
        didSet { store.routeTargetLaps = routeTargetLaps }
    }
    @Published public var routeBriefStopsEnabled: Bool {
        didSet {
            store.routeBriefStopsEnabled = routeBriefStopsEnabled
            session?.setTrajectoryBriefStops(routeBriefStopsEnabled)
        }
    }
    @Published public var routeStartProgress: Double = 0.0
    @Published public var trajectoryProgress: TrajectoryProgress?
    @Published public var isRouteSessionActive = false

    // MARK: - Joystick (Free-Roam) Simulation State
    @Published public var joystickSpeedMps: Double {
        didSet {
            scheduleSpeedPersistence()
            session?.setJoystickSpeed(joystickSpeedMps)
        }
    }
    @Published public var joystickCruiseLocked = false
    @Published public var isJoystickSessionActive = false
    @Published public var joystickProgress: JoystickProgress?

    // MARK: - Altitude Resolution
    @Published public var isResolvingAltitude = false

    // MARK: - Session & Diagnostics
    @Published public var snapshot = SessionSnapshot()
    @Published public var injectionPhase: InjectionPhase = .idle
    @Published public var isAccessoryLocationConfirmed = false
    @Published public var needsLocationServiceRefresh = false
    @Published public var isLocationRefreshGuideActive = false
    @Published public var isRestoringRealLocation = false
    @Published public var needsRestoreLocationRefresh = false
    @Published public var realLocationRestoredNotice = false
    @Published public private(set) var locationAuthorizationStatus: CLAuthorizationStatus = .notDetermined
    @Published public private(set) var isLocationReducedAccuracy = false
    @Published public private(set) var cellularSnapshot = CellularLinkSnapshot()
    @Published public var events: [ProtocolEvent] = []
    @Published public var alertMessage: String?
    @Published public var showLocationShortcutSetupSheet = false
    @Published public var locationShortcutMissingTriggered = false

    private var mfiSigner: RLMFiSigner?
    private var session: AccessoryLocationSession?
    /// Real location cached within 24h, used strictly for stop-time accuracy degradation.
    private var freshRealLocationForDegrade: TargetLocation?
    /// Real location cached within 30 days, used for >15 km distant detection (UI, PiP auto 18s, high-authority NMEA).
    private var lastKnownRealLocation: TargetLocation?
    private var lastPersistedRealLocation: TargetLocation?
    private let cellularMonitor = CellularStateMonitor()
    private var lastCellularSnapshot: CellularLinkSnapshot?
    private var isAppInForeground = true
    private var pendingBackgroundSnapshot: SessionSnapshot?
    private var pendingBackgroundTrajectoryProgress: TrajectoryProgress?
    private var pendingBackgroundJoystickProgress: JoystickProgress?
    private var routePlanningTask: Task<Void, Never>?
    private var routePlanningGeneration: Int = 0
    private var suppressRouteReplan = false
    private var speedPersistTask: Task<Void, Never>?
    private var incomingURLTask: Task<Void, Never>?
    private var subscriptionPulseTask: Task<Void, Never>?
    private var lockWatchdogTask: Task<Void, Never>?
    private var confirmedLivenessTask: Task<Void, Never>?
    private var cooldownSubscriptionRetryTask: Task<Void, Never>?
    private var postRefreshRecoveryTask: Task<Void, Never>?
    private var unexpectedStopRecoveryTask: Task<Void, Never>?
    private var refreshCountdownTask: Task<Void, Never>?
    private var locationStopDebounceTask: Task<Void, Never>?
    private var locationRefreshSawDisabled = false
    private var locationRefreshRecoveryTriggered = false
    private var locationRefreshRetryCount = 0
    private var consecutiveLockLossCount = 0
    private var consecutiveLockConfirmCount = 0
    private var lastConfirmSampleTimestamp: Date?
    private var lastConfirmSampleUptime: TimeInterval = 0
    private var lockEpochStartDate = Date()
    private var lastAccessoryTelemetryUptime: TimeInterval = 0
    private var lastAccessoryVerticalAccuracy: Double?
    private var consecutiveVertAccIncreases = 0
    private var lastPreFreezeShieldUptime: TimeInterval = 0
    private var lastAccessoryReportedCoordinate: CLLocationCoordinate2D?
    private var freezeAnchorCoordinate: CLLocationCoordinate2D?
    private var frozenHighVertAccStreak = 0
    private var consecutivePinnedWhileMovingCount = 0
    private var lastAutoReconnectAt: TimeInterval = 0
    private let autoReconnectCooldownSeconds: TimeInterval = 30.0
    private var loggedReducedAccuracyForSession = false
    private var restoreTask: Task<Void, Never>?
    private var restoreNoticeTask: Task<Void, Never>?
    private var isRestoreRefreshGuideActive = false
    private var lastRestoreAuthStatus: CLAuthorizationStatus = .notDetermined
    private var pendingManualFallbackIsRestore = false
    private var lastShortcutBridgeLaunchUptime: TimeInterval = 0
    private var geocodeTask: Task<Void, Never>?
    private var geocodeGeneration: Int = 0
    private var activeReverseGeocodeCleanup: (() -> Void)?
    private var elevationTask: Task<Void, Never>?
    private var elevationGeneration: Int = 0

    public var isAlwaysLocationAuthorized: Bool {
        locationAuthorizationStatus == .authorizedAlways
    }

    /// Distance in meters between the device's last known real location and the inspected/active target.
    public var distanceFromRealLocationMeters: Double? {
        let real: TargetLocation?
        if let cached = lastKnownRealLocation {
            real = cached
        } else if let latest = coreLocation.latest, latest.isProducedByAccessory == false {
            real = TargetLocation(latitude: latest.latitude, longitude: latest.longitude, altitude: latest.altitude)
        } else {
            real = nil
        }
        guard let real else { return nil }
        let target: TargetLocation
        if snapshot.isRunning {
            target = session?.currentComparisonLocation() ?? targetLocation
        } else if controlMode == .route, let startPt = RouteGeometry.samplePoint(along: plannedRoutePoints, atProgress: routeStartProgress) {
            target = TargetLocation(latitude: startPt.latitude, longitude: startPt.longitude, altitude: startPt.altitude)
        } else {
            target = inspectedLocation
        }
        return RouteGeometry.distanceMeters(
            lat1: real.latitude,
            lon1: real.longitude,
            lat2: target.latitude,
            lon2: target.longitude
        )
    }

    /// True when the inspected pre-start target is > 15 km from the device's known real location.
    public var isInspectedLocationDistant: Bool {
        (distanceFromRealLocationMeters ?? 0) > 15_000.0
    }

    /// True when the active target is > 15 km from the device's last known real location,
    /// where iOS `CLNmeaScreener` will reject accessory NMEA whenever Wi-Fi/Cell scanning runs.
    public var isDistantFromRealLocation: Bool {
        guard let real = lastKnownRealLocation else { return false }
        let expected = session?.currentComparisonLocation() ?? targetLocation
        let dist = RouteGeometry.distanceMeters(
            lat1: real.latitude,
            lon1: real.longitude,
            lat2: expected.latitude,
            lon2: expected.longitude
        )
        return dist > 15_000.0
    }

    /// Effective PiP refresh countdown seconds (honoring Auto distant/cellular escalation or user override).
    public var effectiveRefreshCountdownSeconds: Int {
        refreshCountdownPreset.effectiveSeconds(
            isDistant: isDistantFromRealLocation || isInspectedLocationDistant || lastKnownRealLocation == nil,
            isCellularActive: cellularSnapshot.isCellularBearerActive
        )
    }

    public var effectiveRouteTargetDistanceMeters: Double? {
        routeStopGoalKind == .distance ? max(200.0, routeTargetDistanceKm * 1000.0) : nil
    }

    public var effectiveRouteTargetLaps: Int? {
        routeStopGoalKind == .laps && routeLoopMode != .once ? max(1, routeTargetLaps) : nil
    }

    public init() {
        self.intervalSeconds = store.intervalSeconds
        self.durationSeconds = store.durationSeconds
        self.gcj02CorrectionEnabled = store.gcj02CorrectionEnabled
        self.microJitterEnabled = store.microJitterEnabled
        self.airborneAntiScreeningEnabled = store.airborneAntiScreeningEnabled
        self.backgroundLocationIndicatorEnabled = store.backgroundLocationIndicatorEnabled
        self.appearanceMode = store.appearanceMode
        self.appLanguage = store.appLanguage
        self.mapStyle = store.mapStyle
        self.mapSource = store.mapSource
        self.refreshCountdownPreset = store.refreshCountdownPreset
        self.locationServicesShortcutName = store.locationServicesShortcutName
        self.targetLocation = store.lastTargetLocation
        let initialPreset = store.routePreset
        self.routePreset = initialPreset
        self.routeSpeedMps = store.routeSpeedMps
        self.routeLoopMode = store.routeLoopMode
        self.routeRealisticMotionEnabled = store.routeRealisticMotionEnabled
        self.routeStopGoalKind = store.routeStopGoalKind
        self.routeTargetDistanceKm = store.routeTargetDistanceKm
        self.routeTargetLaps = store.routeTargetLaps
        self.routeBriefStopsEnabled = store.routeBriefStopsEnabled
        self.joystickSpeedMps = store.joystickSpeedMps
        self.favorites = store.loadFavorites()
        self.recents = store.loadRecents()
        self.savedRoutes = store.loadSavedRoutes()
        self.interruptedSession = store.loadInterruptedSession()
        self.locationAuthorizationStatus = coreLocation.authorizationStatus
        self.isLocationReducedAccuracy = coreLocation.isReducedAccuracy
        self.isAppInForeground = UIApplication.shared.applicationState != .background

        self.mfiSigner = store.loadBundledMFiSigner()
        self.freshRealLocationForDegrade = store.loadCachedRealLocation(maxAgeSeconds: 24 * 3600)
        self.lastKnownRealLocation = store.loadCachedRealLocation(maxAgeSeconds: 30 * 24 * 3600)
        self.lastPersistedRealLocation = self.freshRealLocationForDegrade
        self.keepAlive.setBackgroundIndicatorEnabled(self.backgroundLocationIndicatorEnabled)
        self.keepAlive.setAirborneAntiScreeningEnabled(self.airborneAntiScreeningEnabled)

        LocationRefreshPresenter.shared.onGuideClosed = { [weak self] in
            self?.handleRefreshGuideClosed()
        }

        // Monitor Dual-SIM cellular bearer state, Wi-Fi/Cellular coexistence, and network handovers
        // to push cellular shield parameters, boost offline lock acquisition, and pre-arm handover shields.
        cellularMonitor.onUpdate = { [weak self] snap in
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    self?.handleCellularSnapshotUpdate(snap)
                }
            }
        }
        cellularMonitor.start()

        self.keepAlive.onDiagnostic = { [weak self] event, details in
            guard let self else { return }
            var payload = details
            payload["event"] = event
            let detailText: String
            if let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]),
               let str = String(data: data, encoding: .utf8) {
                detailText = str
            } else {
                detailText = "{\"event\":\"\(event)\"}"
            }
            self.appendEvent(ProtocolEvent(name: event, detail: detailText))
        }

        self.keepAlive.onLocationUpdate = { [weak self] loc in
            guard let self else { return }
            self.coreLocation.ingestExternalLocation(loc, publishToUI: self.isAppInForeground)
        }

        self.keepAlive.onAuthorizationChange = { [weak self] status, accuracy in
            guard let self else { return }
            self.coreLocation.syncAuthorization(status: status, accuracy: accuracy)
            if self.locationAuthorizationStatus != status {
                self.locationAuthorizationStatus = status
            }
            self.isLocationReducedAccuracy = self.coreLocation.isReducedAccuracy
            self.handleCoreLocationAuthChangeForRestore(status)
        }

        self.coreLocation.onTelemetryUpdate = { [weak self] telemetry in
            self?.evaluateCoreLocationConfirmation(telemetry)
        }

        NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.isAppInForeground = false
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.handleAppEnteredForeground()
            }
            .store(in: &cancellables)

        self.coreLocation.$authorizationStatus
            .removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { [weak self] status in
                guard let self, status == self.coreLocation.authorizationStatus else { return }
                if self.locationAuthorizationStatus != status {
                    self.locationAuthorizationStatus = status
                }
                self.isLocationReducedAccuracy = self.coreLocation.isReducedAccuracy
                self.handleCoreLocationAuthChangeForRestore(status)
            }
            .store(in: &cancellables)

        self.coreLocation.$accuracyAuthorization
            .removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self else { return }
                self.isLocationReducedAccuracy = self.coreLocation.isReducedAccuracy
            }
            .store(in: &cancellables)

        restorePlaceMetadataForActiveTarget()
    }

    deinit {
        cellularMonitor.stop()
    }

    private func handleCellularSnapshotUpdate(_ snap: CellularLinkSnapshot) {
        let previous = lastCellularSnapshot
        lastCellularSnapshot = snap
        if cellularSnapshot != snap {
            cellularSnapshot = snap
        }
        session?.setCellularShieldActive(snap.isCellularBearerActive)

        guard let previous else { return }

        // Detect offline / Airplane Mode transitions so unconfirmed sessions immediately
        // boost NMEA acquisition and nudge CoreLocation without requiring manual retry.
        if previous.isSatisfied && !snap.isSatisfied,
           snapshot.isRunning,
           !isAccessoryLocationConfirmed,
           !isLocationRefreshGuideActive {
            appendEvent(ProtocolEvent(
                name: "network_offline_lock_boost",
                detail: "{\"event\":\"network_offline_lock_boost\"}"
            ))
            session?.triggerFastBurst(seconds: 15.0)
            if snapshot.activeSentences.isEmpty {
                if snapshot.authenticated {
                    keepAlive.refreshAfterLocationToggle()
                }
            } else {
                keepAlive.nudgeLocationSubscription()
            }
            return
        }

        // Proactive Network Handover Shield: whenever the active interface topology changes
        // (Wi-Fi <-> Cellular, Dual-SIM pdp_ip* handover, or offline drop while confirmed),
        // arm a 15s 5 Hz forced-cadence shield and non-destructively nudge CoreLocation.
        let topologyChanged = previous.isSatisfied != snap.isSatisfied
            || previous.isPrimaryCellular != snap.isPrimaryCellular
            || previous.isPrimaryWiFi != snap.isPrimaryWiFi
            || previous.isCellularBearerActive != snap.isCellularBearerActive
            || previous.activeCellularInterfaces != snap.activeCellularInterfaces

        if topologyChanged,
           snapshot.isRunning,
           !isLocationRefreshGuideActive {
            let payload: [String: Any] = [
                "event": "network_handover_shield",
                "satisfied": snap.isSatisfied,
                "primary_wifi": snap.isPrimaryWiFi,
                "primary_cellular": snap.isPrimaryCellular,
                "cellular_bearer": snap.isCellularBearerActive,
                "coexisting": snap.isWiFiAndCellularCoexisting,
                "ifaces": snap.activeCellularInterfaces,
            ]
            let detailText: String
            if let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]),
               let str = String(data: data, encoding: .utf8) {
                detailText = str
            } else {
                detailText = "{\"event\":\"network_handover_shield\"}"
            }
            appendEvent(ProtocolEvent(name: "network_handover_shield", detail: detailText))
            session?.triggerForcedCadenceShield(seconds: 15.0)
            if !snapshot.activeSentences.isEmpty {
                keepAlive.nudgeLocationSubscription()
            }
        }
    }

    private func appendEvent(_ event: ProtocolEvent) {
        events.append(event)
        if events.count > 500 {
            events.removeFirst(events.count - 500)
        }
    }

    private func scheduleSpeedPersistence() {
        speedPersistTask?.cancel()
        let routeSpeed = routeSpeedMps
        let joySpeed = joystickSpeedMps
        speedPersistTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard !Task.isCancelled, let self else { return }
            self.store.routeSpeedMps = routeSpeed
            self.store.joystickSpeedMps = joySpeed
        }
    }

    private func handleAppEnteredForeground() {
        isAppInForeground = true
        cellularMonitor.refreshNow()
        if let pending = pendingBackgroundSnapshot {
            pendingBackgroundSnapshot = nil
            snapshot = pending
            updateInjectionPhase()
        }
        if let pendingProg = pendingBackgroundTrajectoryProgress {
            pendingBackgroundTrajectoryProgress = nil
            trajectoryProgress = pendingProg
        }
        if let pendingJoy = pendingBackgroundJoystickProgress {
            pendingBackgroundJoystickProgress = nil
            joystickProgress = pendingJoy
        }
        coreLocation.flushLatestToUI()
        if snapshot.isRunning {
            session?.wakeForImmediateReconnect()
            if isLocationRefreshGuideActive && !LocationRefreshPresenter.shared.isActive {
                LocationRefreshPresenter.shared.dismissInactiveGuide()
                if isLocationRefreshGuideActive {
                    handleRefreshGuideClosed()
                }
            }
            if !isAccessoryLocationConfirmed {
                session?.triggerFastBurst(seconds: 12.0)
                if snapshot.activeSentences.isEmpty {
                    keepAlive.refreshAfterLocationToggle(force: true)
                } else {
                    keepAlive.nudgeLocationSubscription()
                }
            } else if !isLocationRefreshGuideActive {
                if !snapshot.authenticated || snapshot.activeSentences.isEmpty {
                    demoteConfirmedLockDueToStall(reason: "subscription_inactive")
                } else {
                    let silentLimit = max(12.0, intervalSeconds * 2.2 + 5.0)
                    let nowUptime = ProcessInfo.processInfo.systemUptime
                    let silentElapsed = lastAccessoryTelemetryUptime > 0
                        ? (nowUptime - lastAccessoryTelemetryUptime)
                        : (silentLimit + 1.0)
                    let latestStale = abs((coreLocation.latestRaw?.timestamp ?? .distantPast).timeIntervalSinceNow) >= silentLimit
                    if silentElapsed >= silentLimit || latestStale {
                        scheduleConfirmedLivenessWatchdog(immediateProbe: true)
                    } else if confirmedLivenessTask == nil {
                        scheduleConfirmedLivenessWatchdog()
                    }
                }
            }
        } else if isRestoreRefreshGuideActive && !LocationRefreshPresenter.shared.isActive {
            LocationRefreshPresenter.shared.dismissInactiveGuide()
            if isRestoreRefreshGuideActive {
                handleRefreshGuideClosed()
            }
        }
    }

    // MARK: - Coordinate Mapping Helpers

    /// True only when displaying Apple's native MapKit with Mainland China GCJ-02 correction enabled.
    /// Pure WGS-84 tile sources (CARTO / OSM / Esri) never apply GCJ-02 display shift.
    public var usesGCJ02MapCoordinates: Bool {
        !mapSource.isPureWGS84 && gcj02CorrectionEnabled
    }

    public func toMapCoordinate(_ wgs: CLLocationCoordinate2D) -> CLLocationCoordinate2D {
        if usesGCJ02MapCoordinates {
            return CoordinateTransform.wgs84ToGCJ02(lat: wgs.latitude, lon: wgs.longitude)
        }
        return wgs
    }

    public func fromMapCoordinate(_ mapCoord: CLLocationCoordinate2D) -> CLLocationCoordinate2D {
        if usesGCJ02MapCoordinates {
            return CoordinateTransform.gcj02ToWGS84(lat: mapCoord.latitude, lon: mapCoord.longitude)
        }
        return mapCoord
    }

    /// Converts a search result coordinate into canonical WGS-84.
    /// Apple's `MKLocalSearch` returns GCJ-02 for Mainland China POIs regardless of custom tile overlays,
    /// while Hong Kong, Macau, Taiwan, Japan, Korea, all overseas POIs, and OSM Nominatim results are pure WGS-84.
    public func selectSearchResultCoordinate(
        _ searchCoord: CLLocationCoordinate2D,
        isoCountryCode: String? = nil,
        isPureWGS84: Bool = false,
        name: String? = nil,
        address: String? = nil
    ) {
        let wgs = resolveSearchCoordinateToWGS84(
            searchCoord,
            isoCountryCode: isoCountryCode,
            isPureWGS84: isPureWGS84
        )
        selectWGSLocation(
            TargetLocation(latitude: wgs.latitude, longitude: wgs.longitude, altitude: inspectedLocation.altitude),
            name: name,
            address: address,
            resolveAltitude: true
        )
    }

    private func resolveSearchCoordinateToWGS84(
        _ searchCoord: CLLocationCoordinate2D,
        isoCountryCode: String?,
        isPureWGS84: Bool
    ) -> CLLocationCoordinate2D {
        guard !isPureWGS84 && gcj02CorrectionEnabled else { return searchCoord }
        if let code = isoCountryCode?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased(),
           !code.isEmpty,
           code != "CN" {
            return searchCoord
        }
        // Let gcj02ToWGS84 validate Mainland China membership in canonical WGS-84 space so
        // border POIs near Shenzhen/HK or Zhuhai/Macau whose GCJ-02 shift crosses a polygon edge invert cleanly.
        return CoordinateTransform.gcj02ToWGS84(lat: searchCoord.latitude, lon: searchCoord.longitude)
    }

    private func rebuildCachedRouteMapCoordinates() {
        cachedRouteMapPolyline = plannedRoutePoints.map { toMapCoordinate($0.coordinate) }
        cachedRouteMapWaypoints = routeWaypoints.map { toMapCoordinate($0.coordinate) }
    }

    public var activeMapCoordinate: CLLocationCoordinate2D {
        if isRouteSessionActive, let loc = trajectoryProgress?.currentLocation {
            return toMapCoordinate(CLLocationCoordinate2D(latitude: loc.latitude, longitude: loc.longitude))
        }
        if isJoystickSessionActive, let loc = joystickProgress?.currentLocation {
            return toMapCoordinate(CLLocationCoordinate2D(latitude: loc.latitude, longitude: loc.longitude))
        }
        if controlMode == .route {
            if let preview = routeStartPreviewCoordinate {
                return preview
            }
            if let first = routeWaypoints.first {
                return toMapCoordinate(first.coordinate)
            }
        }
        return toMapCoordinate(CLLocationCoordinate2D(latitude: targetLocation.latitude, longitude: targetLocation.longitude))
    }

    /// Forward movement heading (0° = North, clockwise) for rotating the internal map arrow
    /// during trajectory simulation, joystick motion, or route start preview.
    public var activeHeadingDegrees: Double? {
        if isRouteSessionActive, let prog = trajectoryProgress {
            return prog.bearingDegrees
        }
        if isJoystickSessionActive, let prog = joystickProgress {
            return prog.headingDegrees
        }
        if controlMode == .route, routeStartPreviewCoordinate != nil, plannedRoutePoints.count >= 2 {
            return RouteGeometry.sampleBearing(along: plannedRoutePoints, atProgress: routeStartProgress)
        }
        return nil
    }

    /// Preview pin coordinate along the planned polyline when starting from mid-route (`routeStartProgress > 0`).
    public var routeStartPreviewCoordinate: CLLocationCoordinate2D? {
        guard controlMode == .route,
              !isRouteSessionActive,
              plannedRoutePoints.count >= 2,
              routeStartProgress > 0.005,
              let pt = RouteGeometry.samplePoint(along: plannedRoutePoints, atProgress: routeStartProgress) else {
            return nil
        }
        return toMapCoordinate(pt.coordinate)
    }

    public var routeMapPolylineCoordinates: [CLLocationCoordinate2D] {
        guard controlMode == .route || isRouteSessionActive else { return [] }
        return cachedRouteMapPolyline
    }

    public var routeMapWaypointCoordinates: [CLLocationCoordinate2D] {
        guard controlMode == .route || isRouteSessionActive else { return [] }
        return cachedRouteMapWaypoints
    }

    public var canDragRouteWaypoints: Bool {
        controlMode == .route && !isRouteSessionActive && !isFreehandDrawing && freehandBasePoints.isEmpty && !routeWaypoints.isEmpty
    }

    public var canStartRouteSession: Bool {
        mfiSigner != nil
            && !snapshot.isRunning
            && !isPlanningRoute
            && plannedRoutePoints.count >= 2
            && plannedRouteDistanceMeters >= 1.0
    }

    public var currentLiveCoordinateSummary: TargetLocation {
        if isRouteSessionActive, let loc = trajectoryProgress?.currentLocation {
            return loc
        }
        if isJoystickSessionActive, let loc = joystickProgress?.currentLocation {
            return loc
        }
        return targetLocation
    }

    // MARK: - Trajectory Route Planning & Saved Routes

    public func addRouteWaypoint(fromMapCoordinate mapCoord: CLLocationCoordinate2D, name: String? = nil) {
        guard !isRouteSessionActive else { return }
        let wgs = fromMapCoordinate(mapCoord)
        let defaultName = name?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedName = (defaultName?.isEmpty == false)
            ? defaultName!
            : String(format: "%.5f, %.5f", wgs.latitude, wgs.longitude)
        addRouteWaypointWGS(
            RoutePoint(latitude: wgs.latitude, longitude: wgs.longitude, altitude: inspectedLocation.altitude),
            name: resolvedName
        )
    }

    public func addRouteWaypoint(
        fromSearchCoordinate searchCoord: CLLocationCoordinate2D,
        isoCountryCode: String? = nil,
        isPureWGS84: Bool = false,
        name: String? = nil
    ) {
        guard !isRouteSessionActive else { return }
        let wgs = resolveSearchCoordinateToWGS84(
            searchCoord,
            isoCountryCode: isoCountryCode,
            isPureWGS84: isPureWGS84
        )
        let defaultName = name?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedName = (defaultName?.isEmpty == false)
            ? defaultName!
            : String(format: "%.5f, %.5f", wgs.latitude, wgs.longitude)
        addRouteWaypointWGS(
            RoutePoint(latitude: wgs.latitude, longitude: wgs.longitude, altitude: inspectedLocation.altitude),
            name: resolvedName
        )
    }

    /// Moves an existing road-route waypoint after dragging its pin on the map and replans the route.
    public func moveRouteWaypoint(at index: Int, toMapCoordinate mapCoord: CLLocationCoordinate2D) {
        guard !isRouteSessionActive,
              freehandBasePoints.isEmpty,
              routeWaypoints.indices.contains(index) else { return }
        let wgs = fromMapCoordinate(mapCoord)
        var updated = routeWaypoints[index]
        updated.latitude = wgs.latitude
        updated.longitude = wgs.longitude
        updated.name = String(format: "%.5f, %.5f", wgs.latitude, wgs.longitude)
        routeWaypoints[index] = updated
        routeStartProgress = 0.0
        if routeWaypoints.count >= 2 {
            replanCurrentRoute()
        } else {
            plannedRoutePoints = [updated.routePoint]
            plannedRouteDistanceMeters = 0
        }
    }

    public func addRouteWaypointWGS(_ point: RoutePoint, name: String) {
        guard !isRouteSessionActive else { return }
        if !freehandBasePoints.isEmpty {
            freehandBasePoints = []
            freehandUndoStack = []
            isCurrentRouteImportedGPX = false
            importedGPXWaypoints = []
            importedRouteTitle = nil
            routeWaypoints = []
            plannedRoutePoints = []
            plannedRouteDistanceMeters = 0
        }
        activeSavedRouteID = nil
        routeCreationMode = .road
        let wp = RouteWaypoint(
            name: name,
            latitude: point.latitude,
            longitude: point.longitude,
            altitude: point.altitude
        )
        routeWaypoints.append(wp)
        if routeWaypoints.count >= 2 {
            replanCurrentRoute()
        } else {
            plannedRoutePoints = [point]
            plannedRouteDistanceMeters = 0
            routePlanningNotice = nil
        }
    }

    private func pushFreehandUndoSnapshot(_ points: [RoutePoint]) {
        guard !points.isEmpty else { return }
        freehandUndoStack.append(points)
        if freehandUndoStack.count > 20 {
            freehandUndoStack.removeFirst(freehandUndoStack.count - 20)
        }
    }

    public func beginFreehandDrawing(append: Bool = false) {
        guard !isRouteSessionActive else { return }
        controlMode = .route
        routeCreationMode = .freehand
        isFreehandAppending = append && !freehandBasePoints.isEmpty
        isFreehandDrawing = true
    }

    public func resetFreehandStrokeForRedraw() {
        guard !isRouteSessionActive else { return }
        routePlanningTask?.cancel()
        routePlanningTask = nil
        isPlanningRoute = false
        pushFreehandUndoSnapshot(freehandBasePoints)
        freehandBasePoints = []
        isCurrentRouteImportedGPX = false
        importedGPXWaypoints = []
        importedRouteTitle = nil
        activeSavedRouteID = nil
        routeWaypoints = []
        plannedRoutePoints = []
        plannedRouteDistanceMeters = 0
        routeStartProgress = 0.0
        routePlanningNotice = nil
        isFreehandAppending = false
        isFreehandDrawing = true
    }

    public func cancelFreehandDrawing() {
        isFreehandDrawing = false
    }

    /// Commits a user-drawn map-coordinate stroke as a smooth freehand trajectory,
    /// either starting a new path or appending onto the previous stroke's tail.
    public func commitFreehandStroke(mapCoordinates: [CLLocationCoordinate2D]) {
        guard !isRouteSessionActive else { return }
        let wgsCoords = mapCoordinates.map { fromMapCoordinate($0) }
        let shouldAppend = isFreehandAppending && !freehandBasePoints.isEmpty
        let result: FreehandRouteResult?
        if shouldAppend {
            result = FreehandRouteProcessor.appendStroke(
                to: freehandBasePoints,
                rawCoordinates: wgsCoords,
                defaultAltitude: inspectedLocation.altitude,
                preferredLoopMode: routeLoopMode
            )
        } else {
            result = FreehandRouteProcessor.processStroke(
                rawCoordinates: wgsCoords,
                defaultAltitude: inspectedLocation.altitude,
                preferredLoopMode: routeLoopMode
            )
        }
        guard let result else { return }

        routePlanningTask?.cancel()
        routePlanningGeneration += 1
        let gen = routePlanningGeneration

        pushFreehandUndoSnapshot(freehandBasePoints)
        freehandBasePoints = result.basePoints
        isCurrentRouteImportedGPX = false
        importedGPXWaypoints = []
        importedRouteTitle = nil
        activeSavedRouteID = nil
        routeCreationMode = .freehand
        routePlanningNotice = nil
        routeStartProgress = 0.0

        if result.detectedClosedLoop {
            if routeLoopMode != .loop {
                suppressRouteReplan = true
                routeLoopMode = .loop
                suppressRouteReplan = false
            }
            isFreehandDrawing = false
            isFreehandAppending = false
        } else {
            // Stay in drawing mode ready to continue from the tail after 2-finger panning/zooming.
            isFreehandDrawing = true
            isFreehandAppending = true
        }

        applyFreehandPoints(result.points, closed: result.isClosedLoop)

        // Enrich freehand vertices with smooth real terrain elevation in the background.
        let snapshotBase = freehandBasePoints
        routePlanningTask = Task { @MainActor [weak self] in
            let enrichedBase = await RoadRoutePlanner.enrichElevationProfile(for: snapshotBase)
            guard !Task.isCancelled,
                  let self,
                  !self.isRouteSessionActive,
                  !self.isCurrentRouteImportedGPX,
                  self.routePlanningGeneration == gen,
                  !self.freehandBasePoints.isEmpty else {
                return
            }
            self.freehandBasePoints = enrichedBase
            let closed = self.routeLoopMode == .loop
            let rebuilt = FreehandRouteProcessor.buildPolyline(fromBase: enrichedBase, closed: closed)
            self.applyFreehandPoints(rebuilt, closed: closed)
        }
    }

    private func buildExactPolyline(from base: [RoutePoint], closed: Bool) -> [RoutePoint] {
        guard base.count >= 2 else { return base }
        if closed,
           let first = base.first,
           let last = base.last,
           RouteGeometry.distanceMeters(from: first, to: last) > 1.0 {
            return base + [first]
        }
        return base
    }

    private func rebuildFreehandRouteForLoopMode() {
        guard !freehandBasePoints.isEmpty else { return }
        let closed = routeLoopMode == .loop
        if isCurrentRouteImportedGPX {
            let rebuilt = buildExactPolyline(from: freehandBasePoints, closed: closed)
            applyFreehandPoints(rebuilt, closed: closed, customWaypoints: importedGPXWaypoints)
        } else {
            let rebuilt = FreehandRouteProcessor.buildPolyline(fromBase: freehandBasePoints, closed: closed)
            applyFreehandPoints(rebuilt, closed: closed)
        }
    }

    private func applyFreehandPoints(
        _ points: [RoutePoint],
        closed: Bool,
        customWaypoints: [RouteWaypoint]? = nil
    ) {
        plannedRoutePoints = points
        plannedRouteDistanceMeters = RouteGeometry.totalDistance(of: points)
        if let customWaypoints, !customWaypoints.isEmpty {
            routeWaypoints = customWaypoints
            return
        }
        guard let first = points.first, let last = points.last else {
            routeWaypoints = []
            return
        }
        let startWP = RouteWaypoint(
            name: L10n.tr("route.pin.start"),
            latitude: first.latitude,
            longitude: first.longitude,
            altitude: first.altitude
        )
        if closed || RouteGeometry.distanceMeters(from: first, to: last) <= 20.0 {
            routeWaypoints = [startWP]
        } else {
            let endWP = RouteWaypoint(
                name: L10n.tr("route.pin.end"),
                latitude: last.latitude,
                longitude: last.longitude,
                altitude: last.altitude
            )
            routeWaypoints = [startWP, endWP]
        }
    }

    public func undoLastRouteWaypoint() {
        guard !isRouteSessionActive else { return }
        if !freehandBasePoints.isEmpty || !freehandUndoStack.isEmpty {
            routePlanningTask?.cancel()
            routePlanningTask = nil
            isPlanningRoute = false
            activeSavedRouteID = nil
            if let prev = freehandUndoStack.popLast(), !prev.isEmpty {
                freehandBasePoints = prev
                isCurrentRouteImportedGPX = false
                importedGPXWaypoints = []
                if isFreehandDrawing {
                    isFreehandAppending = true
                }
                rebuildFreehandRouteForLoopMode()
            } else {
                clearRoute()
            }
            return
        }
        guard !routeWaypoints.isEmpty else { return }
        activeSavedRouteID = nil
        routeWaypoints.removeLast()
        if routeWaypoints.count >= 2 {
            replanCurrentRoute()
        } else {
            routePlanningTask?.cancel()
            routePlanningTask = nil
            isPlanningRoute = false
            plannedRoutePoints = routeWaypoints.map(\.routePoint)
            plannedRouteDistanceMeters = 0
            routePlanningNotice = nil
        }
    }

    public func reverseRouteWaypoints() {
        guard !isRouteSessionActive else { return }
        routeStartProgress = 0.0
        if !freehandBasePoints.isEmpty {
            freehandBasePoints.reverse()
            rebuildFreehandRouteForLoopMode()
            return
        }
        guard routeWaypoints.count >= 2 else { return }
        routeWaypoints.reverse()
        replanCurrentRoute()
    }

    public func clearRoute() {
        guard !isRouteSessionActive else { return }
        routePlanningTask?.cancel()
        routePlanningTask = nil
        isPlanningRoute = false
        freehandBasePoints = []
        freehandUndoStack = []
        isFreehandAppending = false
        isCurrentRouteImportedGPX = false
        importedGPXWaypoints = []
        importedRouteTitle = nil
        activeSavedRouteID = nil
        routeWaypoints = []
        plannedRoutePoints = []
        plannedRouteDistanceMeters = 0
        routeStartProgress = 0.0
        routePlanningNotice = nil
        if routeCreationMode == .freehand {
            isFreehandDrawing = true
        }
    }

    public func replanCurrentRoute() {
        routePlanningTask?.cancel()
        routePlanningGeneration += 1
        let gen = routePlanningGeneration
        let waypoints = routeWaypoints
        let preset = routePreset
        let loopMode = routeLoopMode
        let gcj02 = gcj02CorrectionEnabled

        guard waypoints.count >= 2 else {
            isPlanningRoute = false
            plannedRoutePoints = waypoints.map(\.routePoint)
            plannedRouteDistanceMeters = 0
            routePlanningNotice = nil
            return
        }

        isPlanningRoute = true
        routePlanningNotice = nil
        routePlanningTask = Task { @MainActor [weak self] in
            let result = await RoadRoutePlanner.planRoute(
                waypoints: waypoints,
                preset: preset,
                loopMode: loopMode,
                gcj02CorrectionEnabled: gcj02
            )
            guard !Task.isCancelled, let self, self.routePlanningGeneration == gen else { return }
            self.isPlanningRoute = false
            self.plannedRoutePoints = result.points
            self.plannedRouteDistanceMeters = result.totalDistanceMeters
            if result.usedStraightFallback && !result.usedRoadRouting {
                self.routePlanningNotice = L10n.tr("route.notice.straight_fallback")
            } else if result.usedStraightFallback {
                self.routePlanningNotice = L10n.tr("route.notice.partial_fallback")
            } else {
                self.routePlanningNotice = nil
            }
        }
    }

    public func saveCurrentRoute(name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, plannedRoutePoints.count >= 2 else { return }
        let route = SavedRoute(
            name: trimmed,
            waypoints: routeWaypoints,
            points: plannedRoutePoints,
            preset: routePreset,
            speedMetersPerSecond: routeSpeedMps,
            loopMode: routeLoopMode,
            totalDistanceMeters: plannedRouteDistanceMeters,
            isFreehand: !freehandBasePoints.isEmpty,
            targetDistanceMeters: effectiveRouteTargetDistanceMeters,
            targetLaps: effectiveRouteTargetLaps
        )
        savedRoutes.insert(route, at: 0)
        activeSavedRouteID = route.id
        store.saveSavedRoutes(savedRoutes)
        RelocAppShortcuts.updateAppShortcutParameters()
    }

    public func renameSavedRoute(id: UUID, newName: String) {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let idx = savedRoutes.firstIndex(where: { $0.id == id }) else { return }
        savedRoutes[idx].name = trimmed
        store.saveSavedRoutes(savedRoutes)
        RelocAppShortcuts.updateAppShortcutParameters()
    }

    public func moveSavedRoutes(fromOffsets source: IndexSet, toOffset destination: Int) {
        guard !source.isEmpty, savedRoutes.count >= 2 else { return }
        var updated = savedRoutes
        updated.move(fromOffsets: source, toOffset: destination)
        guard updated != savedRoutes else { return }
        savedRoutes = updated
        store.saveSavedRoutes(savedRoutes)
        RelocAppShortcuts.updateAppShortcutParameters()
    }

    public func moveSavedRouteToTop(id: UUID) {
        guard let idx = savedRoutes.firstIndex(where: { $0.id == id }), idx > 0 else { return }
        moveSavedRoutes(fromOffsets: IndexSet(integer: idx), toOffset: 0)
    }

    public func deleteSavedRoute(id: UUID) {
        savedRoutes.removeAll { $0.id == id }
        if activeSavedRouteID == id {
            activeSavedRouteID = nil
        }
        store.saveSavedRoutes(savedRoutes)
        RelocAppShortcuts.updateAppShortcutParameters()
    }

    public func loadSavedRoute(_ route: SavedRoute) {
        guard !snapshot.isRunning else { return }
        routePlanningTask?.cancel()
        routePlanningTask = nil
        isPlanningRoute = false
        suppressRouteReplan = true
        defer { suppressRouteReplan = false }
        controlMode = .route
        isFreehandDrawing = false
        isFreehandAppending = false
        routeCreationMode = route.isFreehand ? .freehand : .road
        freehandBasePoints = route.isFreehand ? route.points : []
        isCurrentRouteImportedGPX = route.isFreehand
        importedGPXWaypoints = route.isFreehand ? route.waypoints : []
        freehandUndoStack = []
        importedRouteTitle = route.isFreehand ? route.name : nil
        activeSavedRouteID = route.id
        routeWaypoints = route.waypoints
        plannedRoutePoints = route.points
        plannedRouteDistanceMeters = route.totalDistanceMeters
        routePreset = route.preset
        routeSpeedMps = route.speedMetersPerSecond
        routeLoopMode = route.loopMode
        routeStartProgress = 0.0
        if let distGoal = route.targetDistanceMeters, distGoal >= 200.0 {
            routeStopGoalKind = .distance
            routeTargetDistanceKm = (distGoal / 100.0).rounded() / 10.0
        } else if let lapGoal = route.targetLaps, lapGoal >= 1 {
            routeStopGoalKind = .laps
            routeTargetLaps = lapGoal
        } else {
            routeStopGoalKind = .none
        }
        routePlanningNotice = nil
    }

    // MARK: - GPX Import & Export

    /// Imports a `.gpx` file (track, route, or waypoint) into Reloc without overwriting coordinates via road routing.
    @discardableResult
    public func importGPXFile(from url: URL) -> Bool {
        defer { cleanupImportedCopyIfOwned(url) }
        guard !isRouteSessionActive && !isJoystickSessionActive else {
            alertMessage = L10n.tr("gpx.error.stop_session_first")
            return false
        }
        do {
            let result = try GPXCodec.parse(fileURL: url, defaultAltitude: inspectedLocation.altitude)
            if result.isSinglePoint, let pt = result.points.first {
                selectedTab = 0
                controlMode = .fixed
                isFreehandDrawing = false
                selectWGSLocation(
                    TargetLocation(latitude: pt.latitude, longitude: pt.longitude, altitude: pt.altitude),
                    name: result.name,
                    resolveAltitude: !result.hasElevation
                )
                pendingCameraFocus = pendingMapCoordinate ?? activeMapCoordinate
                return true
            }

            guard !snapshot.isRunning else {
                alertMessage = L10n.tr("gpx.error.stop_session_first")
                return false
            }

            routePlanningTask?.cancel()
            routePlanningGeneration += 1
            let gen = routePlanningGeneration

            pushFreehandUndoSnapshot(freehandBasePoints)
            selectedTab = 0
            controlMode = .route
            isFreehandDrawing = false
            isFreehandAppending = false
            activeSavedRouteID = nil
            routeCreationMode = .freehand
            isCurrentRouteImportedGPX = true
            importedGPXWaypoints = result.waypoints
            freehandBasePoints = result.points
            importedRouteTitle = result.name
            routePlanningNotice = nil
            routeStartProgress = 0.0

            let shouldLoop = result.isClosedLoop
            suppressRouteReplan = true
            routeLoopMode = shouldLoop ? .loop : (routeLoopMode == .loop ? .once : routeLoopMode)
            suppressRouteReplan = false

            let activeClosed = routeLoopMode == .loop
            let finalPoints = buildExactPolyline(from: result.points, closed: activeClosed)
            applyFreehandPoints(finalPoints, closed: activeClosed, customWaypoints: result.waypoints)
            if let first = finalPoints.first {
                pendingCameraFocus = toMapCoordinate(first.coordinate)
            }

            if !result.hasElevation {
                let snapshotBase = freehandBasePoints
                let snapshotWaypoints = result.waypoints
                routePlanningTask = Task { @MainActor [weak self] in
                    let enrichedBase = await RoadRoutePlanner.enrichElevationProfile(for: snapshotBase)
                    guard !Task.isCancelled,
                          let self,
                          !self.isRouteSessionActive,
                          !self.snapshot.isRunning,
                          self.routePlanningGeneration == gen,
                          !self.freehandBasePoints.isEmpty else {
                        return
                    }
                    self.freehandBasePoints = enrichedBase
                    let closed = self.routeLoopMode == .loop
                    let rebuilt = self.buildExactPolyline(from: enrichedBase, closed: closed)
                    self.applyFreehandPoints(rebuilt, closed: closed, customWaypoints: snapshotWaypoints)
                }
            }
            return true
        } catch {
            alertMessage = error.localizedDescription
            return false
        }
    }

    /// Exports the currently planned route (road, freehand, or imported GPX) to a temporary `.gpx` file URL.
    public func exportCurrentRouteToGPX(suggestedName: String) -> URL? {
        guard plannedRoutePoints.count >= 2 else { return nil }
        let data = GPXCodec.exportRoute(
            name: suggestedName,
            points: plannedRoutePoints,
            waypoints: routeWaypoints,
            speedMetersPerSecond: routeSpeedMps
        )
        do {
            return try GPXCodec.writeTemporaryFile(name: suggestedName, data: data)
        } catch {
            alertMessage = error.localizedDescription
            return nil
        }
    }

    /// Exports a saved route to a temporary `.gpx` file URL.
    public func exportSavedRouteToGPX(_ route: SavedRoute) -> URL? {
        guard route.points.count >= 2 else { return nil }
        let data = GPXCodec.exportRoute(
            name: route.name,
            points: route.points,
            waypoints: route.waypoints,
            speedMetersPerSecond: route.speedMetersPerSecond,
            startDate: route.createdAt
        )
        do {
            return try GPXCodec.writeTemporaryFile(name: route.name, data: data)
        } catch {
            alertMessage = error.localizedDescription
            return nil
        }
    }

    /// Exports the currently inspected fixed pin as a GPX 1.1 waypoint file.
    public func exportCurrentPinToGPX() -> URL? {
        let loc = inspectedLocation
        let name = selectedPlaceName.isEmpty ? "Reloc_Pin" : selectedPlaceName
        let data = GPXCodec.exportWaypoint(name: name, location: loc)
        do {
            return try GPXCodec.writeTemporaryFile(name: name, data: data)
        } catch {
            alertMessage = error.localizedDescription
            return nil
        }
    }

    /// Exports a specific favorite place as a GPX 1.1 waypoint file.
    public func exportFavoriteToGPX(_ favorite: FavoriteLocation) -> URL? {
        let loc = TargetLocation(latitude: favorite.latitude, longitude: favorite.longitude, altitude: favorite.altitude)
        let data = GPXCodec.exportWaypoint(name: favorite.name, location: loc)
        do {
            return try GPXCodec.writeTemporaryFile(name: favorite.name, data: data)
        } catch {
            alertMessage = error.localizedDescription
            return nil
        }
    }

    // MARK: - Favorites & Routes Backup (JSON Import / Export)

    /// Exports all saved places and saved routes as a versioned Reloc JSON backup file.
    public func exportBackupArchive() -> URL? {
        guard !favorites.isEmpty || !savedRoutes.isEmpty else {
            alertMessage = L10n.tr("backup.error.nothing_to_export")
            return nil
        }
        do {
            let data = try RelocBackupCodec.encode(favorites: favorites, savedRoutes: savedRoutes)
            return try RelocBackupCodec.writeTemporaryBackupFile(data: data)
        } catch {
            alertMessage = error.localizedDescription
            return nil
        }
    }

    /// Imports a Reloc JSON backup archive, merging favorites and routes non-destructively without duplicates.
    @discardableResult
    public func importBackupArchive(from url: URL) -> RelocBackupImportSummary? {
        defer { cleanupImportedCopyIfOwned(url) }
        do {
            let archive = try RelocBackupCodec.decode(fileURL: url)
            var addedFavorites = 0
            var updatedFavorites = 0
            var mergedFavorites = favorites

            for incoming in archive.favorites {
                if let idx = mergedFavorites.firstIndex(where: { existing in
                    existing.id == incoming.id || (
                        existing.name == incoming.name
                        && RouteGeometry.distanceMeters(
                            lat1: existing.latitude, lon1: existing.longitude,
                            lat2: incoming.latitude, lon2: incoming.longitude
                        ) < 10.0
                    )
                }) {
                    if mergedFavorites[idx] != incoming {
                        mergedFavorites[idx] = incoming
                        updatedFavorites += 1
                    }
                } else {
                    mergedFavorites.append(incoming)
                    addedFavorites += 1
                }
            }

            var addedRoutes = 0
            var updatedRoutes = 0
            var mergedRoutes = savedRoutes

            for incoming in archive.savedRoutes {
                if let idx = mergedRoutes.firstIndex(where: { existing in
                    if existing.id == incoming.id { return true }
                    guard existing.name == incoming.name,
                          let eFirst = existing.points.first, let eLast = existing.points.last,
                          let iFirst = incoming.points.first, let iLast = incoming.points.last else {
                        return false
                    }
                    return abs(existing.totalDistanceMeters - incoming.totalDistanceMeters) < 5.0
                        && RouteGeometry.distanceMeters(from: eFirst, to: iFirst) < 10.0
                        && RouteGeometry.distanceMeters(from: eLast, to: iLast) < 10.0
                }) {
                    if mergedRoutes[idx] != incoming {
                        mergedRoutes[idx] = incoming
                        updatedRoutes += 1
                    }
                } else {
                    mergedRoutes.append(incoming)
                    addedRoutes += 1
                }
            }

            favorites = mergedFavorites
            savedRoutes = mergedRoutes
            store.saveFavorites(favorites)
            store.saveSavedRoutes(savedRoutes)
            RelocAppShortcuts.updateAppShortcutParameters()
            if let matched = matchedInspectedFavorite {
                syncStateWithFavorite(matched)
            }
            syncRecentsWithFavorites()

            let summary = RelocBackupImportSummary(
                addedFavorites: addedFavorites,
                updatedFavorites: updatedFavorites,
                addedRoutes: addedRoutes,
                updatedRoutes: updatedRoutes
            )
            let updatedTotal = updatedFavorites + updatedRoutes
            if updatedTotal > 0 {
                alertMessage = L10n.format("backup.import.success_with_updates", addedFavorites, addedRoutes, updatedTotal)
            } else {
                alertMessage = L10n.format("backup.import.success", addedFavorites, addedRoutes)
            }
            return summary
        } catch {
            alertMessage = error.localizedDescription
            return nil
        }
    }

    /// Auto-dispatches an imported file URL to JSON backup restore or GPX import based on extension and content sniffing.
    @discardableResult
    public func importDataFile(from url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        if ext == "json" {
            return importBackupArchive(from: url) != nil
        }
        if ext == "gpx" {
            return importGPXFile(from: url)
        }
        if looksLikeJSONFile(url) {
            return importBackupArchive(from: url) != nil
        }
        return importGPXFile(from: url)
    }

    /// Imports any pending files that iOS copied into `Documents/Inbox` (e.g. via Share Sheet / "Open in Reloc")
    /// including cold launches before SwiftUI attaches `.onOpenURL`.
    public func processPendingInboxFiles() {
        let fm = FileManager.default
        guard let docsDir = fm.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
        let inboxDir = docsDir.appendingPathComponent("Inbox", isDirectory: true)
        guard let items = try? fm.contentsOfDirectory(
            at: inboxDir,
            includingPropertiesForKeys: [.isRegularFileKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ), !items.isEmpty else {
            return
        }
        let files = items
            .filter { (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true }
            .sorted { a, b in
                let da = (try? a.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let db = (try? b.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                return da < db
            }
        for fileURL in files {
            importIncomingFile(from: fileURL)
        }
    }

    private func importIncomingFile(from url: URL) {
        if isOwnedInboxOrStagingFile(url) && !FileManager.default.fileExists(atPath: url.path) {
            return
        }
        if importDataFile(from: url) {
            RelocTheme.hapticSuccess()
        }
    }

    private func isOwnedInboxOrStagingFile(_ url: URL) -> Bool {
        let stdPath = url.resolvingSymlinksInPath().standardizedFileURL.path
        let fm = FileManager.default
        let stagingPrefix = fm.temporaryDirectory
            .appendingPathComponent("RelocImport", isDirectory: true)
            .resolvingSymlinksInPath()
            .standardizedFileURL
            .path
        if stdPath.hasPrefix(stagingPrefix + "/") {
            return true
        }
        if let docsDir = fm.urls(for: .documentDirectory, in: .userDomainMask).first {
            let inboxPrefix = docsDir
                .appendingPathComponent("Inbox", isDirectory: true)
                .resolvingSymlinksInPath()
                .standardizedFileURL
                .path
            if stdPath.hasPrefix(inboxPrefix + "/") {
                return true
            }
        }
        return false
    }

    private func cleanupImportedCopyIfOwned(_ url: URL) {
        guard isOwnedInboxOrStagingFile(url) else { return }
        try? FileManager.default.removeItem(at: url)
    }

    private func looksLikeJSONFile(_ url: URL) -> Bool {
        let accessed = url.startAccessingSecurityScopedResource()
        defer {
            if accessed {
                url.stopAccessingSecurityScopedResource()
            }
        }
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        let prefix = (try? handle.read(upToCount: 64)) ?? Data()
        var idx = prefix.startIndex
        // Skip optional UTF-8 BOM (EF BB BF)
        if prefix.count >= 3,
           prefix[idx] == 0xEF,
           prefix[prefix.index(idx, offsetBy: 1)] == 0xBB,
           prefix[prefix.index(idx, offsetBy: 2)] == 0xBF {
            idx = prefix.index(idx, offsetBy: 3)
        }
        while idx < prefix.endIndex {
            let b = prefix[idx]
            if b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D {
                idx = prefix.index(after: idx)
                continue
            }
            return b == UInt8(ascii: "{") || b == UInt8(ascii: "[")
        }
        return false
    }

    public func toggleTrajectoryPause() {
        guard isRouteSessionActive, let current = trajectoryProgress else { return }
        let nextPaused = !current.isPaused
        session?.setTrajectoryPaused(nextPaused)
        var updated = current
        updated.isPaused = nextPaused
        if nextPaused {
            updated.currentSpeedMps = 0
        }
        trajectoryProgress = updated
    }

    public var pendingMapCoordinate: CLLocationCoordinate2D? {
        guard let pending = pendingLocation else { return nil }
        return toMapCoordinate(CLLocationCoordinate2D(latitude: pending.latitude, longitude: pending.longitude))
    }

    /// Coordinate currently highlighted in the bottom card (pending selection if browsing, else active target).
    public var inspectedLocation: TargetLocation {
        pendingLocation ?? targetLocation
    }

    public func matchingFavorite(forLatitude latitude: Double, longitude: Double) -> FavoriteLocation? {
        favorites.first {
            abs($0.latitude - latitude) < 1e-4 && abs($0.longitude - longitude) < 1e-4
        }
    }

    public var matchedInspectedFavorite: FavoriteLocation? {
        let loc = inspectedLocation
        return matchingFavorite(forLatitude: loc.latitude, longitude: loc.longitude)
    }

    public var isCurrentInspectedFavorite: Bool {
        matchedInspectedFavorite != nil
    }

    private func persistActiveTargetNameIfApplicable() {
        guard pendingLocation == nil, !isRouteSessionActive else { return }
        let coordText = String(format: "%.5f, %.5f", targetLocation.latitude, targetLocation.longitude)
        if let normalized = Self.normalizePlaceTitle(selectedPlaceName),
           normalized != coordText,
           normalized != L10n.tr("map.selected_place") {
            store.lastTargetPlaceName = normalized
        } else {
            store.lastTargetPlaceName = nil
        }
    }

    private func persistActiveTargetAddressIfApplicable() {
        guard pendingLocation == nil, !isRouteSessionActive else { return }
        store.lastTargetPlaceAddress = Self.sanitizePersistedSubtitle(selectedPlaceAddress)
    }

    private func restorePlaceMetadataForActiveTarget() {
        let loc = targetLocation
        let savedName = store.lastTargetPlaceName
        let savedAddress = store.lastTargetPlaceAddress
        cancelActiveGeocode()

        if let fav = matchingFavorite(forLatitude: loc.latitude, longitude: loc.longitude) {
            selectedPlaceName = fav.name
            if let subtitle = Self.sanitizePersistedSubtitle(fav.subtitle) {
                selectedPlaceAddress = subtitle
            } else {
                selectedPlaceAddress = L10n.tr("map.geocoding")
                reverseGeocode(wgsLocation: loc, preserveExistingTitle: true)
            }
            return
        }

        let coordText = String(format: "%.5f, %.5f", loc.latitude, loc.longitude)
        let persistedTitle = Self.normalizePlaceTitle(savedName)
            .flatMap { ($0 != coordText && $0 != L10n.tr("map.selected_place")) ? $0 : nil }
        let recentMatch = recents.first {
            abs($0.latitude - loc.latitude) < 1e-4 && abs($0.longitude - loc.longitude) < 1e-4
        }
        let recentTitle = Self.normalizePlaceTitle(recentMatch?.name)
            .flatMap { ($0 != coordText && $0 != L10n.tr("map.selected_place")) ? $0 : nil }

        if let restoredTitle = persistedTitle ?? recentTitle {
            selectedPlaceName = restoredTitle
            if let restoredAddr = Self.sanitizePersistedSubtitle(savedAddress)
                ?? Self.sanitizePersistedSubtitle(recentMatch?.subtitle) {
                selectedPlaceAddress = restoredAddr
            } else {
                selectedPlaceAddress = L10n.tr("map.geocoding")
                reverseGeocode(wgsLocation: loc, preserveExistingTitle: true)
            }
            return
        }

        selectedPlaceName = coordText
        selectedPlaceAddress = L10n.tr("map.geocoding")
        reverseGeocode(wgsLocation: loc, preserveExistingTitle: false)
    }

    public nonisolated static func normalizePlaceTitle(_ raw: String?) -> String? {
        guard let raw else { return nil }
        var seen = Set<String>()
        var pieces: [String] = []
        for piece in raw.components(separatedBy: .newlines) {
            let trimmed = piece.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seen.insert(trimmed).inserted else { continue }
            pieces.append(trimmed)
        }
        guard !pieces.isEmpty else { return nil }
        return pieces.joined(separator: " · ")
    }

    private static func sanitizePersistedSubtitle(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty,
              trimmed != L10n.tr("map.geocoding"),
              trimmed != L10n.tr("map.wgs84_coord") else {
            return nil
        }
        return trimmed
    }

    private nonisolated static func cleanAddressLines(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let cleaned = raw
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        return cleaned.isEmpty ? nil : cleaned
    }

    private nonisolated static func formatMapItemAddress(_ item: MKMapItem) -> String? {
        let normalizedItemName = normalizePlaceTitle(item.name)
        if #available(iOS 26.0, *) {
            if let full = cleanAddressLines(item.address?.fullAddress),
               full != item.name,
               full != normalizedItemName {
                return full
            }
        }
        let pm = item.placemark
        let parts = [
            pm.country,
            pm.administrativeArea,
            pm.locality,
            pm.subLocality,
            pm.thoroughfare,
            pm.subThoroughfare,
        ]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .reduce(into: [String]()) { acc, part in
                if !part.isEmpty && !acc.contains(part) { acc.append(part) }
            }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }

    private func cancelActiveGeocode() {
        geocoder.cancelGeocode()
        activeReverseGeocodeCleanup?()
        activeReverseGeocodeCleanup = nil
        geocodeTask?.cancel()
        geocodeTask = nil
        geocodeGeneration += 1
        isResolvingAddress = false
    }

    public func selectLocationFromMap(_ mapCoord: CLLocationCoordinate2D, name: String? = nil, address: String? = nil) {
        let wgs = fromMapCoordinate(mapCoord)
        selectWGSLocation(
            TargetLocation(latitude: wgs.latitude, longitude: wgs.longitude, altitude: inspectedLocation.altitude),
            name: name,
            address: address,
            resolveAltitude: true
        )
    }

    public func selectWGSLocation(
        _ wgsLoc: TargetLocation,
        name: String? = nil,
        address: String? = nil,
        resolveAltitude: Bool = false
    ) {
        if snapshot.isRunning {
            // Keep active reported location unchanged until user taps "更新到此位置".
            pendingLocation = wgsLoc
        } else {
            pendingLocation = nil
            targetLocation = wgsLoc
        }

        cancelActiveGeocode()

        let explicitName = Self.normalizePlaceTitle(name)
        let matchedFav = explicitName == nil
            ? matchingFavorite(forLatitude: wgsLoc.latitude, longitude: wgsLoc.longitude)
            : nil

        if let resolvedName = explicitName ?? matchedFav?.name {
            selectedPlaceName = resolvedName
            if let cleanedAddr = Self.sanitizePersistedSubtitle(address)
                ?? Self.sanitizePersistedSubtitle(matchedFav?.subtitle) {
                selectedPlaceAddress = cleanedAddr
            } else {
                selectedPlaceAddress = L10n.tr("map.geocoding")
                reverseGeocode(wgsLocation: wgsLoc, preserveExistingTitle: true)
            }
        } else {
            selectedPlaceName = String(format: "%.5f, %.5f", wgsLoc.latitude, wgsLoc.longitude)
            selectedPlaceAddress = L10n.tr("map.geocoding")
            reverseGeocode(wgsLocation: wgsLoc, preserveExistingTitle: false)
        }

        if resolveAltitude {
            resolveElevation(for: wgsLoc)
        } else {
            cancelElevationResolution()
        }
    }

    public func selectMapFeature(_ feature: MKMapFeatureAnnotation) {
        let normalizedTitle = Self.normalizePlaceTitle(feature.title)
        let wgs = fromMapCoordinate(feature.coordinate)
        let target = TargetLocation(
            latitude: wgs.latitude,
            longitude: wgs.longitude,
            altitude: inspectedLocation.altitude
        )

        if snapshot.isRunning {
            pendingLocation = target
        } else {
            pendingLocation = nil
            targetLocation = target
        }
        resolveElevation(for: target)

        cancelActiveGeocode()
        selectedPlaceName = normalizedTitle ?? String(format: "%.5f, %.5f", target.latitude, target.longitude)
        selectedPlaceAddress = L10n.tr("map.geocoding")
        isResolvingAddress = true

        let gen = geocodeGeneration
        geocodeTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.geocodeGeneration == gen {
                    self.activeReverseGeocodeCleanup = nil
                    self.isResolvingAddress = false
                }
            }

            var hasLockedTitle = (normalizedTitle != nil)
            if let item = await self.fetchMapItem(for: feature, timeoutSeconds: 2.5, generation: gen) {
                guard !Task.isCancelled, self.geocodeGeneration == gen else { return }
                if let upgraded = Self.normalizePlaceTitle(item.name) {
                    self.selectedPlaceName = upgraded
                    hasLockedTitle = true
                }
                if let addr = Self.formatMapItemAddress(item) {
                    self.selectedPlaceAddress = addr
                    self.syncResolvedMetadataIfNeeded(for: target)
                    return
                }
            }

            guard !Task.isCancelled, self.geocodeGeneration == gen else { return }
            await self.performReverseGeocodeSteps(
                wgsLocation: target,
                generation: gen,
                preserveExistingTitle: hasLockedTitle
            )
        }
    }

    private func fetchMapItem(
        for feature: MKMapFeatureAnnotation,
        timeoutSeconds: TimeInterval,
        generation: Int
    ) async -> MKMapItem? {
        let request = MKMapItemRequest(mapFeatureAnnotation: feature)
        return await withCheckedContinuation { continuation in
            let lock = NSLock()
            var resumed = false
            func finish(_ value: MKMapItem?) {
                lock.lock()
                let shouldResume = !resumed
                resumed = true
                lock.unlock()
                if shouldResume {
                    continuation.resume(returning: value)
                }
            }

            self.activeReverseGeocodeCleanup = {
                request.cancel()
                finish(nil)
            }

            DispatchQueue.main.asyncAfter(deadline: .now() + timeoutSeconds) { [weak self] in
                lock.lock()
                let stillPending = !resumed
                lock.unlock()
                if stillPending {
                    if self?.geocodeGeneration == generation {
                        request.cancel()
                        self?.activeReverseGeocodeCleanup = nil
                    }
                    finish(nil)
                }
            }

            request.getMapItem { [weak self] item, _ in
                if self?.geocodeGeneration == generation {
                    self?.activeReverseGeocodeCleanup = nil
                }
                finish(item)
            }
        }
    }

    public func clearPendingSelection() {
        pendingLocation = nil
        cancelElevationResolution()
        restorePlaceMetadataForActiveTarget()
    }

    public func applyPendingLocationUpdate() {
        guard let pending = pendingLocation else { return }
        let previousTarget = targetLocation
        let wasConfirmed = isAccessoryLocationConfirmed
        let wasDistant = isDistantFromRealLocation
        let jumpMeters = RouteGeometry.distanceMeters(
            lat1: previousTarget.latitude,
            lon1: previousTarget.longitude,
            lat2: pending.latitude,
            lon2: pending.longitude
        )
        confirmedLivenessTask?.cancel()
        confirmedLivenessTask = nil
        isAccessoryLocationConfirmed = false
        snapshot.subscriptionPacketsAcknowledged = 0
        resetLockConfirmationTracking(advanceEpoch: true)
        resetDeadReckoningTracker()
        needsLocationServiceRefresh = false
        lastAutoReconnectAt = 0
        pendingLocation = nil
        targetLocation = pending
        let suppressVoidReset = airborneAntiScreeningEnabled
            || cellularSnapshot.isCellularBearerActive
            || lastKnownRealLocation == nil
            || wasDistant
            || isDistantFromRealLocation
            || jumpMeters > 1_000.0
        let shouldEmitVoidReset = wasConfirmed && jumpMeters > 80.0 && !suppressVoidReset
        session?.notifyLocationUpdated(resetKalman: shouldEmitVoidReset, burstSeconds: 15.0)
        persistActiveTargetNameIfApplicable()
        persistActiveTargetAddressIfApplicable()
        recordRecent(name: selectedPlaceName, subtitle: selectedPlaceAddress, location: targetLocation)
        persistRecoveryRecord()
        if snapshot.isRunning {
            updateInjectionPhase()
            scheduleLockWatchdog()
        }
    }

    // MARK: - Automatic Terrain Elevation Lookup

    private func cancelElevationResolution() {
        elevationTask?.cancel()
        elevationTask = nil
        elevationGeneration += 1
        isResolvingAltitude = false
    }

    private func resolveElevation(for wgsLocation: TargetLocation) {
        elevationTask?.cancel()
        elevationGeneration += 1
        let gen = elevationGeneration
        let lat = wgsLocation.latitude
        let lon = wgsLocation.longitude
        isResolvingAltitude = true

        elevationTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.elevationGeneration == gen {
                    self.isResolvingAltitude = false
                }
            }

            var resolved = await self.fetchElevationWithOpenMeteo(latitude: lat, longitude: lon)
            if resolved == nil && !Task.isCancelled {
                resolved = await self.fetchElevationWithOpenTopoData(latitude: lat, longitude: lon)
            }
            guard !Task.isCancelled, self.elevationGeneration == gen, let altitude = resolved else { return }
            let rounded = (min(50_000.0, max(-500.0, altitude)) * 10.0).rounded() / 10.0
            self.applyResolvedAltitude(rounded, forLatitude: lat, longitude: lon)
        }
    }

    private func applyResolvedAltitude(_ altitude: Double, forLatitude lat: Double, longitude lon: Double) {
        if var pending = pendingLocation,
           abs(pending.latitude - lat) < 1e-6,
           abs(pending.longitude - lon) < 1e-6 {
            pending.altitude = altitude
            pendingLocation = pending
            return
        }
        if abs(targetLocation.latitude - lat) < 1e-6,
           abs(targetLocation.longitude - lon) < 1e-6 {
            var updated = targetLocation
            updated.altitude = altitude
            targetLocation = updated
            if isJoystickSessionActive {
                session?.updateJoystickAltitude(altitude)
            }
            if snapshot.isRunning {
                persistRecoveryRecord()
            }
        }
    }

    private func fetchElevationWithOpenMeteo(latitude: Double, longitude: Double) async -> Double? {
        let latStr = String(format: "%.6f", latitude)
        let lonStr = String(format: "%.6f", longitude)
        guard let url = URL(string: "https://api.open-meteo.com/v1/elevation?latitude=\(latStr)&longitude=\(lonStr)") else {
            return nil
        }
        var req = URLRequest(url: url)
        req.timeoutInterval = 3.0
        req.setValue("Reloc/1.0 (iOS)", forHTTPHeaderField: "User-Agent")

        do {
            let (data, response) = try await URLSession.shared.data(for: req)
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode),
                  let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let values = json["elevation"] as? [NSNumber],
                  let first = values.first else {
                return nil
            }
            let alt = first.doubleValue
            return alt.isFinite ? alt : nil
        } catch {
            return nil
        }
    }

    private func fetchElevationWithOpenTopoData(latitude: Double, longitude: Double) async -> Double? {
        let latStr = String(format: "%.6f", latitude)
        let lonStr = String(format: "%.6f", longitude)
        guard let url = URL(string: "https://api.opentopodata.org/v1/aster30m?locations=\(latStr),\(lonStr)") else {
            return nil
        }
        var req = URLRequest(url: url)
        req.timeoutInterval = 3.0
        req.setValue("Reloc/1.0 (iOS)", forHTTPHeaderField: "User-Agent")

        do {
            let (data, response) = try await URLSession.shared.data(for: req)
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode),
                  let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let results = json["results"] as? [[String: Any]],
                  let first = results.first,
                  let elev = first["elevation"] as? NSNumber else {
                return nil
            }
            let alt = elev.doubleValue
            return alt.isFinite ? alt : nil
        } catch {
            return nil
        }
    }

    private func reverseGeocode(wgsLocation: TargetLocation, preserveExistingTitle: Bool = false) {
        cancelActiveGeocode()
        isResolvingAddress = true
        let gen = geocodeGeneration

        geocodeTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.geocodeGeneration == gen {
                    self.activeReverseGeocodeCleanup = nil
                    self.isResolvingAddress = false
                }
            }
            await self.performReverseGeocodeSteps(
                wgsLocation: wgsLocation,
                generation: gen,
                preserveExistingTitle: preserveExistingTitle
            )
        }
    }

    private func performReverseGeocodeSteps(
        wgsLocation: TargetLocation,
        generation gen: Int,
        preserveExistingTitle: Bool
    ) async {
        let coordText = String(format: "%.5f, %.5f", wgsLocation.latitude, wgsLocation.longitude)

        // 1. Try Apple Reverse Geocoding first (CRS-consistent with MapKit + iOS 26 MKReverseGeocodingRequest / CLGeocoder fallback).
        if let resolved = await reverseGeocodeWithApple(wgsLocation: wgsLocation, timeoutSeconds: 2.0, generation: gen) {
            guard !Task.isCancelled, geocodeGeneration == gen else { return }
            if !preserveExistingTitle {
                selectedPlaceName = resolved.title
            }
            selectedPlaceAddress = resolved.address
            syncResolvedMetadataIfNeeded(for: wgsLocation)
            return
        }
        guard !Task.isCancelled, geocodeGeneration == gen else { return }

        // 2. Fallback to free keyless OpenStreetMap Nominatim (pure WGS-84, street-level detail, global micro-feature filter).
        if let resolved = await reverseGeocodeWithNominatim(wgsLocation: wgsLocation) {
            guard !Task.isCancelled, geocodeGeneration == gen else { return }
            if !preserveExistingTitle {
                selectedPlaceName = resolved.title
            }
            selectedPlaceAddress = resolved.address
            syncResolvedMetadataIfNeeded(for: wgsLocation)
            return
        }
        guard !Task.isCancelled, geocodeGeneration == gen else { return }

        // 3. Fallback to free keyless BigDataCloud reverse geocoder (CDN-backed, works reliably globally).
        if let resolved = await reverseGeocodeWithBigDataCloud(wgsLocation: wgsLocation) {
            guard !Task.isCancelled, geocodeGeneration == gen else { return }
            if !preserveExistingTitle {
                selectedPlaceName = resolved.title
            }
            selectedPlaceAddress = resolved.address
            syncResolvedMetadataIfNeeded(for: wgsLocation)
            return
        }
        guard !Task.isCancelled, geocodeGeneration == gen else { return }

        // 4. Final fallback: never leave geocoding placeholder stuck on screen.
        if preserveExistingTitle {
            selectedPlaceAddress = coordText
        } else {
            selectedPlaceName = coordText
            selectedPlaceAddress = L10n.tr("map.wgs84_coord")
        }
        syncResolvedMetadataIfNeeded(for: wgsLocation)
    }

    private func reverseGeocodeWithApple(
        wgsLocation: TargetLocation,
        timeoutSeconds: TimeInterval,
        generation: Int
    ) async -> (title: String, address: String)? {
        let queryCoord = gcj02CorrectionEnabled
            ? CoordinateTransform.wgs84ToGCJ02(lat: wgsLocation.latitude, lon: wgsLocation.longitude)
            : CLLocationCoordinate2D(latitude: wgsLocation.latitude, longitude: wgsLocation.longitude)
        let clLoc = CLLocation(latitude: queryCoord.latitude, longitude: queryCoord.longitude)
        let preferredLocale: Locale? = L10n.currentLanguage == .system ? nil : L10n.currentLanguage.locale
        let coordText = String(format: "%.5f, %.5f", wgsLocation.latitude, wgsLocation.longitude)

        if #available(iOS 26.0, *), let req = MKReverseGeocodingRequest(location: clLoc) {
            req.preferredLocale = preferredLocale
            let startTime = Date()
            let mkResult = await reverseGeocodeWithMKRequest(
                req,
                coordText: coordText,
                timeoutSeconds: timeoutSeconds,
                generation: generation
            )
            if geocodeGeneration == generation {
                activeReverseGeocodeCleanup = nil
            }
            if let mkResult {
                return mkResult
            }
            guard !Task.isCancelled, geocodeGeneration == generation else { return nil }
            let elapsed = Date().timeIntervalSince(startTime)
            let remaining = max(0.8, timeoutSeconds - elapsed)
            let clResult = await reverseGeocodeWithCLGeocoder(
                clLocation: clLoc,
                preferredLocale: preferredLocale,
                coordText: coordText,
                timeoutSeconds: remaining,
                generation: generation
            )
            if geocodeGeneration == generation {
                activeReverseGeocodeCleanup = nil
            }
            return clResult
        }

        let clResult = await reverseGeocodeWithCLGeocoder(
            clLocation: clLoc,
            preferredLocale: preferredLocale,
            coordText: coordText,
            timeoutSeconds: timeoutSeconds,
            generation: generation
        )
        if geocodeGeneration == generation {
            activeReverseGeocodeCleanup = nil
        }
        return clResult
    }

    @available(iOS 26.0, *)
    private func reverseGeocodeWithMKRequest(
        _ req: MKReverseGeocodingRequest,
        coordText: String,
        timeoutSeconds: TimeInterval,
        generation: Int
    ) async -> (title: String, address: String)? {
        return await withCheckedContinuation { continuation in
            let lock = NSLock()
            var resumed = false
            func finish(_ value: (String, String)?) {
                lock.lock()
                let shouldResume = !resumed
                resumed = true
                lock.unlock()
                if shouldResume {
                    continuation.resume(returning: value)
                }
            }

            self.activeReverseGeocodeCleanup = {
                req.cancel()
                finish(nil)
            }

            DispatchQueue.main.asyncAfter(deadline: .now() + timeoutSeconds) { [weak self] in
                lock.lock()
                let stillPending = !resumed
                lock.unlock()
                if stillPending {
                    if self?.geocodeGeneration == generation {
                        req.cancel()
                    }
                    finish(nil)
                }
            }

            req.getMapItems { items, _ in
                guard let item = items?.first else {
                    finish(nil)
                    return
                }
                let title = Self.normalizePlaceTitle(item.name)
                    ?? Self.normalizePlaceTitle(item.address?.shortAddress)
                    ?? Self.normalizePlaceTitle(item.address?.fullAddress)
                let cleanedFull = Self.cleanAddressLines(item.address?.fullAddress)
                    ?? Self.formatMapItemAddress(item)
                guard let finalTitle = title ?? cleanedFull else {
                    finish(nil)
                    return
                }
                let finalAddress = cleanedFull ?? coordText
                finish((finalTitle, finalAddress))
            }
        }
    }

    private func reverseGeocodeWithCLGeocoder(
        clLocation: CLLocation,
        preferredLocale: Locale?,
        coordText: String,
        timeoutSeconds: TimeInterval,
        generation: Int
    ) async -> (title: String, address: String)? {
        let geocoder = self.geocoder
        return await withCheckedContinuation { continuation in
            let lock = NSLock()
            var resumed = false
            func finish(_ value: (String, String)?) {
                lock.lock()
                let shouldResume = !resumed
                resumed = true
                lock.unlock()
                if shouldResume {
                    continuation.resume(returning: value)
                }
            }

            self.activeReverseGeocodeCleanup = {
                geocoder.cancelGeocode()
                finish(nil)
            }

            DispatchQueue.main.asyncAfter(deadline: .now() + timeoutSeconds) { [weak self] in
                lock.lock()
                let stillPending = !resumed
                lock.unlock()
                if stillPending {
                    if self?.geocodeGeneration == generation {
                        geocoder.cancelGeocode()
                    }
                    finish(nil)
                }
            }

            geocoder.reverseGeocodeLocation(clLocation, preferredLocale: preferredLocale) { placemarks, _ in
                guard let pm = placemarks?.first else {
                    finish(nil)
                    return
                }
                let title = Self.normalizePlaceTitle(pm.areasOfInterest?.first)
                    ?? Self.normalizePlaceTitle(pm.name)
                    ?? pm.thoroughfare
                    ?? pm.subLocality
                    ?? pm.locality
                    ?? pm.administrativeArea
                    ?? coordText
                let parts = [pm.country, pm.administrativeArea, pm.locality, pm.subLocality, pm.thoroughfare, pm.subThoroughfare]
                    .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .reduce(into: [String]()) { acc, item in
                        if !item.isEmpty && !acc.contains(item) { acc.append(item) }
                    }
                let addr = parts.isEmpty ? coordText : parts.joined(separator: " ")
                finish((title, addr))
            }
        }
    }

    private static func cleanGeocodeComponent(_ raw: String?) -> String? {
        guard let raw else { return nil }
        // OSM Nominatim occasionally returns semicolon-delimited multi-script variants (e.g. "美国;美國")
        // or embedded newlines.
        for variant in raw.split(separator: ";") {
            if let normalized = normalizePlaceTitle(String(variant)) {
                return normalized
            }
        }
        return nil
    }

    private static func isNominatimMicroFeature(category: String, type: String) -> Bool {
        if category == "tourism",
           ["artwork", "information", "viewpoint", "picnic_site"].contains(type) {
            return true
        }
        if category == "amenity",
           [
               "bench", "waste_basket", "vending_machine", "smoking_area", "toilets",
               "drinking_water", "bicycle_parking", "post_box", "recycling", "telephone",
               "shelter", "clock", "fountain", "atm", "parking_entrance", "parking_space",
           ].contains(type) {
            return true
        }
        if category == "highway",
           [
               "elevator", "steps", "crossing", "street_lamp", "traffic_signals",
               "bus_stop", "platform", "milestone", "give_way", "stop",
           ].contains(type) {
            return true
        }
        return ["man_made", "barrier", "advertising", "power"].contains(category)
    }

    private func reverseGeocodeWithNominatim(
        wgsLocation: TargetLocation
    ) async -> (title: String, address: String)? {
        let latStr = String(format: "%.6f", wgsLocation.latitude)
        let lonStr = String(format: "%.6f", wgsLocation.longitude)
        let acceptLang = L10n.nominatimAcceptLanguage
        guard let url = URL(string: "https://nominatim.openstreetmap.org/reverse?format=jsonv2&lat=\(latStr)&lon=\(lonStr)&zoom=18&addressdetails=1&accept-language=\(acceptLang)") else {
            return nil
        }
        var req = URLRequest(url: url)
        req.timeoutInterval = 3.0
        req.setValue("Reloc/1.0 (iOS)", forHTTPHeaderField: "User-Agent")

        do {
            let (data, response) = try await URLSession.shared.data(for: req)
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode),
                  let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  json["error"] == nil else {
                return nil
            }
            let addrDict = json["address"] as? [String: Any] ?? [:]
            let category = (json["category"] as? String)?.lowercased() ?? ""
            let type = (json["type"] as? String)?.lowercased() ?? ""
            let isMicroFeature = Self.isNominatimMicroFeature(category: category, type: type)
            let rawTopName = Self.cleanGeocodeComponent(json["name"] as? String)

            let titleCandidateKeys = [
                "building", "railway", "aeroway", "amenity", "shop", "tourism", "leisure",
                "road", "pedestrian", "neighbourhood", "suburb", "city_district",
                "city", "town", "municipality", "county", "state", "province", "region",
            ]
            let addressFallbackTitle: String? = {
                for key in titleCandidateKeys {
                    if isMicroFeature && key == category {
                        continue
                    }
                    guard let candidate = Self.cleanGeocodeComponent(addrDict[key] as? String) else {
                        continue
                    }
                    if isMicroFeature,
                       let microName = rawTopName,
                       candidate.caseInsensitiveCompare(microName) == .orderedSame {
                        continue
                    }
                    return candidate
                }
                return nil
            }()
            let name = isMicroFeature ? addressFallbackTitle : (rawTopName ?? addressFallbackTitle)

            let rawDisplaySegments = (json["display_name"] as? String)?
                .split(separator: ",")
                .compactMap { Self.cleanGeocodeComponent(String($0)) } ?? []
            let filteredDisplaySegments: [String]
            if isMicroFeature,
               let first = rawDisplaySegments.first,
               rawDisplaySegments.count > 1,
               (rawTopName.map { first.caseInsensitiveCompare($0) == .orderedSame } ?? false)
                || (Self.cleanGeocodeComponent(addrDict[category] as? String).map { first.caseInsensitiveCompare($0) == .orderedSame } ?? false)
                || (Self.cleanGeocodeComponent(addrDict[type] as? String).map { first.caseInsensitiveCompare($0) == .orderedSame } ?? false) {
                filteredDisplaySegments = Array(rawDisplaySegments.dropFirst())
            } else {
                filteredDisplaySegments = rawDisplaySegments
            }
            let displayName = filteredDisplaySegments.isEmpty ? nil : filteredDisplaySegments.joined(separator: ", ")

            let countryPart = addrDict["country"] as? String
            let statePart = (addrDict["state"] as? String)
                ?? (addrDict["province"] as? String)
                ?? (addrDict["region"] as? String)
            let cityPart = (addrDict["city"] as? String)
                ?? (addrDict["town"] as? String)
                ?? (addrDict["municipality"] as? String)
                ?? (addrDict["county"] as? String)
            let districtPart = (addrDict["city_district"] as? String)
                ?? (addrDict["suburb"] as? String)
                ?? (addrDict["borough"] as? String)
                ?? (addrDict["quarter"] as? String)
                ?? (addrDict["neighbourhood"] as? String)
            let roadPart = (addrDict["road"] as? String)
                ?? (addrDict["pedestrian"] as? String)
            let houseNumberPart = addrDict["house_number"] as? String
            let rawParts: [String?] = [countryPart, statePart, cityPart, districtPart, roadPart, houseNumberPart]
            var parts: [String] = []
            for rawPart in rawParts {
                if let cleaned = Self.cleanGeocodeComponent(rawPart), !parts.contains(cleaned) {
                    parts.append(cleaned)
                }
            }

            guard name != nil || !parts.isEmpty || displayName != nil else {
                return nil
            }

            let resolvedTitle = name
                ?? filteredDisplaySegments.first
                ?? String(format: "%.5f, %.5f", wgsLocation.latitude, wgsLocation.longitude)
            let resolvedAddress = !parts.isEmpty
                ? parts.joined(separator: " ")
                : (displayName ?? String(format: "%.5f, %.5f", wgsLocation.latitude, wgsLocation.longitude))
            return (resolvedTitle, resolvedAddress)
        } catch {
            return nil
        }
    }

    private func reverseGeocodeWithBigDataCloud(
        wgsLocation: TargetLocation
    ) async -> (title: String, address: String)? {
        let latStr = String(format: "%.6f", wgsLocation.latitude)
        let lonStr = String(format: "%.6f", wgsLocation.longitude)
        let lang = L10n.bigDataCloudLanguage
        guard let url = URL(string: "https://api.bigdatacloud.net/data/reverse-geocode-client?latitude=\(latStr)&longitude=\(lonStr)&localityLanguage=\(lang)") else {
            return nil
        }
        var req = URLRequest(url: url)
        req.timeoutInterval = 3.0

        do {
            let (data, response) = try await URLSession.shared.data(for: req)
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode),
                  let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return nil
            }
            let country = json["countryName"] as? String
            let subdivision = json["principalSubdivision"] as? String
            let city = json["city"] as? String
            let locality = json["locality"] as? String

            let parts = [country, subdivision, city, locality]
                .compactMap { Self.normalizePlaceTitle($0) }
                .reduce(into: [String]()) { acc, item in
                    if !item.isEmpty && !acc.contains(item) { acc.append(item) }
                }
            guard !parts.isEmpty else { return nil }
            let title = Self.normalizePlaceTitle(locality)
                ?? Self.normalizePlaceTitle(city)
                ?? Self.normalizePlaceTitle(subdivision)
                ?? parts.last!
            return (title, parts.joined(separator: " "))
        } catch {
            return nil
        }
    }

    private func syncResolvedMetadataIfNeeded(for wgs: TargetLocation) {
        let coordText = String(format: "%.5f, %.5f", wgs.latitude, wgs.longitude)
        let sanitizedSubtitle = Self.sanitizePersistedSubtitle(selectedPlaceAddress)
        let normalizedTitle = Self.normalizePlaceTitle(selectedPlaceName)

        if let idx = recents.firstIndex(where: {
            abs($0.latitude - wgs.latitude) < 1e-5 && abs($0.longitude - wgs.longitude) < 1e-5
        }) {
            var updated = recents[idx]
            var changed = false
            let matchedFav = matchingFavorite(forLatitude: wgs.latitude, longitude: wgs.longitude)
            let nameWasRawCoord = updated.name == coordText || updated.name.isEmpty
            if let matchedFav {
                if updated.name != matchedFav.name {
                    updated.name = matchedFav.name
                    changed = true
                }
            } else if nameWasRawCoord, let normalizedTitle, normalizedTitle != updated.name {
                updated.name = normalizedTitle
                changed = true
            }
            if updated.subtitle == nil, let sanitizedSubtitle {
                updated.subtitle = sanitizedSubtitle
                changed = true
            }
            if changed {
                recents[idx] = updated
                store.saveRecents(recents)
            }
        }

        if snapshot.isRunning,
           !isRouteSessionActive,
           abs(targetLocation.latitude - wgs.latitude) < 1e-5,
           abs(targetLocation.longitude - wgs.longitude) < 1e-5 {
            persistRecoveryRecord()
        }
    }

    // MARK: - Live Coordinate Sync

    private func pushLocationToSession() {
        session?.locationBox.set(targetLocation)
    }

    // MARK: - Interrupted Session Recovery

    public func resumeInterruptedSession() {
        guard let record = interruptedSession, !snapshot.isRunning else { return }
        cancelActiveGeocode()
        let loc = TargetLocation(latitude: record.latitude, longitude: record.longitude, altitude: record.altitude)
        let matchedFav = matchingFavorite(forLatitude: loc.latitude, longitude: loc.longitude)
        let favSubtitle = Self.sanitizePersistedSubtitle(matchedFav?.subtitle)
        targetLocation = loc
        pendingLocation = nil
        selectedPlaceName = matchedFav?.name ?? Self.normalizePlaceTitle(record.placeName) ?? record.placeName
        selectedPlaceAddress = favSubtitle ?? L10n.tr("map.geocoding")
        start(mode: .send)
        if favSubtitle == nil {
            reverseGeocode(wgsLocation: targetLocation, preserveExistingTitle: true)
        }
    }

    public func dismissInterruptedSession() {
        interruptedSession = nil
        store.saveInterruptedSession(nil)
    }

    private func persistRecoveryRecord() {
        let rec = InterruptedSessionRecord(
            placeName: selectedPlaceName,
            latitude: targetLocation.latitude,
            longitude: targetLocation.longitude,
            altitude: targetLocation.altitude
        )
        store.saveInterruptedSession(rec)
    }

    // MARK: - Session Readiness

    public var canStartSession: Bool {
        mfiSigner != nil && !snapshot.isRunning
    }

    // MARK: - Location Injection Session

    public func start(mode: SessionMode, durationOverrideSeconds: TimeInterval? = nil) {
        startSessionInternal(
            mode: mode,
            trajectoryDriver: nil,
            joystickDriver: nil,
            durationOverrideSeconds: durationOverrideSeconds
        )
    }

    public func startRouteSession(durationOverrideSeconds: TimeInterval? = nil) {
        guard !snapshot.isRunning, plannedRoutePoints.count >= 2 else { return }
        isFreehandDrawing = false
        guard let driver = TrajectoryDriver(
            points: plannedRoutePoints,
            preset: routePreset,
            speedMetersPerSecond: routeSpeedMps,
            loopMode: routeLoopMode,
            realisticMotionEnabled: routeRealisticMotionEnabled,
            waitForStartLock: true,
            initialProgress: routeStartProgress,
            targetTotalDistanceMeters: effectiveRouteTargetDistanceMeters,
            targetLaps: effectiveRouteTargetLaps,
            briefStopsEnabled: routeBriefStopsEnabled
        ) else { return }

        let startLoc = driver.currentTargetLocation()
        cancelActiveGeocode()
        targetLocation = startLoc
        pendingLocation = nil
        if !freehandBasePoints.isEmpty {
            selectedPlaceName = importedRouteTitle ?? "\(L10n.tr("route.creation.freehand")) · \(RouteGeometry.formatDistance(plannedRouteDistanceMeters))"
        } else if let firstName = routeWaypoints.first?.name, let lastName = routeWaypoints.last?.name {
            selectedPlaceName = "\(firstName) → \(lastName)"
        }
        isRouteSessionActive = true
        isJoystickSessionActive = false
        joystickProgress = nil
        joystickCruiseLocked = false
        pendingBackgroundJoystickProgress = nil
        trajectoryProgress = driver.initialProgress()
        pendingBackgroundTrajectoryProgress = nil
        startSessionInternal(
            mode: .send,
            trajectoryDriver: driver,
            joystickDriver: nil,
            durationOverrideSeconds: durationOverrideSeconds
        )
    }

    public func startJoystickSession(durationOverrideSeconds: TimeInterval? = nil) {
        guard !snapshot.isRunning else { return }
        isFreehandDrawing = false
        if let pending = pendingLocation {
            targetLocation = pending
            pendingLocation = nil
            persistActiveTargetNameIfApplicable()
            persistActiveTargetAddressIfApplicable()
        }
        let driver = JoystickDriver(
            initialLocation: targetLocation,
            maxSpeedMps: joystickSpeedMps,
            realisticMotionEnabled: routeRealisticMotionEnabled,
            waitForStartLock: true
        )
        controlMode = .joystick
        isRouteSessionActive = false
        trajectoryProgress = nil
        pendingBackgroundTrajectoryProgress = nil
        isJoystickSessionActive = true
        joystickCruiseLocked = false
        joystickProgress = driver.initialProgress()
        pendingBackgroundJoystickProgress = nil
        recordRecent(name: selectedPlaceName, subtitle: selectedPlaceAddress, location: targetLocation)
        persistRecoveryRecord()
        startSessionInternal(
            mode: .send,
            trajectoryDriver: nil,
            joystickDriver: driver,
            durationOverrideSeconds: durationOverrideSeconds
        )
    }

    public func updateJoystickInput(magnitude: Double, headingDegrees: Double?) {
        guard isJoystickSessionActive else { return }
        session?.setJoystickVector(magnitude: magnitude, headingDegrees: headingDegrees)
    }

    public func toggleJoystickCruiseLock() {
        guard isJoystickSessionActive else { return }
        joystickCruiseLocked.toggle()
        session?.setJoystickCruiseLocked(joystickCruiseLocked)
        if var prog = joystickProgress {
            prog.isCruiseLocked = joystickCruiseLocked
            joystickProgress = prog
        }
    }

    private func startSessionInternal(
        mode: SessionMode,
        trajectoryDriver: TrajectoryDriver?,
        joystickDriver: JoystickDriver?,
        durationOverrideSeconds: TimeInterval? = nil
    ) {
        guard !snapshot.isRunning else { return }
        guard let mfiSigner else {
            alertMessage = L10n.tr("error.mfi_unavailable")
            isRouteSessionActive = false
            trajectoryProgress = nil
            isJoystickSessionActive = false
            joystickProgress = nil
            return
        }

        if trajectoryDriver == nil && joystickDriver == nil {
            isRouteSessionActive = false
            trajectoryProgress = nil
            pendingBackgroundTrajectoryProgress = nil
            isJoystickSessionActive = false
            joystickProgress = nil
            joystickCruiseLocked = false
            pendingBackgroundJoystickProgress = nil
            if let pending = pendingLocation {
                targetLocation = pending
                pendingLocation = nil
                persistActiveTargetNameIfApplicable()
                persistActiveTargetAddressIfApplicable()
            }
            recordRecent(name: selectedPlaceName, subtitle: selectedPlaceAddress, location: targetLocation)
            persistRecoveryRecord()
        }
        interruptedSession = nil

        let effectiveDuration = durationOverrideSeconds ?? durationSeconds
        let config = SessionConfiguration(
            mode: mode,
            intervalSeconds: intervalSeconds,
            durationSeconds: mode == .probe ? max(20.0, effectiveDuration) : effectiveDuration
        )

        isAccessoryLocationConfirmed = false
        lastAccessoryTelemetryUptime = 0
        lastPreFreezeShieldUptime = 0
        resetLockConfirmationTracking(advanceEpoch: true)
        resetDeadReckoningTracker()
        needsLocationServiceRefresh = false
        isLocationRefreshGuideActive = false
        lastAutoReconnectAt = 0
        pendingBackgroundSnapshot = nil
        loggedReducedAccuracyForSession = false
        cancelRestoreRecovery()
        injectionPhase = .connecting
        cancelTriggerTasks()

        // Arm a temporary OS background task until iAP2 auth completes and activates pure CoreLocation
        // background keep-alive (no silent audio playback, no internal GPS wake before auth).
        keepAlive.prepareForSession()

        let sessionID = UUID()
        let newSession = AccessoryLocationSession(
            id: sessionID,
            initialLocation: targetLocation,
            microJitterEnabled: microJitterEnabled,
            cellularShieldActive: cellularSnapshot.isCellularBearerActive,
            trajectoryDriver: trajectoryDriver,
            joystickDriver: joystickDriver,
            onEvent: { [weak self] event in
                Task { @MainActor in
                    guard let self, self.session?.id == sessionID else { return }
                    self.appendEvent(event)
                }
            },
            onSnapshot: { [weak self] snap in
                Task { @MainActor in
                    guard let self, self.session?.id == sessionID else { return }
                    let stateChanged = self.snapshot.isRunning != snap.isRunning
                        || self.snapshot.linkReady != snap.linkReady
                        || self.snapshot.identified != snap.identified
                        || self.snapshot.authenticated != snap.authenticated
                        || self.snapshot.activeSentences != snap.activeSentences
                        || self.snapshot.lastError != snap.lastError

                    if snap.isRunning && (!snap.authenticated || snap.activeSentences.isEmpty) && self.isAccessoryLocationConfirmed {
                        self.confirmedLivenessTask?.cancel()
                        self.confirmedLivenessTask = nil
                        self.isAccessoryLocationConfirmed = false
                        self.resetLockConfirmationTracking(advanceEpoch: true)
                        self.resetDeadReckoningTracker()
                        self.session?.markCoreLocationConfirmed(false)
                    }

                    if self.isAppInForeground || stateChanged || !self.isAccessoryLocationConfirmed {
                        self.pendingBackgroundSnapshot = nil
                        self.snapshot = snap
                        self.updateInjectionPhase()
                    } else {
                        self.pendingBackgroundSnapshot = snap
                    }

                    if !snap.isRunning {
                        let wasRouteSession = self.isRouteSessionActive
                        self.session = nil
                        self.pendingBackgroundSnapshot = nil
                        self.pendingBackgroundTrajectoryProgress = nil
                        self.pendingBackgroundJoystickProgress = nil
                        self.isRouteSessionActive = false
                        self.trajectoryProgress = nil
                        self.isJoystickSessionActive = false
                        self.joystickProgress = nil
                        self.joystickCruiseLocked = false
                        self.cancelTriggerTasks()
                        self.keepAlive.stop()
                        self.coreLocation.setExternalFeedActive(false)
                        if snap.lastError == nil {
                            self.store.saveInterruptedSession(nil)
                            self.interruptedSession = nil
                        } else {
                            self.interruptedSession = self.store.loadInterruptedSession()
                        }
                        if !self.isRestoringRealLocation {
                            self.coreLocation.stop()
                        }
                        self.isAccessoryLocationConfirmed = false
                        self.resetLockConfirmationTracking(advanceEpoch: false)
                        self.resetDeadReckoningTracker()
                        self.needsLocationServiceRefresh = false
                        self.injectionPhase = .idle
                        if self.isLocationRefreshGuideActive {
                            self.isLocationRefreshGuideActive = false
                            LocationRefreshPresenter.shared.finishLocationRefresh(succeeded: false, message: L10n.tr("pip.finish.stopped.message"))
                        } else {
                            LocationRefreshPresenter.shared.stopTransientAudioKeepAlive()
                        }
                        if wasRouteSession {
                            self.restorePlaceMetadataForActiveTarget()
                        }
                    }
                }
            },
            onTrajectoryProgress: { [weak self] progress in
                Task { @MainActor in
                    guard let self, self.session?.id == sessionID else { return }
                    let importantTransition = self.trajectoryProgress?.isCompleted != progress.isCompleted
                        || self.trajectoryProgress?.isWaitingForStartLock != progress.isWaitingForStartLock
                        || self.trajectoryProgress?.lapCount != progress.lapCount
                        || self.trajectoryProgress?.isPaused != progress.isPaused
                        || self.trajectoryProgress?.isBriefStopping != progress.isBriefStopping
                    if self.isAppInForeground || importantTransition {
                        self.pendingBackgroundTrajectoryProgress = nil
                        self.trajectoryProgress = progress
                    } else {
                        self.pendingBackgroundTrajectoryProgress = progress
                    }
                }
            },
            onJoystickProgress: { [weak self] progress in
                Task { @MainActor in
                    guard let self, self.session?.id == sessionID else { return }
                    let importantTransition = self.joystickProgress?.isWaitingForStartLock != progress.isWaitingForStartLock
                        || self.joystickProgress?.isCruiseLocked != progress.isCruiseLocked
                        || self.joystickProgress?.isMoving != progress.isMoving
                    if self.isAppInForeground || importantTransition {
                        self.pendingBackgroundJoystickProgress = nil
                        self.joystickProgress = progress
                    } else {
                        self.pendingBackgroundJoystickProgress = progress
                    }
                }
            },
            onAuthenticated: { [weak self] in
                Task { @MainActor in
                    guard let self, self.session?.id == sessionID else { return }
                    self.handleSessionAuthenticated()
                }
            },
            onLocationRequested: { [weak self] in
                Task { @MainActor in
                    guard let self, self.session?.id == sessionID else { return }
                    self.handleLocationSubscribed()
                }
            },
            onLocationStopped: { [weak self] in
                Task { @MainActor in
                    guard let self, self.session?.id == sessionID else { return }
                    self.handleLocationStoppedBySystem()
                }
            },
            onSubscriptionRestarted: { [weak self] in
                Task { @MainActor in
                    guard let self, self.session?.id == sessionID else { return }
                    self.keepAlive.refreshAfterLocationToggle()
                }
            },
            onReconnecting: { [weak self] in
                Task { @MainActor in
                    guard let self, self.session?.id == sessionID else { return }
                    self.handleSessionReconnecting()
                }
            }
        )
        newSession.setFallbackRealLocation(freshRealLocationForDegrade)
        newSession.setDistantReferenceLocation(lastKnownRealLocation)
        self.session = newSession
        snapshot.isRunning = true
        newSession.start(configuration: config, mfiSigner: mfiSigner)
    }

    public func stopAndRestore() {
        let wasRouteSession = isRouteSessionActive
        cancelTriggerTasks()
        let activeSession = session
        session = nil
        pendingBackgroundSnapshot = nil
        pendingBackgroundTrajectoryProgress = nil
        pendingBackgroundJoystickProgress = nil
        isRouteSessionActive = false
        trajectoryProgress = nil
        isJoystickSessionActive = false
        joystickProgress = nil
        joystickCruiseLocked = false
        activeSession?.stop()
        keepAlive.stop()
        coreLocation.setExternalFeedActive(false)
        snapshot.isRunning = false
        snapshot.activeSentences = []
        snapshot.subscriptionPacketsAcknowledged = 0
        isAccessoryLocationConfirmed = false
        resetLockConfirmationTracking(advanceEpoch: false)
        resetDeadReckoningTracker()
        needsLocationServiceRefresh = false
        injectionPhase = .idle
        if isLocationRefreshGuideActive {
            isLocationRefreshGuideActive = false
            LocationRefreshPresenter.shared.teardown()
        }
        LocationRefreshPresenter.shared.stopTransientAudioKeepAlive()
        store.saveInterruptedSession(nil)
        interruptedSession = nil
        if wasRouteSession {
            restorePlaceMetadataForActiveTarget()
        }
        beginRealLocationRecovery()
    }

    // MARK: - Post-Stop Real GPS Recovery

    private func cancelRestoreRecovery() {
        restoreTask?.cancel()
        restoreTask = nil
        restoreNoticeTask?.cancel()
        restoreNoticeTask = nil
        isRestoringRealLocation = false
        needsRestoreLocationRefresh = false
        realLocationRestoredNotice = false
        if isRestoreRefreshGuideActive {
            isRestoreRefreshGuideActive = false
            LocationRefreshPresenter.shared.teardown()
        }
        LocationRefreshPresenter.shared.stopTransientAudioKeepAlive()
    }

    private func beginRealLocationRecovery() {
        restoreTask?.cancel()
        restoreNoticeTask?.cancel()
        restoreNoticeTask = nil
        isRestoringRealLocation = true
        needsRestoreLocationRefresh = false
        realLocationRestoredNotice = false
        lastRestoreAuthStatus = coreLocation.authorizationStatus

        restoreTask = Task { @MainActor [weak self] in
            // Wait briefly for Void NMEA (GGA quality=0 / RMC status=V) + iAP2 RST + tunnel close to flush.
            try? await Task.sleep(nanoseconds: 650_000_000)
            guard !Task.isCancelled, let self, !self.snapshot.isRunning else { return }

            // Actively request fresh internal GNSS/Wi-Fi/Cell fix so `locationd` flushes the cached accessory fix.
            self.coreLocation.requestAndStart()
            self.coreLocation.pulseForAccessoryLock(requestSingleFix: true)
            self.appendEvent(ProtocolEvent(
                name: "real_location_recovery_started",
                detail: "{\"event\":\"real_location_recovery_started\"}"
            ))

            try? await Task.sleep(nanoseconds: 3_500_000_000)
            guard !Task.isCancelled, self.isRestoringRealLocation, !self.snapshot.isRunning else { return }
            self.coreLocation.pulseForAccessoryLock(requestSingleFix: true)

            try? await Task.sleep(nanoseconds: 3_500_000_000)
            guard !Task.isCancelled, self.isRestoringRealLocation, !self.snapshot.isRunning else { return }
            // Indoors / weak GNSS: offer 1-tap PiP Location Services flush to guarantee instant restoration.
            self.needsRestoreLocationRefresh = true

            try? await Task.sleep(nanoseconds: 15_000_000_000)
            guard !Task.isCancelled, self.isRestoringRealLocation, !self.snapshot.isRunning else { return }
            if !self.isRestoreRefreshGuideActive {
                self.coreLocation.stop()
                self.isRestoringRealLocation = false
            }
        }
    }

    private func handleCoreLocationAuthChangeForRestore(_ status: CLAuthorizationStatus) {
        let prev = lastRestoreAuthStatus
        lastRestoreAuthStatus = status

        // Active injection refresh guide: react directly to real system Location Services OFF/ON transitions.
        if isLocationRefreshGuideActive && snapshot.isRunning {
            if status == .denied || status == .restricted {
                locationStopDebounceTask?.cancel()
                locationStopDebounceTask = nil
                if !locationRefreshSawDisabled || locationRefreshRecoveryTriggered {
                    locationRefreshSawDisabled = true
                    locationRefreshRecoveryTriggered = false
                    startLocationRefreshCountdown()
                }
            } else if locationRefreshSawDisabled,
                      !locationRefreshRecoveryTriggered,
                      (status == .authorizedAlways || status == .authorizedWhenInUse) {
                locationRefreshRecoveryTriggered = true
                refreshCountdownTask?.cancel()
                refreshCountdownTask = nil
                LocationRefreshPresenter.shared.updateLocationRefresh(
                    step: 3,
                    headline: L10n.tr("pip.step3.reopened.headline"),
                    subtitle: L10n.tr("pip.step3.reopened.subtitle")
                )
                keepAlive.refreshAfterLocationToggle(force: true)
                session?.triggerFastBurst(seconds: 25.0)
                schedulePostRefreshRecoveryWatchdog()
            }
            return
        }

        guard isRestoreRefreshGuideActive else { return }

        if status == .denied || status == .restricted {
            // User just toggled Location Services OFF -> start 5s countdown in PiP!
            startRestoreRefreshCountdown()
        } else if (prev == .denied || prev == .restricted)
            && (status == .authorizedAlways || status == .authorizedWhenInUse) {
            refreshCountdownTask?.cancel()
            refreshCountdownTask = nil
            LocationRefreshPresenter.shared.updateLocationRefresh(
                step: 3,
                headline: L10n.tr("pip.step3.restoring.headline"),
                subtitle: L10n.tr("pip.step3.restoring.subtitle")
            )
            coreLocation.requestAndStart()
            coreLocation.pulseForAccessoryLock(requestSingleFix: true)
        }
    }

    public func launchOneTapRestoreRefresh(skipAutoSettingsJump: Bool = false) {
        if !skipAutoSettingsJump && !canOpenShortcutsApp {
            presentLocationShortcutSetupSheet(missingTriggered: true, forRestore: true)
            return
        }
        restoreTask?.cancel()
        restoreTask = nil
        refreshCountdownTask?.cancel()
        refreshCountdownTask = nil
        isRestoreRefreshGuideActive = true
        isRestoringRealLocation = true
        lastRestoreAuthStatus = coreLocation.authorizationStatus
        let started = LocationRefreshPresenter.shared.startLocationRefreshGuide(countdownSeconds: 7, isDistant: false)
        guard started else {
            isRestoreRefreshGuideActive = false
            return
        }
        LocationRefreshPresenter.shared.updateLocationRefresh(
            step: 1,
            headline: L10n.tr("pip.step1.headline"),
            subtitle: L10n.tr("pip.step1.restore.subtitle")
        )
        guard !skipAutoSettingsJump else { return }
        // Let PiP enter smoothly before switching apps to Settings (avoids transition stutter).
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { [weak self] in
            guard let self, self.isRestoreRefreshGuideActive else { return }
            self.openLocationServicesSettings()
        }
    }

    private func startRestoreRefreshCountdown() {
        refreshCountdownTask?.cancel()
        let countdownTotal = 7
        refreshCountdownTask = Task { @MainActor [weak self] in
            for remaining in stride(from: countdownTotal, through: 1, by: -1) {
                guard !Task.isCancelled, let self, self.isRestoreRefreshGuideActive else { return }
                LocationRefreshPresenter.shared.updateLocationRefresh(
                    step: 2,
                    headline: L10n.tr("pip.step2.restore.headline"),
                    subtitle: L10n.tr("pip.step2.subtitle"),
                    countdown: remaining
                )
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
            guard !Task.isCancelled, let self, self.isRestoreRefreshGuideActive else { return }
            RelocTheme.hapticMedium()
            LocationRefreshPresenter.shared.updateLocationRefresh(
                step: 3,
                headline: L10n.tr("pip.step3.enable.headline"),
                subtitle: L10n.tr("pip.step3.restore.subtitle"),
                countdown: 0
            )
        }
    }

    // MARK: - Fast-Lock Auto-Trigger & One-Tap PiP Location Refresh

    private func cancelTriggerTasks() {
        subscriptionPulseTask?.cancel()
        subscriptionPulseTask = nil
        lockWatchdogTask?.cancel()
        lockWatchdogTask = nil
        confirmedLivenessTask?.cancel()
        confirmedLivenessTask = nil
        cooldownSubscriptionRetryTask?.cancel()
        cooldownSubscriptionRetryTask = nil
        postRefreshRecoveryTask?.cancel()
        postRefreshRecoveryTask = nil
        unexpectedStopRecoveryTask?.cancel()
        unexpectedStopRecoveryTask = nil
        refreshCountdownTask?.cancel()
        refreshCountdownTask = nil
        locationStopDebounceTask?.cancel()
        locationStopDebounceTask = nil
        locationRefreshSawDisabled = false
        locationRefreshRecoveryTriggered = false
    }

    private func handleSessionReconnecting() {
        guard snapshot.isRunning else { return }
        keepAlive.beginTransientBackgroundBridge(reason: "Reloc.Reconnect")
        confirmedLivenessTask?.cancel()
        confirmedLivenessTask = nil
        cooldownSubscriptionRetryTask?.cancel()
        cooldownSubscriptionRetryTask = nil
        if !isLocationRefreshGuideActive {
            subscriptionPulseTask?.cancel()
            subscriptionPulseTask = nil
            lockWatchdogTask?.cancel()
            lockWatchdogTask = nil
            unexpectedStopRecoveryTask?.cancel()
            unexpectedStopRecoveryTask = nil
        }
        let wasConfirmed = isAccessoryLocationConfirmed
        isAccessoryLocationConfirmed = false
        snapshot.linkReady = false
        snapshot.identified = false
        snapshot.authenticated = false
        snapshot.activeSentences = []
        snapshot.subscriptionPacketsAcknowledged = 0
        resetLockConfirmationTracking(advanceEpoch: true)
        resetDeadReckoningTracker()
        session?.markCoreLocationConfirmed(false)
        if wasConfirmed {
            appendEvent(ProtocolEvent(
                name: "accessory_lock_cleared_on_reconnect",
                detail: "{\"event\":\"accessory_lock_cleared_on_reconnect\"}"
            ))
        }
        updateInjectionPhase()
    }

    private func canTriggerAutoReconnect() -> Bool {
        let now = ProcessInfo.processInfo.systemUptime
        return lastAutoReconnectAt == 0 || (now - lastAutoReconnectAt) >= autoReconnectCooldownSeconds
    }

    private func handleSessionAuthenticated(forceRestartLocation: Bool = true) {
        guard snapshot.isRunning else { return }
        // Route LiveCoreLocationMonitor through BackgroundKeepAlive's single CLLocationManager
        // to avoid running two simultaneous navigation-grade CoreLocation consumers.
        coreLocation.setExternalFeedActive(true)
        // Activate navigation-grade CoreLocation right AFTER iAP2 auth succeeds so `locationd`
        // immediately pairs this fresh request with our authenticated external MFi GPS accessory.
        let effectiveForceRestart = isLocationRefreshGuideActive ? false : forceRestartLocation
        keepAlive.activateLocationSubscription(forceRestart: effectiveForceRestart)
        updateInjectionPhase()

        if isLocationRefreshGuideActive {
            subscriptionPulseTask?.cancel()
            subscriptionPulseTask = nil
            return
        }

        // Escalating wake-up strategy if `locationd` doesn't dispatch 0xFFFA promptly:
        // 1–2: non-destructive accuracy-tier nudge (avoids dropping active consumers to 0)
        // 3: hard CoreLocation pulse
        // 4: cooldown-guarded iAP2 link reconnect to clear stale `iap2d` state, then surface 1-tap refresh.
        subscriptionPulseTask?.cancel()
        cooldownSubscriptionRetryTask?.cancel()
        cooldownSubscriptionRetryTask = nil
        subscriptionPulseTask = Task { @MainActor [weak self] in
            for attempt in 1...3 {
                let delayNs: UInt64 = attempt == 1 ? 1_500_000_000 : 2_000_000_000
                try? await Task.sleep(nanoseconds: delayNs)
                guard !Task.isCancelled, let self, self.snapshot.isRunning else { return }
                if !self.snapshot.activeSentences.isEmpty { return }
                self.appendEvent(ProtocolEvent(
                    name: "auto_subscription_pulse",
                    detail: "{\"event\":\"auto_subscription_pulse\",\"attempt\":\(attempt),\"mode\":\"\(attempt < 3 ? "nudge" : "pulse")\"}"
                ))
                if attempt < 3 {
                    self.keepAlive.nudgeLocationSubscription()
                } else {
                    self.keepAlive.pulseLocationSubscription()
                }
            }

            try? await Task.sleep(nanoseconds: 2_500_000_000)
            guard !Task.isCancelled, let self, self.snapshot.isRunning else { return }
            if !self.snapshot.activeSentences.isEmpty { return }

            if self.canTriggerAutoReconnect() {
                self.lastAutoReconnectAt = ProcessInfo.processInfo.systemUptime
                self.appendEvent(ProtocolEvent(
                    name: "auto_subscription_reconnect",
                    detail: "{\"event\":\"auto_subscription_reconnect\"}"
                ))
                self.session?.requestLinkReconnect(reason: "waiting_subscription_timeout")
            } else {
                self.needsLocationServiceRefresh = true
                let elapsed = ProcessInfo.processInfo.systemUptime - self.lastAutoReconnectAt
                let remaining = max(2.0, self.autoReconnectCooldownSeconds - elapsed + 0.5)
                self.cooldownSubscriptionRetryTask?.cancel()
                self.cooldownSubscriptionRetryTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: UInt64(remaining * 1_000_000_000))
                    guard !Task.isCancelled,
                          let self,
                          self.snapshot.isRunning,
                          !self.isLocationRefreshGuideActive,
                          self.snapshot.activeSentences.isEmpty else { return }
                    self.lastAutoReconnectAt = ProcessInfo.processInfo.systemUptime
                    self.appendEvent(ProtocolEvent(
                        name: "auto_subscription_reconnect",
                        detail: "{\"event\":\"auto_subscription_reconnect\",\"reason\":\"cooldown_retry\"}"
                    ))
                    self.session?.requestLinkReconnect(reason: "waiting_subscription_cooldown_retry")
                }
            }
        }
    }

    private func handleLocationSubscribed() {
        subscriptionPulseTask?.cancel()
        subscriptionPulseTask = nil
        cooldownSubscriptionRetryTask?.cancel()
        cooldownSubscriptionRetryTask = nil
        unexpectedStopRecoveryTask?.cancel()
        unexpectedStopRecoveryTask = nil
        locationStopDebounceTask?.cancel()
        locationStopDebounceTask = nil
        if !isAccessoryLocationConfirmed {
            resetLockConfirmationTracking(advanceEpoch: true)
        }
        updateInjectionPhase()

        if isLocationRefreshGuideActive {
            if locationRefreshSawDisabled {
                refreshCountdownTask?.cancel()
                refreshCountdownTask = nil
                LocationRefreshPresenter.shared.updateLocationRefresh(
                    step: 3,
                    headline: L10n.tr("pip.step3.subscribed.headline"),
                    subtitle: L10n.tr("pip.step3.subscribed.subtitle")
                )
                session?.triggerFastBurst(seconds: 25.0)
                if !locationRefreshRecoveryTriggered {
                    locationRefreshRecoveryTriggered = true
                    schedulePostRefreshRecoveryWatchdog()
                }
            }
            return
        }
        scheduleLockWatchdog()
    }

    private func handleLocationStoppedBySystem() {
        confirmedLivenessTask?.cancel()
        confirmedLivenessTask = nil
        lockWatchdogTask?.cancel()
        lockWatchdogTask = nil
        isAccessoryLocationConfirmed = false
        snapshot.subscriptionPacketsAcknowledged = 0
        resetLockConfirmationTracking(advanceEpoch: true)
        resetDeadReckoningTracker()
        session?.markCoreLocationConfirmed(false)
        updateInjectionPhase()

        // Debounce 0xFFFC by 0.9s during PiP refresh so transient app-switch hiccups never falsely
        // start the countdown before the user actually toggles Location Services off.
        if isLocationRefreshGuideActive && !locationRefreshSawDisabled {
            locationStopDebounceTask?.cancel()
            locationStopDebounceTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 900_000_000)
                guard !Task.isCancelled,
                      let self,
                      self.isLocationRefreshGuideActive,
                      !self.locationRefreshSawDisabled,
                      self.snapshot.isRunning,
                      self.snapshot.activeSentences.isEmpty else { return }
                self.locationRefreshSawDisabled = true
                self.locationRefreshRecoveryTriggered = false
                self.startLocationRefreshCountdown()
            }
            return
        }

        // Unexpected 0xFFFC during a multi-hour background session: debounce briefly, then
        // wake 0xFFFA non-destructively (never dropping the background location assertion).
        if !isLocationRefreshGuideActive && snapshot.isRunning {
            unexpectedStopRecoveryTask?.cancel()
            unexpectedStopRecoveryTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                guard !Task.isCancelled,
                      let self,
                      self.snapshot.isRunning,
                      !self.isLocationRefreshGuideActive,
                      self.snapshot.activeSentences.isEmpty else { return }
                self.appendEvent(ProtocolEvent(
                    name: "auto_subscription_recovery_after_stop",
                    detail: "{\"event\":\"auto_subscription_recovery_after_stop\"}"
                ))
                self.handleSessionAuthenticated(forceRestartLocation: false)
            }
        }
    }

    private func scheduleLockWatchdog() {
        lockWatchdogTask?.cancel()
        lockWatchdogTask = Task { @MainActor [weak self] in
            // Stage 1 (2.0s): boost valid NMEA stream to 5 Hz + non-destructive CoreLocation nudge.
            // Never emit void NMEA (quality=0) or tear down an active 0xFFFA endpoint here, as doing so
            // drops external GPS authority and causes CLNMEAScreener to lock onto real Wi-Fi/Cell fixes.
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            do {
                guard !Task.isCancelled, let vm = self, vm.snapshot.isRunning else { return }
                if vm.isAccessoryLocationConfirmed { return }
                vm.appendEvent(ProtocolEvent(
                    name: "auto_lock_nudge",
                    detail: "{\"event\":\"auto_lock_nudge\"}"
                ))
                vm.session?.triggerFastBurst(seconds: 12.0)
                if !vm.snapshot.activeSentences.isEmpty {
                    vm.keepAlive.nudgeLocationSubscription()
                }
            }

            // Stage 2 (5.0s): second non-destructive nudge while keeping the healthy 0xFFFA stream unbroken.
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            do {
                guard !Task.isCancelled, let vm = self, vm.snapshot.isRunning else { return }
                if vm.isAccessoryLocationConfirmed { return }
                vm.session?.triggerFastBurst(seconds: 10.0)
                if !vm.snapshot.activeSentences.isEmpty {
                    vm.keepAlive.nudgeLocationSubscription()
                }
            }

            // Stage 3 (8.0s): if valid NMEA has been ACKed for 8s without confirmation, CLNMEAScreener
            // is blocking the jump — surface the 1-tap Location Services refresh banner cleanly.
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            do {
                guard !Task.isCancelled, let vm = self, vm.snapshot.isRunning else { return }
                if vm.isAccessoryLocationConfirmed { return }
                vm.needsLocationServiceRefresh = true
            }

            // Stage 4+: non-terminating exponential-backoff relock loop (15s -> 30s -> 60s capped)
            // so unconfirmed sessions keep self-healing automatically if interference clears.
            var backoffSeconds: UInt64 = 15
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: backoffSeconds * 1_000_000_000)
                guard !Task.isCancelled, let vm = self, vm.snapshot.isRunning else { return }
                if vm.isAccessoryLocationConfirmed { return }
                if !vm.isLocationRefreshGuideActive {
                    vm.appendEvent(ProtocolEvent(
                        name: "auto_lock_watchdog_retry",
                        detail: "{\"event\":\"auto_lock_watchdog_retry\",\"backoff_s\":\(backoffSeconds)}"
                    ))
                    vm.session?.triggerFastBurst(seconds: 10.0)
                    if vm.snapshot.activeSentences.isEmpty {
                        if vm.snapshot.authenticated {
                            vm.keepAlive.refreshAfterLocationToggle()
                        }
                    } else {
                        vm.keepAlive.nudgeLocationSubscription()
                    }
                }
                backoffSeconds = min(60, backoffSeconds * 2)
            }
        }
    }

    private func resetLockConfirmationTracking(advanceEpoch: Bool = true) {
        consecutiveLockConfirmCount = 0
        lastConfirmSampleTimestamp = nil
        lastConfirmSampleUptime = 0
        consecutiveLockLossCount = 0
        if advanceEpoch {
            lockEpochStartDate = Date()
        }
    }

    private func resetDeadReckoningTracker() {
        lastAccessoryVerticalAccuracy = nil
        consecutiveVertAccIncreases = 0
        lastAccessoryReportedCoordinate = nil
        freezeAnchorCoordinate = nil
        frozenHighVertAccStreak = 0
        consecutivePinnedWhileMovingCount = 0
    }

    /// Low-wakeup two-stage liveness monitor active while `isAccessoryLocationConfirmed == true`.
    /// Sleeps dynamically to the next deadline instead of fixed polling, enforces callback liveness in
    /// foreground and active moving sessions (route/joystick), and leaves screen-locked stationary
    /// background sessions to `BackgroundKeepAlive`'s native 30s watchdog so `v1.2.1` smooth
    /// micro-jitter and 15x snapshot throttling remain undisturbed.
    private func scheduleConfirmedLivenessWatchdog(immediateProbe: Bool = false) {
        confirmedLivenessTask?.cancel()
        confirmedLivenessTask = Task { @MainActor [weak self] in
            var runImmediateProbe = immediateProbe
            while !Task.isCancelled {
                guard let self,
                      self.snapshot.isRunning,
                      self.isAccessoryLocationConfirmed,
                      !self.isLocationRefreshGuideActive else { return }

                if !self.snapshot.authenticated || self.snapshot.activeSentences.isEmpty {
                    self.demoteConfirmedLockDueToStall(reason: "subscription_inactive")
                    return
                }

                let isMovingSession = self.isRouteSessionActive || self.isJoystickSessionActive
                let shouldEnforceCallbackLiveness = self.isAppInForeground || isMovingSession

                var silentElapsedForLog: TimeInterval = 0
                if !runImmediateProbe {
                    if !shouldEnforceCallbackLiveness {
                        try? await Task.sleep(nanoseconds: 15_000_000_000)
                        continue
                    }

                    let silentLimit = (isMovingSession && !self.isAppInForeground)
                        ? max(20.0, self.intervalSeconds * 2.5 + 10.0)
                        : max(12.0, self.intervalSeconds * 2.2 + 5.0)
                    let nowUptime = ProcessInfo.processInfo.systemUptime
                    let silentElapsed = self.lastAccessoryTelemetryUptime > 0
                        ? (nowUptime - self.lastAccessoryTelemetryUptime)
                        : (silentLimit + 1.0)
                    let latestTimestampStale: Bool = {
                        guard let raw = self.coreLocation.latestRaw else { return true }
                        return abs(raw.timestamp.timeIntervalSinceNow) >= silentLimit
                    }()

                    if silentElapsed < silentLimit && !latestTimestampStale {
                        let waitSeconds = max(2.0, silentLimit - silentElapsed + 0.25)
                        try? await Task.sleep(nanoseconds: UInt64(waitSeconds * 1_000_000_000))
                        continue
                    }
                    silentElapsedForLog = silentElapsed
                } else {
                    let nowUptime = ProcessInfo.processInfo.systemUptime
                    silentElapsedForLog = self.lastAccessoryTelemetryUptime > 0
                        ? (nowUptime - self.lastAccessoryTelemetryUptime)
                        : 0
                }

                let wasImmediate = runImmediateProbe
                runImmediateProbe = false

                guard !Task.isCancelled,
                      self.snapshot.isRunning,
                      self.isAccessoryLocationConfirmed,
                      !self.isLocationRefreshGuideActive else { return }

                if !self.snapshot.authenticated || self.snapshot.activeSentences.isEmpty {
                    self.demoteConfirmedLockDueToStall(reason: "subscription_inactive")
                    return
                }
                guard self.isAppInForeground || self.isRouteSessionActive || self.isJoystickSessionActive else {
                    continue
                }

                // Stage A: Non-destructive probe to distinguish coalesced stationary updates from a genuine stall.
                let probeStartUptime = ProcessInfo.processInfo.systemUptime
                self.appendEvent(ProtocolEvent(
                    name: "confirmed_lock_liveness_probe",
                    detail: String(
                        format: "{\"event\":\"confirmed_lock_liveness_probe\",\"silent_s\":%.1f,\"foreground_resume\":%@}",
                        silentElapsedForLog,
                        wasImmediate ? "true" : "false"
                    )
                ))
                self.session?.triggerFastBurst(seconds: 6.0)
                self.keepAlive.nudgeLocationSubscription()

                try? await Task.sleep(nanoseconds: 3_500_000_000)
                guard !Task.isCancelled,
                      self.snapshot.isRunning,
                      self.isAccessoryLocationConfirmed,
                      !self.isLocationRefreshGuideActive else { return }

                if !self.snapshot.authenticated || self.snapshot.activeSentences.isEmpty {
                    self.demoteConfirmedLockDueToStall(reason: "subscription_inactive")
                    return
                }
                guard self.isAppInForeground || self.isRouteSessionActive || self.isJoystickSessionActive else {
                    continue
                }

                let receivedFreshAccessoryCallback = self.lastAccessoryTelemetryUptime >= probeStartUptime
                    && (self.coreLocation.latestRaw?.isProducedByAccessory == true)
                    && abs((self.coreLocation.latestRaw?.timestamp ?? .distantPast).timeIntervalSinceNow) < 10.0

                if !receivedFreshAccessoryCallback {
                    // Stage B: Confirmed silent callback stall -> demote false lock & run auto-recovery.
                    self.demoteConfirmedLockDueToStall(reason: "telemetry_callback_stalled")
                    return
                }
            }
        }
    }

    private func demoteConfirmedLockDueToStall(reason: String) {
        guard isAccessoryLocationConfirmed else { return }
        confirmedLivenessTask?.cancel()
        confirmedLivenessTask = nil
        isAccessoryLocationConfirmed = false
        resetLockConfirmationTracking(advanceEpoch: true)
        resetDeadReckoningTracker()
        session?.markCoreLocationConfirmed(false)
        appendEvent(ProtocolEvent(
            name: "accessory_lock_lost",
            detail: "{\"event\":\"accessory_lock_lost\",\"reason\":\"\(reason)\"}",
            isError: true
        ))
        if snapshot.isRunning && !isLocationRefreshGuideActive {
            if snapshot.activeSentences.isEmpty {
                if snapshot.authenticated {
                    handleSessionAuthenticated(forceRestartLocation: false)
                }
            } else {
                session?.triggerFastBurst(seconds: 20.0)
                keepAlive.nudgeLocationSubscription()
                scheduleLockWatchdog()
            }
        }
        updateInjectionPhase()
    }

    private func evaluateCoreLocationConfirmation(_ telemetry: LiveLocationTelemetry?) {
        if let telemetry, telemetry.isProducedByAccessory == false {
            let real = TargetLocation(latitude: telemetry.latitude, longitude: telemetry.longitude, altitude: telemetry.altitude)
            freshRealLocationForDegrade = real
            lastKnownRealLocation = real
            session?.setFallbackRealLocation(real)
            session?.setDistantReferenceLocation(real)
            let shouldPersist: Bool
            if let prev = lastPersistedRealLocation {
                shouldPersist = RouteGeometry.distanceMeters(
                    lat1: prev.latitude,
                    lon1: prev.longitude,
                    lat2: real.latitude,
                    lon2: real.longitude
                ) > 50.0
            } else {
                shouldPersist = true
            }
            if shouldPersist {
                lastPersistedRealLocation = real
                store.saveCachedRealLocation(real)
            }
        }
        // Post-stop recovery check: wait until `locationd` delivers a fresh internal (non-accessory) fix.
        if isRestoringRealLocation && !snapshot.isRunning {
            guard let telemetry else { return }
            let isFresh = abs(telemetry.timestamp.timeIntervalSinceNow) < 15.0
            if isFresh && telemetry.isProducedByAccessory == false {
                restoreTask?.cancel()
                restoreTask = nil
                isRestoringRealLocation = false
                needsRestoreLocationRefresh = false
                realLocationRestoredNotice = true
                coreLocation.stop()
                LocationRefreshPresenter.shared.stopTransientAudioKeepAlive()
                RelocTheme.hapticSuccess()
                appendEvent(ProtocolEvent(
                    name: "real_location_restored",
                    detail: String(format: "{\"event\":\"real_location_restored\",\"lat\":%.5f,\"lon\":%.5f,\"accuracy_m\":%.1f}", telemetry.latitude, telemetry.longitude, telemetry.horizontalAccuracy)
                ))
                if isRestoreRefreshGuideActive {
                    isRestoreRefreshGuideActive = false
                    refreshCountdownTask?.cancel()
                    refreshCountdownTask = nil
                    LocationRefreshPresenter.shared.finishLocationRefresh(
                        succeeded: true,
                        message: L10n.tr("pip.finish.restored.message"),
                        headline: L10n.tr("pip.finish.restored.headline")
                    )
                }
                restoreNoticeTask?.cancel()
                restoreNoticeTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: 4_000_000_000)
                    guard !Task.isCancelled, let self else { return }
                    self.realLocationRestoredNotice = false
                }
            }
            return
        }

        guard snapshot.isRunning, let telemetry else {
            if !snapshot.isRunning {
                isAccessoryLocationConfirmed = false
                resetDeadReckoningTracker()
            }
            return
        }
        if coreLocation.isReducedAccuracy && !loggedReducedAccuracyForSession {
            loggedReducedAccuracyForSession = true
            appendEvent(ProtocolEvent(
                name: "reduced_accuracy_detected",
                detail: "{\"event\":\"reduced_accuracy_detected\"}",
                isError: true
            ))
        }
        let expectedLoc = session?.currentComparisonLocation() ?? targetLocation
        let targetCL = CLLocation(latitude: expectedLoc.latitude, longitude: expectedLoc.longitude)
        let reportedCL = CLLocation(latitude: telemetry.latitude, longitude: telemetry.longitude)
        let distance = targetCL.distance(from: reportedCL)
        let nowUptime = ProcessInfo.processInfo.systemUptime
        let isWithinRecentWindow = abs(telemetry.timestamp.timeIntervalSinceNow) < 10.0
        let isAfterEpochStart = isAccessoryLocationConfirmed
            || telemetry.timestamp >= lockEpochStartDate.addingTimeInterval(-1.0)
        let isFreshFix = isWithinRecentWindow && isAfterEpochStart

        // Multi-signal detection for iOS `locationd` @ClxADL dead-reckoning freeze when `CLNmeaScreener`
        // rejects external NMEA:
        // 1. Anchor-based displacement resists sub-meter stationary 0.1 kt noise resets;
        // 2. Detects both monotonic `verticalAccuracy` inflation (>=20 m) and high-ceiling plateaus (>=22 m);
        // 3. Detects active route/joystick motion where expected target pulls away while reported fix stays pinned.
        var isDeadReckoningFrozen = false
        if telemetry.isProducedByAccessory == true {
            if isWithinRecentWindow {
                lastAccessoryTelemetryUptime = nowUptime
            }
            let curCoord = CLLocationCoordinate2D(latitude: telemetry.latitude, longitude: telemetry.longitude)
            let isActivelyMovingSession: Bool
            let activeExpectedSpeedMps: Double
            if isRouteSessionActive {
                let waiting = session?.isTrajectoryWaitingForLock() ?? true
                let liveProg = pendingBackgroundTrajectoryProgress ?? trajectoryProgress
                if !waiting, let prog = liveProg, !prog.isPaused && !prog.isCompleted && !prog.isBriefStopping {
                    isActivelyMovingSession = prog.currentSpeedMps >= 1.0
                    activeExpectedSpeedMps = prog.currentSpeedMps
                } else {
                    isActivelyMovingSession = false
                    activeExpectedSpeedMps = 0.0
                }
            } else if isJoystickSessionActive {
                let waiting = session?.isTrajectoryWaitingForLock() ?? true
                let liveJoy = pendingBackgroundJoystickProgress ?? joystickProgress
                if !waiting, let joy = liveJoy, joy.isMoving {
                    isActivelyMovingSession = joy.currentSpeedMps >= 1.0
                    activeExpectedSpeedMps = joy.currentSpeedMps
                } else {
                    isActivelyMovingSession = false
                    activeExpectedSpeedMps = 0.0
                }
            } else {
                isActivelyMovingSession = false
                activeExpectedSpeedMps = 0.0
            }

            let anchor = freezeAnchorCoordinate ?? lastAccessoryReportedCoordinate ?? curCoord
            if freezeAnchorCoordinate == nil {
                freezeAnchorCoordinate = anchor
            }
            let distFromAnchor = RouteGeometry.distanceMeters(
                lat1: anchor.latitude,
                lon1: anchor.longitude,
                lat2: curCoord.latitude,
                lon2: curCoord.longitude
            )
            let anchorResetMeters = (isRouteSessionActive || isJoystickSessionActive) ? 1.5 : 3.0
            let vertAccHealthyRecovery = telemetry.verticalAccuracy >= 0 && telemetry.verticalAccuracy < 12.0

            if distFromAnchor >= anchorResetMeters {
                freezeAnchorCoordinate = curCoord
                consecutivePinnedWhileMovingCount = 0
                consecutiveVertAccIncreases = 0
                frozenHighVertAccStreak = 0
            } else {
                if isActivelyMovingSession && distance >= max(20.0, activeExpectedSpeedMps * 2.5) {
                    consecutivePinnedWhileMovingCount += 1
                } else {
                    consecutivePinnedWhileMovingCount = 0
                }

                if telemetry.verticalAccuracy >= 0, let prevVert = lastAccessoryVerticalAccuracy {
                    if telemetry.verticalAccuracy > prevVert + 0.05 {
                        consecutiveVertAccIncreases += 1
                    } else if telemetry.verticalAccuracy < prevVert - 0.1 {
                        consecutiveVertAccIncreases = 0
                    }

                    if telemetry.verticalAccuracy >= 22.0 && telemetry.verticalAccuracy >= prevVert - 0.05 {
                        frozenHighVertAccStreak += 1
                    } else if telemetry.verticalAccuracy < 18.0 {
                        frozenHighVertAccStreak = 0
                    }
                }
            }
            if vertAccHealthyRecovery {
                frozenHighVertAccStreak = 0
            }
            lastAccessoryVerticalAccuracy = telemetry.verticalAccuracy >= 0 ? telemetry.verticalAccuracy : nil
            lastAccessoryReportedCoordinate = curCoord

            let vertInflationFrozen = consecutiveVertAccIncreases >= 6 && telemetry.verticalAccuracy >= 20.0
            let vertPlateauFrozen = frozenHighVertAccStreak >= 6 && telemetry.verticalAccuracy >= 22.0
            let motionPinnedFrozen = consecutivePinnedWhileMovingCount >= 5
            if vertInflationFrozen || vertPlateauFrozen || motionPinnedFrozen {
                isDeadReckoningFrozen = true
            } else if consecutiveVertAccIncreases >= 3,
                      telemetry.verticalAccuracy >= 12.0,
                      !snapshot.activeSentences.isEmpty,
                      !isLocationRefreshGuideActive,
                      (nowUptime - lastPreFreezeShieldUptime) >= 15.0 {
                // Early @ClxADL pre-freeze shield: fire a bounded 10s 5 Hz forced-cadence shield
                // and non-destructive CoreLocation nudge before verticalAccuracy climbs to the 20m freeze cliff.
                lastPreFreezeShieldUptime = nowUptime
                appendEvent(ProtocolEvent(
                    name: "dead_reckoning_early_shield",
                    detail: String(
                        format: "{\"event\":\"dead_reckoning_early_shield\",\"vert_acc_m\":%.1f,\"streak\":%d,\"distance_m\":%.1f}",
                        telemetry.verticalAccuracy,
                        consecutiveVertAccIncreases,
                        distance
                    )
                ))
                session?.triggerForcedCadenceShield(seconds: 10.0)
                keepAlive.nudgeLocationSubscription()
            }
        } else {
            resetDeadReckoningTracker()
        }

        // Tight distance thresholds prevent stale dead-reckoned pins from falsely confirming a route
        // or short-range fixed-point relocation (25m acquire / 35m steady-state hysteresis).
        // Use the live (unthrottled) progress while backgrounded so high-speed driving/cycling
        // doesn't fall back to a stale foreground speed and falsely trigger lock loss.
        let maxDistanceMeters: Double
        if isRouteSessionActive {
            let waitingForLock = session?.isTrajectoryWaitingForLock() ?? true
            let liveProg = pendingBackgroundTrajectoryProgress ?? trajectoryProgress
            if waitingForLock {
                maxDistanceMeters = 25.0
            } else if let prog = liveProg, !prog.isPaused && !prog.isCompleted {
                maxDistanceMeters = max(35.0, prog.currentSpeedMps * 3.5)
            } else {
                maxDistanceMeters = 50.0
            }
        } else if isJoystickSessionActive {
            let waitingForLock = session?.isTrajectoryWaitingForLock() ?? true
            let liveJoy = pendingBackgroundJoystickProgress ?? joystickProgress
            if waitingForLock {
                maxDistanceMeters = 25.0
            } else if let joy = liveJoy, joy.isMoving {
                maxDistanceMeters = max(40.0, joy.currentSpeedMps * 3.5)
            } else {
                maxDistanceMeters = 55.0
            }
        } else {
            maxDistanceMeters = isAccessoryLocationConfirmed ? 35.0 : 25.0
        }

        let hasFreshSessionPackets = isAccessoryLocationConfirmed || snapshot.subscriptionPacketsAcknowledged >= 2
        let rawCandidateConfirmed = !snapshot.activeSentences.isEmpty
            && hasFreshSessionPackets
            && isFreshFix
            && (telemetry.isProducedByAccessory == true)
            && !isDeadReckoningFrozen
            && distance < maxDistanceMeters

        let confirmed: Bool
        if isAccessoryLocationConfirmed {
            if rawCandidateConfirmed {
                consecutiveLockLossCount = 0
                confirmed = true
            } else {
                consecutiveLockLossCount += 1
                // Tolerate brief transient lag on tight turns (3 misses while still accessory-sourced;
                // 2 misses if internal GPS took over; immediate hold if @ClxADL dead-reckoning froze).
                let requiredMisses = (telemetry.isProducedByAccessory == true) ? 3 : 2
                if !isDeadReckoningFrozen && consecutiveLockLossCount < requiredMisses {
                    return
                }
                confirmed = false
            }
        } else {
            if rawCandidateConfirmed {
                let sampleAdvanced: Bool
                if let prevTS = lastConfirmSampleTimestamp {
                    sampleAdvanced = telemetry.timestamp > prevTS || (nowUptime - lastConfirmSampleUptime) >= 0.18
                } else {
                    sampleAdvanced = true
                }
                if sampleAdvanced {
                    consecutiveLockConfirmCount += 1
                    lastConfirmSampleTimestamp = telemetry.timestamp
                    lastConfirmSampleUptime = nowUptime
                }
                confirmed = (consecutiveLockConfirmCount >= 2)
            } else {
                consecutiveLockConfirmCount = 0
                lastConfirmSampleTimestamp = nil
                lastConfirmSampleUptime = 0
                confirmed = false
            }
        }

        if confirmed != isAccessoryLocationConfirmed {
            let wasConfirmed = isAccessoryLocationConfirmed
            isAccessoryLocationConfirmed = confirmed
            session?.markCoreLocationConfirmed(confirmed)
            if confirmed {
                consecutiveLockConfirmCount = 0
                consecutiveLockLossCount = 0
                lastPreFreezeShieldUptime = 0
                needsLocationServiceRefresh = false
                lockWatchdogTask?.cancel()
                lockWatchdogTask = nil
                keepAlive.endTransientBackgroundBridge()
                LocationRefreshPresenter.shared.stopTransientAudioKeepAlive()
                RelocTheme.hapticSuccess()
                appendEvent(ProtocolEvent(
                    name: "accessory_location_confirmed",
                    detail: String(format: "{\"event\":\"accessory_location_confirmed\",\"distance_m\":%.1f,\"accuracy_m\":%.1f,\"vert_acc_m\":%.1f,\"alt_m\":%.1f}", distance, telemetry.horizontalAccuracy, telemetry.verticalAccuracy, telemetry.altitude)
                ))
                if isLocationRefreshGuideActive {
                    isLocationRefreshGuideActive = false
                    locationRefreshRetryCount = 0
                    postRefreshRecoveryTask?.cancel()
                    postRefreshRecoveryTask = nil
                    refreshCountdownTask?.cancel()
                    refreshCountdownTask = nil
                    LocationRefreshPresenter.shared.finishLocationRefresh(
                        succeeded: true,
                        message: L10n.format("pip.finish.succeeded.message", selectedPlaceName)
                    )
                }
                scheduleConfirmedLivenessWatchdog()
            } else {
                confirmedLivenessTask?.cancel()
                confirmedLivenessTask = nil
                resetLockConfirmationTracking(advanceEpoch: true)
                if wasConfirmed && !isLocationRefreshGuideActive && !snapshot.activeSentences.isEmpty {
                    // Mid-session lock drift or `CLNmeaScreener` dead-reckoning freeze: hold trajectory,
                    // burst valid NMEA, and surface refresh banner immediately if screening blocked updates.
                    let reason = isDeadReckoningFrozen ? "dead_reckoning_screening_block" : "coordinate_drift"
                    appendEvent(ProtocolEvent(
                        name: "accessory_lock_lost",
                        detail: String(format: "{\"event\":\"accessory_lock_lost\",\"reason\":\"%@\",\"distance_m\":%.1f,\"vert_acc_m\":%.1f}", reason, distance, telemetry.verticalAccuracy),
                        isError: isDeadReckoningFrozen
                    ))
                    session?.triggerFastBurst(seconds: 20.0)
                    keepAlive.nudgeLocationSubscription()
                    if isDeadReckoningFrozen {
                        needsLocationServiceRefresh = true
                    }
                    scheduleLockWatchdog()
                }
            }
            updateInjectionPhase()
        } else if !confirmed && isDeadReckoningFrozen && !needsLocationServiceRefresh && !isLocationRefreshGuideActive {
            needsLocationServiceRefresh = true
            appendEvent(ProtocolEvent(
                name: "accessory_screening_blocked",
                detail: String(format: "{\"event\":\"accessory_screening_blocked\",\"distance_m\":%.1f,\"vert_acc_m\":%.1f}", distance, telemetry.verticalAccuracy),
                isError: true
            ))
            updateInjectionPhase()
        }
    }

    private func updateInjectionPhase() {
        guard snapshot.isRunning else {
            injectionPhase = .idle
            return
        }
        if isAccessoryLocationConfirmed {
            injectionPhase = .activeConfirmed
        } else if !snapshot.activeSentences.isEmpty || snapshot.subscriptionPacketsAcknowledged > 0 {
            injectionPhase = .injectingPendingLock
        } else if snapshot.authenticated {
            injectionPhase = .waitingSubscription
        } else {
            injectionPhase = .connecting
        }
    }

    /// Launches a floating PiP countdown guide and jumps straight to iOS Location Services Settings
    /// for a guaranteed 100% cache flush when `locationd` clings to a stale internal GNSS/Wi-Fi fix.
    public func launchOneTapLocationRefresh(skipAutoSettingsJump: Bool = false) {
        guard snapshot.isRunning else { return }
        if !skipAutoSettingsJump && !canOpenShortcutsApp {
            presentLocationShortcutSetupSheet(missingTriggered: true, forRestore: false)
            return
        }
        // Cancel background pulse/watchdog tasks immediately so they never stop CLLocationManager
        // and falsely trigger a 0xFFFC countdown before the user touches Location Services.
        cancelTriggerTasks()
        let countdown = effectiveRefreshCountdownSeconds
        let distant = isDistantFromRealLocation || isInspectedLocationDistant
        // Acquire a temporary OS background task (~25–30s) paired with PiP to bridge the
        // Location Services OFF window without playing any silent audio.
        keepAlive.beginTransientBackgroundBridge(reason: "Reloc.LocationRefresh")
        isLocationRefreshGuideActive = true
        locationRefreshSawDisabled = false
        locationRefreshRecoveryTriggered = false
        locationRefreshRetryCount = 0
        lastRestoreAuthStatus = coreLocation.authorizationStatus
        let started = LocationRefreshPresenter.shared.startLocationRefreshGuide(countdownSeconds: countdown, isDistant: distant)
        guard started else {
            isLocationRefreshGuideActive = false
            keepAlive.endTransientBackgroundBridge()
            if !isAccessoryLocationConfirmed {
                if snapshot.activeSentences.isEmpty {
                    handleSessionAuthenticated(forceRestartLocation: false)
                } else {
                    scheduleLockWatchdog()
                }
            }
            return
        }
        session?.triggerFastBurst(seconds: max(60.0, Double(countdown) + 40.0))
        guard !skipAutoSettingsJump else { return }
        // Wait briefly for PiP to enter smoothly before switching to Settings (prevents stutter).
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { [weak self] in
            guard let self, self.isLocationRefreshGuideActive, self.snapshot.isRunning else { return }
            self.openLocationServicesSettings()
        }
    }

    private func handleRefreshGuideClosed() {
        let wasInjectionGuide = isLocationRefreshGuideActive
        let wasRestoreGuide = isRestoreRefreshGuideActive
        isLocationRefreshGuideActive = false
        isRestoreRefreshGuideActive = false
        locationRefreshSawDisabled = false
        locationRefreshRecoveryTriggered = false
        refreshCountdownTask?.cancel()
        refreshCountdownTask = nil
        postRefreshRecoveryTask?.cancel()
        postRefreshRecoveryTask = nil
        if wasInjectionGuide && snapshot.isRunning {
            if !isAccessoryLocationConfirmed {
                LocationRefreshPresenter.shared.extendPostCloseAudioGrace(seconds: 15.0)
                if snapshot.activeSentences.isEmpty {
                    handleSessionAuthenticated(forceRestartLocation: false)
                } else {
                    scheduleLockWatchdog()
                }
            } else {
                keepAlive.endTransientBackgroundBridge()
                LocationRefreshPresenter.shared.stopTransientAudioKeepAlive()
                scheduleConfirmedLivenessWatchdog()
            }
        }
        if wasRestoreGuide && !snapshot.isRunning {
            restoreTask?.cancel()
            restoreTask = nil
            isRestoringRealLocation = false
            needsRestoreLocationRefresh = false
            coreLocation.stop()
            LocationRefreshPresenter.shared.stopTransientAudioKeepAlive()
        }
    }

    /// Actively monitors lock acquisition after the user re-enables Location Services inside the PiP guide.
    /// Wakes stalled 0xFFFA subscriptions rapidly (0.55s nudge / 1.15s soft-reconnect) to beat Wi-Fi/Cell
    /// anchoring, reinforces 5 Hz acquisition, and prompts a deeper 25–30s retry in-place if needed.
    private func schedulePostRefreshRecoveryWatchdog() {
        postRefreshRecoveryTask?.cancel()
        postRefreshRecoveryTask = Task { @MainActor [weak self] in
            // T_on + 0.55s: if 0xFFFA hasn't returned yet, immediately nudge CoreLocation.
            try? await Task.sleep(nanoseconds: 550_000_000)
            guard !Task.isCancelled, let self, self.snapshot.isRunning, self.isLocationRefreshGuideActive else { return }
            if self.isAccessoryLocationConfirmed { return }
            if self.snapshot.activeSentences.isEmpty {
                self.appendEvent(ProtocolEvent(
                    name: "post_refresh_wake_subscription",
                    detail: "{\"event\":\"post_refresh_wake_subscription\"}"
                ))
                self.keepAlive.nudgeLocationSubscription()
            }

            // T_on + 1.15s: if 0xFFFA is still empty, fast soft-reconnect (0.08s) + nudge.
            try? await Task.sleep(nanoseconds: 600_000_000)
            guard !Task.isCancelled, self.snapshot.isRunning, self.isLocationRefreshGuideActive else { return }
            if self.isAccessoryLocationConfirmed { return }
            if self.snapshot.activeSentences.isEmpty {
                self.appendEvent(ProtocolEvent(
                    name: "post_refresh_soft_reconnect",
                    detail: "{\"event\":\"post_refresh_soft_reconnect\"}"
                ))
                self.session?.requestLinkReconnect(reason: "post_refresh_sub_timeout")
                self.keepAlive.nudgeLocationSubscription()
            }

            // T_on + 2.8s: if still unconfirmed, reinforce 5 Hz high-authority burst + nudge.
            try? await Task.sleep(nanoseconds: 1_650_000_000)
            guard !Task.isCancelled, self.snapshot.isRunning, self.isLocationRefreshGuideActive else { return }
            if self.isAccessoryLocationConfirmed { return }
            self.session?.triggerFastBurst(seconds: 20.0)
            self.keepAlive.nudgeLocationSubscription()

            // T_on + 10.5s: if STILL unconfirmed, reset recovery state and prompt a deeper 25–30s retry in PiP.
            try? await Task.sleep(nanoseconds: 7_700_000_000)
            guard !Task.isCancelled, self.snapshot.isRunning, self.isLocationRefreshGuideActive else { return }
            if self.isAccessoryLocationConfirmed { return }
            self.locationRefreshRetryCount += 1
            self.locationRefreshSawDisabled = false
            self.locationRefreshRecoveryTriggered = false
            self.needsLocationServiceRefresh = true
            let nextSecs = min(30, max(self.effectiveRefreshCountdownSeconds, 25))
            LocationRefreshPresenter.shared.updateLocationRefresh(
                step: 1,
                headline: L10n.tr("pip.step3.retry_longer.headline"),
                subtitle: L10n.format("pip.step3.retry_longer.subtitle", nextSecs)
            )
        }
    }

    /// Manually triggers a zero-click iAP2 soft-reconnect + fast NMEA burst without leaving Reloc.
    public func retryAutoLock() {
        guard snapshot.isRunning else { return }
        needsLocationServiceRefresh = false
        lastAutoReconnectAt = ProcessInfo.processInfo.systemUptime
        session?.triggerFastBurst(seconds: 15.0)
        if snapshot.activeSentences.isEmpty {
            keepAlive.pulseLocationSubscription()
            handleSessionAuthenticated()
        } else {
            session?.requestLinkReconnect(reason: "manual_retry_soft_reconnect")
            keepAlive.nudgeLocationSubscription()
            scheduleLockWatchdog()
        }
    }

    private func startLocationRefreshCountdown() {
        refreshCountdownTask?.cancel()
        postRefreshRecoveryTask?.cancel()
        postRefreshRecoveryTask = nil
        keepAlive.beginTransientBackgroundBridge(reason: "Reloc.LocationRefreshCountdown")
        let baseCountdown = effectiveRefreshCountdownSeconds
        let rawCountdown = locationRefreshRetryCount > 0 ? max(baseCountdown, 25) : baseCountdown
        let countdownTotal = max(5, min(30, rawCountdown))
        refreshCountdownTask = Task { @MainActor [weak self] in
            for remaining in stride(from: countdownTotal, through: 1, by: -1) {
                guard !Task.isCancelled, let self, self.isLocationRefreshGuideActive, self.snapshot.isRunning else { return }
                LocationRefreshPresenter.shared.updateLocationRefresh(
                    step: 2,
                    headline: L10n.tr("pip.step2.headline"),
                    subtitle: L10n.tr("pip.step2.subtitle"),
                    countdown: remaining
                )
                if remaining <= 2 {
                    for subStep in 0..<3 {
                        let sleepNs: UInt64 = subStep < 2 ? 350_000_000 : 300_000_000
                        try? await Task.sleep(nanoseconds: sleepNs)
                        guard !Task.isCancelled, self.isLocationRefreshGuideActive, self.snapshot.isRunning else { return }
                        let polled = self.keepAlive.authorizationStatus
                        if polled == .authorizedAlways || polled == .authorizedWhenInUse {
                            self.coreLocation.syncAuthorization(status: polled, accuracy: self.keepAlive.accuracyAuthorization)
                            if self.locationAuthorizationStatus != polled {
                                self.locationAuthorizationStatus = polled
                            }
                            self.handleCoreLocationAuthChangeForRestore(polled)
                            return
                        }
                    }
                } else {
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                }
            }
            guard !Task.isCancelled, let self, self.isLocationRefreshGuideActive, self.snapshot.isRunning else { return }
            let immediateStatus = self.keepAlive.authorizationStatus
            if immediateStatus == .authorizedAlways || immediateStatus == .authorizedWhenInUse {
                self.coreLocation.syncAuthorization(status: immediateStatus, accuracy: self.keepAlive.accuracyAuthorization)
                if self.locationAuthorizationStatus != immediateStatus {
                    self.locationAuthorizationStatus = immediateStatus
                }
                self.handleCoreLocationAuthChangeForRestore(immediateStatus)
                return
            }
            RelocTheme.hapticMedium()
            LocationRefreshPresenter.shared.updateLocationRefresh(
                step: 3,
                headline: L10n.tr("pip.step3.enable.headline"),
                subtitle: L10n.tr("pip.step3.enable.subtitle"),
                countdown: 0
            )
            let waitDeadline = ProcessInfo.processInfo.systemUptime + 30.0
            while !Task.isCancelled,
                  self.isLocationRefreshGuideActive,
                  self.snapshot.isRunning,
                  !self.locationRefreshRecoveryTriggered,
                  ProcessInfo.processInfo.systemUptime < waitDeadline {
                try? await Task.sleep(nanoseconds: 350_000_000)
                guard !Task.isCancelled,
                      self.isLocationRefreshGuideActive,
                      self.snapshot.isRunning,
                      !self.locationRefreshRecoveryTriggered else { return }
                let polled = self.keepAlive.authorizationStatus
                if polled == .authorizedAlways || polled == .authorizedWhenInUse {
                    self.coreLocation.syncAuthorization(status: polled, accuracy: self.keepAlive.accuracyAuthorization)
                    if self.locationAuthorizationStatus != polled {
                        self.locationAuthorizationStatus = polled
                    }
                    self.handleCoreLocationAuthChangeForRestore(polled)
                    return
                }
            }
        }
    }

    public var effectiveLocationShortcutName: String {
        LocationServicesShortcutBridge.sanitizedShortcutName(locationServicesShortcutName)
    }

    public var canOpenShortcutsApp: Bool {
        UIApplication.shared.canOpenURL(LocationServicesShortcutBridge.shortcutsAppProbeURL)
    }

    public func locationServicesShortcutBridgeURL() -> URL? {
        LocationServicesShortcutBridge.runShortcutBridgeURL(
            shortcutName: effectiveLocationShortcutName,
            includeMissingCallback: true
        )
    }

    public func recordShortcutBridgeLaunch() {
        lastShortcutBridgeLaunchUptime = ProcessInfo.processInfo.systemUptime
    }

    /// Prevents infinite shortcut recursion if the user named their main Reloc shortcut
    /// identically to the Location Services helper shortcut.
    public func consumeShortcutBridgeRecursionGuard() -> Bool {
        let now = ProcessInfo.processInfo.systemUptime
        if lastShortcutBridgeLaunchUptime > 0 && (now - lastShortcutBridgeLaunchUptime) < 3.0 {
            lastShortcutBridgeLaunchUptime = 0
            return false
        }
        lastShortcutBridgeLaunchUptime = now
        return true
    }

    public func presentLocationShortcutSetupSheet(missingTriggered: Bool = false, forRestore: Bool = false) {
        if missingTriggered {
            UIPasteboard.general.string = LocationServicesShortcutBridge.systemPrefsURLString
        }
        pendingManualFallbackIsRestore = forRestore
        locationShortcutMissingTriggered = missingTriggered
        showLocationShortcutSetupSheet = true
    }

    private func cancelActiveRefreshGuidePreservingBanner() {
        let wasInjectionGuide = isLocationRefreshGuideActive
        let wasRestoreGuide = isRestoreRefreshGuideActive
        if wasInjectionGuide || wasRestoreGuide || LocationRefreshPresenter.shared.isActive {
            LocationRefreshPresenter.shared.teardown()
            handleRefreshGuideClosed()
            LocationRefreshPresenter.shared.stopTransientAudioKeepAlive()
            if wasInjectionGuide && snapshot.isRunning && !isAccessoryLocationConfirmed {
                needsLocationServiceRefresh = true
            }
            if wasRestoreGuide && !snapshot.isRunning {
                needsRestoreLocationRefresh = true
            }
        }
    }

    public func handleMissingLocationShortcutCallback() {
        let wasRestore = isRestoreRefreshGuideActive && !snapshot.isRunning
        cancelActiveRefreshGuidePreservingBanner()
        presentLocationShortcutSetupSheet(missingTriggered: true, forRestore: wasRestore)
    }

    public func startManualFallbackLocationRefresh() {
        showLocationShortcutSetupSheet = false
        locationShortcutMissingTriggered = false
        let useRestore = pendingManualFallbackIsRestore || !snapshot.isRunning
        if !useRestore && snapshot.isRunning {
            launchOneTapLocationRefresh(skipAutoSettingsJump: true)
        } else {
            launchOneTapRestoreRefresh(skipAutoSettingsJump: true)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { [weak self] in
            self?.openAppSettings()
        }
    }

    public func openLocationServicesSettings() {
        let isRestore = isRestoreRefreshGuideActive && !snapshot.isRunning
        guard canOpenShortcutsApp, let bridgeURL = locationServicesShortcutBridgeURL() else {
            cancelActiveRefreshGuidePreservingBanner()
            presentLocationShortcutSetupSheet(missingTriggered: true, forRestore: isRestore)
            return
        }
        recordShortcutBridgeLaunch()
        UIApplication.shared.open(bridgeURL, options: [:]) { [weak self] success in
            if !success {
                Task { @MainActor in
                    guard let self else { return }
                    self.cancelActiveRefreshGuidePreservingBanner()
                    self.presentLocationShortcutSetupSheet(missingTriggered: true, forRestore: isRestore)
                }
            }
        }
    }

    public func openAppSettings() {
        if let url = URL(string: UIApplication.openSettingsURLString) {
            UIApplication.shared.open(url)
        }
    }

    // MARK: - Places Management

    public var favoriteGroups: [String] {
        var seen = Set<String>()
        var result: [String] = []
        for fav in favorites {
            if let grp = fav.group?.trimmingCharacters(in: .whitespacesAndNewlines), !grp.isEmpty, seen.insert(grp).inserted {
                result.append(grp)
            }
        }
        return result.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }

    public func toggleFavoriteForInspected() {
        let loc = inspectedLocation
        if let idx = favorites.firstIndex(where: { abs($0.latitude - loc.latitude) < 1e-4 && abs($0.longitude - loc.longitude) < 1e-4 }) {
            favorites.remove(at: idx)
        } else {
            favorites.insert(
                FavoriteLocation(
                    name: Self.normalizePlaceTitle(selectedPlaceName) ?? selectedPlaceName,
                    subtitle: Self.sanitizePersistedSubtitle(selectedPlaceAddress),
                    latitude: loc.latitude,
                    longitude: loc.longitude,
                    altitude: loc.altitude
                ),
                at: 0
            )
        }
        store.saveFavorites(favorites)
        RelocAppShortcuts.updateAppShortcutParameters()
    }

    private func syncStateWithFavorite(_ fav: FavoriteLocation, previousCoordinate: (lat: Double, lon: Double)? = nil) {
        let loc = inspectedLocation
        let matchesNew = abs(fav.latitude - loc.latitude) < 1e-4 && abs(fav.longitude - loc.longitude) < 1e-4
        let matchesOld = previousCoordinate.map {
            abs($0.lat - loc.latitude) < 1e-4 && abs($0.lon - loc.longitude) < 1e-4
        } ?? false

        if matchesNew || matchesOld {
            let updatedLoc = TargetLocation(latitude: fav.latitude, longitude: fav.longitude, altitude: fav.altitude)
            if pendingLocation != nil {
                pendingLocation = updatedLoc
            } else if !snapshot.isRunning {
                targetLocation = updatedLoc
            }

            let activeLoc = inspectedLocation
            cancelActiveGeocode()
            selectedPlaceName = fav.name
            if let sub = Self.sanitizePersistedSubtitle(fav.subtitle) {
                selectedPlaceAddress = sub
            } else {
                selectedPlaceAddress = L10n.tr("map.geocoding")
                reverseGeocode(wgsLocation: activeLoc, preserveExistingTitle: true)
            }
            if snapshot.isRunning && !isRouteSessionActive && pendingLocation == nil {
                persistRecoveryRecord()
            }
        }

        var recentsChanged = false
        for idx in recents.indices {
            if abs(recents[idx].latitude - fav.latitude) < 1e-4 && abs(recents[idx].longitude - fav.longitude) < 1e-4 {
                if recents[idx].name != fav.name {
                    recents[idx].name = fav.name
                    recentsChanged = true
                }
                if let sub = Self.sanitizePersistedSubtitle(fav.subtitle), recents[idx].subtitle != sub {
                    recents[idx].subtitle = sub
                    recentsChanged = true
                }
            }
        }
        if recentsChanged {
            store.saveRecents(recents)
        }
    }

    private func syncRecentsWithFavorites() {
        var changed = false
        for idx in recents.indices {
            if let fav = matchingFavorite(forLatitude: recents[idx].latitude, longitude: recents[idx].longitude) {
                if recents[idx].name != fav.name {
                    recents[idx].name = fav.name
                    changed = true
                }
                if let sub = Self.sanitizePersistedSubtitle(fav.subtitle), recents[idx].subtitle != sub {
                    recents[idx].subtitle = sub
                    changed = true
                }
            }
        }
        if changed {
            store.saveRecents(recents)
        }
    }

    public func toggleFavorite(forRecent recent: RecentLocation) {
        var addedFavorite: FavoriteLocation?
        if let idx = favorites.firstIndex(where: { abs($0.latitude - recent.latitude) < 1e-4 && abs($0.longitude - recent.longitude) < 1e-4 }) {
            favorites.remove(at: idx)
        } else {
            let fav = FavoriteLocation(
                name: recent.name,
                subtitle: Self.sanitizePersistedSubtitle(recent.subtitle),
                latitude: recent.latitude,
                longitude: recent.longitude,
                altitude: recent.altitude
            )
            favorites.insert(fav, at: 0)
            addedFavorite = fav
        }
        store.saveFavorites(favorites)
        RelocAppShortcuts.updateAppShortcutParameters()
        if let addedFavorite {
            syncStateWithFavorite(addedFavorite)
        }
    }

    public func saveCurrentAsFavorite(name: String, group: String? = nil, note: String? = nil) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let loc = inspectedLocation
        let fav = FavoriteLocation(
            name: trimmed,
            subtitle: Self.sanitizePersistedSubtitle(selectedPlaceAddress),
            group: group,
            note: note,
            latitude: loc.latitude,
            longitude: loc.longitude,
            altitude: loc.altitude
        )
        favorites.insert(fav, at: 0)
        store.saveFavorites(favorites)
        RelocAppShortcuts.updateAppShortcutParameters()
        syncStateWithFavorite(fav)
    }

    public func updateFavorite(
        id: UUID,
        name: String,
        subtitle: String?,
        group: String?,
        note: String?,
        latitude: Double,
        longitude: Double,
        altitude: Double
    ) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              latitude.isFinite, longitude.isFinite, altitude.isFinite,
              (-90.0...90.0).contains(latitude),
              (-180.0...180.0).contains(longitude),
              let idx = favorites.firstIndex(where: { $0.id == id }) else { return }
        let oldCoord = (lat: favorites[idx].latitude, lon: favorites[idx].longitude)
        let cleanSubtitle = Self.sanitizePersistedSubtitle(subtitle)
        let cleanGroup = group?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanNote = note?.trimmingCharacters(in: .whitespacesAndNewlines)
        let updated = FavoriteLocation(
            id: id,
            name: trimmed,
            subtitle: cleanSubtitle,
            group: (cleanGroup?.isEmpty == false) ? cleanGroup : nil,
            note: (cleanNote?.isEmpty == false) ? cleanNote : nil,
            latitude: latitude,
            longitude: longitude,
            altitude: min(50_000.0, max(-500.0, altitude))
        )
        favorites[idx] = updated
        store.saveFavorites(favorites)
        RelocAppShortcuts.updateAppShortcutParameters()
        syncStateWithFavorite(updated, previousCoordinate: oldCoord)
    }

    public func renameFavorite(id: UUID, newName: String) {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let idx = favorites.firstIndex(where: { $0.id == id }) else { return }
        favorites[idx].name = trimmed
        let updated = favorites[idx]
        store.saveFavorites(favorites)
        RelocAppShortcuts.updateAppShortcutParameters()
        syncStateWithFavorite(updated)
    }

    public func moveFavorites(fromOffsets source: IndexSet, toOffset destination: Int) {
        guard !source.isEmpty, favorites.count >= 2 else { return }
        var updated = favorites
        updated.move(fromOffsets: source, toOffset: destination)
        guard updated != favorites else { return }
        favorites = updated
        store.saveFavorites(favorites)
        RelocAppShortcuts.updateAppShortcutParameters()
    }

    /// Reorders a visible subset of favorites (e.g., an active group filter) by writing the new relative
    /// order back into those items' original index slots in `favorites`, leaving other groups untouched.
    public func moveFavorites(withinSubset subsetIDs: [UUID], fromOffsets source: IndexSet, toOffset destination: Int) {
        guard !source.isEmpty else { return }
        let idSet = Set(subsetIDs)
        let targetSlots = favorites.indices.filter { idSet.contains(favorites[$0].id) }
        guard targetSlots.count == subsetIDs.count, targetSlots.count >= 2 else { return }
        var reorderedSubset = targetSlots.map { favorites[$0] }
        reorderedSubset.move(fromOffsets: source, toOffset: destination)
        var updated = favorites
        for (slotIdx, item) in zip(targetSlots, reorderedSubset) {
            updated[slotIdx] = item
        }
        guard updated != favorites else { return }
        favorites = updated
        store.saveFavorites(favorites)
        RelocAppShortcuts.updateAppShortcutParameters()
    }

    public func moveFavoriteToTop(id: UUID, withinSubset subsetIDs: [UUID]? = nil) {
        if let subsetIDs {
            guard let subIdx = subsetIDs.firstIndex(of: id), subIdx > 0 else { return }
            moveFavorites(withinSubset: subsetIDs, fromOffsets: IndexSet(integer: subIdx), toOffset: 0)
        } else {
            guard let idx = favorites.firstIndex(where: { $0.id == id }), idx > 0 else { return }
            moveFavorites(fromOffsets: IndexSet(integer: idx), toOffset: 0)
        }
    }

    public func deleteFavorite(at offsets: IndexSet) {
        favorites.remove(atOffsets: offsets)
        store.saveFavorites(favorites)
        RelocAppShortcuts.updateAppShortcutParameters()
    }

    public func deleteFavorite(id: UUID) {
        favorites.removeAll { $0.id == id }
        store.saveFavorites(favorites)
        RelocAppShortcuts.updateAppShortcutParameters()
    }

    public func recordRecent(name: String, subtitle: String?, location: TargetLocation) {
        recents.removeAll {
            abs($0.latitude - location.latitude) < 1e-4 && abs($0.longitude - location.longitude) < 1e-4
        }
        let matchedFav = matchingFavorite(forLatitude: location.latitude, longitude: location.longitude)
        let cleanedName = matchedFav?.name
            ?? Self.normalizePlaceTitle(name)
            ?? String(format: "%.5f, %.5f", location.latitude, location.longitude)
        let cleanedSubtitle = Self.sanitizePersistedSubtitle(matchedFav?.subtitle)
            ?? Self.sanitizePersistedSubtitle(subtitle)
        recents.insert(
            RecentLocation(
                name: cleanedName,
                subtitle: cleanedSubtitle,
                latitude: location.latitude,
                longitude: location.longitude,
                altitude: location.altitude
            ),
            at: 0
        )
        if recents.count > 30 {
            recents = Array(recents.prefix(30))
        }
        store.saveRecents(recents)
    }

    public func deleteRecent(id: UUID) {
        recents.removeAll { $0.id == id }
        store.saveRecents(recents)
    }

    public func clearRecents() {
        recents.removeAll()
        store.saveRecents([])
    }

    public func clearLogs() {
        events.removeAll()
    }

    public func exportedLogsText() -> String {
        let formatter = ISO8601DateFormatter()
        return events.map { "[\(formatter.string(from: $0.timestamp))] \($0.detail)" }.joined(separator: "\n")
    }

    // MARK: - Shortcuts (App Intents) & URL Scheme Helpers

    public var isMFiSignerReady: Bool {
        mfiSigner != nil
    }

    /// Tears down an active session cleanly without launching real-GPS recovery so a Shortcut
    /// can immediately switch from a route/joystick session to a fixed favorite or another route.
    private func stopSessionForImmediateSwitch() async {
        guard snapshot.isRunning else { return }
        cancelTriggerTasks()
        if isLocationRefreshGuideActive || isRestoreRefreshGuideActive {
            isLocationRefreshGuideActive = false
            isRestoreRefreshGuideActive = false
            LocationRefreshPresenter.shared.teardown()
        }
        LocationRefreshPresenter.shared.stopTransientAudioKeepAlive()
        let activeSession = session
        session = nil
        pendingBackgroundSnapshot = nil
        pendingBackgroundTrajectoryProgress = nil
        pendingBackgroundJoystickProgress = nil
        isRouteSessionActive = false
        trajectoryProgress = nil
        isJoystickSessionActive = false
        joystickProgress = nil
        joystickCruiseLocked = false
        activeSession?.stop()
        keepAlive.stop()
        coreLocation.setExternalFeedActive(false)
        snapshot.isRunning = false
        snapshot.activeSentences = []
        snapshot.subscriptionPacketsAcknowledged = 0
        isAccessoryLocationConfirmed = false
        resetLockConfirmationTracking(advanceEpoch: false)
        resetDeadReckoningTracker()
        needsLocationServiceRefresh = false
        injectionPhase = .idle
        try? await Task.sleep(nanoseconds: 200_000_000)
    }

    /// Starts fixed-pin location injection (or live-updates coordinates if fixed mode is already active).
    public func startFixedLocationFromShortcut(
        wgsLocation: TargetLocation,
        name: String?,
        subtitle: String? = nil,
        resolveAltitude: Bool = false
    ) async {
        let explicitName = Self.normalizePlaceTitle(name)
        let matchedFav = explicitName == nil
            ? matchingFavorite(forLatitude: wgsLocation.latitude, longitude: wgsLocation.longitude)
            : nil
        let displayName = explicitName
            ?? matchedFav?.name
            ?? String(format: "%.5f, %.5f", wgsLocation.latitude, wgsLocation.longitude)
        let cleanedSubtitle = Self.sanitizePersistedSubtitle(subtitle)
            ?? Self.sanitizePersistedSubtitle(matchedFav?.subtitle)

        if snapshot.isRunning && !isRouteSessionActive && !isJoystickSessionActive {
            cancelActiveGeocode()
            selectedPlaceName = displayName
            selectedPlaceAddress = cleanedSubtitle ?? L10n.tr("map.geocoding")
            pendingLocation = wgsLocation
            applyPendingLocationUpdate()
            if cleanedSubtitle == nil {
                reverseGeocode(wgsLocation: wgsLocation, preserveExistingTitle: true)
            }
            if resolveAltitude {
                resolveElevation(for: wgsLocation)
            }
            return
        }

        if snapshot.isRunning {
            await stopSessionForImmediateSwitch()
        }

        cancelActiveGeocode()
        controlMode = .fixed
        pendingLocation = nil
        targetLocation = wgsLocation
        selectedPlaceName = displayName
        selectedPlaceAddress = cleanedSubtitle ?? L10n.tr("map.geocoding")
        if resolveAltitude {
            resolveElevation(for: wgsLocation)
        }
        pendingCameraFocus = activeMapCoordinate
        start(mode: .send)
        if cleanedSubtitle == nil {
            reverseGeocode(wgsLocation: wgsLocation, preserveExistingTitle: true)
        }
    }

    /// Loads and starts a saved route by ID or name (used by App Intents and `reloc://route`).
    @discardableResult
    public func startSavedRouteFromShortcut(
        routeID: String? = nil,
        routeName: String? = nil,
        speedOverrideMps: Double? = nil
    ) async -> Bool {
        let match: SavedRoute? = {
            if let idStr = routeID, let uuid = UUID(uuidString: idStr),
               let found = savedRoutes.first(where: { $0.id == uuid }) {
                return found
            }
            if let name = routeName?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
                if let exact = savedRoutes.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) {
                    return exact
                }
                if let partial = savedRoutes.first(where: { $0.name.localizedCaseInsensitiveContains(name) }) {
                    return partial
                }
            }
            return nil
        }()
        guard let route = match else { return false }

        if snapshot.isRunning {
            await stopSessionForImmediateSwitch()
        }
        loadSavedRoute(route)
        if let overrideSpeed = speedOverrideMps, overrideSpeed.isFinite, overrideSpeed >= 0.3 {
            routeSpeedMps = min(35.0, overrideSpeed)
        }
        if let first = routeMapWaypointCoordinates.first {
            pendingCameraFocus = first
        }
        startRouteSession()
        return isRouteSessionActive
    }

    /// Waits briefly until iAP2 MFi authentication finishes (or session errors/stops) before
    /// launching the Location Services cache-refresh transition.
    public func waitForShortcutAuthReady(timeoutSeconds: TimeInterval = 2.5) async {
        let deadline = Date().addingTimeInterval(max(0.2, timeoutSeconds))
        while Date() < deadline {
            if !snapshot.isRunning || snapshot.lastError != nil || snapshot.authenticated {
                break
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
    }

    /// Handles incoming `.gpx` / `.json` backup files (from Files / AirDrop / "Open in Reloc") as well as
    /// `reloc://` URL commands:
    /// - `reloc://start?lat=...&lon=...&alt=...&name=...&gcj02=0|1&refresh=0|1`
    /// - `reloc://route?id=...&name=...&speed=...&refresh=0|1`
    /// - `reloc://favorite?id=...&name=...&refresh=0|1`
    /// - `reloc://stop?refresh=0|1`
    /// - `reloc://refresh`
    /// - `reloc://shortcut-missing`
    public func handleIncomingURL(_ url: URL) {
        if url.isFileURL {
            Task { @MainActor [weak self] in
                self?.importIncomingFile(from: url)
            }
            return
        }
        guard url.scheme?.lowercased() == "reloc" else { return }
        let action = (url.host ?? "").lowercased()
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let queryItems = components?.queryItems ?? []
        func param(_ key: String) -> String? {
            queryItems.first(where: { $0.name.lowercased() == key })?.value
        }
        let autoRefresh = (param("refresh")?.lowercased() ?? "1") != "0"

        incomingURLTask?.cancel()
        incomingURLTask = Task { @MainActor [weak self] in
            guard let self else { return }
            switch action {
            case "stop":
                if self.snapshot.isRunning {
                    self.stopAndRestore()
                }
                if param("refresh")?.lowercased() == "1" {
                    self.launchOneTapRestoreRefresh()
                }
            case "refresh":
                if self.snapshot.isRunning {
                    self.launchOneTapLocationRefresh()
                } else {
                    self.launchOneTapRestoreRefresh()
                }
            case "shortcut-missing":
                self.handleMissingLocationShortcutCallback()
            case "start":
                guard let latStr = param("lat"), let lonStr = param("lon"),
                      let rawLat = Double(latStr), let rawLon = Double(lonStr),
                      rawLat.isFinite, rawLon.isFinite,
                      (-90.0...90.0).contains(rawLat),
                      (-180.0...180.0).contains(rawLon) else {
                    self.alertMessage = L10n.tr("intent.error.invalid_coordinate")
                    return
                }
                let isGCJ02 = (param("gcj02")?.lowercased() == "1" || param("gcj02")?.lowercased() == "true")
                let wgs: CLLocationCoordinate2D = isGCJ02
                    ? CoordinateTransform.gcj02ToWGS84(lat: rawLat, lon: rawLon)
                    : CLLocationCoordinate2D(latitude: rawLat, longitude: rawLon)
                let parsedAlt = param("alt").flatMap(Double.init).flatMap { $0.isFinite ? min(50_000.0, max(-500.0, $0)) : nil }
                let loc = TargetLocation(
                    latitude: wgs.latitude,
                    longitude: wgs.longitude,
                    altitude: parsedAlt ?? self.inspectedLocation.altitude
                )
                await self.startFixedLocationFromShortcut(
                    wgsLocation: loc,
                    name: param("name"),
                    subtitle: nil,
                    resolveAltitude: parsedAlt == nil
                )
                guard !Task.isCancelled else { return }
                if autoRefresh {
                    await self.waitForShortcutAuthReady(timeoutSeconds: 2.5)
                    guard !Task.isCancelled else { return }
                    if self.snapshot.isRunning {
                        self.launchOneTapLocationRefresh()
                    }
                }
            case "route":
                let speedOverride = param("speed").flatMap(Double.init)
                let started = await self.startSavedRouteFromShortcut(
                    routeID: param("id"),
                    routeName: param("name"),
                    speedOverrideMps: speedOverride
                )
                guard !Task.isCancelled else { return }
                if !started {
                    self.alertMessage = L10n.tr("intent.error.route_not_found")
                    return
                }
                if autoRefresh {
                    await self.waitForShortcutAuthReady(timeoutSeconds: 2.5)
                    guard !Task.isCancelled else { return }
                    if self.snapshot.isRunning {
                        self.launchOneTapLocationRefresh()
                    }
                }
            case "favorite":
                let idParam = param("id")?.trimmingCharacters(in: .whitespacesAndNewlines)
                let nameParam = param("name")?.trimmingCharacters(in: .whitespacesAndNewlines)
                let hasExplicitFilter = (idParam?.isEmpty == false) || (nameParam?.isEmpty == false)
                let fav: FavoriteLocation? = {
                    if let idStr = idParam, !idStr.isEmpty {
                        if let uuid = UUID(uuidString: idStr) {
                            return self.favorites.first(where: { $0.id == uuid })
                        }
                        return nil
                    }
                    if let name = nameParam, !name.isEmpty {
                        if let exact = self.favorites.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) {
                            return exact
                        }
                        return self.favorites.first(where: { $0.name.localizedCaseInsensitiveContains(name) })
                    }
                    return self.favorites.first
                }()
                if let fav {
                    await self.startFixedLocationFromShortcut(
                        wgsLocation: TargetLocation(latitude: fav.latitude, longitude: fav.longitude, altitude: fav.altitude),
                        name: fav.name,
                        subtitle: fav.subtitle
                    )
                    guard !Task.isCancelled else { return }
                    if autoRefresh {
                        await self.waitForShortcutAuthReady(timeoutSeconds: 2.5)
                        guard !Task.isCancelled else { return }
                        if self.snapshot.isRunning {
                            self.launchOneTapLocationRefresh()
                        }
                    }
                } else if hasExplicitFilter {
                    self.alertMessage = L10n.tr("places.search.empty")
                }
            default:
                break
            }
        }
    }
}
