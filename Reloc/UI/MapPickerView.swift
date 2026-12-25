import CoreLocation
import MapKit
import SwiftUI
import UniformTypeIdentifiers

struct MapPickerView: View {
    private enum PostPlacesAction {
        case importGPX
        case importBackup
        case exportBackup
        case exportRouteGPX(SavedRoute)
        case exportFavoriteGPX(FavoriteLocation)
    }

    @ObservedObject var viewModel: RelocViewModel
    let switchToConfig: () -> Void
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass

    private enum SearchProvider: String, CaseIterable {
        case apple
        case osm
    }

    @State private var searchText = ""
    @State private var searchProvider: SearchProvider = .apple
    @State private var searchResults: [PlaceSearchResult] = []
    @State private var isSearching = false
    @State private var searchGeneration = 0
    @State private var searchStatusMessage: String?
    @State private var activeSearch: MKLocalSearch?
    @State private var activeNominatimSearchTask: Task<Void, Never>?
    @StateObject private var searchCompleter = LocationSearchCompleter()
    @FocusState private var isSearchFocused: Bool
    @State private var cameraTarget: CLLocationCoordinate2D?
    @State private var pendingFlyToRealLocation = false
    @State private var visibleMapRegion: MKCoordinateRegion?
    @State private var isPrecisionPicking = false
    @State private var liveCrosshairMapCoord: CLLocationCoordinate2D?
    @State private var precisionCenterTarget: CLLocationCoordinate2D?
    @State private var precisionStepMeters: Int = 5
    private enum ActiveMapSheet: Identifiable {
        case manualCoordinate
        case places
        case share(SharedFileItem)
        case proxyRules
        case routeGoal
        case paceEditor

        var id: String {
            switch self {
            case .manualCoordinate: return "manualCoordinate"
            case .places: return "places"
            case .share(let item): return "share-\(item.id.uuidString)"
            case .proxyRules: return "proxyRules"
            case .routeGoal: return "routeGoal"
            case .paceEditor: return "paceEditor"
            }
        }
    }

    @State private var activeSheet: ActiveMapSheet?
    @State private var pendingPostPlacesAction: PostPlacesAction?
    @State private var showStopConfirm = false
    @State private var showSaveRouteAlert = false
    @State private var saveRouteName = ""
    @State private var copiedAddressToast = false

    private var pendingCameraFocusKey: String? {
        guard let c = viewModel.pendingCameraFocus else { return nil }
        return "\(c.latitude),\(c.longitude)"
    }

    private var floatingCardMaxWidth: CGFloat {
        horizontalSizeClass == .regular ? 520 : .infinity
    }

    private var isRouteMode: Bool {
        viewModel.controlMode == .route || viewModel.isRouteSessionActive
    }

    private var isJoystickMode: Bool {
        viewModel.controlMode == .joystick || viewModel.isJoystickSessionActive
    }

    private var trimmedSearchQuery: String {
        searchText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var canShowOSMSearchPrompt: Bool {
        searchProvider == .osm
            && isSearchFocused
            && !isSearching
            && searchResults.isEmpty
            && searchStatusMessage == nil
            && !trimmedSearchQuery.isEmpty
            && parseCoordinateInput(trimmedSearchQuery) == nil
    }

    private var hasSearchDropdown: Bool {
        !searchResults.isEmpty
            || !searchCompleter.suggestions.isEmpty
            || searchStatusMessage != nil
            || canShowOSMSearchPrompt
    }

    private var canUsePrecisionPicker: Bool {
        !viewModel.isFreehandDrawing
            && !viewModel.isJoystickSessionActive
            && !(isRouteMode && viewModel.isRouteSessionActive)
    }

    private var effectiveCrosshairCoord: CLLocationCoordinate2D {
        liveCrosshairMapCoord ?? visibleMapRegion?.center ?? viewModel.activeMapCoordinate
    }

    private var currentSearchRegion: MKCoordinateRegion {
        if let region = visibleMapRegion {
            if viewModel.mapSource.isPureWGS84,
               viewModel.gcj02CorrectionEnabled,
               !CoordinateTransform.isOutsideChina(lat: region.center.latitude, lon: region.center.longitude) {
                let gcjCenter = CoordinateTransform.wgs84ToGCJ02(lat: region.center.latitude, lon: region.center.longitude)
                return MKCoordinateRegion(center: gcjCenter, span: region.span)
            }
            return region
        }
        return MKCoordinateRegion(
            center: viewModel.activeMapCoordinate,
            span: MKCoordinateSpan(latitudeDelta: 0.04, longitudeDelta: 0.04)
        )
    }

    init(viewModel: RelocViewModel, switchToConfig: @escaping () -> Void) {
        self.viewModel = viewModel
        self.switchToConfig = switchToConfig
    }

    var body: some View {
        ZStack(alignment: .top) {
            if viewModel.mapSource.isPureWGS84 {
                WebMercatorMapView(
                    activeCoordinate: viewModel.activeMapCoordinate,
                    activeHeadingDegrees: viewModel.activeHeadingDegrees,
                    isSessionRunning: viewModel.snapshot.isRunning,
                    pendingCoordinate: (isRouteMode || viewModel.isJoystickSessionActive) ? nil : viewModel.pendingMapCoordinate,
                    routePolyline: viewModel.routeMapPolylineCoordinates,
                    routeWaypoints: viewModel.routeMapWaypointCoordinates,
                    showActivePin: !isRouteMode || viewModel.isRouteSessionActive || viewModel.routeStartPreviewCoordinate != nil,
                    isFreehandDrawing: viewModel.isFreehandDrawing,
                    freehandHeadCoordinate: viewModel.freehandContinuationHeadMapCoordinate,
                    freehandTailCoordinate: viewModel.freehandContinuationTailMapCoordinate,
                    canDragRouteWaypoints: viewModel.canDragRouteWaypoints,
                    mapSource: viewModel.mapSource,
                    cameraTarget: $cameraTarget,
                    precisionCenterTarget: $precisionCenterTarget,
                    onTapCoordinate: { coord in
                        handleMapTap(coord)
                    },
                    onRegionChange: { region in
                        visibleMapRegion = region
                        if isPrecisionPicking {
                            liveCrosshairMapCoord = region.center
                        }
                    },
                    onLiveCenterChange: isPrecisionPicking ? { coord in
                        liveCrosshairMapCoord = coord
                    } : nil,
                    onFinishFreehandStroke: { coords in
                        RelocTheme.hapticMedium()
                        viewModel.commitFreehandStroke(mapCoordinates: coords)
                    },
                    onMoveRouteWaypoint: { index, coord in
                        RelocTheme.hapticMedium()
                        viewModel.moveRouteWaypoint(at: index, toMapCoordinate: coord)
                    }
                )
                .ignoresSafeArea()
            } else {
                InteractiveMKMapView(
                    activeCoordinate: viewModel.activeMapCoordinate,
                    activeHeadingDegrees: viewModel.activeHeadingDegrees,
                    isSessionRunning: viewModel.snapshot.isRunning,
                    activePinTitle: viewModel.snapshot.isRunning ? L10n.tr("map.pin.active") : viewModel.selectedPlaceName,
                    pendingPinTitle: viewModel.selectedPlaceName,
                    pendingCoordinate: (isRouteMode || viewModel.isJoystickSessionActive) ? nil : viewModel.pendingMapCoordinate,
                    routePolyline: viewModel.routeMapPolylineCoordinates,
                    routeWaypoints: viewModel.routeMapWaypointCoordinates,
                    showActivePin: !isRouteMode || viewModel.isRouteSessionActive || viewModel.routeStartPreviewCoordinate != nil,
                    isFreehandDrawing: viewModel.isFreehandDrawing,
                    freehandHeadCoordinate: viewModel.freehandContinuationHeadMapCoordinate,
                    freehandTailCoordinate: viewModel.freehandContinuationTailMapCoordinate,
                    canDragRouteWaypoints: viewModel.canDragRouteWaypoints,
                    mapStyle: viewModel.mapStyle,
                    cameraTarget: $cameraTarget,
                    precisionCenterTarget: $precisionCenterTarget,
                    onTapCoordinate: { coord in
                        handleMapTap(coord)
                    },
                    onSelectMapFeature: { feature in
                        handleMapFeatureTap(feature)
                    },
                    onRegionChange: { region in
                        visibleMapRegion = region
                        if isPrecisionPicking {
                            liveCrosshairMapCoord = region.center
                        }
                    },
                    onLiveCenterChange: isPrecisionPicking ? { coord in
                        liveCrosshairMapCoord = coord
                    } : nil,
                    onFinishFreehandStroke: { coords in
                        RelocTheme.hapticMedium()
                        viewModel.commitFreehandStroke(mapCoordinates: coords)
                    },
                    onMoveRouteWaypoint: { index, coord in
                        RelocTheme.hapticMedium()
                        viewModel.moveRouteWaypoint(at: index, toMapCoordinate: coord)
                    }
                )
                .ignoresSafeArea()
            }

            if isPrecisionPicking && !viewModel.isFreehandDrawing {
                PrecisionCrosshairOverlay()
            }

            VStack(spacing: 10) {
                Spacer(minLength: 0)

                if !viewModel.isFreehandDrawing {
                    HStack(alignment: .bottom) {
                        if viewModel.isJoystickSessionActive {
                            JoystickPadView(
                                headingDegrees: viewModel.joystickProgress?.headingDegrees ?? 0,
                                isMoving: viewModel.joystickProgress?.isMoving ?? false,
                                isCruiseLocked: viewModel.joystickCruiseLocked,
                                isWaitingForLock: viewModel.joystickProgress?.isWaitingForStartLock ?? true,
                                onVectorChange: { mag, heading in
                                    viewModel.updateJoystickInput(magnitude: mag, headingDegrees: heading)
                                }
                            )
                        }
                        Spacer()
                        rightControlDock
                    }
                }

                Group {
                    if viewModel.isFreehandDrawing && !viewModel.isRouteSessionActive {
                        compactFreehandDrawingCard
                    } else if isPrecisionPicking {
                        precisionPickerCard
                    } else if isRouteMode {
                        routeControlCard
                    } else if isJoystickMode {
                        joystickControlCard
                    } else {
                        fixedLocationCard
                    }
                }
                .frame(maxWidth: floatingCardMaxWidth)
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 10)
            .ignoresSafeArea(.keyboard, edges: .bottom)

            VStack(spacing: 10) {
                if viewModel.isFreehandDrawing && !viewModel.isRouteSessionActive {
                    freehandDrawingBanner
                } else {
                    searchBar
                    if hasSearchDropdown {
                        searchDropdownCard
                    } else {
                        topStatusRow

                        if let interrupted = viewModel.interruptedSession, !viewModel.snapshot.isRunning {
                            interruptedRecoveryBanner(interrupted)
                        }
                    }
                }
            }
            .frame(maxWidth: floatingCardMaxWidth)
            .padding(.horizontal, 12)
            .padding(.top, 8)
        }
        .ignoresSafeArea(.keyboard, edges: .bottom)
        .toolbarBackground(.hidden, for: .tabBar)
        .relocOnChange(of: searchText) { newValue in
            handleSearchTextChange(newValue)
        }
        .relocOnChange(of: isSearchFocused) { focused in
            if focused && searchProvider == .apple {
                let trimmed = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty, searchCompleter.suggestions.isEmpty, searchResults.isEmpty {
                    handleSearchTextChange(trimmed)
                }
            }
        }
        .relocOnChange(of: canUsePrecisionPicker) { allowed in
            if !allowed && isPrecisionPicking {
                isPrecisionPicking = false
            }
        }
        .sheet(item: $activeSheet, onDismiss: {
            DispatchQueue.main.async {
                executePendingPostPlacesAction()
            }
        }) { sheet in
            switch sheet {
            case .manualCoordinate:
                ManualCoordinateSheet(viewModel: viewModel) { coord in
                    cameraTarget = coord
                }
            case .places:
                PlacesSheet(
                    viewModel: viewModel,
                    onSelect: { coord in
                        cameraTarget = coord
                    },
                    onImportGPX: {
                        pendingPostPlacesAction = .importGPX
                    },
                    onExportGPX: { route in
                        pendingPostPlacesAction = .exportRouteGPX(route)
                    },
                    onExportFavoriteGPX: { fav in
                        pendingPostPlacesAction = .exportFavoriteGPX(fav)
                    },
                    onExportBackup: {
                        pendingPostPlacesAction = .exportBackup
                    },
                    onImportBackup: {
                        pendingPostPlacesAction = .importBackup
                    }
                )
            case .share(let item):
                ActivityShareSheet(url: item.url)
            case .proxyRules:
                AntiSnapbackRulesSheet()
            case .routeGoal:
                RouteGoalSheet(viewModel: viewModel)
                    .presentationDetents([.fraction(0.62), .large])
                    .presentationDragIndicator(.visible)
            case .paceEditor:
                RoutePaceSheet(viewModel: viewModel)
                    .presentationDetents([.fraction(0.56), .large])
                    .presentationDragIndicator(.visible)
            }
        }
        .onAppear {
            if let coord = viewModel.pendingCameraFocus {
                cameraTarget = coord
                viewModel.pendingCameraFocus = nil
            }
        }
        .relocOnChange(of: pendingCameraFocusKey) { _ in
            if let coord = viewModel.pendingCameraFocus {
                cameraTarget = coord
                viewModel.pendingCameraFocus = nil
            }
        }
        .relocOnChange(of: viewModel.coreLocation.latest) { latest in
            guard pendingFlyToRealLocation, !viewModel.snapshot.isRunning,
                  let latest, latest.isProducedByAccessory != true else { return }
            pendingFlyToRealLocation = false
            cameraTarget = viewModel.toMapCoordinate(
                CLLocationCoordinate2D(latitude: latest.latitude, longitude: latest.longitude)
            )
        }
        .confirmationDialog(L10n.tr("map.stop_confirm.title"), isPresented: $showStopConfirm, titleVisibility: .visible) {
            Button(L10n.tr("map.stop_confirm.button"), role: .destructive) {
                RelocTheme.hapticMedium()
                viewModel.stopAndRestore()
            }
            Button(L10n.tr("common.cancel"), role: .cancel) {}
        } message: {
            Text(L10n.tr("map.stop_confirm.message"))
        }
        .alert(L10n.tr("route.save.title"), isPresented: $showSaveRouteAlert) {
            TextField(L10n.tr("route.save.placeholder"), text: $saveRouteName)
            Button(L10n.tr("common.cancel"), role: .cancel) {
                saveRouteName = ""
            }
            Button(L10n.tr("common.save")) {
                viewModel.saveCurrentRoute(name: saveRouteName)
                saveRouteName = ""
                RelocTheme.hapticSuccess()
            }
        } message: {
            Text(L10n.tr("route.save.message"))
        }
    }

    // MARK: - Top Search Bar & Status Row

    private func executePendingPostPlacesAction() {
        guard let action = pendingPostPlacesAction else { return }
        pendingPostPlacesAction = nil
        switch action {
        case .importGPX:
            presentGPXImporter()
        case .importBackup:
            presentDataImporter()
        case .exportBackup:
            if let url = viewModel.exportBackupArchive() {
                activeSheet = .share(SharedFileItem(url: url))
            }
        case .exportRouteGPX(let route):
            if let url = viewModel.exportSavedRouteToGPX(route) {
                activeSheet = .share(SharedFileItem(url: url))
            }
        case .exportFavoriteGPX(let fav):
            if let url = viewModel.exportFavoriteToGPX(fav) {
                activeSheet = .share(SharedFileItem(url: url))
            }
        }
    }

    private func presentGPXImporter() {
        RelocDocumentPicker.present(kind: .gpx) { url in
            if viewModel.importGPXFile(from: url) {
                RelocTheme.hapticSuccess()
            }
        }
    }

    private func presentDataImporter() {
        RelocDocumentPicker.present(kind: .backupOrGPX) { url in
            if viewModel.importDataFile(from: url) {
                RelocTheme.hapticSuccess()
            }
        }
    }

    private var searchBar: some View {
        HStack(spacing: 10) {
            Button {
                if !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    performSearch()
                } else {
                    isSearchFocused = true
                }
            } label: {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(RelocTheme.accent)
                    .frame(width: 24, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            TextField(
                isRouteMode ? L10n.tr("route.search.placeholder") : L10n.tr("map.search.placeholder"),
                text: $searchText
            )
                .font(.subheadline)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.search)
                .focused($isSearchFocused)
                .onSubmit { performSearch() }
                .frame(maxWidth: .infinity, minHeight: 44)

            Button {
                toggleSearchProvider()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: searchProvider == .apple ? "map.fill" : "globe")
                        .font(.system(size: 10.5, weight: .bold))
                    Text(searchProvider == .apple ? L10n.tr("map.search.engine.apple") : L10n.tr("map.search.engine.osm"))
                        .font(.caption2.weight(.bold))
                        .lineLimit(1)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(
                    (searchProvider == .osm ? RelocTheme.emerald : RelocTheme.accent).opacity(0.15),
                    in: Capsule()
                )
                .foregroundStyle(searchProvider == .osm ? RelocTheme.emerald : RelocTheme.accent)
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .fixedSize(horizontal: true, vertical: false)

            Group {
                if isSearching {
                    ProgressView().controlSize(.small)
                } else if !searchText.isEmpty {
                    Button {
                        clearSearch()
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 18))
                            .foregroundStyle(Color(uiColor: .secondaryLabel))
                            .frame(width: 28, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(L10n.tr("map.search.clear"))
                } else {
                    Button {
                        RelocTheme.hapticLight()
                        dismissSearchOverlay()
                        activeSheet = .manualCoordinate
                    } label: {
                        Image(systemName: "number.circle.fill")
                            .font(.system(size: 19))
                            .foregroundStyle(Color(uiColor: .secondaryLabel))
                            .frame(width: 28, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(L10n.tr("map.search.manual"))
                }
            }
            .frame(width: 28, height: 44)
        }
        .padding(.horizontal, 14)
        .frame(minHeight: 44)
        .background {
            Capsule()
                .fill(.regularMaterial)
                .contentShape(Capsule())
                .onTapGesture {
                    isSearchFocused = true
                }
        }
        .overlay(
            Capsule()
                .strokeBorder(Color.white.opacity(0.28), lineWidth: 0.7)
                .allowsHitTesting(false)
        )
        .shadow(color: .black.opacity(0.12), radius: 10, y: 4)
    }

    private var statusPillButton: some View {
        Button(action: switchToConfig) {
            HStack(spacing: 6) {
                PulsingStatusDot(
                    color: statusDotColor,
                    isPulsing: viewModel.snapshot.isRunning
                )
                Text(statusPillTitle)
                    .font(.caption.monospacedDigit().weight(.semibold))
                    .foregroundStyle(Color.primary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                Image(systemName: "chevron.forward")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(Color.secondary)
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 6.5)
            .background(.regularMaterial, in: Capsule())
            .overlay(
                Capsule().strokeBorder(Color.white.opacity(0.24), lineWidth: 0.7)
            )
            .shadow(color: .black.opacity(0.10), radius: 8, y: 3)
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private var topStatusRow: some View {
        if viewModel.snapshot.isRunning {
            HStack(spacing: 8) {
                statusPillButton
                Spacer(minLength: 4)
                let live = viewModel.currentLiveCoordinateSummary
                HStack(spacing: 5) {
                    Image(
                        systemName: viewModel.isRouteSessionActive
                            ? viewModel.routePreset.systemImage
                            : (viewModel.isJoystickSessionActive ? "gamecontroller.fill" : "location.fill")
                    )
                        .font(.caption2)
                        .foregroundStyle(RelocTheme.emerald)
                    if viewModel.isRouteSessionActive, let prog = viewModel.trajectoryProgress {
                        if viewModel.routePreset == .running, let pace = RouteGeometry.formatPacePerKm(prog.currentSpeedMps) {
                            Text("\(pace) · \(Int((prog.progress * 100).rounded()))%")
                                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                .lineLimit(1)
                                .minimumScaleFactor(0.85)
                        } else {
                            Text("\(RouteGeometry.formatSpeedKmh(prog.currentSpeedMps)) · \(Int((prog.progress * 100).rounded()))%")
                                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                .lineLimit(1)
                                .minimumScaleFactor(0.85)
                        }
                    } else if viewModel.isJoystickSessionActive, let joy = viewModel.joystickProgress {
                        Text("\(RouteGeometry.formatHeading(joy.headingDegrees)) · \(RouteGeometry.formatSpeedKmh(joy.currentSpeedMps))")
                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)
                    } else {
                        Text(String(format: "%.4f, %.4f · %.0fm", live.latitude, live.longitude, live.altitude))
                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)
                            .environment(\.layoutDirection, .leftToRight)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6.5)
                .background(.regularMaterial, in: Capsule())
                .overlay(Capsule().strokeBorder(Color.white.opacity(0.22), lineWidth: 0.7))
            }
        } else {
            VStack(alignment: .leading, spacing: 7) {
                modeTogglePill
                HStack {
                    statusPillButton
                    Spacer()
                }
            }
        }
    }

    private var modeTogglePill: some View {
        HStack(spacing: 3) {
            ForEach(LocationControlMode.allCases) { mode in
                let selected = viewModel.controlMode == mode
                Button {
                    guard viewModel.controlMode != mode else { return }
                    RelocTheme.hapticLight()
                    withAnimation(.easeInOut(duration: 0.18)) {
                        viewModel.controlMode = mode
                    }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: mode.systemImage)
                            .font(.system(size: 11, weight: .bold))
                        Text(mode.title)
                            .font(.caption.weight(.semibold))
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6.5)
                    .background(selected ? RelocTheme.accent : Color.clear, in: Capsule())
                    .foregroundStyle(selected ? .white : .primary)
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(3)
        .background(.regularMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(Color.white.opacity(0.24), lineWidth: 0.7))
        .shadow(color: .black.opacity(0.10), radius: 8, y: 3)
    }

    private var rightControlDock: some View {
        VStack(spacing: 10) {
            if canUsePrecisionPicker {
                MapHUDIconButton(
                    systemName: "plus.viewfinder",
                    isActive: isPrecisionPicking,
                    activeColor: RelocTheme.accent
                ) {
                    withAnimation(.easeInOut(duration: 0.18)) {
                        isPrecisionPicking.toggle()
                    }
                    if isPrecisionPicking {
                        liveCrosshairMapCoord = visibleMapRegion?.center ?? viewModel.activeMapCoordinate
                    }
                }
                .accessibilityLabel(L10n.tr("map.precision.title"))
            }

            MapHUDIconButton(systemName: "bookmark.fill") {
                activeSheet = .places
            }
            .accessibilityLabel(L10n.tr("places.title"))

            Menu {
                Section(L10n.tr("map.menu.source")) {
                    ForEach(MapSource.allCases) { source in
                        Button {
                            viewModel.mapSource = source
                        } label: {
                            Label(source.shortTitle, systemImage: viewModel.mapSource == source ? "checkmark" : "globe")
                        }
                    }
                }
                if viewModel.mapSource == .appleNative {
                    Section(L10n.tr("map.menu.style")) {
                        ForEach(MapDisplayStyle.allCases) { style in
                            Button {
                                viewModel.mapStyle = style
                            } label: {
                                Label(style.title, systemImage: viewModel.mapStyle == style ? "checkmark" : "map")
                            }
                        }
                    }
                }
                Section(L10n.tr("map.menu.coordinates")) {
                    Button { activeSheet = .manualCoordinate } label: {
                        Label(L10n.tr("map.menu.manual_input"), systemImage: "number")
                    }
                    if !viewModel.isRouteSessionActive {
                        Button { presentGPXImporter() } label: {
                            Label(L10n.tr("gpx.action.import"), systemImage: "square.and.arrow.down")
                        }
                    }
                    Button {
                        if isRouteMode && viewModel.plannedRoutePoints.count >= 2 {
                            if let url = viewModel.exportCurrentRouteToGPX(suggestedName: defaultRouteSaveName) {
                                activeSheet = .share(SharedFileItem(url: url))
                            }
                        } else if let url = viewModel.exportCurrentPinToGPX() {
                            activeSheet = .share(SharedFileItem(url: url))
                        }
                    } label: {
                        Label(L10n.tr("gpx.action.export"), systemImage: "square.and.arrow.up")
                    }
                }
            } label: {
                Image(systemName: "map.fill")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(Color.primary)
                    .frame(width: 42, height: 42)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .tint(.primary)
            .background(Circle().fill(.regularMaterial))
            .overlay(Circle().strokeBorder(Color.white.opacity(0.22), lineWidth: 0.7))
            .shadow(color: .black.opacity(0.14), radius: 8, y: 3)
            .accessibilityLabel(L10n.tr("map.menu.source"))

            MapHUDIconButton(systemName: viewModel.snapshot.isRunning ? "scope" : "location.fill") {
                if viewModel.snapshot.isRunning {
                    pendingFlyToRealLocation = false
                    cameraTarget = viewModel.pendingMapCoordinate ?? viewModel.activeMapCoordinate
                } else if let real = viewModel.coreLocation.latest,
                          real.isProducedByAccessory != true,
                          abs(real.timestamp.timeIntervalSinceNow) < 60.0 {
                    pendingFlyToRealLocation = false
                    cameraTarget = viewModel.toMapCoordinate(
                        CLLocationCoordinate2D(latitude: real.latitude, longitude: real.longitude)
                    )
                } else {
                    pendingFlyToRealLocation = true
                    viewModel.coreLocation.requestOneShot()
                }
            }
            .accessibilityLabel(viewModel.snapshot.isRunning ? L10n.tr("map.pin.active") : L10n.tr("tab.location"))
        }
    }

    private var freehandDrawingBanner: some View {
        let hasDrawn = viewModel.plannedRoutePoints.count >= 2 && viewModel.isFreehandAppending
        return HStack(spacing: 8) {
            Image(systemName: hasDrawn ? "point.topleft.down.curvedto.point.bottomright.up" : "scribble.variable")
                .font(.caption.weight(.bold))
                .foregroundStyle(.white)
                .frame(width: 24, height: 24)
                .background(hasDrawn ? RelocTheme.emerald : RelocTheme.accent, in: Circle())
            Text(hasDrawn ? L10n.tr("route.freehand.continue_banner") : L10n.tr("route.freehand.banner"))
                .font(.caption.weight(.semibold))
                .foregroundStyle(.primary)
                .lineLimit(2)
            Spacer(minLength: 4)
            Button(hasDrawn ? L10n.tr("route.freehand.done") : L10n.tr("route.freehand.stop_draw")) {
                RelocTheme.hapticLight()
                viewModel.cancelFreehandDrawing()
            }
            .font(.caption.weight(.bold))
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(hasDrawn ? RelocTheme.emerald : RelocTheme.amber, in: Capsule())
            .foregroundStyle(.white)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder((hasDrawn ? RelocTheme.emerald : RelocTheme.accent).opacity(0.45), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.10), radius: 8, y: 3)
    }

    private var compactFreehandDrawingCard: some View {
        let hasDrawn = viewModel.plannedRoutePoints.count >= 2
        return HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(
                    hasDrawn
                        ? L10n.format("route.freehand.drawn_distance", RouteGeometry.formatDistance(viewModel.plannedRouteDistanceMeters))
                        : L10n.tr("route.freehand.drawing_title")
                )
                    .font(.subheadline.weight(.bold))
                    .monospacedDigit()
                    .lineLimit(1)
                Text(
                    hasDrawn
                        ? L10n.tr("route.freehand.continue_subtitle")
                        : L10n.tr("route.freehand.drawing_subtitle")
                )
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 4)
            if viewModel.canUndoFreehandRoute {
                routeMiniIconButton("arrow.uturn.backward") {
                    viewModel.undoLastRouteWaypoint()
                }
            }
            if hasDrawn {
                routeMiniIconButton("arrow.counterclockwise") {
                    viewModel.resetFreehandStrokeForRedraw()
                }
            }
            Button(hasDrawn ? L10n.tr("route.freehand.done") : L10n.tr("route.freehand.stop_draw")) {
                RelocTheme.hapticLight()
                viewModel.cancelFreehandDrawing()
            }
            .font(.caption.weight(.bold))
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(hasDrawn ? RelocTheme.emerald : Color.secondary.opacity(0.16), in: Capsule())
            .foregroundStyle(hasDrawn ? Color.white : Color.primary)
            .buttonStyle(.plain)
        }
        .relocGlassCard(cornerRadius: 20, padding: 12)
    }

    private var statusDotColor: Color {
        switch viewModel.injectionPhase {
        case .activeConfirmed:
            return RelocTheme.emerald
        case .injectingPendingLock, .waitingSubscription:
            return viewModel.needsLocationServiceRefresh ? RelocTheme.amber : RelocTheme.accent
        case .connecting:
            return RelocTheme.amber
        case .idle:
            return RelocTheme.accent
        }
    }

    private var statusPillTitle: String {
        switch viewModel.injectionPhase {
        case .activeConfirmed:
            return L10n.tr("map.status.confirmed")
        case .injectingPendingLock:
            return viewModel.needsLocationServiceRefresh
                ? L10n.format("map.status.pending_refresh", viewModel.snapshot.subscriptionPacketsAcknowledged)
                : L10n.format("map.status.switching", viewModel.snapshot.subscriptionPacketsAcknowledged)
        case .waitingSubscription:
            return viewModel.needsLocationServiceRefresh ? L10n.tr("map.status.auth_refresh") : L10n.tr("map.status.auth_waking")
        case .connecting:
            return L10n.tr("map.status.connecting")
        case .idle:
            return L10n.tr("map.status.idle")
        }
    }

    private var searchCompletionsContent: some View {
        let items = Array(searchCompleter.suggestions.prefix(6).enumerated())
        return VStack(alignment: .leading, spacing: 0) {
            ForEach(items, id: \.element.id) { index, suggestion in
                Button {
                    selectSuggestion(suggestion)
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: suggestion.isDirectMapItem ? "mappin.circle.fill" : "magnifyingglass")
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(suggestion.isDirectMapItem ? RelocTheme.accent : Color(uiColor: .secondaryLabel))
                            .frame(width: 20)
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(suggestion.title)
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(Color(uiColor: .label))
                                    .lineLimit(1)
                                if suggestion.isOSMResult {
                                    Text("OSM")
                                        .font(.system(size: 9, weight: .bold))
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 1.5)
                                        .background(RelocTheme.emerald.opacity(0.16), in: Capsule())
                                        .foregroundStyle(RelocTheme.emerald)
                                }
                            }
                            if let subtitle = suggestion.subtitle {
                                Text(subtitle)
                                    .font(.caption)
                                    .foregroundStyle(Color(uiColor: .secondaryLabel))
                                    .lineLimit(1)
                            }
                        }
                        Spacer()
                        Image(systemName: "arrow.up.backward")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(Color(uiColor: .tertiaryLabel))
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                if index < items.count - 1 {
                    Rectangle()
                        .fill(Color(uiColor: .separator).opacity(0.45))
                        .frame(height: 0.5)
                        .padding(.leading, 44)
                }
            }
        }
    }

    private var searchResultsContent: some View {
        let items = Array(searchResults.prefix(8).enumerated())
        return VStack(alignment: .leading, spacing: 0) {
            ForEach(items, id: \.element.id) { index, item in
                Button {
                    applyPlaceResultSelection(item)
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: item.isOSMResult ? "globe" : "mappin.circle.fill")
                            .foregroundStyle(item.isOSMResult ? RelocTheme.emerald : RelocTheme.accent)
                            .frame(width: 20)
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(item.name)
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(Color(uiColor: .label))
                                    .lineLimit(1)
                                if item.isOSMResult {
                                    Text("OSM")
                                        .font(.system(size: 9, weight: .bold))
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 1.5)
                                        .background(RelocTheme.emerald.opacity(0.16), in: Capsule())
                                        .foregroundStyle(RelocTheme.emerald)
                                }
                            }
                            if let subtitle = item.address, !subtitle.isEmpty {
                                Text(subtitle)
                                    .font(.caption)
                                    .foregroundStyle(Color(uiColor: .secondaryLabel))
                                    .lineLimit(1)
                            }
                        }
                        Spacer()
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                if index < items.count - 1 {
                    Rectangle()
                        .fill(Color(uiColor: .separator).opacity(0.45))
                        .frame(height: 0.5)
                        .padding(.leading, 44)
                }
            }
        }
    }

    private func osmSearchFooterButton(query: String) -> some View {
        VStack(spacing: 0) {
            Rectangle()
                .fill(Color(uiColor: .separator).opacity(0.45))
                .frame(height: 0.5)
            Button {
                RelocTheme.hapticLight()
                searchProvider = .osm
                performOSMSearch(query: query)
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "globe")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(RelocTheme.emerald)
                        .frame(width: 20)
                    Text(L10n.format("map.search.osm_action", query))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(RelocTheme.emerald)
                        .lineLimit(1)
                    Spacer()
                    Image(systemName: "chevron.forward")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(RelocTheme.emerald.opacity(0.8))
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
    }

    @ViewBuilder
    private var searchDropdownCard: some View {
        let trimmed = trimmedSearchQuery
        let showAppleOSMFooter = searchProvider == .apple
            && !trimmed.isEmpty
            && parseCoordinateInput(trimmed) == nil
            && (!searchResults.isEmpty || !searchCompleter.suggestions.isEmpty)

        VStack(alignment: .leading, spacing: 0) {
            if !searchResults.isEmpty {
                if searchResults.count > 4 {
                    ScrollView {
                        searchResultsContent
                    }
                    .frame(maxHeight: 240)
                } else {
                    searchResultsContent
                }
            } else if !searchCompleter.suggestions.isEmpty {
                if searchCompleter.suggestions.count > 4 {
                    ScrollView {
                        searchCompletionsContent
                    }
                    .frame(maxHeight: 240)
                } else {
                    searchCompletionsContent
                }
            } else if let message = searchStatusMessage {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Color(uiColor: .secondaryLabel))
                    Text(message)
                        .font(.caption)
                        .foregroundStyle(Color(uiColor: .secondaryLabel))
                    Spacer()
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 11)
            } else if canShowOSMSearchPrompt {
                Button {
                    RelocTheme.hapticLight()
                    performOSMSearch(query: trimmed)
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "globe")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(RelocTheme.emerald)
                            .frame(width: 22)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(L10n.format("map.search.osm_action", trimmed))
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(Color(uiColor: .label))
                                .lineLimit(1)
                            Text(L10n.tr("map.search.osm_submit_hint"))
                                .font(.caption)
                                .foregroundStyle(Color(uiColor: .secondaryLabel))
                                .lineLimit(1)
                        }
                        Spacer()
                        Image(systemName: "arrow.forward.circle.fill")
                            .font(.subheadline)
                            .foregroundStyle(RelocTheme.emerald)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 11)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }

            if showAppleOSMFooter {
                osmSearchFooterButton(query: trimmed)
            }
        }
        .background {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(.regularMaterial)
                .contentShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                .onTapGesture {}
        }
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(Color.white.opacity(0.24), lineWidth: 0.7)
                .allowsHitTesting(false)
        )
        .shadow(color: .black.opacity(0.14), radius: 12, y: 6)
    }

    private func interruptedRecoveryBanner(_ record: InterruptedSessionRecord) -> some View {
        HStack(spacing: 10) {
            SettingsIconBadge(systemName: "arrow.counterclockwise", color: RelocTheme.amber)
            VStack(alignment: .leading, spacing: 1) {
                Text(L10n.tr("map.interrupted.title"))
                    .font(.caption.weight(.bold))
                Text(L10n.format("map.interrupted.subtitle", record.placeName))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
            Button(L10n.tr("common.restore")) {
                RelocTheme.hapticMedium()
                viewModel.resumeInterruptedSession()
                cameraTarget = viewModel.activeMapCoordinate
            }
            .font(.caption.weight(.bold))
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(RelocTheme.amber, in: Capsule())
            .foregroundStyle(.white)

            Button {
                viewModel.dismissInterruptedSession()
            } label: {
                Image(systemName: "xmark")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(Color(uiColor: .secondaryLabel))
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(RelocTheme.amber.opacity(0.35), lineWidth: 0.8))
    }

    // MARK: - Bottom Fixed Location Card

    private var sheetGrabber: some View {
        Capsule()
            .fill(Color.secondary.opacity(0.3))
            .frame(width: 36, height: 4)
            .frame(maxWidth: .infinity)
            .padding(.bottom, 2)
    }

    private var precisionPickerCard: some View {
        let wgs = viewModel.fromMapCoordinate(effectiveCrosshairCoord)
        return VStack(alignment: .leading, spacing: 11) {
            sheetGrabber

            HStack(alignment: .center, spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(RelocTheme.accent.opacity(0.16))
                        .frame(width: 40, height: 40)
                    Image(systemName: "plus.viewfinder")
                        .font(.system(size: 19, weight: .semibold))
                        .foregroundStyle(RelocTheme.accent)
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text(L10n.tr("map.precision.title"))
                        .font(.subheadline.weight(.bold))
                        .lineLimit(1)
                    Text(L10n.tr("map.precision.subtitle"))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Text(String(format: "%.6f, %.6f", wgs.latitude, wgs.longitude))
                        .font(.caption.monospacedDigit().weight(.semibold))
                        .foregroundStyle(RelocTheme.accent)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                        .environment(\.layoutDirection, .leftToRight)
                }

                Spacer(minLength: 4)

                Button {
                    cyclePrecisionStep()
                } label: {
                    Text(L10n.format("map.precision.step", precisionStepMeters))
                        .font(.caption2.monospacedDigit().weight(.bold))
                        .padding(.horizontal, 9)
                        .padding(.vertical, 6)
                        .background(RelocTheme.accent.opacity(0.14), in: Capsule())
                        .foregroundStyle(RelocTheme.accent)
                }
                .buttonStyle(.plain)

                Button {
                    RelocTheme.hapticLight()
                    withAnimation(.easeInOut(duration: 0.18)) {
                        isPrecisionPicking = false
                    }
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(.secondary)
                        .frame(width: 32, height: 32)
                        .background(Color.secondary.opacity(0.12), in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(L10n.tr("common.cancel"))
            }

            HStack(spacing: 8) {
                precisionNudgeButton(systemName: "chevron.left") {
                    nudgeCrosshair(northMeters: 0, eastMeters: -Double(precisionStepMeters))
                }
                precisionNudgeButton(systemName: "chevron.up") {
                    nudgeCrosshair(northMeters: Double(precisionStepMeters), eastMeters: 0)
                }
                precisionNudgeButton(systemName: "chevron.down") {
                    nudgeCrosshair(northMeters: -Double(precisionStepMeters), eastMeters: 0)
                }
                precisionNudgeButton(systemName: "chevron.right") {
                    nudgeCrosshair(northMeters: 0, eastMeters: Double(precisionStepMeters))
                }
            }

            if isRouteMode {
                RelocPrimaryButton(
                    title: L10n.tr("map.precision.add_waypoint"),
                    systemImage: "plus.circle.fill",
                    gradient: RelocTheme.emeraldGradient
                ) {
                    viewModel.addRouteWaypoint(fromMapCoordinate: effectiveCrosshairCoord)
                }
            } else {
                RelocPrimaryButton(
                    title: L10n.tr("map.precision.confirm"),
                    systemImage: "checkmark.circle.fill",
                    gradient: RelocTheme.accentGradient
                ) {
                    viewModel.selectLocationFromMap(effectiveCrosshairCoord)
                    withAnimation(.easeInOut(duration: 0.18)) {
                        isPrecisionPicking = false
                    }
                }
            }
        }
        .relocGlassCard(cornerRadius: 24, padding: 14)
        .background {
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .fill(Color.clear)
                .contentShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
                .onTapGesture {}
        }
    }

    private func precisionNudgeButton(systemName: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 13, weight: .bold))
                .foregroundStyle(.primary)
                .frame(maxWidth: .infinity)
                .frame(height: 36)
                .background(Color.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    private func cyclePrecisionStep() {
        RelocTheme.hapticLight()
        switch precisionStepMeters {
        case 1: precisionStepMeters = 5
        case 5: precisionStepMeters = 25
        default: precisionStepMeters = 1
        }
    }

    private func nudgeCrosshair(northMeters: Double, eastMeters: Double) {
        RelocTheme.hapticLight()
        let base = effectiveCrosshairCoord
        let dLat = northMeters / 111_320.0
        let dLon = eastMeters / (111_320.0 * max(0.05, cos(base.latitude * .pi / 180.0)))
        let nextLat = max(-85.0, min(85.0, base.latitude + dLat))
        var nextLon = base.longitude + dLon
        if nextLon > 180.0 { nextLon -= 360.0 }
        if nextLon < -180.0 { nextLon += 360.0 }
        let next = CLLocationCoordinate2D(latitude: nextLat, longitude: nextLon)
        liveCrosshairMapCoord = next
        precisionCenterTarget = next
    }

    private var fixedLocationCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            sheetGrabber

            HStack(alignment: .center, spacing: 11) {
                ZStack {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill((viewModel.pendingLocation != nil ? RelocTheme.amber : (viewModel.snapshot.isRunning ? RelocTheme.emerald : RelocTheme.accent)).opacity(0.16))
                        .frame(width: 42, height: 42)
                    Image(systemName: viewModel.pendingLocation != nil ? "mappin.and.ellipse" : (viewModel.snapshot.isRunning ? "location.fill" : "mappin.circle.fill"))
                        .font(.system(size: 20, weight: .semibold))
                        .foregroundStyle(viewModel.pendingLocation != nil ? RelocTheme.amber : (viewModel.snapshot.isRunning ? RelocTheme.emerald : RelocTheme.accent))
                }

                VStack(alignment: .leading, spacing: 3) {
                    Text(viewModel.selectedPlaceName)
                        .font(.headline)
                        .lineLimit(1)
                    HStack(spacing: 5) {
                        let hasAddress = !viewModel.selectedPlaceAddress.isEmpty
                        if viewModel.isResolvingAddress {
                            ProgressView().controlSize(.mini)
                        }
                        Text(hasAddress
                             ? viewModel.selectedPlaceAddress
                             : String(format: "%.5f, %.5f", viewModel.inspectedLocation.latitude, viewModel.inspectedLocation.longitude))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .environment(\.layoutDirection, hasAddress ? (L10n.isRTL ? .rightToLeft : .leftToRight) : .leftToRight)
                        Button {
                            let text = "\(viewModel.selectedPlaceName) (\(String(format: "%.6f, %.6f, %.1fm", viewModel.inspectedLocation.latitude, viewModel.inspectedLocation.longitude, viewModel.inspectedLocation.altitude)))"
                            UIPasteboard.general.string = text
                            RelocTheme.hapticLight()
                            copiedAddressToast = true
                            DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) { copiedAddressToast = false }
                        } label: {
                            Image(systemName: copiedAddressToast ? "checkmark.circle.fill" : "doc.on.doc")
                                .font(.caption)
                                .foregroundStyle(copiedAddressToast ? RelocTheme.emerald : RelocTheme.accent)
                        }
                    }
                    HStack(spacing: 6) {
                        Button {
                            RelocTheme.hapticLight()
                            activeSheet = .manualCoordinate
                        } label: {
                            HStack(spacing: 3) {
                                if viewModel.isResolvingAltitude {
                                    ProgressView().controlSize(.mini)
                                    Text(L10n.tr("map.altitude.resolving"))
                                } else {
                                    Group {
                                        if #available(iOS 16.1, *) {
                                            Image(systemName: "mountain.2.fill")
                                        } else {
                                            Image(systemName: "arrow.up.and.down")
                                        }
                                    }
                                    .font(.system(size: 9, weight: .semibold))
                                    Text(L10n.format("map.altitude.value", viewModel.inspectedLocation.altitude))
                                        .monospacedDigit()
                                }
                            }
                            .font(.caption2.weight(.semibold))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .foregroundStyle(RelocTheme.accent)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2.5)
                            .background(RelocTheme.accent.opacity(0.12), in: Capsule())
                        }
                        .buttonStyle(.plain)

                        Text(String(format: "%.5f, %.5f", viewModel.inspectedLocation.latitude, viewModel.inspectedLocation.longitude))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                            .environment(\.layoutDirection, .leftToRight)

                        if let distMeters = viewModel.distanceFromRealLocationMeters {
                            distanceFromRealPill(distMeters)
                        }
                    }
                }

                Spacer()

                Button {
                    RelocTheme.hapticLight()
                    viewModel.toggleFavoriteForInspected()
                } label: {
                    Image(systemName: viewModel.isCurrentInspectedFavorite ? "heart.fill" : "heart")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(viewModel.isCurrentInspectedFavorite ? .pink : .secondary)
                        .frame(width: 34, height: 34)
                        .background(Color.secondary.opacity(0.12), in: Circle())
                }
                .disabled(viewModel.isResolvingAddress)
                .opacity(viewModel.isResolvingAddress ? 0.45 : 1.0)

                if viewModel.pendingLocation != nil {
                    Button {
                        viewModel.clearPendingSelection()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.secondary)
                            .frame(width: 34, height: 34)
                            .background(Color.secondary.opacity(0.12), in: Circle())
                    }
                }
            }

            if viewModel.locationAuthorizationStatus == .denied || viewModel.locationAuthorizationStatus == .restricted {
                HStack(spacing: 8) {
                    Image(systemName: "location.slash.fill").foregroundStyle(RelocTheme.crimson)
                    Text(L10n.tr("map.permission.denied")).font(.caption.weight(.semibold))
                    Spacer()
                    Button(L10n.tr("common.enable")) {
                        viewModel.openAppSettings()
                    }
                    .font(.caption.weight(.bold))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(RelocTheme.crimson, in: Capsule())
                    .foregroundStyle(.white)
                }
                .padding(10)
                .background(RelocTheme.crimson.opacity(0.12), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            } else if viewModel.isLocationReducedAccuracy {
                HStack(spacing: 8) {
                    Image(systemName: "scope").foregroundStyle(RelocTheme.amber)
                    Text(L10n.tr("map.permission.reduced")).font(.caption.weight(.semibold))
                    Spacer()
                    Button(L10n.tr("common.enable")) {
                        viewModel.openAppSettings()
                    }
                    .font(.caption.weight(.bold))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(RelocTheme.amber, in: Capsule())
                    .foregroundStyle(.white)
                }
                .padding(10)
                .background(RelocTheme.amber.opacity(0.14), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            } else if viewModel.snapshot.isRunning {
                liveTriggerStatusBanner
            } else if viewModel.isRestoringRealLocation {
                restoreLocationStatusBanner
            } else if viewModel.realLocationRestoredNotice {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(RelocTheme.emerald)
                    Text(L10n.tr("map.restored.notice"))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(RelocTheme.emerald)
                    Spacer()
                }
                .padding(10)
                .background(RelocTheme.emerald.opacity(0.12), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            } else if let err = viewModel.snapshot.lastError {
                Text(L10n.format("map.last_error", err))
                    .font(.caption)
                    .foregroundStyle(RelocTheme.crimson)
                    .lineLimit(2)
            } else if viewModel.isInspectedLocationDistant, let distMeters = viewModel.distanceFromRealLocationMeters {
                distantLocationWarningBanner(distMeters)
            }

            HStack(spacing: 10) {
                if viewModel.snapshot.isRunning {
                    if viewModel.pendingLocation != nil {
                        RelocPrimaryButton(
                            title: L10n.tr("map.button.update_location"),
                            systemImage: "paperplane.fill",
                            gradient: RelocTheme.accentGradient
                        ) {
                            viewModel.applyPendingLocationUpdate()
                        }
                    }
                    RelocPrimaryButton(
                        title: L10n.tr("map.button.stop_restore"),
                        systemImage: "stop.fill",
                        gradient: RelocTheme.crimsonGradient
                    ) {
                        showStopConfirm = true
                    }
                } else {
                    RelocPrimaryButton(
                        title: L10n.tr("map.button.start"),
                        systemImage: "paperplane.fill",
                        gradient: RelocTheme.accentGradient,
                        disabled: !viewModel.canStartSession
                    ) {
                        viewModel.start(mode: .send)
                    }
                }
            }
        }
        .relocGlassCard(cornerRadius: 24, padding: 15)
        .background {
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .fill(Color.clear)
                .contentShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
                .onTapGesture {}
        }
    }

    private func distanceFromRealPill(_ meters: Double) -> some View {
        let distant = meters > 15_000.0
        return HStack(spacing: 3) {
            Image(systemName: distant ? "exclamationmark.triangle.fill" : "ruler")
                .font(.system(size: 8.5, weight: .bold))
            Text(RouteGeometry.formatDistance(meters))
                .monospacedDigit()
        }
        .font(.caption2.weight(.semibold))
        .lineLimit(1)
        .fixedSize(horizontal: true, vertical: false)
        .foregroundStyle(distant ? RelocTheme.amber : .secondary)
        .padding(.horizontal, 6.5)
        .padding(.vertical, 2)
        .background((distant ? RelocTheme.amber.opacity(0.16) : Color.secondary.opacity(0.12)), in: Capsule())
    }

    private func distantLocationWarningBanner(_ meters: Double) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "airplane.circle.fill")
                .foregroundStyle(RelocTheme.amber)
            Text(L10n.format("map.distant.warning", RouteGeometry.formatDistance(meters)))
                .font(.caption2)
                .foregroundStyle(.primary)
                .lineLimit(2)
            Spacer(minLength: 4)
            Button(L10n.tr("map.distant.rules_button")) {
                RelocTheme.hapticLight()
                activeSheet = .proxyRules
            }
            .font(.caption2.weight(.bold))
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(RelocTheme.amber.opacity(0.18), in: Capsule())
            .foregroundStyle(RelocTheme.amber)
            .buttonStyle(.plain)
        }
        .padding(9)
        .background(RelocTheme.amber.opacity(0.11), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    // MARK: - Bottom Joystick Control Card

    private var joystickControlCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            sheetGrabber

            HStack(alignment: .center, spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill((viewModel.isJoystickSessionActive ? RelocTheme.emerald : RelocTheme.accent).opacity(0.16))
                        .frame(width: 40, height: 40)
                    Image(systemName: "gamecontroller.fill")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(viewModel.isJoystickSessionActive ? RelocTheme.emerald : RelocTheme.accent)
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text(joystickHeaderTitle)
                        .font(.subheadline.weight(.bold))
                        .lineLimit(1)
                    Text(joystickHeaderSubtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                        .lineLimit(1)
                }

                Spacer(minLength: 4)

                if let distMeters = viewModel.distanceFromRealLocationMeters, !viewModel.snapshot.isRunning {
                    distanceFromRealPill(distMeters)
                }
            }

            // 4 Quick Speed Presets
            HStack(spacing: 6) {
                ForEach(RouteTransportPreset.allCases) { preset in
                    let isClose = abs(viewModel.joystickSpeedMps - preset.defaultSpeedMps) < 0.35
                    Button {
                        RelocTheme.hapticLight()
                        viewModel.joystickSpeedMps = preset.defaultSpeedMps
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: preset.systemImage)
                                .font(.system(size: 11, weight: .semibold))
                            Text(preset.title)
                                .font(.caption2.weight(.semibold))
                                .lineLimit(1)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                        .background(isClose ? RelocTheme.accent : Color.secondary.opacity(0.12), in: Capsule())
                        .foregroundStyle(isClose ? .white : .primary)
                    }
                    .buttonStyle(.plain)
                }
            }

            // Real-time Speed Slider
            VStack(spacing: 2) {
                HStack {
                    Text(L10n.tr("joystick.speed.label"))
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text(joystickSpeedLabel(viewModel.joystickSpeedMps))
                        .font(.caption2.monospacedDigit().weight(.semibold))
                        .foregroundStyle(RelocTheme.accent)
                }
                Slider(value: $viewModel.joystickSpeedMps, in: 0.5...25.0, step: 0.2)
                    .tint(RelocTheme.accent)
            }

            if viewModel.locationAuthorizationStatus == .denied || viewModel.locationAuthorizationStatus == .restricted {
                HStack(spacing: 8) {
                    Image(systemName: "location.slash.fill").foregroundStyle(RelocTheme.crimson)
                    Text(L10n.tr("map.permission.denied")).font(.caption.weight(.semibold))
                    Spacer()
                    Button(L10n.tr("common.enable")) { viewModel.openAppSettings() }
                        .font(.caption.weight(.bold))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(RelocTheme.crimson, in: Capsule())
                        .foregroundStyle(.white)
                }
                .padding(10)
                .background(RelocTheme.crimson.opacity(0.12), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            } else if viewModel.isLocationReducedAccuracy {
                HStack(spacing: 8) {
                    Image(systemName: "scope").foregroundStyle(RelocTheme.amber)
                    Text(L10n.tr("map.permission.reduced")).font(.caption.weight(.semibold))
                    Spacer()
                    Button(L10n.tr("common.enable")) { viewModel.openAppSettings() }
                        .font(.caption.weight(.bold))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(RelocTheme.amber, in: Capsule())
                        .foregroundStyle(.white)
                }
                .padding(10)
                .background(RelocTheme.amber.opacity(0.14), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            } else if viewModel.snapshot.isRunning {
                liveTriggerStatusBanner
            } else if viewModel.isRestoringRealLocation {
                restoreLocationStatusBanner
            } else if viewModel.isInspectedLocationDistant, let distMeters = viewModel.distanceFromRealLocationMeters {
                distantLocationWarningBanner(distMeters)
            }

            HStack(spacing: 10) {
                if viewModel.isJoystickSessionActive {
                    RelocPrimaryButton(
                        title: viewModel.joystickCruiseLocked ? L10n.tr("joystick.cruise.unlock") : L10n.tr("joystick.cruise.lock"),
                        systemImage: viewModel.joystickCruiseLocked ? "lock.open.fill" : "lock.fill",
                        gradient: viewModel.joystickCruiseLocked
                            ? LinearGradient(colors: [RelocTheme.amber, Color(red: 0.85, green: 0.48, blue: 0.08)], startPoint: .topLeading, endPoint: .bottomTrailing)
                            : RelocTheme.emeraldGradient
                    ) {
                        viewModel.toggleJoystickCruiseLock()
                    }
                    RelocPrimaryButton(
                        title: L10n.tr("map.button.stop_restore"),
                        systemImage: "stop.fill",
                        gradient: RelocTheme.crimsonGradient
                    ) {
                        showStopConfirm = true
                    }
                } else {
                    RelocPrimaryButton(
                        title: L10n.tr("joystick.button.start"),
                        systemImage: "gamecontroller.fill",
                        gradient: RelocTheme.accentGradient,
                        disabled: !viewModel.canStartSession
                    ) {
                        viewModel.startJoystickSession()
                    }
                }
            }
        }
        .relocGlassCard(cornerRadius: 24, padding: 14)
        .background {
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .fill(Color.clear)
                .contentShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
                .onTapGesture {}
        }
    }

    private var joystickHeaderTitle: String {
        if viewModel.isJoystickSessionActive, let joy = viewModel.joystickProgress {
            if joy.isWaitingForStartLock {
                return L10n.tr("joystick.status.waiting_lock")
            } else if joy.isCruiseLocked {
                return L10n.tr("joystick.status.cruising")
            } else if joy.isMoving {
                return L10n.tr("joystick.status.moving")
            } else {
                return L10n.tr("joystick.status.ready")
            }
        }
        return L10n.format("joystick.idle.title", viewModel.selectedPlaceName)
    }

    private var joystickHeaderSubtitle: String {
        if viewModel.isJoystickSessionActive, let joy = viewModel.joystickProgress {
            let heading = RouteGeometry.formatHeading(joy.headingDegrees)
            let speed = RouteGeometry.formatSpeedKmh(joy.currentSpeedMps)
            let dist = RouteGeometry.formatDistance(joy.traveledMeters)
            return "\(heading) · \(speed) · \(dist)"
        }
        return L10n.tr("joystick.idle.subtitle")
    }

    private func joystickSpeedLabel(_ mps: Double) -> String {
        let kmh = RouteGeometry.formatSpeedKmh(mps)
        if mps <= 6.5, let pace = RouteGeometry.formatPacePerKm(mps) {
            return "\(kmh) · \(pace)"
        }
        return String(format: "%@ (%.1f m/s)", kmh, mps)
    }

    // MARK: - Bottom Trajectory / Route Control Card

    @ViewBuilder
    private var routeControlCard: some View {
        let cardInner = VStack(alignment: .leading, spacing: 10) {
            sheetGrabber

            // Header: Route title, stats & quick edit buttons
            HStack(alignment: .center, spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill((viewModel.isRouteSessionActive ? RelocTheme.emerald : RelocTheme.accent).opacity(0.16))
                        .frame(width: 40, height: 40)
                    if viewModel.isPlanningRoute {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: viewModel.isRouteSessionActive ? viewModel.routePreset.systemImage : viewModel.routeCreationMode.systemImage)
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundStyle(viewModel.isRouteSessionActive ? RelocTheme.emerald : RelocTheme.accent)
                    }
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text(routeHeaderTitle)
                        .font(.subheadline.weight(.bold))
                        .lineLimit(1)
                    Text(routeHeaderSubtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                        .lineLimit(1)
                }

                Spacer(minLength: 4)

                if !viewModel.isRouteSessionActive {
                    if !viewModel.routeWaypoints.isEmpty || viewModel.plannedRoutePoints.count >= 2 {
                        HStack(spacing: 6) {
                            if viewModel.plannedRoutePoints.count >= 2 && !viewModel.isPlanningRoute {
                                routeMiniIconButton(
                                    viewModel.activeSavedRouteID != nil ? "bookmark.fill" : "bookmark",
                                    tint: viewModel.activeSavedRouteID != nil ? RelocTheme.emerald : RelocTheme.accent
                                ) {
                                    saveRouteName = defaultRouteSaveName
                                    showSaveRouteAlert = true
                                }
                            }
                            routeMiniIconButton("arrow.uturn.backward") {
                                viewModel.undoLastRouteWaypoint()
                            }
                            Menu {
                                if viewModel.plannedRoutePoints.count >= 2 || viewModel.routeWaypoints.count >= 2 {
                                    Button {
                                        RelocTheme.hapticLight()
                                        viewModel.reverseRouteWaypoints()
                                    } label: {
                                        Label(L10n.tr("route.action.reverse"), systemImage: "arrow.up.arrow.down")
                                    }
                                }
                                if viewModel.plannedRoutePoints.count >= 2 && !viewModel.isPlanningRoute {
                                    Button {
                                        saveRouteName = defaultRouteSaveName
                                        showSaveRouteAlert = true
                                    } label: {
                                        Label(L10n.tr("route.save.title"), systemImage: "bookmark")
                                    }
                                    Button {
                                        if let url = viewModel.exportCurrentRouteToGPX(suggestedName: defaultRouteSaveName) {
                                            activeSheet = .share(SharedFileItem(url: url))
                                        }
                                    } label: {
                                        Label(L10n.tr("gpx.action.export"), systemImage: "square.and.arrow.up")
                                    }
                                }
                                Button {
                                    presentGPXImporter()
                                } label: {
                                    Label(L10n.tr("gpx.action.import"), systemImage: "square.and.arrow.down")
                                }
                                Divider()
                                Button(role: .destructive) {
                                    RelocTheme.hapticMedium()
                                    viewModel.clearRoute()
                                } label: {
                                    Label(L10n.tr("common.clear"), systemImage: "trash")
                                }
                            } label: {
                                Image(systemName: "ellipsis")
                                    .font(.system(size: 13, weight: .bold))
                                    .foregroundStyle(Color(uiColor: .label).opacity(0.75))
                                    .frame(width: 30, height: 30)
                                    .background(Color.secondary.opacity(0.12), in: Circle())
                            }
                            .tint(.primary)
                        }
                    } else {
                        Button {
                            RelocTheme.hapticLight()
                            presentGPXImporter()
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "square.and.arrow.down")
                                    .font(.system(size: 10.5, weight: .bold))
                                Text(L10n.tr("gpx.action.import_short"))
                                    .font(.caption2.weight(.semibold))
                                    .lineLimit(1)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(RelocTheme.accent.opacity(0.14), in: Capsule())
                            .foregroundStyle(RelocTheme.accent)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            if !viewModel.isRouteSessionActive {
                HStack(spacing: 6) {
                    ForEach(RouteCreationMode.allCases) { mode in
                        let selected = viewModel.routeCreationMode == mode
                        Button {
                            RelocTheme.hapticLight()
                            withAnimation(.easeInOut(duration: 0.16)) {
                                viewModel.routeCreationMode = mode
                            }
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: mode.systemImage)
                                    .font(.system(size: 10.5, weight: .semibold))
                                Text(mode.title)
                                    .font(.caption2.weight(.semibold))
                                    .lineLimit(1)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5.5)
                            .background(selected ? RelocTheme.accent.opacity(0.16) : Color.secondary.opacity(0.10), in: Capsule())
                            .foregroundStyle(selected ? RelocTheme.accent : .secondary)
                        }
                        .buttonStyle(.plain)
                    }

                    Spacer(minLength: 4)

                    if viewModel.routeCreationMode == .freehand {
                        HStack(spacing: 5) {
                            if viewModel.canContinueFreehandRoute && !viewModel.isFreehandDrawing {
                                Button {
                                    RelocTheme.hapticLight()
                                    viewModel.beginFreehandDrawing(append: true)
                                } label: {
                                    HStack(spacing: 3) {
                                        Image(systemName: "plus")
                                            .font(.system(size: 10, weight: .bold))
                                        Text(L10n.tr("route.freehand.continue"))
                                            .font(.caption2.weight(.bold))
                                            .lineLimit(1)
                                    }
                                    .padding(.horizontal, 9)
                                    .padding(.vertical, 5.5)
                                    .background(RelocTheme.accent, in: Capsule())
                                    .foregroundStyle(.white)
                                }
                                .buttonStyle(.plain)
                            }
                            Button {
                                RelocTheme.hapticLight()
                                if viewModel.isFreehandDrawing {
                                    viewModel.cancelFreehandDrawing()
                                } else {
                                    viewModel.beginFreehandDrawing(append: false)
                                }
                            } label: {
                                let hasExisting = viewModel.plannedRoutePoints.count >= 2 && !viewModel.isFreehandDrawing
                                HStack(spacing: 4) {
                                    Image(systemName: viewModel.isFreehandDrawing ? "xmark" : (hasExisting ? "arrow.counterclockwise" : "pencil"))
                                        .font(.system(size: 10, weight: .bold))
                                    Text(
                                        viewModel.isFreehandDrawing
                                            ? L10n.tr("route.freehand.stop_draw")
                                            : (hasExisting
                                                ? L10n.tr("route.freehand.redraw")
                                                : L10n.tr("route.freehand.start_draw"))
                                    )
                                    .font(.caption2.weight(.bold))
                                    .lineLimit(1)
                                }
                                .padding(.horizontal, 9)
                                .padding(.vertical, 5.5)
                                .background(
                                    viewModel.isFreehandDrawing
                                        ? RelocTheme.amber
                                        : (hasExisting ? Color.secondary.opacity(0.14) : RelocTheme.accent),
                                    in: Capsule()
                                )
                                .foregroundStyle(viewModel.isFreehandDrawing || !hasExisting ? Color.white : Color.primary)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }

            if !viewModel.isRouteSessionActive && !viewModel.savedRoutes.isEmpty {
                savedRoutePresetsStrip
            }

            if let notice = viewModel.routePlanningNotice, !viewModel.isRouteSessionActive {
                HStack(spacing: 6) {
                    Image(systemName: "info.circle.fill")
                        .font(.caption2)
                        .foregroundStyle(RelocTheme.amber)
                    Text(notice)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }

            if viewModel.isRouteSessionActive, let prog = viewModel.trajectoryProgress {
                // Live trajectory progress & free pace/speed control
                VStack(alignment: .leading, spacing: 6) {
                    ProgressView(value: prog.progress)
                        .tint(prog.isPaused ? RelocTheme.amber : RelocTheme.emerald)

                    routeSpeedControlRow(liveSpeedMps: prog.currentSpeedMps)
                }
            } else {
                // 4 Transport Presets
                HStack(spacing: 6) {
                    ForEach(RouteTransportPreset.allCases) { preset in
                        let selected = viewModel.routePreset == preset
                        Button {
                            RelocTheme.hapticLight()
                            viewModel.routePreset = preset
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: preset.systemImage)
                                    .font(.system(size: 11, weight: .semibold))
                                Text(preset.title)
                                    .font(.caption2.weight(.semibold))
                                    .lineLimit(1)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 6.5)
                            .background(selected ? RelocTheme.accent : Color.secondary.opacity(0.12), in: Capsule())
                            .foregroundStyle(selected ? .white : .primary)
                        }
                        .buttonStyle(.plain)
                    }
                }

                // Speed / Pace Slider + Fine Stepper + Tappable Exact Editor
                routeSpeedControlRow(liveSpeedMps: nil)

                // Loop Mode + Realistic Motion toggle
                HStack(spacing: 6) {
                    ForEach(RouteLoopMode.allCases) { loop in
                        let selected = viewModel.routeLoopMode == loop
                        Button {
                            RelocTheme.hapticLight()
                            viewModel.routeLoopMode = loop
                        } label: {
                            HStack(spacing: 3) {
                                Image(systemName: loop.systemImage)
                                    .font(.system(size: 10, weight: .semibold))
                                Text(loop.title)
                                    .font(.caption2.weight(.semibold))
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.85)
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5.5)
                            .background(selected ? RelocTheme.accent.opacity(0.16) : Color.secondary.opacity(0.10), in: Capsule())
                            .foregroundStyle(selected ? RelocTheme.accent : .secondary)
                        }
                        .buttonStyle(.plain)
                    }

                    Spacer(minLength: 2)

                    Button {
                        RelocTheme.hapticLight()
                        viewModel.routeRealisticMotionEnabled.toggle()
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: "waveform.path")
                                .font(.system(size: 10, weight: .bold))
                            Text(L10n.tr("route.realistic.short"))
                                .font(.caption2.weight(.semibold))
                                .lineLimit(1)
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5.5)
                        .background(
                            viewModel.routeRealisticMotionEnabled ? RelocTheme.emerald.opacity(0.16) : Color.secondary.opacity(0.10),
                            in: Capsule()
                        )
                        .foregroundStyle(viewModel.routeRealisticMotionEnabled ? RelocTheme.emerald : .secondary)
                    }
                    .buttonStyle(.plain)
                }

                // Stop Goal + Brief Stops Row
                HStack(spacing: 6) {
                    Button {
                        RelocTheme.hapticLight()
                        activeSheet = .routeGoal
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: viewModel.routeStopGoalKind.systemImage)
                                .font(.system(size: 10, weight: .bold))
                            Text(routeGoalSummaryLabel)
                                .font(.caption2.weight(.semibold))
                                .lineLimit(1)
                        }
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5.5)
                        .background(
                            viewModel.routeStopGoalKind != .none ? RelocTheme.accent.opacity(0.16) : Color.secondary.opacity(0.10),
                            in: Capsule()
                        )
                        .foregroundStyle(viewModel.routeStopGoalKind != .none ? RelocTheme.accent : .secondary)
                    }
                    .buttonStyle(.plain)

                    Button {
                        RelocTheme.hapticLight()
                        viewModel.routeBriefStopsEnabled.toggle()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "pause.circle")
                                .font(.system(size: 10, weight: .bold))
                            Text(L10n.tr("route.brief_stops.short"))
                                .font(.caption2.weight(.semibold))
                                .lineLimit(1)
                        }
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5.5)
                        .background(
                            viewModel.routeBriefStopsEnabled ? RelocTheme.amber.opacity(0.16) : Color.secondary.opacity(0.10),
                            in: Capsule()
                        )
                        .foregroundStyle(viewModel.routeBriefStopsEnabled ? RelocTheme.amber : .secondary)
                    }
                    .buttonStyle(.plain)

                    Spacer(minLength: 2)

                    if let distMeters = viewModel.distanceFromRealLocationMeters {
                        distanceFromRealPill(distMeters)
                    }
                }

                // Mid-route start progress scrubber when route is ready
                if viewModel.plannedRoutePoints.count >= 2 && !viewModel.isPlanningRoute {
                    HStack(spacing: 8) {
                        Text(L10n.tr("route.start_progress.label"))
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Slider(value: $viewModel.routeStartProgress, in: 0.0...0.95, step: 0.01)
                            .tint(RelocTheme.emerald)
                        Text(
                            viewModel.routeStartProgress > 0.005
                                ? "\(Int((viewModel.routeStartProgress * 100).rounded()))%"
                                : L10n.tr("route.pin.start")
                        )
                        .font(.caption2.monospacedDigit().weight(.semibold))
                        .foregroundStyle(viewModel.routeStartProgress > 0.005 ? RelocTheme.emerald : .secondary)
                        .frame(minWidth: 34, alignment: .trailing)
                    }
                }
            }

            // Shared permission / live / restore / error banners
            if viewModel.locationAuthorizationStatus == .denied || viewModel.locationAuthorizationStatus == .restricted {
                HStack(spacing: 8) {
                    Image(systemName: "location.slash.fill").foregroundStyle(RelocTheme.crimson)
                    Text(L10n.tr("map.permission.denied")).font(.caption.weight(.semibold))
                    Spacer()
                    Button(L10n.tr("common.enable")) {
                        viewModel.openAppSettings()
                    }
                    .font(.caption.weight(.bold))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(RelocTheme.crimson, in: Capsule())
                    .foregroundStyle(.white)
                }
                .padding(10)
                .background(RelocTheme.crimson.opacity(0.12), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            } else if viewModel.isLocationReducedAccuracy {
                HStack(spacing: 8) {
                    Image(systemName: "scope").foregroundStyle(RelocTheme.amber)
                    Text(L10n.tr("map.permission.reduced")).font(.caption.weight(.semibold))
                    Spacer()
                    Button(L10n.tr("common.enable")) {
                        viewModel.openAppSettings()
                    }
                    .font(.caption.weight(.bold))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(RelocTheme.amber, in: Capsule())
                    .foregroundStyle(.white)
                }
                .padding(10)
                .background(RelocTheme.amber.opacity(0.14), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            } else if viewModel.snapshot.isRunning {
                liveTriggerStatusBanner
            } else if viewModel.isRestoringRealLocation {
                restoreLocationStatusBanner
            } else if viewModel.realLocationRestoredNotice {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(RelocTheme.emerald)
                    Text(L10n.tr("map.restored.notice"))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(RelocTheme.emerald)
                    Spacer()
                }
                .padding(10)
                .background(RelocTheme.emerald.opacity(0.12), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            } else if let err = viewModel.snapshot.lastError {
                Text(L10n.format("map.last_error", err))
                    .font(.caption)
                    .foregroundStyle(RelocTheme.crimson)
                    .lineLimit(2)
            } else if viewModel.isInspectedLocationDistant,
                      viewModel.plannedRoutePoints.count >= 2,
                      let distMeters = viewModel.distanceFromRealLocationMeters {
                distantLocationWarningBanner(distMeters)
            }

            // Primary Action CTA
            HStack(spacing: 10) {
                if viewModel.isRouteSessionActive {
                    let isPaused = viewModel.trajectoryProgress?.isPaused ?? false
                    RelocPrimaryButton(
                        title: isPaused ? L10n.tr("route.button.resume") : L10n.tr("route.button.pause"),
                        systemImage: isPaused ? "play.fill" : "pause.fill",
                        gradient: isPaused ? RelocTheme.emeraldGradient : LinearGradient(colors: [RelocTheme.amber, Color(red: 0.85, green: 0.48, blue: 0.08)], startPoint: .topLeading, endPoint: .bottomTrailing)
                    ) {
                        viewModel.toggleTrajectoryPause()
                    }
                    RelocPrimaryButton(
                        title: L10n.tr("map.button.stop_restore"),
                        systemImage: "stop.fill",
                        gradient: RelocTheme.crimsonGradient
                    ) {
                        showStopConfirm = true
                    }
                } else {
                    RelocPrimaryButton(
                        title: L10n.tr("route.button.start"),
                        systemImage: "play.fill",
                        gradient: RelocTheme.emeraldGradient,
                        disabled: !viewModel.canStartRouteSession
                    ) {
                        viewModel.startRouteSession()
                    }
                }
            }
        }
        if verticalSizeClass == .compact {
            ScrollView(.vertical, showsIndicators: false) {
                cardInner
            }
            .frame(maxHeight: 220)
            .relocGlassCard(cornerRadius: 24, padding: 14)
            .background {
                RoundedRectangle(cornerRadius: 24, style: .continuous)
                    .fill(Color.clear)
                    .contentShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
                    .onTapGesture {}
            }
        } else {
            cardInner
                .relocGlassCard(cornerRadius: 24, padding: 14)
                .background {
                    RoundedRectangle(cornerRadius: 24, style: .continuous)
                        .fill(Color.clear)
                        .contentShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
                        .onTapGesture {}
                }
        }
    }

    private func routeMiniIconButton(_ systemName: String, tint: Color = .secondary, action: @escaping () -> Void) -> some View {
        Button {
            RelocTheme.hapticLight()
            action()
        } label: {
            Image(systemName: systemName)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 30, height: 30)
                .background(Color.secondary.opacity(0.12), in: Circle())
        }
        .buttonStyle(.plain)
    }

    private var savedRoutePresetsStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(viewModel.savedRoutes) { route in
                    let isSelected = viewModel.activeSavedRouteID == route.id
                    let speedTag: String = {
                        if route.preset.usesPaceControl, let pace = RouteGeometry.formatPacePerKm(route.speedMetersPerSecond) {
                            return pace
                        }
                        return RouteGeometry.formatSpeedKmh(route.speedMetersPerSecond)
                    }()
                    Button {
                        RelocTheme.hapticLight()
                        viewModel.loadSavedRoute(route)
                        if let first = viewModel.routeMapWaypointCoordinates.first ?? viewModel.routeMapPolylineCoordinates.first {
                            cameraTarget = first
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: isSelected ? "checkmark.circle.fill" : route.preset.systemImage)
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(isSelected ? .white : RelocTheme.accent)
                            Text(route.name)
                                .font(.caption2.weight(.semibold))
                                .lineLimit(1)
                                .frame(maxWidth: 112, alignment: .leading)
                            Text("· \(speedTag)")
                                .font(.system(size: 10, weight: .medium).monospacedDigit())
                                .opacity(isSelected ? 0.88 : 0.65)
                                .lineLimit(1)
                        }
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5.5)
                        .background(
                            isSelected ? RelocTheme.accent : Color.secondary.opacity(0.11),
                            in: Capsule()
                        )
                        .foregroundStyle(isSelected ? Color.white : Color.primary)
                    }
                    .buttonStyle(.plain)
                }

                Button {
                    RelocTheme.hapticLight()
                    activeSheet = .places
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "bookmark.fill")
                            .font(.system(size: 9.5, weight: .bold))
                        Text(L10n.tr("route.presets.manage"))
                            .font(.caption2.weight(.semibold))
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5.5)
                    .background(Color.secondary.opacity(0.09), in: Capsule())
                    .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }
            .padding(.vertical, 1)
        }
    }

    private func routeSpeedControlRow(liveSpeedMps: Double?) -> some View {
        let preset = viewModel.routePreset
        let isPaceMode = preset.usesPaceControl
        let targetBadgeText: String = {
            if liveSpeedMps != nil {
                if isPaceMode, let pace = RouteGeometry.formatPacePerKm(viewModel.routeSpeedMps) {
                    return L10n.format("route.pace.target_short", pace)
                }
                return L10n.format("route.pace.target_short", RouteGeometry.formatSpeedKmh(viewModel.routeSpeedMps))
            }
            return configuredSpeedLabel
        }()

        return VStack(spacing: 3) {
            HStack(spacing: 6) {
                if let liveMps = liveSpeedMps {
                    Image(systemName: "speedometer")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(RelocTheme.emerald)
                    Text(liveSpeedLabel(liveMps))
                        .font(.caption2.monospacedDigit().weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                } else {
                    Text(isPaceMode ? L10n.tr("route.pace.label") : L10n.tr("route.speed.label"))
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 4)

                Button {
                    RelocTheme.hapticLight()
                    activeSheet = .paceEditor
                } label: {
                    HStack(spacing: 3) {
                        Text(targetBadgeText)
                            .font(.caption2.monospacedDigit().weight(.semibold))
                            .lineLimit(1)
                        Image(systemName: "slider.horizontal.3")
                            .font(.system(size: 9.5, weight: .bold))
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3.5)
                    .background(RelocTheme.accent.opacity(0.13), in: Capsule())
                    .foregroundStyle(RelocTheme.accent)
                }
                .buttonStyle(.plain)
            }

            HStack(spacing: 6) {
                routeSpeedStepButton(systemName: "minus") {
                    nudgeRouteSpeed(faster: false)
                }
                if isPaceMode {
                    Slider(
                        value: paceSliderBinding,
                        in: 0...(preset.paceRangeSecondsPerKm.upperBound - preset.paceRangeSecondsPerKm.lowerBound),
                        step: 5.0
                    )
                    .tint(RelocTheme.accent)
                } else {
                    Slider(
                        value: kmhSliderBinding,
                        in: preset.speedRangeKmh,
                        step: preset.speedStepKmh
                    )
                    .tint(RelocTheme.accent)
                }
                routeSpeedStepButton(systemName: "plus") {
                    nudgeRouteSpeed(faster: true)
                }
            }
        }
    }

    private func routeSpeedStepButton(systemName: String, action: @escaping () -> Void) -> some View {
        Button {
            RelocTheme.hapticLight()
            action()
        } label: {
            Image(systemName: systemName)
                .font(.system(size: 10.5, weight: .bold))
                .foregroundStyle(.primary)
                .frame(width: 24, height: 24)
                .background(Color.secondary.opacity(0.13), in: Circle())
        }
        .buttonStyle(.plain)
    }

    /// Inverted pace slider binding for walking/running: moving right increases speed (decreases s/km).
    private var paceSliderBinding: Binding<Double> {
        let range = viewModel.routePreset.paceRangeSecondsPerKm
        let span = range.upperBound - range.lowerBound
        return Binding<Double>(
            get: {
                let currentPace = 1000.0 / max(0.3, viewModel.routeSpeedMps)
                let clamped = min(range.upperBound, max(range.lowerBound, currentPace))
                return range.upperBound - clamped
            },
            set: { newSliderValue in
                let clampedSlider = min(span, max(0.0, newSliderValue))
                let targetPace = max(30.0, range.upperBound - clampedSlider)
                viewModel.routeSpeedMps = min(50.0, max(0.3, 1000.0 / targetPace))
            }
        )
    }

    /// Clamped km/h slider binding for cycling/driving.
    private var kmhSliderBinding: Binding<Double> {
        let range = viewModel.routePreset.speedRangeKmh
        return Binding<Double>(
            get: {
                let kmh = viewModel.routeSpeedMps * 3.6
                return min(range.upperBound, max(range.lowerBound, kmh))
            },
            set: { newKmh in
                viewModel.routeSpeedMps = min(50.0, max(0.3, newKmh / 3.6))
            }
        )
    }

    private func nudgeRouteSpeed(faster: Bool) {
        let preset = viewModel.routePreset
        if preset.usesPaceControl {
            let currentPaceSec = Int((1000.0 / max(0.3, viewModel.routeSpeedMps)).rounded())
            let nextPaceSec = faster
                ? max(60, currentPaceSec - 5)
                : min(1800, currentPaceSec + 5)
            viewModel.routeSpeedMps = min(50.0, max(0.3, 1000.0 / Double(nextPaceSec)))
        } else {
            let stepKmh: Double = preset == .driving ? 5.0 : 1.0
            let currentKmh = (viewModel.routeSpeedMps * 3.6).rounded()
            let nextKmh = faster
                ? min(180.0, currentKmh + stepKmh)
                : max(2.0, currentKmh - stepKmh)
            viewModel.routeSpeedMps = min(50.0, max(0.3, nextKmh / 3.6))
        }
    }

    private var defaultRouteSaveName: String {
        if let imported = viewModel.importedRouteTitle, !imported.isEmpty {
            return imported
        }
        if viewModel.isCurrentRouteFreehand {
            return "\(L10n.tr("route.creation.freehand")) \(RouteGeometry.formatDistance(viewModel.plannedRouteDistanceMeters))"
        }
        if let first = viewModel.routeWaypoints.first?.name,
           let last = viewModel.routeWaypoints.last?.name,
           first != last {
            return "\(first) → \(last)"
        }
        return "\(viewModel.routePreset.title) \(RouteGeometry.formatDistance(viewModel.plannedRouteDistanceMeters))"
    }

    private var routeGoalSummaryLabel: String {
        switch viewModel.routeStopGoalKind {
        case .none:
            return L10n.tr("route.goal.chip.none")
        case .distance:
            return L10n.format("route.goal.chip.distance", viewModel.routeTargetDistanceKm)
        case .laps:
            return L10n.format("route.goal.chip.laps", viewModel.routeTargetLaps)
        }
    }

    private var routeHeaderTitle: String {
        if viewModel.isRouteSessionActive, let prog = viewModel.trajectoryProgress {
            if prog.isCompleted {
                return L10n.tr("route.status.completed")
            } else if prog.isPaused {
                return L10n.tr("route.status.paused")
            } else if prog.isWaitingForStartLock {
                return prog.cumulativeTraveledMeters > 1.0
                    ? L10n.tr("route.status.waiting_relock")
                    : L10n.tr("route.status.waiting_lock")
            } else if prog.isBriefStopping {
                return L10n.tr("route.status.brief_stop")
            } else if let maxLaps = prog.targetLaps, viewModel.routeLoopMode != .once {
                return L10n.format("route.status.moving_lap_goal", prog.lapCount, maxLaps)
            } else if viewModel.routeLoopMode != .once {
                return L10n.format("route.status.moving_lap", prog.lapCount)
            } else {
                return L10n.tr("route.status.moving")
            }
        }
        if viewModel.isPlanningRoute {
            return L10n.tr("route.planning.calculating")
        }
        if viewModel.isFreehandDrawing {
            return L10n.tr("route.freehand.drawing_title")
        }
        if viewModel.isCurrentRouteFreehand {
            if viewModel.plannedRoutePoints.count >= 2 {
                if let imported = viewModel.importedRouteTitle, !imported.isEmpty {
                    return "\(imported) · \(RouteGeometry.formatDistance(viewModel.plannedRouteDistanceMeters))"
                }
                let key = viewModel.routeLoopMode == .loop
                    ? "route.freehand.ready_loop_title"
                    : "route.freehand.ready_title"
                return L10n.format(key, RouteGeometry.formatDistance(viewModel.plannedRouteDistanceMeters))
            }
            return L10n.tr("route.freehand.empty_title")
        }
        switch viewModel.routeWaypoints.count {
        case 0:
            return L10n.tr("route.planning.empty_title")
        case 1:
            return L10n.tr("route.planning.need_end_title")
        default:
            return L10n.format("route.planning.ready_title", RouteGeometry.formatDistance(viewModel.plannedRouteDistanceMeters))
        }
    }

    private var routeHeaderSubtitle: String {
        if viewModel.isRouteSessionActive, let prog = viewModel.trajectoryProgress {
            let pct = Int((prog.progress * 100).rounded())
            let speedForETA = max(prog.currentSpeedMps, viewModel.routeSpeedMps)
            if let goalDist = prog.targetTotalDistanceMeters, goalDist > 0 {
                let traveled = RouteGeometry.formatDistance(prog.cumulativeTraveledMeters)
                let target = RouteGeometry.formatDistance(goalDist)
                let rem = max(0, goalDist - prog.cumulativeTraveledMeters)
                let eta = prog.isCompleted ? L10n.tr("route.eta.done") : RouteGeometry.formatETA(seconds: rem / max(0.3, speedForETA))
                return "\(traveled) / \(target) · \(pct)% · ETA \(eta)"
            }
            let traveled = RouteGeometry.formatDistance(prog.traveledMeters)
            let total = RouteGeometry.formatDistance(prog.totalDistanceMeters)
            let remainingMeters = prog.isReversing ? prog.traveledMeters : max(0, prog.totalDistanceMeters - prog.traveledMeters)
            let eta = prog.isCompleted ? L10n.tr("route.eta.done") : RouteGeometry.formatETA(seconds: remainingMeters / max(0.3, speedForETA))
            return "\(traveled) / \(total) · \(pct)% · ETA \(eta)"
        }
        if viewModel.isFreehandDrawing {
            return L10n.tr("route.freehand.drawing_subtitle")
        }
        if viewModel.isCurrentRouteFreehand {
            if viewModel.plannedRoutePoints.count >= 2 {
                let eta = RouteGeometry.formatETA(seconds: viewModel.plannedRouteDistanceMeters / max(0.3, viewModel.routeSpeedMps))
                return L10n.format("route.freehand.ready_subtitle", viewModel.routeLoopMode.title, eta)
            }
            return L10n.tr("route.freehand.empty_subtitle")
        }
        switch viewModel.routeWaypoints.count {
        case 0:
            return L10n.tr("route.planning.empty_subtitle")
        case 1:
            return L10n.format("route.planning.start_selected", viewModel.routeWaypoints[0].name)
        default:
            let eta = RouteGeometry.formatETA(seconds: viewModel.plannedRouteDistanceMeters / max(0.3, viewModel.routeSpeedMps))
            return L10n.format("route.planning.ready_subtitle", viewModel.routeWaypoints.count, eta)
        }
    }

    private var configuredSpeedLabel: String {
        let mps = viewModel.routeSpeedMps
        let kmh = RouteGeometry.formatSpeedKmh(mps)
        if (viewModel.routePreset == .running || viewModel.routePreset == .walking),
           let pace = RouteGeometry.formatPacePerKm(mps) {
            return "\(kmh) · \(pace)"
        }
        return String(format: "%@ (%.1f m/s)", kmh, mps)
    }

    private func liveSpeedLabel(_ mps: Double) -> String {
        let kmh = RouteGeometry.formatSpeedKmh(mps)
        if (viewModel.routePreset == .running || viewModel.routePreset == .walking),
           let pace = RouteGeometry.formatPacePerKm(mps) {
            return "\(kmh) · \(pace)"
        }
        return kmh
    }

    @ViewBuilder
    private var restoreLocationStatusBanner: some View {
        if viewModel.needsRestoreLocationRefresh {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 7) {
                    Image(systemName: "arrow.triangle.2.circlepath.circle.fill").foregroundStyle(RelocTheme.amber)
                    Text(L10n.tr("map.restore.banner.stale"))
                        .font(.caption2)
                        .foregroundStyle(.primary)
                }
                Button {
                    RelocTheme.hapticMedium()
                    viewModel.launchOneTapRestoreRefresh()
                } label: {
                    Label(L10n.tr("map.restore.banner.button"), systemImage: "pip.enter")
                        .font(.caption.weight(.bold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                        .background(RelocTheme.amber, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .foregroundStyle(.white)
                }
            }
            .padding(10)
            .background(RelocTheme.amber.opacity(0.12), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        } else {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(L10n.tr("map.restore.banner.working"))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Spacer()
                Button(L10n.tr("map.restore.banner.refresh_now")) {
                    RelocTheme.hapticLight()
                    viewModel.launchOneTapRestoreRefresh()
                }
                .font(.caption2.weight(.bold))
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(RelocTheme.accent.opacity(0.14), in: Capsule())
                .foregroundStyle(RelocTheme.accent)
            }
            .padding(9)
            .background(RelocTheme.accent.opacity(0.10), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
        }
    }

    @ViewBuilder
    private var liveTriggerStatusBanner: some View {
        switch viewModel.injectionPhase {
        case .activeConfirmed:
            HStack(spacing: 8) {
                Image(systemName: "checkmark.seal.fill")
                    .foregroundStyle(RelocTheme.emerald)
                VStack(alignment: .leading, spacing: 1) {
                    Text(L10n.tr("map.live.confirmed.title"))
                        .font(.caption.weight(.bold))
                        .foregroundStyle(RelocTheme.emerald)
                    Text(L10n.tr("map.live.confirmed.subtitle"))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
            }
            .padding(10)
            .background(RelocTheme.emerald.opacity(0.12), in: RoundedRectangle(cornerRadius: 12, style: .continuous))

        case .injectingPendingLock where viewModel.needsLocationServiceRefresh,
             .waitingSubscription where viewModel.needsLocationServiceRefresh:
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 7) {
                    Image(systemName: "bolt.circle.fill").foregroundStyle(RelocTheme.amber)
                    Text(
                        viewModel.injectionPhase == .waitingSubscription
                            ? L10n.tr("map.live.waiting_sub.detail")
                            : (viewModel.isDistantFromRealLocation
                                ? L10n.tr("map.live.pending_lock.distant_detail")
                                : L10n.tr("map.live.pending_lock.detail"))
                    )
                        .font(.caption2)
                        .foregroundStyle(.primary)
                }
                if viewModel.cellularSnapshot.isCellularBearerActive {
                    HStack(alignment: .top, spacing: 6) {
                        Image(systemName: "antenna.radiowaves.left.and.right")
                            .font(.caption2)
                            .foregroundStyle(RelocTheme.amber)
                            .padding(.top, 1)
                        Text(
                            viewModel.cellularSnapshot.isWiFiAndCellularCoexisting
                                ? L10n.tr("map.live.cellular.coexisting_tip")
                                : L10n.tr("map.live.cellular.cellular_only_tip")
                        )
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    }
                }
                HStack(spacing: 8) {
                    Button {
                        RelocTheme.hapticMedium()
                        viewModel.launchOneTapLocationRefresh()
                    } label: {
                        Label(L10n.tr("map.live.refresh_button"), systemImage: "pip.enter")
                            .font(.caption.weight(.bold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                            .background(RelocTheme.amber, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            .foregroundStyle(.white)
                    }
                    Button {
                        RelocTheme.hapticLight()
                        viewModel.retryAutoLock()
                    } label: {
                        Text(L10n.tr("common.retry"))
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .background(Color.secondary.opacity(0.14), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            .foregroundStyle(.primary)
                    }
                }
            }
            .padding(10)
            .background(RelocTheme.amber.opacity(0.12), in: RoundedRectangle(cornerRadius: 12, style: .continuous))

        default:
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(
                    viewModel.injectionPhase == .connecting
                        ? L10n.tr("map.live.connecting")
                        : (viewModel.injectionPhase == .waitingSubscription
                            ? L10n.tr("map.live.waking_sub")
                            : L10n.tr("map.live.injecting"))
                )
                .font(.caption2)
                .foregroundStyle(.secondary)
                Spacer()
                if viewModel.snapshot.authenticated {
                    Button(L10n.tr("map.live.force_refresh")) {
                        RelocTheme.hapticLight()
                        viewModel.launchOneTapLocationRefresh()
                    }
                    .font(.caption2.weight(.bold))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(RelocTheme.accent.opacity(0.14), in: Capsule())
                    .foregroundStyle(RelocTheme.accent)
                }
            }
            .padding(9)
            .background(RelocTheme.accent.opacity(0.10), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
        }
    }

    // MARK: - Search Action

    private func handleMapTap(_ coord: CLLocationCoordinate2D) {
        if isSearchFocused || hasSearchDropdown {
            dismissSearchOverlay()
            return
        }
        RelocTheme.hapticLight()
        if isRouteMode {
            guard !viewModel.isRouteSessionActive else { return }
            if viewModel.routeCreationMode == .freehand {
                return
            }
            viewModel.addRouteWaypoint(fromMapCoordinate: coord)
        } else if viewModel.isJoystickSessionActive {
            return
        } else {
            viewModel.selectLocationFromMap(coord)
        }
    }

    private func handleMapFeatureTap(_ feature: MKMapFeatureAnnotation) {
        if isSearchFocused || hasSearchDropdown {
            dismissSearchOverlay()
            return
        }
        RelocTheme.hapticLight()
        if isRouteMode {
            guard !viewModel.isRouteSessionActive && viewModel.routeCreationMode != .freehand else {
                return
            }
            viewModel.addRouteWaypoint(
                fromMapCoordinate: feature.coordinate,
                name: RelocViewModel.normalizePlaceTitle(feature.title)
            )
        } else if !viewModel.isJoystickSessionActive {
            viewModel.selectMapFeature(feature)
        }
    }

    private func toggleSearchProvider() {
        RelocTheme.hapticLight()
        let nextProvider: SearchProvider = (searchProvider == .apple) ? .osm : .apple
        searchProvider = nextProvider
        let trimmed = trimmedSearchQuery
        searchStatusMessage = nil

        if nextProvider == .osm {
            searchCompleter.clear()
            activeSearch?.cancel()
            activeSearch = nil
            searchResults = []
            if !trimmed.isEmpty && parseCoordinateInput(trimmed) == nil {
                performOSMSearch(query: trimmed)
            } else {
                activeNominatimSearchTask?.cancel()
                activeNominatimSearchTask = nil
                isSearching = false
            }
        } else {
            activeNominatimSearchTask?.cancel()
            activeNominatimSearchTask = nil
            isSearching = false
            searchResults = []
            if !trimmed.isEmpty && parseCoordinateInput(trimmed) == nil {
                searchCompleter.update(query: trimmed, region: currentSearchRegion)
            }
        }
    }

    private func clearSearch() {
        searchGeneration += 1
        activeSearch?.cancel()
        activeSearch = nil
        activeNominatimSearchTask?.cancel()
        activeNominatimSearchTask = nil
        isSearching = false
        searchText = ""
        searchResults = []
        searchStatusMessage = nil
        searchCompleter.clear()
    }

    private func dismissSearchOverlay() {
        searchGeneration += 1
        isSearchFocused = false
        activeSearch?.cancel()
        activeSearch = nil
        activeNominatimSearchTask?.cancel()
        activeNominatimSearchTask = nil
        isSearching = false
        searchStatusMessage = nil
        searchResults = []
        searchCompleter.clear()
    }

    static func formattedAddress(for item: MKMapItem) -> String? {
        if let title = item.placemark.title?.trimmingCharacters(in: .whitespacesAndNewlines),
           !title.isEmpty, title != item.name {
            return title
        }
        let parts = [
            item.placemark.administrativeArea,
            item.placemark.locality,
            item.placemark.subLocality,
            item.placemark.thoroughfare,
            item.placemark.subThoroughfare
        ]
        .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
        .filter { !$0.isEmpty }
        if !parts.isEmpty {
            return parts.joined(separator: " ")
        }
        let coord = item.placemark.coordinate
        return String(format: "%.5f, %.5f", coord.latitude, coord.longitude)
    }

    private func searchErrorDescription(for error: Error?) -> String {
        if let mkError = error as? MKError {
            switch mkError.code {
            case .placemarkNotFound:
                return L10n.tr("map.search.error.not_found")
            case .loadingThrottled:
                return L10n.tr("map.search.error.throttled")
            default:
                return L10n.tr("map.search.error.network")
            }
        }
        return error != nil ? L10n.tr("map.search.error.network") : L10n.tr("map.search.error.not_found")
    }

    private func parseCoordinateInput(_ input: String) -> (lat: Double, lon: Double, alt: Double?)? {
        let normalized = L10n.normalizeNumericString(input)
            .replacingOccurrences(of: "，", with: ",")
            .replacingOccurrences(of: "،", with: ",")
        let parts = normalized.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        guard parts.count == 2 || parts.count == 3,
              let lat = Double(parts[0]), let lon = Double(parts[1]),
              lat.isFinite, lon.isFinite,
              (-90.0...90.0).contains(lat), (-180.0...180.0).contains(lon) else {
            return nil
        }
        if parts.count == 3 {
            let altToken = parts[2].trimmingCharacters(in: CharacterSet(charactersIn: "mMم "))
            guard let alt = Double(altToken), alt.isFinite, (-500.0...50_000.0).contains(alt) else {
                return nil
            }
            return (lat, lon, alt)
        }
        return (lat, lon, nil)
    }

    private func handleSearchTextChange(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        searchStatusMessage = nil
        if !searchResults.isEmpty {
            searchResults = []
        }
        guard !trimmed.isEmpty, parseCoordinateInput(trimmed) == nil else {
            searchCompleter.clear()
            activeNominatimSearchTask?.cancel()
            activeNominatimSearchTask = nil
            isSearching = false
            return
        }
        if searchProvider == .osm {
            searchCompleter.clear()
            activeSearch?.cancel()
            activeSearch = nil
            activeNominatimSearchTask?.cancel()
            activeNominatimSearchTask = nil
            isSearching = false
            return
        }
        searchCompleter.update(query: trimmed, region: currentSearchRegion)
    }

    private static func makePlaceSearchResult(from item: MKMapItem, index: Int) -> PlaceSearchResult {
        let coord = item.placemark.coordinate
        let title = item.name ?? L10n.tr("map.unknown_place")
        return PlaceSearchResult(
            id: "mk-\(index)-\(title)-\(coord.latitude)-\(coord.longitude)",
            name: title,
            address: formattedAddress(for: item),
            latitude: coord.latitude,
            longitude: coord.longitude,
            isoCountryCode: item.placemark.isoCountryCode,
            isPureWGS84: false,
            isOSMResult: false
        )
    }

    private func applyPlaceResultSelection(_ result: PlaceSearchResult) {
        RelocTheme.hapticLight()
        searchGeneration += 1
        isSearchFocused = false
        activeSearch?.cancel()
        activeSearch = nil
        activeNominatimSearchTask?.cancel()
        activeNominatimSearchTask = nil
        isSearching = false
        searchStatusMessage = nil
        searchCompleter.clear()
        let coord = result.coordinate
        if isRouteMode && !viewModel.isRouteSessionActive {
            if viewModel.routeCreationMode == .freehand {
                let wgs: CLLocationCoordinate2D
                if !result.isPureWGS84 && viewModel.gcj02CorrectionEnabled {
                    let iso = result.isoCountryCode?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
                    let isExplicitNonCN = (iso != nil && !iso!.isEmpty && iso != "CN")
                    wgs = isExplicitNonCN
                        ? coord
                        : CoordinateTransform.gcj02ToWGS84(lat: coord.latitude, lon: coord.longitude)
                } else {
                    wgs = coord
                }
                cameraTarget = viewModel.toMapCoordinate(wgs)
            } else {
                viewModel.addRouteWaypoint(
                    fromSearchCoordinate: coord,
                    isoCountryCode: result.isoCountryCode,
                    isPureWGS84: result.isPureWGS84,
                    name: result.name
                )
                if let last = viewModel.routeMapWaypointCoordinates.last {
                    cameraTarget = last
                }
            }
        } else if viewModel.isJoystickSessionActive || viewModel.isRouteSessionActive {
            let wgs: CLLocationCoordinate2D
            if !result.isPureWGS84 && viewModel.gcj02CorrectionEnabled {
                let iso = result.isoCountryCode?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
                let isExplicitNonCN = (iso != nil && !iso!.isEmpty && iso != "CN")
                wgs = isExplicitNonCN
                    ? coord
                    : CoordinateTransform.gcj02ToWGS84(lat: coord.latitude, lon: coord.longitude)
            } else {
                wgs = coord
            }
            cameraTarget = viewModel.toMapCoordinate(wgs)
        } else {
            viewModel.selectSearchResultCoordinate(
                coord,
                isoCountryCode: result.isoCountryCode,
                isPureWGS84: result.isPureWGS84,
                name: result.name,
                address: result.address
            )
            cameraTarget = viewModel.pendingMapCoordinate ?? viewModel.activeMapCoordinate
        }
        searchResults = []
        searchText = ""
    }

    private func selectSuggestion(_ suggestion: LocationSearchSuggestion) {
        switch suggestion {
        case .place(let result):
            applyPlaceResultSelection(result)
        case .completion(let completion, _):
            selectCompletion(completion)
        }
    }

    private func selectCompletion(_ completion: MKLocalSearchCompletion) {
        RelocTheme.hapticLight()
        isSearchFocused = false
        activeSearch?.cancel()
        activeNominatimSearchTask?.cancel()
        activeNominatimSearchTask = nil
        isSearching = true
        searchStatusMessage = nil
        searchResults = []
        searchCompleter.clear()

        let req = MKLocalSearch.Request(completion: completion)
        let search = MKLocalSearch(request: req)
        activeSearch = search
        let fallbackQuery = [completion.title, completion.subtitle].filter { !$0.isEmpty }.joined(separator: " ")
        search.start { response, error in
            Task { @MainActor in
                guard activeSearch === search else { return }
                activeSearch = nil
                let items = response?.mapItems ?? []
                let mapped = items.enumerated().map { Self.makePlaceSearchResult(from: $1, index: $0) }
                if let first = mapped.first, mapped.count == 1 || !completion.subtitle.isEmpty {
                    isSearching = false
                    applyPlaceResultSelection(first)
                } else if !mapped.isEmpty {
                    isSearching = false
                    searchResults = mapped
                } else {
                    runNominatimFallbackSearch(query: fallbackQuery, originalError: error)
                }
            }
        }
    }

    private func performSearch() {
        let trimmed = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        isSearchFocused = false
        searchStatusMessage = nil
        searchCompleter.clear()

        if let coord = parseCoordinateInput(trimmed) {
            if isRouteMode && !viewModel.isRouteSessionActive {
                if viewModel.routeCreationMode == .freehand {
                    cameraTarget = viewModel.toMapCoordinate(
                        CLLocationCoordinate2D(latitude: coord.lat, longitude: coord.lon)
                    )
                } else {
                    let pt = RoutePoint(
                        latitude: coord.lat,
                        longitude: coord.lon,
                        altitude: coord.alt ?? viewModel.inspectedLocation.altitude
                    )
                    viewModel.addRouteWaypointWGS(pt, name: String(format: "%.5f, %.5f", coord.lat, coord.lon))
                    if let last = viewModel.routeMapWaypointCoordinates.last {
                        cameraTarget = last
                    }
                }
            } else if viewModel.isJoystickSessionActive || viewModel.isRouteSessionActive {
                cameraTarget = viewModel.toMapCoordinate(
                    CLLocationCoordinate2D(latitude: coord.lat, longitude: coord.lon)
                )
            } else {
                let loc = TargetLocation(
                    latitude: coord.lat,
                    longitude: coord.lon,
                    altitude: coord.alt ?? viewModel.inspectedLocation.altitude
                )
                viewModel.selectWGSLocation(loc, resolveAltitude: coord.alt == nil)
                cameraTarget = viewModel.pendingMapCoordinate ?? viewModel.activeMapCoordinate
            }
            searchResults = []
            searchText = ""
            return
        }

        if searchProvider == .osm {
            performOSMSearch(query: trimmed)
            return
        }

        searchGeneration += 1
        activeSearch?.cancel()
        activeNominatimSearchTask?.cancel()
        activeNominatimSearchTask = nil
        isSearching = true
        let regionSnapshot = currentSearchRegion
        let req = MKLocalSearch.Request()
        req.naturalLanguageQuery = trimmed
        req.region = regionSnapshot
        let search = MKLocalSearch(request: req)
        activeSearch = search
        search.start { response, error in
            Task { @MainActor in
                guard activeSearch === search else { return }
                activeSearch = nil
                let items = response?.mapItems ?? []
                let mapped = items.enumerated().map { Self.makePlaceSearchResult(from: $1, index: $0) }
                if !mapped.isEmpty {
                    isSearching = false
                    searchResults = mapped
                } else {
                    runNominatimFallbackSearch(query: trimmed, originalError: error)
                }
            }
        }
    }

    private func performOSMSearch(query: String) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        isSearchFocused = false
        searchStatusMessage = nil
        searchCompleter.clear()
        activeSearch?.cancel()
        activeSearch = nil
        activeNominatimSearchTask?.cancel()
        searchGeneration += 1
        let gen = searchGeneration
        isSearching = true
        activeNominatimSearchTask = Task { @MainActor in
            defer {
                if searchGeneration == gen {
                    isSearching = false
                }
            }
            let osmResults = await NominatimSearchClient.search(query: trimmed, region: nil, limit: 8)
            guard !Task.isCancelled, searchGeneration == gen else { return }
            if !osmResults.isEmpty {
                searchResults = osmResults
            } else {
                searchResults = []
                searchStatusMessage = L10n.tr("map.search.error.not_found")
            }
        }
    }

    private func runNominatimFallbackSearch(query: String, originalError: Error?) {
        activeNominatimSearchTask?.cancel()
        searchGeneration += 1
        let gen = searchGeneration
        activeNominatimSearchTask = Task { @MainActor in
            defer {
                if searchGeneration == gen {
                    isSearching = false
                }
            }
            let osmResults = await NominatimSearchClient.search(query: query, region: nil, limit: 8)
            guard !Task.isCancelled, searchGeneration == gen else { return }
            if !osmResults.isEmpty {
                searchResults = osmResults
            } else {
                searchResults = []
                searchStatusMessage = searchErrorDescription(for: originalError)
            }
        }
    }
}

// MARK: - Live Viewport-Scoped Location Search Completer

private enum LocationSearchSuggestion: Identifiable {
    case completion(MKLocalSearchCompletion, Int)
    case place(PlaceSearchResult)

    var id: String {
        switch self {
        case .completion(let c, let idx):
            return "c-\(idx)-\(c.title)-\(c.subtitle)"
        case .place(let p):
            return p.id
        }
    }

    var isDirectMapItem: Bool {
        if case .place = self { return true }
        return false
    }

    var isOSMResult: Bool {
        if case .place(let p) = self { return p.isOSMResult }
        return false
    }

    var title: String {
        switch self {
        case .completion(let c, _): return c.title
        case .place(let p): return p.name
        }
    }

    var subtitle: String? {
        switch self {
        case .completion(let c, _):
            let trimmed = c.subtitle.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        case .place(let p):
            return p.address
        }
    }
}

@MainActor
private final class LocationSearchCompleter: NSObject, ObservableObject, MKLocalSearchCompleterDelegate {
    @Published private(set) var suggestions: [LocationSearchSuggestion] = []

    private let completer = MKLocalSearchCompleter()
    private var debounceTask: Task<Void, Never>?
    private var fallbackTask: Task<Void, Never>?
    private var fallbackSearch: MKLocalSearch?
    private var activeQuery = ""
    private var activeRegion = MKCoordinateRegion(
        center: CLLocationCoordinate2D(latitude: 37.334606, longitude: -122.009102),
        span: MKCoordinateSpan(latitudeDelta: 0.04, longitudeDelta: 0.04)
    )
    private var completerRespondedForActiveQuery = false

    override init() {
        super.init()
        completer.delegate = self
        completer.resultTypes = [.address, .pointOfInterest]
    }

    func update(query: String, region: MKCoordinateRegion) {
        debounceTask?.cancel()
        fallbackTask?.cancel()
        fallbackSearch?.cancel()
        fallbackSearch = nil

        activeQuery = query
        activeRegion = region
        completerRespondedForActiveQuery = false

        debounceTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 150_000_000)
            guard !Task.isCancelled, let self, self.activeQuery == query else { return }
            self.completer.region = region
            self.completer.queryFragment = query
            self.scheduleFallbackSearch(for: query, region: region, delayNanoseconds: 420_000_000)
        }
    }

    func clear() {
        debounceTask?.cancel()
        debounceTask = nil
        fallbackTask?.cancel()
        fallbackTask = nil
        fallbackSearch?.cancel()
        fallbackSearch = nil
        activeQuery = ""
        completerRespondedForActiveQuery = false
        if !completer.queryFragment.isEmpty {
            completer.queryFragment = ""
        }
        if !suggestions.isEmpty {
            suggestions = []
        }
    }

    private func scheduleFallbackSearch(for query: String, region: MKCoordinateRegion, delayNanoseconds: UInt64) {
        fallbackTask?.cancel()
        fallbackTask = Task { [weak self] in
            if delayNanoseconds > 0 {
                try? await Task.sleep(nanoseconds: delayNanoseconds)
            }
            guard !Task.isCancelled, let self, self.activeQuery == query else { return }
            if self.completerRespondedForActiveQuery && !self.suggestions.isEmpty {
                return
            }
            self.runFallbackLocalSearch(query: query, region: region)
        }
    }

    private func runFallbackLocalSearch(query: String, region: MKCoordinateRegion) {
        fallbackSearch?.cancel()
        let req = MKLocalSearch.Request()
        req.naturalLanguageQuery = query
        req.region = region
        let search = MKLocalSearch(request: req)
        fallbackSearch = search
        search.start { [weak self] response, _ in
            Task { @MainActor [weak self] in
                guard let self,
                      self.fallbackSearch === search,
                      self.activeQuery == query else { return }
                self.fallbackSearch = nil
                guard !(self.completerRespondedForActiveQuery && !self.suggestions.isEmpty) else { return }
                let items = response?.mapItems ?? []
                if !items.isEmpty {
                    self.suggestions = items.prefix(6).enumerated().map { idx, item in
                        let coord = item.placemark.coordinate
                        let title = item.name ?? L10n.tr("map.unknown_place")
                        return .place(PlaceSearchResult(
                            id: "mk-fb-\(idx)-\(title)-\(coord.latitude)-\(coord.longitude)",
                            name: title,
                            address: MapPickerView.formattedAddress(for: item),
                            latitude: coord.latitude,
                            longitude: coord.longitude,
                            isoCountryCode: item.placemark.isoCountryCode,
                            isPureWGS84: false,
                            isOSMResult: false
                        ))
                    }
                }
            }
        }
    }

    nonisolated func completerDidUpdateResults(_ completer: MKLocalSearchCompleter) {
        let results = completer.results
        let fragment = completer.queryFragment
        Task { @MainActor [weak self] in
            guard let self, !self.activeQuery.isEmpty, fragment == self.activeQuery else { return }
            if !results.isEmpty {
                self.completerRespondedForActiveQuery = true
                self.fallbackTask?.cancel()
                self.fallbackSearch?.cancel()
                self.fallbackSearch = nil
                self.suggestions = results.prefix(6).enumerated().map { .completion($1, $0) }
            } else {
                self.scheduleFallbackSearch(for: self.activeQuery, region: self.activeRegion, delayNanoseconds: 0)
            }
        }
    }

    nonisolated func completer(_ completer: MKLocalSearchCompleter, didFailWithError error: Error) {
        let fragment = completer.queryFragment
        Task { @MainActor [weak self] in
            guard let self, !self.activeQuery.isEmpty, fragment == self.activeQuery else { return }
            self.scheduleFallbackSearch(for: self.activeQuery, region: self.activeRegion, delayNanoseconds: 0)
        }
    }
}

// MARK: - Precision Crosshair Overlay

private struct PrecisionCrosshairOverlay: View {
    var body: some View {
        ZStack {
            Circle()
                .stroke(Color.black.opacity(0.45), lineWidth: 4.5)
                .frame(width: 36, height: 36)
            Circle()
                .stroke(Color.white.opacity(0.95), lineWidth: 2.0)
                .frame(width: 36, height: 36)
            Circle()
                .stroke(RelocTheme.accent, lineWidth: 1.5)
                .frame(width: 36, height: 36)

            ForEach(0..<4, id: \.self) { idx in
                ZStack {
                    Capsule()
                        .fill(Color.black.opacity(0.5))
                        .frame(width: 3.5, height: 11.5)
                    Capsule()
                        .fill(Color.white)
                        .frame(width: 1.8, height: 10)
                }
                .offset(y: -18)
                .rotationEffect(.degrees(Double(idx) * 90))
            }

            Circle()
                .stroke(Color.black.opacity(0.55), lineWidth: 3.0)
                .frame(width: 5, height: 5)
            Circle()
                .stroke(Color.white, lineWidth: 1.4)
                .frame(width: 5, height: 5)
        }
        .shadow(color: .black.opacity(0.28), radius: 3, y: 1)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
        .ignoresSafeArea()
        .allowsHitTesting(false)
    }
}

// MARK: - Interactive MKMapView Wrapper

private final class MKFreehandHostView: UIView {
    let mapView = MKMapView(frame: .zero)
    let freehandOverlay = FreehandDrawingOverlayView(frame: .zero)

    override init(frame: CGRect) {
        super.init(frame: frame)
        mapView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        freehandOverlay.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        addSubview(mapView)
        addSubview(freehandOverlay)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        mapView.frame = bounds
        freehandOverlay.frame = bounds
    }
}

private final class HeadingPuckAnnotationView: MKAnnotationView {
    private let rotatableContainer = UIView()
    private let pointerTipLayer = CAShapeLayer()
    private let badge = UIView()
    private let arrowIcon = UIImageView()
    private var hasAppliedInitialHeading = false

    private static let arrowSymbolConfig = UIImage.SymbolConfiguration(pointSize: 13.5, weight: .bold)

    override init(annotation: MKAnnotation?, reuseIdentifier: String?) {
        super.init(annotation: annotation, reuseIdentifier: reuseIdentifier)
        frame = CGRect(x: 0, y: 0, width: 44, height: 44)
        centerOffset = .zero
        isEnabled = false
        canShowCallout = false
        displayPriority = .required
        collisionMode = .none

        rotatableContainer.frame = bounds
        rotatableContainer.isUserInteractionEnabled = false
        addSubview(rotatableContainer)

        let tipPath = UIBezierPath()
        tipPath.move(to: CGPoint(x: 22, y: 0.5))
        tipPath.addLine(to: CGPoint(x: 16.5, y: 10.5))
        tipPath.addLine(to: CGPoint(x: 27.5, y: 10.5))
        tipPath.close()
        pointerTipLayer.path = tipPath.cgPath
        pointerTipLayer.strokeColor = UIColor.white.cgColor
        pointerTipLayer.lineWidth = 1.6
        pointerTipLayer.lineJoin = .round
        rotatableContainer.layer.addSublayer(pointerTipLayer)

        badge.frame = CGRect(x: 7, y: 7, width: 30, height: 30)
        badge.layer.cornerRadius = 15
        badge.layer.borderWidth = 2.5
        badge.layer.borderColor = UIColor.white.cgColor
        badge.layer.shadowColor = UIColor.black.cgColor
        badge.layer.shadowOpacity = 0.28
        badge.layer.shadowRadius = 5
        badge.layer.shadowOffset = CGSize(width: 0, height: 3)
        rotatableContainer.addSubview(badge)

        arrowIcon.image = UIImage(systemName: "location.north.fill", withConfiguration: Self.arrowSymbolConfig)
        arrowIcon.tintColor = .white
        arrowIcon.contentMode = .center
        arrowIcon.frame = badge.bounds
        badge.addSubview(arrowIcon)
    }

    required init?(coder aDecoder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure(headingDegrees: Double, mapHeading: CLLocationDirection, isRunning: Bool, animated: Bool) {
        let color = isRunning ? UIColor(RelocTheme.emerald) : UIColor(RelocTheme.accent)
        badge.backgroundColor = color
        pointerTipLayer.fillColor = color.cgColor

        guard headingDegrees.isFinite else { return }
        let relativeDeg = headingDegrees - (mapHeading.isFinite ? mapHeading : 0.0)
        let norm = (relativeDeg.truncatingRemainder(dividingBy: 360.0) + 360.0).truncatingRemainder(dividingBy: 360.0)
        let radians = CGFloat(norm * .pi / 180.0)
        let shouldAnimate = animated && hasAppliedInitialHeading
        hasAppliedInitialHeading = true
        if shouldAnimate {
            UIView.animate(withDuration: 0.16, delay: 0, options: [.beginFromCurrentState, .curveEaseOut, .allowUserInteraction]) {
                self.rotatableContainer.transform = CGAffineTransform(rotationAngle: radians)
            }
        } else {
            rotatableContainer.transform = CGAffineTransform(rotationAngle: radians)
        }
    }
}

private struct InteractiveMKMapView: UIViewRepresentable {
    let activeCoordinate: CLLocationCoordinate2D
    var activeHeadingDegrees: Double? = nil
    let isSessionRunning: Bool
    var activePinTitle: String = L10n.tr("map.pin.active")
    var pendingPinTitle: String = L10n.tr("map.pin.pending")
    let pendingCoordinate: CLLocationCoordinate2D?
    var routePolyline: [CLLocationCoordinate2D] = []
    var routeWaypoints: [CLLocationCoordinate2D] = []
    var showActivePin: Bool = true
    var isFreehandDrawing: Bool = false
    var freehandHeadCoordinate: CLLocationCoordinate2D? = nil
    var freehandTailCoordinate: CLLocationCoordinate2D? = nil
    var canDragRouteWaypoints: Bool = false
    let mapStyle: MapDisplayStyle
    @Binding var cameraTarget: CLLocationCoordinate2D?
    var precisionCenterTarget: Binding<CLLocationCoordinate2D?> = .constant(nil)
    let onTapCoordinate: (CLLocationCoordinate2D) -> Void
    var onSelectMapFeature: ((MKMapFeatureAnnotation) -> Void)? = nil
    var onRegionChange: ((MKCoordinateRegion) -> Void)? = nil
    var onLiveCenterChange: ((CLLocationCoordinate2D) -> Void)? = nil
    var onFinishFreehandStroke: (([CLLocationCoordinate2D]) -> Void)? = nil
    var onMoveRouteWaypoint: ((Int, CLLocationCoordinate2D) -> Void)? = nil

    func makeCoordinator() -> Coordinator {
        Coordinator(
            onTapCoordinate: onTapCoordinate,
            onSelectMapFeature: onSelectMapFeature,
            onRegionChange: onRegionChange,
            onLiveCenterChange: onLiveCenterChange,
            onFinishFreehandStroke: onFinishFreehandStroke,
            onMoveRouteWaypoint: onMoveRouteWaypoint
        )
    }

    static func dismantleUIView(_ uiView: MKFreehandHostView, coordinator: Coordinator) {
        coordinator.cancelPendingBlankTap()
    }

    func makeUIView(context: Context) -> MKFreehandHostView {
        let host = MKFreehandHostView(frame: .zero)
        let mapView = host.mapView
        mapView.delegate = context.coordinator
        mapView.showsCompass = true
        mapView.showsScale = true
        mapView.selectableMapFeatures = [.pointsOfInterest]

        let doubleTap = UITapGestureRecognizer(target: nil, action: nil)
        doubleTap.numberOfTapsRequired = 2
        doubleTap.cancelsTouchesInView = false
        doubleTap.delegate = context.coordinator
        context.coordinator.doubleTapRecognizer = doubleTap
        mapView.addGestureRecognizer(doubleTap)

        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleTap(_:)))
        tap.numberOfTapsRequired = 1
        tap.cancelsTouchesInView = false
        tap.delegate = context.coordinator
        tap.require(toFail: doubleTap)
        context.coordinator.singleTapRecognizer = tap
        mapView.addGestureRecognizer(tap)

        context.coordinator.bindFreehandOverlay(host.freehandOverlay, mapView: mapView)
        context.coordinator.updateFreehandDrawing(
            isFreehandDrawing,
            head: freehandHeadCoordinate,
            tail: freehandTailCoordinate,
            on: host
        )

        applyMapStyle(to: mapView)
        context.coordinator.isSessionRunning = isSessionRunning
        context.coordinator.activeHeadingDegrees = activeHeadingDegrees
        context.coordinator.canDragRouteWaypoints = canDragRouteWaypoints

        if showActivePin {
            let activeAnn = TaggedAnnotation(kind: .active, isDirectional: activeHeadingDegrees != nil)
            activeAnn.coordinate = activeCoordinate
            activeAnn.title = activePinTitle
            mapView.addAnnotation(activeAnn)
            context.coordinator.activeAnnotation = activeAnn
        }

        if let pending = pendingCoordinate {
            let pendingAnn = TaggedAnnotation(kind: .pending)
            pendingAnn.coordinate = pending
            pendingAnn.title = pendingPinTitle
            mapView.addAnnotation(pendingAnn)
            context.coordinator.pendingAnnotation = pendingAnn
        }

        context.coordinator.syncRoute(on: mapView, polyline: routePolyline, waypoints: routeWaypoints, isRunning: isSessionRunning)

        let region = MKCoordinateRegion(
            center: activeCoordinate,
            span: MKCoordinateSpan(latitudeDelta: 0.02, longitudeDelta: 0.02)
        )
        mapView.setRegion(region, animated: false)
        if let onRegionChange {
            DispatchQueue.main.async {
                onRegionChange(region)
            }
        }
        return host
    }

    func updateUIView(_ uiView: MKFreehandHostView, context: Context) {
        let mapView = uiView.mapView
        context.coordinator.onTapCoordinate = onTapCoordinate
        context.coordinator.onSelectMapFeature = onSelectMapFeature
        context.coordinator.onRegionChange = onRegionChange
        context.coordinator.onLiveCenterChange = onLiveCenterChange
        context.coordinator.onFinishFreehandStroke = onFinishFreehandStroke
        context.coordinator.onMoveRouteWaypoint = onMoveRouteWaypoint
        context.coordinator.isSessionRunning = isSessionRunning
        context.coordinator.activeHeadingDegrees = activeHeadingDegrees
        let dragChanged = context.coordinator.canDragRouteWaypoints != canDragRouteWaypoints
        context.coordinator.canDragRouteWaypoints = canDragRouteWaypoints
        if dragChanged {
            for ann in context.coordinator.routeWaypointAnnotations {
                mapView.view(for: ann)?.isDraggable = canDragRouteWaypoints
            }
        }
        context.coordinator.updateFreehandDrawing(
            isFreehandDrawing,
            head: freehandHeadCoordinate,
            tail: freehandTailCoordinate,
            on: uiView
        )

        applyMapStyle(to: mapView)

        if showActivePin {
            let wantDirectional = (activeHeadingDegrees != nil)
            if let existing = context.coordinator.activeAnnotation, existing.isDirectional != wantDirectional {
                mapView.removeAnnotation(existing)
                context.coordinator.activeAnnotation = nil
            }
            if let activeAnn = context.coordinator.activeAnnotation {
                if activeAnn.title != activePinTitle {
                    activeAnn.title = activePinTitle
                }
                if abs(activeAnn.coordinate.latitude - activeCoordinate.latitude) > 1e-9 ||
                   abs(activeAnn.coordinate.longitude - activeCoordinate.longitude) > 1e-9 {
                    activeAnn.coordinate = activeCoordinate
                }
                if let heading = activeHeadingDegrees,
                   let puckView = mapView.view(for: activeAnn) as? HeadingPuckAnnotationView {
                    puckView.configure(
                        headingDegrees: heading,
                        mapHeading: mapView.camera.heading,
                        isRunning: isSessionRunning,
                        animated: true
                    )
                } else if let markerView = mapView.view(for: activeAnn) as? MKMarkerAnnotationView {
                    markerView.markerTintColor = isSessionRunning ? UIColor(RelocTheme.emerald) : UIColor(RelocTheme.accent)
                    markerView.glyphImage = UIImage(systemName: isSessionRunning ? "location.fill" : "mappin")
                }
            } else {
                let activeAnn = TaggedAnnotation(kind: .active, isDirectional: wantDirectional)
                activeAnn.coordinate = activeCoordinate
                activeAnn.title = activePinTitle
                mapView.addAnnotation(activeAnn)
                context.coordinator.activeAnnotation = activeAnn
            }
        } else if let activeAnn = context.coordinator.activeAnnotation {
            mapView.removeAnnotation(activeAnn)
            context.coordinator.activeAnnotation = nil
        }

        if let pending = pendingCoordinate {
            if let existing = context.coordinator.pendingAnnotation {
                if existing.title != pendingPinTitle {
                    existing.title = pendingPinTitle
                }
                if abs(existing.coordinate.latitude - pending.latitude) > 1e-9 ||
                   abs(existing.coordinate.longitude - pending.longitude) > 1e-9 {
                    existing.coordinate = pending
                }
            } else {
                let ann = TaggedAnnotation(kind: .pending)
                ann.coordinate = pending
                ann.title = pendingPinTitle
                mapView.addAnnotation(ann)
                context.coordinator.pendingAnnotation = ann
            }
        } else if let existing = context.coordinator.pendingAnnotation {
            mapView.removeAnnotation(existing)
            context.coordinator.pendingAnnotation = nil
        }

        context.coordinator.syncRoute(on: mapView, polyline: routePolyline, waypoints: routeWaypoints, isRunning: isSessionRunning)

        if let nudge = precisionCenterTarget.wrappedValue {
            mapView.setCenter(nudge, animated: true)
            let binding = precisionCenterTarget
            DispatchQueue.main.async {
                binding.wrappedValue = nil
            }
        }

        if let target = cameraTarget {
            let region = MKCoordinateRegion(
                center: target,
                span: mapView.region.span.latitudeDelta > 0.25
                    ? MKCoordinateSpan(latitudeDelta: 0.02, longitudeDelta: 0.02)
                    : mapView.region.span
            )
            mapView.setRegion(region, animated: true)
            DispatchQueue.main.async {
                cameraTarget = nil
            }
        }
    }

    private func applyMapStyle(to mapView: MKMapView) {
        let targetType: MKMapType
        switch mapStyle {
        case .standard: targetType = .standard
        case .satellite: targetType = .satellite
        case .hybrid: targetType = .hybrid
        }
        if mapView.mapType != targetType {
            mapView.mapType = targetType
        }
    }

    final class TaggedAnnotation: MKPointAnnotation {
        enum Kind { case active, pending }
        let kind: Kind
        let isDirectional: Bool
        init(kind: Kind, isDirectional: Bool = false) {
            self.kind = kind
            self.isDirectional = isDirectional
            super.init()
        }
    }

    final class RoutePinAnnotation: MKPointAnnotation {
        enum Role {
            case start
            case via(Int)
            case end
        }
        let role: Role
        let index: Int
        init(role: Role, index: Int) {
            self.role = role
            self.index = index
            super.init()
        }
    }

    final class Coordinator: NSObject, MKMapViewDelegate, UIGestureRecognizerDelegate {
        var onTapCoordinate: (CLLocationCoordinate2D) -> Void
        var onSelectMapFeature: ((MKMapFeatureAnnotation) -> Void)?
        var onRegionChange: ((MKCoordinateRegion) -> Void)?
        var onLiveCenterChange: ((CLLocationCoordinate2D) -> Void)?
        var onFinishFreehandStroke: (([CLLocationCoordinate2D]) -> Void)?
        var onMoveRouteWaypoint: ((Int, CLLocationCoordinate2D) -> Void)?
        weak var doubleTapRecognizer: UITapGestureRecognizer?
        weak var singleTapRecognizer: UITapGestureRecognizer?
        weak var freehandOverlayView: FreehandDrawingOverlayView?
        var isSessionRunning = false
        var activeHeadingDegrees: Double?
        var canDragRouteWaypoints = false
        var activeAnnotation: TaggedAnnotation?
        var pendingAnnotation: TaggedAnnotation?
        var routeOverlay: MKPolyline?
        var routeWaypointAnnotations: [RoutePinAnnotation] = []
        var lastPolylineSignature = ""
        var lastWaypointsSignature = ""
        var lastRunningColorState = false

        private var pendingBlankTapWork: DispatchWorkItem?
        private var lastFeatureSelectUptime: TimeInterval = -100
        private var lastReportedLiveCenter: CLLocationCoordinate2D?

        private var twoFingerStartRect: MKMapRect?
        private var twoFingerAnchorPoint: MKMapPoint?
        private var twoFingerPanActive = false
        private var twoFingerPinchActive = false
        private var twoFingerScale: Double = 1.0
        private var twoFingerMidPoint: CGPoint = .zero
        private weak var activeTwoFingerPinchGesture: UIPinchGestureRecognizer?

        init(
            onTapCoordinate: @escaping (CLLocationCoordinate2D) -> Void,
            onSelectMapFeature: ((MKMapFeatureAnnotation) -> Void)?,
            onRegionChange: ((MKCoordinateRegion) -> Void)?,
            onLiveCenterChange: ((CLLocationCoordinate2D) -> Void)?,
            onFinishFreehandStroke: (([CLLocationCoordinate2D]) -> Void)?,
            onMoveRouteWaypoint: ((Int, CLLocationCoordinate2D) -> Void)?
        ) {
            self.onTapCoordinate = onTapCoordinate
            self.onSelectMapFeature = onSelectMapFeature
            self.onRegionChange = onRegionChange
            self.onLiveCenterChange = onLiveCenterChange
            self.onFinishFreehandStroke = onFinishFreehandStroke
            self.onMoveRouteWaypoint = onMoveRouteWaypoint
        }

        func cancelPendingBlankTap() {
            pendingBlankTapWork?.cancel()
            pendingBlankTapWork = nil
        }

        private func resetTwoFingerAnchor(on mapView: MKMapView, midPoint: CGPoint) {
            twoFingerStartRect = mapView.visibleMapRect
            twoFingerAnchorPoint = MKMapPoint(mapView.convert(midPoint, toCoordinateFrom: mapView))
            twoFingerMidPoint = midPoint
            twoFingerScale = 1.0
            activeTwoFingerPinchGesture?.scale = 1.0
        }

        private func applyTwoFingerCameraTransform(on mapView: MKMapView) {
            guard let startRect = twoFingerStartRect,
                  let anchor = twoFingerAnchorPoint,
                  mapView.bounds.width > 1,
                  mapView.bounds.height > 1 else { return }

            let worldW = MKMapSize.world.width
            let worldH = MKMapSize.world.height
            let aspect = startRect.size.height / max(1.0, startRect.size.width)
            let targetW = min(worldW * 0.9, max(400.0, startRect.size.width / max(0.05, twoFingerScale)))
            let targetH = min(worldH * 0.9, max(400.0, targetW * aspect))

            let normX = Double(twoFingerMidPoint.x / mapView.bounds.width)
            let normY = Double(twoFingerMidPoint.y / mapView.bounds.height)
            var originX = anchor.x - normX * targetW
            if originX < 0 { originX += worldW }
            if originX >= worldW { originX = originX.truncatingRemainder(dividingBy: worldW) }
            let rawOriginY = anchor.y - normY * targetH
            let originY = min(max(0.0, rawOriginY), max(0.0, worldH - targetH))

            mapView.setVisibleMapRect(
                MKMapRect(x: originX, y: originY, width: targetW, height: targetH),
                animated: false
            )
        }

        func bindFreehandOverlay(_ overlay: FreehandDrawingOverlayView, mapView: MKMapView) {
            freehandOverlayView = overlay
            overlay.convertPointToCoordinate = { [weak mapView] pt in
                guard let mapView else { return kCLLocationCoordinate2DInvalid }
                return mapView.convert(pt, toCoordinateFrom: mapView)
            }
            overlay.convertCoordinateToPoint = { [weak mapView, weak overlay] coord in
                guard let mapView, let overlay else { return CGPoint(x: CGFloat.nan, y: CGFloat.nan) }
                return mapView.convert(coord, toPointTo: overlay)
            }
            overlay.onFinishStroke = { [weak self] coords in
                self?.onFinishFreehandStroke?(coords)
            }
            overlay.onTwoFingerPan = { [weak self, weak mapView] gesture in
                guard let self, let mapView, mapView.bounds.width > 1, mapView.bounds.height > 1 else { return }
                let mid = gesture.location(in: mapView)
                switch gesture.state {
                case .began:
                    let wasIdle = !self.twoFingerPanActive && !self.twoFingerPinchActive
                    self.twoFingerPanActive = true
                    if wasIdle {
                        self.resetTwoFingerAnchor(on: mapView, midPoint: mid)
                    }
                case .changed:
                    guard gesture.numberOfTouches >= 2 else { return }
                    if self.twoFingerStartRect == nil {
                        self.resetTwoFingerAnchor(on: mapView, midPoint: mid)
                    }
                    self.twoFingerMidPoint = mid
                    self.applyTwoFingerCameraTransform(on: mapView)
                case .ended, .cancelled, .failed:
                    self.twoFingerPanActive = false
                    if !self.twoFingerPinchActive {
                        self.twoFingerStartRect = nil
                        self.twoFingerAnchorPoint = nil
                        self.twoFingerScale = 1.0
                    } else {
                        self.resetTwoFingerAnchor(on: mapView, midPoint: mid)
                    }
                default:
                    break
                }
            }
            overlay.onTwoFingerPinch = { [weak self, weak mapView] gesture in
                guard let self, let mapView, mapView.bounds.width > 1, mapView.bounds.height > 1 else { return }
                self.activeTwoFingerPinchGesture = gesture
                let mid = gesture.location(in: mapView)
                switch gesture.state {
                case .began:
                    let wasIdle = !self.twoFingerPanActive && !self.twoFingerPinchActive
                    self.twoFingerPinchActive = true
                    if wasIdle {
                        self.resetTwoFingerAnchor(on: mapView, midPoint: mid)
                    }
                    self.twoFingerScale = max(0.05, Double(gesture.scale))
                case .changed:
                    guard gesture.numberOfTouches >= 2, gesture.scale > 0.05 else { return }
                    if self.twoFingerStartRect == nil {
                        self.resetTwoFingerAnchor(on: mapView, midPoint: mid)
                    }
                    self.twoFingerScale = Double(gesture.scale)
                    self.twoFingerMidPoint = mid
                    self.applyTwoFingerCameraTransform(on: mapView)
                case .ended, .cancelled, .failed:
                    self.twoFingerPinchActive = false
                    if !self.twoFingerPanActive {
                        self.twoFingerStartRect = nil
                        self.twoFingerAnchorPoint = nil
                        self.twoFingerScale = 1.0
                    } else {
                        self.resetTwoFingerAnchor(on: mapView, midPoint: mid)
                    }
                default:
                    break
                }
            }
        }

        func updateFreehandDrawing(
            _ enabled: Bool,
            head: CLLocationCoordinate2D?,
            tail: CLLocationCoordinate2D?,
            on host: MKFreehandHostView
        ) {
            let mapView = host.mapView
            host.freehandOverlay.isDrawingEnabled = enabled
            host.freehandOverlay.setContinuationEndpoints(head: head, tail: tail)
            if mapView.isScrollEnabled == enabled {
                mapView.isScrollEnabled = !enabled
            }
            if mapView.isZoomEnabled == enabled {
                mapView.isZoomEnabled = !enabled
            }
            if mapView.isRotateEnabled == enabled {
                mapView.isRotateEnabled = !enabled
            }
            if mapView.isPitchEnabled == enabled {
                mapView.isPitchEnabled = !enabled
            }
            singleTapRecognizer?.isEnabled = !enabled
            doubleTapRecognizer?.isEnabled = !enabled
            if enabled {
                cancelPendingBlankTap()
            }
        }

        private static func polylineSignature(for polyline: [CLLocationCoordinate2D]) -> String {
            guard !polyline.isEmpty else { return "" }
            var hash: UInt64 = 14695981039346656037
            let strideStep = max(1, polyline.count / 32)
            var idx = 0
            while idx < polyline.count {
                let c = polyline[idx]
                let latBits = Int64((c.latitude * 1e5).rounded())
                let lonBits = Int64((c.longitude * 1e5).rounded())
                hash = (hash ^ UInt64(bitPattern: latBits)) &* 1099511628211
                hash = (hash ^ UInt64(bitPattern: lonBits)) &* 1099511628211
                idx += strideStep
            }
            if let last = polyline.last {
                let latBits = Int64((last.latitude * 1e5).rounded())
                let lonBits = Int64((last.longitude * 1e5).rounded())
                hash = (hash ^ UInt64(bitPattern: latBits)) &* 1099511628211
                hash = (hash ^ UInt64(bitPattern: lonBits)) &* 1099511628211
            }
            return "\(polyline.count):\(hash)"
        }

        func syncRoute(
            on mapView: MKMapView,
            polyline: [CLLocationCoordinate2D],
            waypoints: [CLLocationCoordinate2D],
            isRunning: Bool
        ) {
            let polySig = Self.polylineSignature(for: polyline)
            if polySig != lastPolylineSignature || lastRunningColorState != isRunning {
                lastPolylineSignature = polySig
                lastRunningColorState = isRunning
                if let existing = routeOverlay {
                    mapView.removeOverlay(existing)
                    routeOverlay = nil
                }
                if polyline.count >= 2 {
                    let overlay = MKPolyline(coordinates: polyline, count: polyline.count)
                    mapView.addOverlay(overlay, level: .aboveRoads)
                    routeOverlay = overlay
                }
            }

            let wpSig = waypoints.map { String(format: "%.5f,%.5f", $0.latitude, $0.longitude) }.joined(separator: ";")
            if wpSig != lastWaypointsSignature {
                lastWaypointsSignature = wpSig
                if !routeWaypointAnnotations.isEmpty {
                    mapView.removeAnnotations(routeWaypointAnnotations)
                    routeWaypointAnnotations.removeAll()
                }
                for (idx, coord) in waypoints.enumerated() {
                    let role: RoutePinAnnotation.Role
                    let title: String
                    if idx == 0 {
                        role = .start
                        title = L10n.tr("route.pin.start")
                    } else if idx == waypoints.count - 1 {
                        role = .end
                        title = L10n.tr("route.pin.end")
                    } else {
                        role = .via(idx)
                        title = L10n.format("route.pin.via", idx)
                    }
                    let ann = RoutePinAnnotation(role: role, index: idx)
                    ann.coordinate = coord
                    ann.title = title
                    routeWaypointAnnotations.append(ann)
                }
                if !routeWaypointAnnotations.isEmpty {
                    mapView.addAnnotations(routeWaypointAnnotations)
                }
            }
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            if gestureRecognizer === singleTapRecognizer {
                var currentView = touch.view
                while let v = currentView {
                    if let annView = v as? MKAnnotationView,
                       annView.annotation is RoutePinAnnotation,
                       canDragRouteWaypoints {
                        return false
                    }
                    currentView = v.superview
                }
            }
            return true
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            // Allow MKMapView's native double-tap zoom and internal vector POI tap recognizer
            // to fire alongside our recognizers.
            if gestureRecognizer === doubleTapRecognizer || otherGestureRecognizer === doubleTapRecognizer {
                return true
            }
            if gestureRecognizer === singleTapRecognizer,
               let otherTap = otherGestureRecognizer as? UITapGestureRecognizer,
               otherTap.numberOfTapsRequired == 1 {
                return true
            }
            return false
        }

        @objc func handleTap(_ gesture: UITapGestureRecognizer) {
            guard let mapView = gesture.view as? MKMapView else { return }
            cancelPendingBlankTap()
            if ProcessInfo.processInfo.systemUptime - lastFeatureSelectUptime < 0.35 {
                return
            }
            let point = gesture.location(in: mapView)
            let coord = mapView.convert(point, toCoordinateFrom: mapView)
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.pendingBlankTapWork = nil
                guard ProcessInfo.processInfo.systemUptime - self.lastFeatureSelectUptime >= 0.25 else {
                    return
                }
                self.onTapCoordinate(coord)
            }
            pendingBlankTapWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.23, execute: work)
        }

        func mapView(_ mapView: MKMapView, didSelect annotation: MKAnnotation) {
            if let feature = annotation as? MKMapFeatureAnnotation {
                cancelPendingBlankTap()
                lastFeatureSelectUptime = ProcessInfo.processInfo.systemUptime
                mapView.deselectAnnotation(annotation, animated: false)
                onSelectMapFeature?(feature)
            } else if annotation is TaggedAnnotation {
                mapView.deselectAnnotation(annotation, animated: false)
            }
        }

        func mapViewDidChangeVisibleRegion(_ mapView: MKMapView) {
            if let overlay = freehandOverlayView, overlay.isDrawingEnabled {
                overlay.refreshAnchorOverlay()
            }
            if let onLiveCenterChange {
                let center = mapView.centerCoordinate
                let changed: Bool
                if let last = lastReportedLiveCenter {
                    changed = abs(last.latitude - center.latitude) > 1e-7
                        || abs(last.longitude - center.longitude) > 1e-7
                } else {
                    changed = true
                }
                if changed {
                    lastReportedLiveCenter = center
                    DispatchQueue.main.async {
                        onLiveCenterChange(center)
                    }
                }
            } else {
                lastReportedLiveCenter = nil
            }
            guard let heading = activeHeadingDegrees,
                  let activeAnn = activeAnnotation,
                  let puckView = mapView.view(for: activeAnn) as? HeadingPuckAnnotationView else {
                return
            }
            puckView.configure(
                headingDegrees: heading,
                mapHeading: mapView.camera.heading,
                isRunning: isSessionRunning,
                animated: false
            )
        }

        func mapView(_ mapView: MKMapView, regionDidChangeAnimated animated: Bool) {
            let region = mapView.region
            DispatchQueue.main.async { [weak self] in
                self?.onRegionChange?(region)
            }
        }

        func mapView(_ mapView: MKMapView, rendererFor overlay: MKOverlay) -> MKOverlayRenderer {
            if let polyline = overlay as? MKPolyline {
                let renderer = MKPolylineRenderer(polyline: polyline)
                renderer.strokeColor = isSessionRunning ? UIColor(RelocTheme.emerald) : UIColor(RelocTheme.accent)
                renderer.lineWidth = 5.5
                renderer.lineCap = .round
                renderer.lineJoin = .round
                return renderer
            }
            return MKOverlayRenderer(overlay: overlay)
        }

        func mapView(_ mapView: MKMapView, viewFor annotation: MKAnnotation) -> MKAnnotationView? {
            if let routePin = annotation as? RoutePinAnnotation {
                let id = "reloc.route.pin"
                let view = (mapView.dequeueReusableAnnotationView(withIdentifier: id) as? MKMarkerAnnotationView)
                    ?? MKMarkerAnnotationView(annotation: annotation, reuseIdentifier: id)
                view.annotation = annotation
                view.displayPriority = .required
                view.isEnabled = true
                view.isDraggable = canDragRouteWaypoints
                switch routePin.role {
                case .start:
                    view.markerTintColor = UIColor(RelocTheme.emerald)
                    view.glyphText = nil
                    view.glyphImage = UIImage(systemName: "flag.fill")
                case .end:
                    view.markerTintColor = UIColor(RelocTheme.crimson)
                    view.glyphText = nil
                    view.glyphImage = UIImage(systemName: "flag.checkered")
                case .via(let number):
                    view.markerTintColor = UIColor(RelocTheme.accent)
                    view.glyphImage = nil
                    view.glyphText = "\(number)"
                }
                return view
            }
            guard let tagged = annotation as? TaggedAnnotation else { return nil }
            if tagged.kind == .active && tagged.isDirectional {
                let id = "reloc.active.heading"
                let view = (mapView.dequeueReusableAnnotationView(withIdentifier: id) as? HeadingPuckAnnotationView)
                    ?? HeadingPuckAnnotationView(annotation: annotation, reuseIdentifier: id)
                view.annotation = annotation
                view.isEnabled = false
                view.canShowCallout = false
                view.configure(
                    headingDegrees: activeHeadingDegrees ?? 0.0,
                    mapHeading: mapView.camera.heading,
                    isRunning: isSessionRunning,
                    animated: false
                )
                return view
            }
            let id = tagged.kind == .active ? "reloc.active" : "reloc.pending"
            let view = (mapView.dequeueReusableAnnotationView(withIdentifier: id) as? MKMarkerAnnotationView)
                ?? MKMarkerAnnotationView(annotation: annotation, reuseIdentifier: id)
            view.annotation = annotation
            view.displayPriority = .required
            view.isEnabled = false
            view.canShowCallout = false
            if tagged.kind == .active {
                view.markerTintColor = isSessionRunning ? UIColor(RelocTheme.emerald) : UIColor(RelocTheme.accent)
                view.glyphImage = UIImage(systemName: isSessionRunning ? "location.fill" : "mappin")
            } else {
                view.markerTintColor = UIColor(RelocTheme.amber)
                view.glyphImage = UIImage(systemName: "mappin")
            }
            return view
        }

        func mapView(
            _ mapView: MKMapView,
            annotationView view: MKAnnotationView,
            didChange newState: MKAnnotationView.DragState,
            fromOldState oldState: MKAnnotationView.DragState
        ) {
            guard let routePin = view.annotation as? RoutePinAnnotation else { return }
            if newState == .ending {
                view.setDragState(.none, animated: true)
                onMoveRouteWaypoint?(routePin.index, routePin.coordinate)
            } else if newState == .canceling {
                view.setDragState(.none, animated: true)
            }
        }
    }
}

// MARK: - Route Goal Sheet (Target Distance / Target Laps / Brief Stops)

private struct RouteGoalSheet: View {
    @ObservedObject var viewModel: RelocViewModel
    @Environment(\.dismiss) private var dismiss

    private let distancePresets: [Double] = [1.0, 2.0, 3.0, 5.0, 10.0]
    private let lapPresets: [Int] = [2, 3, 5, 8, 10]

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker(L10n.tr("route.goal.mode.label"), selection: $viewModel.routeStopGoalKind) {
                        ForEach(RouteStopGoalKind.allCases) { kind in
                            Text(kind.title).tag(kind)
                        }
                    }
                    .pickerStyle(.segmented)
                } header: {
                    Text(L10n.tr("route.goal.section.header"))
                } footer: {
                    Text(L10n.tr("route.goal.section.footer"))
                }

                if viewModel.routeStopGoalKind == .distance {
                    Section(L10n.tr("route.goal.distance.header")) {
                        Stepper(
                            value: $viewModel.routeTargetDistanceKm,
                            in: 0.2...100.0,
                            step: 0.2
                        ) {
                            Text(L10n.format("route.goal.distance.value", viewModel.routeTargetDistanceKm))
                                .monospacedDigit()
                                .font(.headline)
                        }
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 8) {
                                ForEach(distancePresets, id: \.self) { km in
                                    let selected = abs(viewModel.routeTargetDistanceKm - km) < 0.05
                                    Button {
                                        RelocTheme.hapticLight()
                                        viewModel.routeTargetDistanceKm = km
                                    } label: {
                                        Text(String(format: "%.0f km", km))
                                            .font(.caption.monospacedDigit().weight(.semibold))
                                            .padding(.horizontal, 12)
                                            .padding(.vertical, 6)
                                            .background(selected ? RelocTheme.accent : Color.secondary.opacity(0.14), in: Capsule())
                                            .foregroundStyle(selected ? .white : .primary)
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                            .padding(.vertical, 2)
                        }
                    }
                } else if viewModel.routeStopGoalKind == .laps {
                    Section {
                        Stepper(value: $viewModel.routeTargetLaps, in: 1...100, step: 1) {
                            Text(L10n.format("route.goal.laps.value", viewModel.routeTargetLaps))
                                .monospacedDigit()
                                .font(.headline)
                        }
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 8) {
                                ForEach(lapPresets, id: \.self) { laps in
                                    let selected = viewModel.routeTargetLaps == laps
                                    Button {
                                        RelocTheme.hapticLight()
                                        viewModel.routeTargetLaps = laps
                                    } label: {
                                        Text(L10n.format("route.goal.laps.short", laps))
                                            .font(.caption.monospacedDigit().weight(.semibold))
                                            .padding(.horizontal, 12)
                                            .padding(.vertical, 6)
                                            .background(selected ? RelocTheme.accent : Color.secondary.opacity(0.14), in: Capsule())
                                            .foregroundStyle(selected ? .white : .primary)
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                            .padding(.vertical, 2)
                        }
                    } header: {
                        Text(L10n.tr("route.goal.laps.header"))
                    } footer: {
                        if viewModel.routeLoopMode == .once {
                            Text(L10n.tr("route.goal.laps.once_hint"))
                                .foregroundStyle(RelocTheme.amber)
                        }
                    }
                }

                Section {
                    Toggle(isOn: $viewModel.routeBriefStopsEnabled) {
                        Label {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(L10n.tr("route.brief_stops.title"))
                                Text(L10n.tr("route.brief_stops.subtitle"))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        } icon: {
                            SettingsIconBadge(systemName: "pause.circle.fill", color: RelocTheme.amber)
                        }
                    }
                }
            }
            .navigationTitle(L10n.tr("route.goal.title"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(L10n.tr("common.ok")) { dismiss() }
                }
            }
        }
    }
}

// MARK: - Free Pace & Speed Editor Sheet

private struct RoutePaceSheet: View {
    @ObservedObject var viewModel: RelocViewModel
    @Environment(\.dismiss) private var dismiss

    @State private var paceMinutes: Int = 5
    @State private var paceSeconds: Int = 30
    @State private var kmhText: String = ""
    @State private var isSyncingFields = false

    private var usesPace: Bool {
        viewModel.routePreset.usesPaceControl
    }

    private var totalPaceSeconds: Int {
        max(60, min(1800, paceMinutes * 60 + paceSeconds))
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    VStack(spacing: 6) {
                        if usesPace {
                            Text(RouteGeometry.formatPaceSeconds(totalPaceSeconds))
                                .font(.system(size: 32, weight: .bold, design: .rounded).monospacedDigit())
                                .foregroundStyle(RelocTheme.accent)
                            Text(RouteGeometry.formatSpeedKmh(viewModel.routeSpeedMps))
                                .font(.subheadline.monospacedDigit())
                                .foregroundStyle(.secondary)
                        } else {
                            Text(RouteGeometry.formatSpeedKmh(viewModel.routeSpeedMps))
                                .font(.system(size: 32, weight: .bold, design: .rounded).monospacedDigit())
                                .foregroundStyle(RelocTheme.accent)
                            Text(String(format: "%.1f m/s", viewModel.routeSpeedMps))
                                .font(.subheadline.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        if viewModel.plannedRouteDistanceMeters >= 10.0 {
                            let eta = RouteGeometry.formatETA(
                                seconds: viewModel.plannedRouteDistanceMeters / max(0.3, viewModel.routeSpeedMps)
                            )
                            Text("\(RouteGeometry.formatDistance(viewModel.plannedRouteDistanceMeters)) · \(eta)")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)
                }

                if usesPace {
                    Section(L10n.tr("route.pace.custom_header")) {
                        HStack(spacing: 12) {
                            Stepper(value: $paceMinutes, in: 1...30) {
                                HStack {
                                    Text(L10n.tr("route.pace.minutes"))
                                        .foregroundStyle(.secondary)
                                    Spacer()
                                    Text("\(paceMinutes)'")
                                        .font(.headline.monospacedDigit())
                                }
                            }
                        }

                        HStack(spacing: 12) {
                            Stepper(value: $paceSeconds, in: 0...59) {
                                HStack {
                                    Text(L10n.tr("route.pace.seconds"))
                                        .foregroundStyle(.secondary)
                                    Spacer()
                                    Text(String(format: "%02d\"", paceSeconds))
                                        .font(.headline.monospacedDigit())
                                }
                            }
                        }

                        HStack(spacing: 8) {
                            paceNudgeChip(label: "+10s", deltaSeconds: 10)
                            paceNudgeChip(label: "+5s", deltaSeconds: 5)
                            paceNudgeChip(label: "-5s", deltaSeconds: -5)
                            paceNudgeChip(label: "-10s", deltaSeconds: -10)
                        }
                        .padding(.vertical, 2)
                    }

                    Section(L10n.tr("route.pace.presets_header")) {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 78), spacing: 8)], spacing: 8) {
                            ForEach(viewModel.routePreset.quickPacePresetsSeconds, id: \.self) { sec in
                                let selected = abs(totalPaceSeconds - sec) <= 1
                                Button {
                                    RelocTheme.hapticLight()
                                    applyPaceSeconds(sec)
                                } label: {
                                    Text(RouteGeometry.formatPaceSeconds(sec))
                                        .font(.caption.monospacedDigit().weight(.semibold))
                                        .frame(maxWidth: .infinity)
                                        .padding(.vertical, 7)
                                        .background(selected ? RelocTheme.accent : Color.secondary.opacity(0.13), in: Capsule())
                                        .foregroundStyle(selected ? .white : .primary)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.vertical, 4)
                    }
                }

                Section(L10n.tr("route.pace.kmh_header")) {
                    HStack(spacing: 10) {
                        TextField("km/h", text: $kmhText)
                            .keyboardType(.decimalPad)
                            .font(.body.monospacedDigit())
                            .onSubmit { applyKmhInput() }
                        Text("km/h")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        Button(L10n.tr("common.apply")) {
                            RelocTheme.hapticLight()
                            applyKmhInput()
                        }
                        .font(.caption.weight(.bold))
                        .padding(.horizontal, 11)
                        .padding(.vertical, 6)
                        .background(RelocTheme.accent, in: Capsule())
                        .foregroundStyle(.white)
                        .buttonStyle(.plain)
                    }

                    if !usesPace {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 74), spacing: 8)], spacing: 8) {
                            ForEach(viewModel.routePreset.quickSpeedPresetsKmh, id: \.self) { kmh in
                                let selected = abs(viewModel.routeSpeedMps * 3.6 - kmh) < 0.6
                                Button {
                                    RelocTheme.hapticLight()
                                    applySpeedKmh(kmh)
                                } label: {
                                    Text(String(format: "%.0f km/h", kmh))
                                        .font(.caption.monospacedDigit().weight(.semibold))
                                        .frame(maxWidth: .infinity)
                                        .padding(.vertical, 7)
                                        .background(selected ? RelocTheme.accent : Color.secondary.opacity(0.13), in: Capsule())
                                        .foregroundStyle(selected ? .white : .primary)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.vertical, 4)
                    }
                }
            }
            .navigationTitle(usesPace ? L10n.tr("route.pace.sheet_title") : L10n.tr("route.speed.sheet_title"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(L10n.tr("common.ok")) {
                        applyKmhInputIfEdited()
                        dismiss()
                    }
                }
            }
            .onAppear {
                syncFromViewModel()
            }
            .relocOnChange(of: paceMinutes) { _ in
                guard !isSyncingFields else { return }
                commitPaceFields()
            }
            .relocOnChange(of: paceSeconds) { _ in
                guard !isSyncingFields else { return }
                commitPaceFields()
            }
        }
    }

    private func paceNudgeChip(label: String, deltaSeconds: Int) -> some View {
        Button {
            RelocTheme.hapticLight()
            applyPaceSeconds(totalPaceSeconds + deltaSeconds)
        } label: {
            Text(label)
                .font(.caption.monospacedDigit().weight(.semibold))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
                .background(Color.secondary.opacity(0.13), in: Capsule())
                .foregroundStyle(.primary)
        }
        .buttonStyle(.plain)
    }

    private func syncFromViewModel() {
        isSyncingFields = true
        let sec = max(60, min(1800, Int((1000.0 / max(0.3, viewModel.routeSpeedMps)).rounded())))
        paceMinutes = sec / 60
        paceSeconds = sec % 60
        kmhText = String(format: "%.1f", viewModel.routeSpeedMps * 3.6)
        isSyncingFields = false
    }

    private func commitPaceFields() {
        let clamped = max(60, min(1800, paceMinutes * 60 + paceSeconds))
        let mps = min(50.0, max(0.3, 1000.0 / Double(clamped)))
        viewModel.routeSpeedMps = mps
        isSyncingFields = true
        kmhText = String(format: "%.1f", mps * 3.6)
        isSyncingFields = false
    }

    private func applyPaceSeconds(_ sec: Int) {
        let clamped = max(60, min(1800, sec))
        isSyncingFields = true
        paceMinutes = clamped / 60
        paceSeconds = clamped % 60
        let mps = min(50.0, max(0.3, 1000.0 / Double(clamped)))
        viewModel.routeSpeedMps = mps
        kmhText = String(format: "%.1f", mps * 3.6)
        isSyncingFields = false
    }

    private func applySpeedKmh(_ kmh: Double) {
        let clamped = min(180.0, max(1.1, kmh))
        let mps = clamped / 3.6
        viewModel.routeSpeedMps = mps
        syncFromViewModel()
    }

    private func applyKmhInput() {
        guard let kmh = L10n.parseDouble(kmhText), kmh.isFinite else { return }
        applySpeedKmh(kmh)
    }

    private func applyKmhInputIfEdited() {
        let formattedCurrent = String(format: "%.1f", viewModel.routeSpeedMps * 3.6)
        guard kmhText.trimmingCharacters(in: .whitespacesAndNewlines) != formattedCurrent,
              let kmh = L10n.parseDouble(kmhText),
              kmh.isFinite else { return }
        applySpeedKmh(kmh)
    }
}

private enum ManualCoordinateDatum: String, CaseIterable, Identifiable {
    case wgs84
    case gcj02

    var id: String { rawValue }

    var title: String {
        switch self {
        case .wgs84: return L10n.tr("manual.datum.wgs84")
        case .gcj02: return L10n.tr("manual.datum.gcj02")
        }
    }
}

private struct ManualCoordinateSheet: View {
    @ObservedObject var viewModel: RelocViewModel
    let onApply: (CLLocationCoordinate2D) -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var datum: ManualCoordinateDatum = .wgs84
    @State private var latText = ""
    @State private var lonText = ""
    @State private var altText = ""
    @State private var favoriteName = ""

    private var parsedCoordinate: (lat: Double, lon: Double, alt: Double, autoAltitude: Bool)? {
        guard let lat = L10n.parseDouble(latText),
              let lon = L10n.parseDouble(lonText),
              lat.isFinite, lon.isFinite,
              (-90.0...90.0).contains(lat),
              (-180.0...180.0).contains(lon) else {
            return nil
        }
        let trimmedAlt = altText.trimmingCharacters(in: .whitespaces)
        if trimmedAlt.isEmpty {
            return (lat, lon, viewModel.inspectedLocation.altitude, true)
        }
        guard let alt = L10n.parseDouble(trimmedAlt), alt.isFinite, (-500.0...50_000.0).contains(alt) else {
            return nil
        }
        return (lat, lon, alt, false)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker(L10n.tr("manual.datum.label"), selection: $datum) {
                        ForEach(ManualCoordinateDatum.allCases) { item in
                            Text(item.title).tag(item)
                        }
                    }
                    .pickerStyle(.segmented)
                    TextField(L10n.tr("manual.lat.placeholder"), text: $latText)
                        .keyboardType(.numbersAndPunctuation)
                        .environment(\.layoutDirection, .leftToRight)
                    TextField(L10n.tr("manual.lon.placeholder"), text: $lonText)
                        .keyboardType(.numbersAndPunctuation)
                        .environment(\.layoutDirection, .leftToRight)
                    TextField(L10n.tr("manual.alt.placeholder"), text: $altText)
                        .keyboardType(.numbersAndPunctuation)
                        .environment(\.layoutDirection, .leftToRight)
                } header: {
                    Text(L10n.tr("manual.section.header"))
                } footer: {
                    if parsedCoordinate == nil {
                        Text(L10n.tr("manual.footer.invalid"))
                            .foregroundStyle(RelocTheme.crimson)
                    } else if datum == .gcj02 {
                        Text(L10n.tr("manual.footer.gcj02_hint"))
                    } else {
                        Text(L10n.tr("manual.footer.hint"))
                    }
                }

                Section(L10n.tr("manual.favorite.header")) {
                    TextField(L10n.tr("manual.favorite.placeholder"), text: $favoriteName)
                }
            }
            .navigationTitle(L10n.tr("manual.title"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L10n.tr("common.cancel")) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(L10n.tr("common.apply")) {
                        guard let parsed = parsedCoordinate else { return }
                        let wgs: CLLocationCoordinate2D = datum == .gcj02
                            ? CoordinateTransform.gcj02ToWGS84(lat: parsed.lat, lon: parsed.lon)
                            : CLLocationCoordinate2D(latitude: parsed.lat, longitude: parsed.lon)
                        let trimmedName = favoriteName.trimmingCharacters(in: .whitespaces)
                        if viewModel.controlMode == .route && !viewModel.isRouteSessionActive {
                            if viewModel.routeCreationMode == .freehand {
                                onApply(viewModel.toMapCoordinate(wgs))
                            } else {
                                let wpName = trimmedName.isEmpty
                                    ? String(format: "%.5f, %.5f", wgs.latitude, wgs.longitude)
                                    : trimmedName
                                viewModel.addRouteWaypointWGS(
                                    RoutePoint(latitude: wgs.latitude, longitude: wgs.longitude, altitude: parsed.alt),
                                    name: wpName
                                )
                                if let last = viewModel.routeMapWaypointCoordinates.last {
                                    onApply(last)
                                }
                            }
                            if !trimmedName.isEmpty {
                                let fav = FavoriteLocation(
                                    name: trimmedName,
                                    latitude: wgs.latitude,
                                    longitude: wgs.longitude,
                                    altitude: parsed.alt
                                )
                                viewModel.favorites.insert(fav, at: 0)
                                viewModel.store.saveFavorites(viewModel.favorites)
                                RelocAppShortcuts.updateAppShortcutParameters()
                            }
                        } else if viewModel.isJoystickSessionActive || viewModel.isRouteSessionActive {
                            onApply(viewModel.toMapCoordinate(wgs))
                        } else {
                            viewModel.selectWGSLocation(
                                TargetLocation(latitude: wgs.latitude, longitude: wgs.longitude, altitude: parsed.alt),
                                name: trimmedName.isEmpty ? nil : trimmedName,
                                resolveAltitude: parsed.autoAltitude
                            )
                            if !trimmedName.isEmpty {
                                viewModel.saveCurrentAsFavorite(name: trimmedName)
                            }
                            onApply(viewModel.pendingMapCoordinate ?? viewModel.activeMapCoordinate)
                        }
                        dismiss()
                    }
                    .disabled(parsedCoordinate == nil)
                }
            }
            .relocOnChange(of: datum) { newDatum in
                guard let lat = L10n.parseDouble(latText),
                      let lon = L10n.parseDouble(lonText),
                      lat.isFinite, lon.isFinite,
                      (-90.0...90.0).contains(lat),
                      (-180.0...180.0).contains(lon) else { return }
                let converted: CLLocationCoordinate2D = newDatum == .gcj02
                    ? CoordinateTransform.wgs84ToGCJ02(lat: lat, lon: lon)
                    : CoordinateTransform.gcj02ToWGS84(lat: lat, lon: lon)
                latText = String(format: "%.6f", converted.latitude)
                lonText = String(format: "%.6f", converted.longitude)
            }
            .onAppear {
                datum = .wgs84
                let loc = viewModel.inspectedLocation
                latText = String(format: "%.6f", loc.latitude)
                lonText = String(format: "%.6f", loc.longitude)
                altText = String(format: "%.1f", loc.altitude)
            }
        }
    }
}

struct SharedFileItem: Identifiable {
    let id = UUID()
    let url: URL
}

struct ActivityShareSheet: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        if let popover = controller.popoverPresentationController {
            popover.permittedArrowDirections = []
        }
        return controller
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
