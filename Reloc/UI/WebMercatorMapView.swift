import CoreLocation
import MapKit
import SwiftUI
import UIKit

/// Pure UIKit Web Mercator (EPSG:3857) tile map view for WGS-84 global tile sources.
/// Completely independent of `MKMapView` so Apple China GeoServices / AutoNavi ("高德地图")
/// logos and GCJ-02 shifts never appear.
struct WebMercatorMapView: UIViewRepresentable {
    let activeCoordinate: CLLocationCoordinate2D
    var activeHeadingDegrees: Double? = nil
    let isSessionRunning: Bool
    let pendingCoordinate: CLLocationCoordinate2D?
    var routePolyline: [CLLocationCoordinate2D] = []
    var routeWaypoints: [CLLocationCoordinate2D] = []
    var showActivePin: Bool = true
    var isFreehandDrawing: Bool = false
    var freehandHeadCoordinate: CLLocationCoordinate2D? = nil
    var freehandTailCoordinate: CLLocationCoordinate2D? = nil
    var canDragRouteWaypoints: Bool = false
    let mapSource: MapSource
    @Binding var cameraTarget: CLLocationCoordinate2D?
    var precisionCenterTarget: Binding<CLLocationCoordinate2D?> = .constant(nil)
    let onTapCoordinate: (CLLocationCoordinate2D) -> Void
    var onRegionChange: ((MKCoordinateRegion) -> Void)? = nil
    var onLiveCenterChange: ((CLLocationCoordinate2D) -> Void)? = nil
    var onFinishFreehandStroke: (([CLLocationCoordinate2D]) -> Void)? = nil
    var onMoveRouteWaypoint: ((Int, CLLocationCoordinate2D) -> Void)? = nil

    func makeUIView(context: Context) -> WebMercatorCanvasView {
        let view = WebMercatorCanvasView(frame: .zero)
        view.semanticContentAttribute = .forceLeftToRight
        view.onTapCoordinate = onTapCoordinate
        view.onRegionChange = onRegionChange
        view.onLiveCenterChange = onLiveCenterChange
        view.onFinishFreehandStroke = onFinishFreehandStroke
        view.onMoveRouteWaypoint = onMoveRouteWaypoint
        view.isFreehandDrawing = isFreehandDrawing
        view.updateFreehandEndpoints(head: freehandHeadCoordinate, tail: freehandTailCoordinate)
        view.canDragRouteWaypoints = canDragRouteWaypoints
        view.mapSource = mapSource
        view.setCenter(activeCoordinate, zoom: 15.0, animated: false)
        view.updatePins(
            active: activeCoordinate,
            headingDegrees: activeHeadingDegrees,
            isRunning: isSessionRunning,
            pending: pendingCoordinate,
            showActive: showActivePin
        )
        view.updateRoute(polyline: routePolyline, waypoints: routeWaypoints, isRunning: isSessionRunning)
        return view
    }

    func updateUIView(_ uiView: WebMercatorCanvasView, context: Context) {
        uiView.onTapCoordinate = onTapCoordinate
        uiView.onRegionChange = onRegionChange
        uiView.onLiveCenterChange = onLiveCenterChange
        uiView.onFinishFreehandStroke = onFinishFreehandStroke
        uiView.onMoveRouteWaypoint = onMoveRouteWaypoint
        if uiView.isFreehandDrawing != isFreehandDrawing {
            uiView.isFreehandDrawing = isFreehandDrawing
        }
        uiView.updateFreehandEndpoints(head: freehandHeadCoordinate, tail: freehandTailCoordinate)
        if uiView.canDragRouteWaypoints != canDragRouteWaypoints {
            uiView.canDragRouteWaypoints = canDragRouteWaypoints
        }
        if uiView.mapSource != mapSource {
            uiView.mapSource = mapSource
        }
        uiView.updatePins(
            active: activeCoordinate,
            headingDegrees: activeHeadingDegrees,
            isRunning: isSessionRunning,
            pending: pendingCoordinate,
            showActive: showActivePin,
            deferLayout: true
        )
        uiView.updateRoute(polyline: routePolyline, waypoints: routeWaypoints, isRunning: isSessionRunning)

        if let target = cameraTarget {
            let desiredZoom = max(uiView.currentZoom, 14.5)
            uiView.setCenter(target, zoom: desiredZoom, animated: true)
            DispatchQueue.main.async {
                cameraTarget = nil
            }
        }
        if let nudgeTarget = precisionCenterTarget.wrappedValue {
            uiView.setCenter(nudgeTarget, zoom: uiView.currentZoom, animated: true)
            DispatchQueue.main.async {
                precisionCenterTarget.wrappedValue = nil
            }
        }
    }

    static func dismantleUIView(_ uiView: WebMercatorCanvasView, coordinator: ()) {
        uiView.cleanup()
    }
}

// MARK: - Projection Helpers

enum WebMercatorProjection {
    static let maxLatitude: Double = 85.05112878

    static func toNormalized(_ coord: CLLocationCoordinate2D) -> CGPoint {
        let lon = coord.longitude.isFinite ? coord.longitude : 0.0
        let lat = min(maxLatitude, max(-maxLatitude, coord.latitude.isFinite ? coord.latitude : 0.0))
        let x = (lon + 180.0) / 360.0
        let rad = lat * .pi / 180.0
        let y = (1.0 - log(tan(rad) + 1.0 / cos(rad)) / .pi) / 2.0
        return CGPoint(x: x - floor(x), y: min(1.0, max(0.0, y)))
    }

    static func toCoordinate(_ normalized: CGPoint) -> CLLocationCoordinate2D {
        let wx = normalized.x - floor(normalized.x)
        let lon = wx * 360.0 - 180.0
        let clampedY = min(1.0, max(0.0, normalized.y))
        let n = .pi - 2.0 * .pi * clampedY
        let lat = atan(sinh(n)) * 180.0 / .pi
        return CLLocationCoordinate2D(latitude: lat, longitude: lon)
    }
}

// MARK: - Native UIKit Tile Map Canvas

final class WebMercatorCanvasView: UIView, UIGestureRecognizerDelegate {
    private struct TileKey: Hashable {
        let source: MapSource
        let z: Int
        let x: Int
        let y: Int

        var cacheKey: NSString {
            "\(source.rawValue)/\(z)/\(x)/\(y)" as NSString
        }
    }

    private struct DisplayTileKey: Hashable {
        let source: MapSource
        let z: Int
        let rawX: Int
        let y: Int

        func dataKey(worldTiles n: Int) -> TileKey {
            let wrappedX = ((rawX % n) + n) % n
            return TileKey(source: source, z: z, x: wrappedX, y: y)
        }
    }

    var onTapCoordinate: ((CLLocationCoordinate2D) -> Void)?
    var onRegionChange: ((MKCoordinateRegion) -> Void)?
    var onLiveCenterChange: ((CLLocationCoordinate2D) -> Void)?
    var onFinishFreehandStroke: (([CLLocationCoordinate2D]) -> Void)?
    var onMoveRouteWaypoint: ((Int, CLLocationCoordinate2D) -> Void)?
    private var lastReportedLiveCenter: CLLocationCoordinate2D?
    var isFreehandDrawing: Bool = false {
        didSet {
            if oldValue != isFreehandDrawing {
                updateGestureModeForFreehand()
            }
        }
    }
    var canDragRouteWaypoints: Bool = false {
        didSet {
            if oldValue != canDragRouteWaypoints {
                updateWaypointDragInteraction()
            }
        }
    }
    private var draggingWaypointIndex: Int?
    private var draggingWaypointOriginalNorm: CGPoint?
    private var hasReportedInitialRegion = false
    var mapSource: MapSource = .globalStreet {
        didSet {
            if oldValue != mapSource {
                clearRenderedTiles()
                setNeedsLayout()
            }
        }
    }

    private(set) var currentZoom: Double = 15.0
    private var centerNorm = CGPoint(x: 0.5, y: 0.5)
    private let minZoom: Double = 2.0
    private let maxZoom: Double = 18.5

    private let tileContainer = UIView()
    private let routeContainer = UIView()
    private let routeCasingLayer = CAShapeLayer()
    private let routeStrokeLayer = CAShapeLayer()
    private let pinContainer = PassthroughPinContainerView()
    private let freehandOverlay = FreehandDrawingOverlayView()
    private let activePin = MapPinView(kind: .active)
    private let pendingPin = MapPinView(kind: .pending)
    private var routeWaypointViews: [RouteBadgeView] = []
    private var routePolylineNorms: [CGPoint] = []
    private var routeWaypointNorms: [CGPoint] = []
    private var lastPolylineSignature = ""
    private var lastWaypointsSignature = ""

    private var panGesture: UIPanGestureRecognizer?
    private var pinchGesture: UIPinchGestureRecognizer?
    private var doubleTapGesture: UITapGestureRecognizer?
    private var singleTapGesture: UITapGestureRecognizer?

    private var activeCoord = CLLocationCoordinate2D(latitude: 37.334606, longitude: -122.009102)
    private var pendingCoord: CLLocationCoordinate2D?
    private var showActivePin = true

    private var tileViews: [DisplayTileKey: UIImageView] = [:]
    private var inFlightTasks: [TileKey: URLSessionDataTask] = [:]
    private var failedTiles: [TileKey: CFAbsoluteTime] = [:]

    // Pan / Pinch / Animation state
    private var panStartCenterNorm = CGPoint.zero
    private var pinchStartZoom: Double = 15.0
    private var pinchAnchorNorm = CGPoint.zero
    private var isPinchActive = false
    private var panNeedsRebaseAfterPinch = false
    private var displayLink: CADisplayLink?
    private var velocityPixelsPerSec = CGPoint.zero
    private var animationStartTime: CFTimeInterval = 0
    private var animationDuration: CFTimeInterval = 0
    private var animFromNorm = CGPoint.zero
    private var animToNorm = CGPoint.zero
    private var animFromZoom: Double = 15.0
    private var animToZoom: Double = 15.0
    private var isCameraAnimating = false

    private static let memoryCache: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.countLimit = 260
        cache.totalCostLimit = 64 * 1024 * 1024
        return cache
    }()

    private static let tileSession: URLSession = {
        let config = URLSessionConfiguration.default
        config.urlCache = URLCache(
            memoryCapacity: 32 * 1024 * 1024,
            diskCapacity: 128 * 1024 * 1024,
            diskPath: "reloc_mercator_tiles"
        )
        config.requestCachePolicy = .returnCacheDataElseLoad
        config.httpAdditionalHeaders = [
            "User-Agent": "Reloc/1.0 (iOS; https://github.com/reloc)",
        ]
        config.timeoutIntervalForRequest = 12
        return URLSession(configuration: config)
    }()

    override init(frame: CGRect) {
        super.init(frame: frame)
        setup()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setup()
    }

    deinit {
        cleanup()
    }

    override func willMove(toWindow newWindow: UIWindow?) {
        super.willMove(toWindow: newWindow)
        if newWindow == nil {
            stopDisplayLink()
        }
    }

    func cleanup() {
        stopDisplayLink()
        for task in inFlightTasks.values {
            task.cancel()
        }
        inFlightTasks.removeAll()
    }

    private func setup() {
        backgroundColor = UIColor.secondarySystemBackground
        clipsToBounds = true

        tileContainer.isUserInteractionEnabled = false
        addSubview(tileContainer)

        routeContainer.isUserInteractionEnabled = false
        addSubview(routeContainer)

        routeCasingLayer.fillColor = UIColor.clear.cgColor
        routeCasingLayer.strokeColor = UIColor.white.withAlphaComponent(0.92).cgColor
        routeCasingLayer.lineWidth = 8.0
        routeCasingLayer.lineCap = .round
        routeCasingLayer.lineJoin = .round
        routeContainer.layer.addSublayer(routeCasingLayer)

        routeStrokeLayer.fillColor = UIColor.clear.cgColor
        routeStrokeLayer.strokeColor = UIColor(RelocTheme.accent).cgColor
        routeStrokeLayer.lineWidth = 5.0
        routeStrokeLayer.lineCap = .round
        routeStrokeLayer.lineJoin = .round
        routeContainer.layer.addSublayer(routeStrokeLayer)

        pinContainer.isUserInteractionEnabled = false
        addSubview(pinContainer)

        pinContainer.addSubview(activePin)
        pendingPin.isHidden = true
        pinContainer.addSubview(pendingPin)

        freehandOverlay.convertPointToCoordinate = { [weak self] pt in
            guard let self else { return kCLLocationCoordinate2DInvalid }
            return WebMercatorProjection.toCoordinate(self.normalized(forScreenPoint: pt))
        }
        freehandOverlay.convertCoordinateToPoint = { [weak self] coord in
            guard let self else { return CGPoint(x: CGFloat.nan, y: CGFloat.nan) }
            return self.screenPoint(for: WebMercatorProjection.toNormalized(coord))
        }
        freehandOverlay.onFinishStroke = { [weak self] coords in
            self?.onFinishFreehandStroke?(coords)
        }
        freehandOverlay.onTwoFingerPan = { [weak self] gesture in
            self?.handlePan(gesture)
        }
        freehandOverlay.onTwoFingerPinch = { [weak self] gesture in
            self?.handlePinch(gesture)
        }
        addSubview(freehandOverlay)

        let pan = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
        pan.delegate = self
        addGestureRecognizer(pan)
        self.panGesture = pan

        let pinch = UIPinchGestureRecognizer(target: self, action: #selector(handlePinch(_:)))
        pinch.delegate = self
        addGestureRecognizer(pinch)
        self.pinchGesture = pinch

        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(handleDoubleTap(_:)))
        doubleTap.numberOfTapsRequired = 2
        addGestureRecognizer(doubleTap)
        self.doubleTapGesture = doubleTap

        let singleTap = UITapGestureRecognizer(target: self, action: #selector(handleSingleTap(_:)))
        singleTap.numberOfTapsRequired = 1
        singleTap.require(toFail: doubleTap)
        addGestureRecognizer(singleTap)
        self.singleTapGesture = singleTap
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        tileContainer.frame = bounds
        routeContainer.frame = bounds
        routeCasingLayer.frame = bounds
        routeStrokeLayer.frame = bounds
        pinContainer.frame = bounds
        freehandOverlay.frame = bounds
        renderScene()
        if !hasReportedInitialRegion, bounds.width > 1, bounds.height > 1 {
            hasReportedInitialRegion = true
            notifyRegionChanged()
        }
    }

    var currentVisibleRegion: MKCoordinateRegion {
        let center = WebMercatorProjection.toCoordinate(centerNorm)
        guard bounds.width > 1, bounds.height > 1 else {
            return MKCoordinateRegion(
                center: center,
                span: MKCoordinateSpan(latitudeDelta: 0.03, longitudeDelta: 0.03)
            )
        }
        let worldPixels = 256.0 * pow(2.0, currentZoom)
        let lonDelta = min(360.0, max(0.002, Double(bounds.width) / worldPixels * 360.0))
        let topCoord = WebMercatorProjection.toCoordinate(normalized(forScreenPoint: CGPoint(x: bounds.midX, y: 0)))
        let bottomCoord = WebMercatorProjection.toCoordinate(normalized(forScreenPoint: CGPoint(x: bounds.midX, y: bounds.height)))
        let latDelta = min(170.0, max(0.002, abs(topCoord.latitude - bottomCoord.latitude)))
        return MKCoordinateRegion(
            center: center,
            span: MKCoordinateSpan(latitudeDelta: latDelta, longitudeDelta: lonDelta)
        )
    }

    private func reportLiveCenterIfNeeded() {
        guard let onLiveCenterChange, bounds.width > 1, bounds.height > 1 else { return }
        let coord = WebMercatorProjection.toCoordinate(centerNorm)
        if let last = lastReportedLiveCenter,
           abs(last.latitude - coord.latitude) <= 1e-7,
           abs(last.longitude - coord.longitude) <= 1e-7 {
            return
        }
        lastReportedLiveCenter = coord
        DispatchQueue.main.async {
            onLiveCenterChange(coord)
        }
    }

    private func notifyRegionChanged() {
        reportLiveCenterIfNeeded()
        guard let onRegionChange else { return }
        let region = currentVisibleRegion
        DispatchQueue.main.async {
            onRegionChange(region)
        }
    }

    func setCenter(_ coordinate: CLLocationCoordinate2D, zoom: Double, animated: Bool) {
        let targetNorm = WebMercatorProjection.toNormalized(coordinate)
        let clampedZoom = min(maxZoom, max(minZoom, zoom))
        stopDisplayLink()

        if !animated || bounds.isEmpty {
            centerNorm = targetNorm
            currentZoom = clampedZoom
            renderScene()
            if !bounds.isEmpty {
                notifyRegionChanged()
            }
            return
        }

        animFromNorm = centerNorm
        animToNorm = targetNorm
        // Take shortest longitudinal path across the antimeridian
        var dx = animToNorm.x - animFromNorm.x
        if dx > 0.5 { dx -= 1.0 }
        if dx < -0.5 { dx += 1.0 }
        animToNorm.x = animFromNorm.x + dx

        animFromZoom = currentZoom
        animToZoom = clampedZoom
        animationStartTime = CACurrentMediaTime()
        animationDuration = 0.36
        isCameraAnimating = true
        startDisplayLink()
    }

    func updateFreehandEndpoints(head: CLLocationCoordinate2D?, tail: CLLocationCoordinate2D?) {
        freehandOverlay.setContinuationEndpoints(head: head, tail: tail)
    }

    func updatePins(
        active: CLLocationCoordinate2D,
        headingDegrees: Double? = nil,
        isRunning: Bool,
        pending: CLLocationCoordinate2D?,
        showActive: Bool = true,
        deferLayout: Bool = false
    ) {
        activeCoord = active
        pendingCoord = pending
        showActivePin = showActive
        activePin.setRunning(isRunning)
        activePin.setHeading(headingDegrees)
        activePin.isHidden = !showActive
        pendingPin.isHidden = (pending == nil)
        if !deferLayout {
            layoutPins()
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

    func updateRoute(polyline: [CLLocationCoordinate2D], waypoints: [CLLocationCoordinate2D], isRunning: Bool) {
        routeStrokeLayer.strokeColor = (isRunning ? UIColor(RelocTheme.emerald) : UIColor(RelocTheme.accent)).cgColor

        let polySig = Self.polylineSignature(for: polyline)
        if polySig != lastPolylineSignature {
            lastPolylineSignature = polySig
            routePolylineNorms = polyline.map { WebMercatorProjection.toNormalized($0) }
        }

        let wpSig = waypoints.map { String(format: "%.5f,%.5f", $0.latitude, $0.longitude) }.joined(separator: ";")
        if wpSig != lastWaypointsSignature {
            lastWaypointsSignature = wpSig
            routeWaypointNorms = waypoints.map { WebMercatorProjection.toNormalized($0) }
            for v in routeWaypointViews {
                v.removeFromSuperview()
            }
            routeWaypointViews.removeAll()
            for idx in waypoints.indices {
                let role: RouteBadgeView.Role
                if idx == 0 {
                    role = .start
                } else if idx == waypoints.count - 1 {
                    role = .end
                } else {
                    role = .via(idx)
                }
                let badge = RouteBadgeView(role: role)
                badge.tag = idx
                let drag = UILongPressGestureRecognizer(target: self, action: #selector(handleWaypointLongPress(_:)))
                drag.minimumPressDuration = 0.22
                drag.allowableMovement = 20
                badge.addGestureRecognizer(drag)
                badge.isUserInteractionEnabled = canDragRouteWaypoints
                pinContainer.insertSubview(badge, belowSubview: activePin)
                routeWaypointViews.append(badge)
            }
            updateWaypointDragInteraction()
        }
        layoutPins()
    }

    private func updateWaypointDragInteraction() {
        pinContainer.isUserInteractionEnabled = canDragRouteWaypoints
        for badge in routeWaypointViews {
            badge.isUserInteractionEnabled = canDragRouteWaypoints
        }
    }

    @objc private func handleWaypointLongPress(_ gesture: UILongPressGestureRecognizer) {
        guard canDragRouteWaypoints, let badge = gesture.view else { return }
        let idx = badge.tag
        guard routeWaypointNorms.indices.contains(idx) else { return }
        let pt = gesture.location(in: self)
        switch gesture.state {
        case .began:
            stopDisplayLink()
            draggingWaypointIndex = idx
            draggingWaypointOriginalNorm = routeWaypointNorms[idx]
            RelocTheme.hapticMedium()
            UIView.animate(withDuration: 0.14) {
                badge.transform = CGAffineTransform(scaleX: 1.25, y: 1.25)
            }
            badge.center = pt
        case .changed:
            badge.center = pt
            routeWaypointNorms[idx] = normalized(forScreenPoint: pt)
        case .ended:
            draggingWaypointIndex = nil
            draggingWaypointOriginalNorm = nil
            let norm = normalized(forScreenPoint: pt)
            routeWaypointNorms[idx] = norm
            UIView.animate(withDuration: 0.14) {
                badge.transform = .identity
            }
            let coord = WebMercatorProjection.toCoordinate(norm)
            onMoveRouteWaypoint?(idx, coord)
        case .cancelled, .failed:
            draggingWaypointIndex = nil
            if let orig = draggingWaypointOriginalNorm, routeWaypointNorms.indices.contains(idx) {
                routeWaypointNorms[idx] = orig
            }
            draggingWaypointOriginalNorm = nil
            UIView.animate(withDuration: 0.14) {
                badge.transform = .identity
            }
            layoutPins()
        default:
            break
        }
    }

    // MARK: - Gestures

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        // Pinch already tracks two-finger anchor translation; disallowing simultaneous pan+pinch
        // prevents competing centerNorm writes and camera jumps.
        false
    }

    @objc private func handlePan(_ gesture: UIPanGestureRecognizer) {
        let worldPixels = 256.0 * pow(2.0, currentZoom)
        switch gesture.state {
        case .began:
            stopDisplayLink()
            panStartCenterNorm = centerNorm
            panNeedsRebaseAfterPinch = false
        case .changed:
            if isPinchActive {
                panNeedsRebaseAfterPinch = true
                return
            }
            if panNeedsRebaseAfterPinch {
                gesture.setTranslation(.zero, in: self)
                panStartCenterNorm = centerNorm
                panNeedsRebaseAfterPinch = false
                return
            }
            let translation = gesture.translation(in: self)
            let nx = panStartCenterNorm.x - Double(translation.x) / worldPixels
            let ny = panStartCenterNorm.y - Double(translation.y) / worldPixels
            centerNorm = CGPoint(x: nx - floor(nx), y: min(0.999, max(0.001, ny)))
            renderScene()
            reportLiveCenterIfNeeded()
        case .ended:
            panNeedsRebaseAfterPinch = false
            if isPinchActive {
                return
            }
            let vel = gesture.velocity(in: self)
            let speed = hypot(vel.x, vel.y)
            if speed > 80 {
                velocityPixelsPerSec = vel
                isCameraAnimating = false
                startDisplayLink()
            } else {
                notifyRegionChanged()
            }
        case .cancelled:
            panNeedsRebaseAfterPinch = false
            notifyRegionChanged()
        default:
            break
        }
    }

    @objc private func handlePinch(_ gesture: UIPinchGestureRecognizer) {
        let location = gesture.location(in: self)
        switch gesture.state {
        case .began:
            stopDisplayLink()
            isPinchActive = true
            panNeedsRebaseAfterPinch = true
            pinchStartZoom = currentZoom
            pinchAnchorNorm = normalized(forScreenPoint: location)
        case .changed:
            guard gesture.scale > 0 else { return }
            let nextZoom = min(maxZoom, max(minZoom, pinchStartZoom + log2(Double(gesture.scale))))
            currentZoom = nextZoom
            let newWorld = 256.0 * pow(2.0, currentZoom)
            let dx = Double(location.x - bounds.midX) / newWorld
            let dy = Double(location.y - bounds.midY) / newWorld
            let nx = pinchAnchorNorm.x - dx
            let ny = pinchAnchorNorm.y - dy
            centerNorm = CGPoint(x: nx - floor(nx), y: min(0.999, max(0.001, ny)))
            renderScene()
            reportLiveCenterIfNeeded()
        case .ended, .cancelled, .failed:
            isPinchActive = false
            panNeedsRebaseAfterPinch = true
            notifyRegionChanged()
        default:
            break
        }
    }

    @objc private func handleDoubleTap(_ gesture: UITapGestureRecognizer) {
        let pt = gesture.location(in: self)
        let coord = WebMercatorProjection.toCoordinate(normalized(forScreenPoint: pt))
        setCenter(coord, zoom: min(maxZoom, currentZoom + 1.25), animated: true)
    }

    private func updateGestureModeForFreehand() {
        // Isolate single-finger touches exclusively inside `freehandOverlay` while preserving
        // 2-finger pan + pinch zoom forwarded from `freehandOverlay`.
        freehandOverlay.isDrawingEnabled = isFreehandDrawing
        panGesture?.isEnabled = !isFreehandDrawing
        pinchGesture?.isEnabled = !isFreehandDrawing
        doubleTapGesture?.isEnabled = !isFreehandDrawing
        singleTapGesture?.isEnabled = !isFreehandDrawing
    }

    @objc private func handleSingleTap(_ gesture: UITapGestureRecognizer) {
        let pt = gesture.location(in: self)
        let norm = normalized(forScreenPoint: pt)
        let coord = WebMercatorProjection.toCoordinate(norm)
        onTapCoordinate?(coord)
    }

    // MARK: - DisplayLink Physics & Camera Animation

    private func startDisplayLink() {
        displayLink?.invalidate()
        displayLink = nil
        let link = CADisplayLink(target: self, selector: #selector(stepDisplayLink(_:)))
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    private func stopDisplayLink() {
        displayLink?.invalidate()
        displayLink = nil
        isCameraAnimating = false
        velocityPixelsPerSec = .zero
    }

    @objc private func stepDisplayLink(_ link: CADisplayLink) {
        if isCameraAnimating {
            let elapsed = CACurrentMediaTime() - animationStartTime
            let t = min(1.0, max(0.0, elapsed / max(0.01, animationDuration)))
            // Cubic ease-out
            let eased = 1.0 - pow(1.0 - t, 3.0)
            let nx = animFromNorm.x + (animToNorm.x - animFromNorm.x) * eased
            let ny = animFromNorm.y + (animToNorm.y - animFromNorm.y) * eased
            centerNorm = CGPoint(x: nx - floor(nx), y: min(0.999, max(0.001, ny)))
            currentZoom = animFromZoom + (animToZoom - animFromZoom) * eased
            renderScene()
            reportLiveCenterIfNeeded()
            if t >= 1.0 {
                stopDisplayLink()
                notifyRegionChanged()
            }
            return
        }

        // Inertial pan deceleration
        let dt = min(0.05, max(0.001, link.targetTimestamp - link.timestamp))
        let worldPixels = 256.0 * pow(2.0, currentZoom)
        let nx = centerNorm.x - Double(velocityPixelsPerSec.x) * dt / worldPixels
        let ny = centerNorm.y - Double(velocityPixelsPerSec.y) * dt / worldPixels
        centerNorm = CGPoint(x: nx - floor(nx), y: min(0.999, max(0.001, ny)))

        let damping = pow(0.04, dt)
        velocityPixelsPerSec.x *= damping
        velocityPixelsPerSec.y *= damping
        renderScene()
        reportLiveCenterIfNeeded()

        if hypot(velocityPixelsPerSec.x, velocityPixelsPerSec.y) < 18.0 {
            stopDisplayLink()
            notifyRegionChanged()
        }
    }

    // MARK: - Coordinate <-> Screen Mapping

    private func screenPoint(for norm: CGPoint) -> CGPoint {
        let worldPixels = 256.0 * pow(2.0, currentZoom)
        var dx = norm.x - centerNorm.x
        if dx > 0.5 { dx -= 1.0 }
        if dx < -0.5 { dx += 1.0 }
        let dy = norm.y - centerNorm.y
        return CGPoint(
            x: bounds.midX + dx * worldPixels,
            y: bounds.midY + dy * worldPixels
        )
    }

    private func normalized(forScreenPoint pt: CGPoint) -> CGPoint {
        let worldPixels = 256.0 * pow(2.0, currentZoom)
        let nx = centerNorm.x + Double(pt.x - bounds.midX) / worldPixels
        let ny = centerNorm.y + Double(pt.y - bounds.midY) / worldPixels
        return CGPoint(x: nx - floor(nx), y: min(0.999, max(0.001, ny)))
    }

    // MARK: - Tile Rendering & Caching

    private func clearRenderedTiles() {
        for task in inFlightTasks.values {
            task.cancel()
        }
        inFlightTasks.removeAll()
        failedTiles.removeAll()
        for view in tileViews.values {
            view.removeFromSuperview()
        }
        tileViews.removeAll()
    }

    private func renderScene() {
        guard bounds.width > 1, bounds.height > 1 else { return }

        let worldPixels = 256.0 * pow(2.0, currentZoom)
        let tileZ = max(2, min(19, Int(ceil(currentZoom))))
        let n = 1 << tileZ

        let halfW = Double(bounds.width) / 2.0 / worldPixels
        let halfH = Double(bounds.height) / 2.0 / worldPixels

        let minTileX = Int(floor((centerNorm.x - halfW) * Double(n))) - 1
        let maxTileX = Int(floor((centerNorm.x + halfW) * Double(n))) + 1
        let minTileY = max(0, Int(floor((centerNorm.y - halfH) * Double(n))) - 1)
        let maxTileY = min(n - 1, Int(floor((centerNorm.y + halfH) * Double(n))) + 1)

        var neededDisplayKeys = Set<DisplayTileKey>()
        var neededDataKeys = Set<TileKey>()

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        let pixelScale = max(1.0, Double(window?.screen.scale ?? UIScreen.main.scale))

        for ty in minTileY...maxTileY {
            for rawTx in minTileX...maxTileX {
                let displayKey = DisplayTileKey(source: mapSource, z: tileZ, rawX: rawTx, y: ty)
                let dataKey = displayKey.dataKey(worldTiles: n)
                neededDisplayKeys.insert(displayKey)
                neededDataKeys.insert(dataKey)

                let tileNormX = Double(rawTx) / Double(n)
                let tileNormY = Double(ty) / Double(n)
                let nextNormX = Double(rawTx + 1) / Double(n)
                let nextNormY = Double(ty + 1) / Double(n)
                let screenX = Double(bounds.midX) + (tileNormX - centerNorm.x) * worldPixels
                let screenY = Double(bounds.midY) + (tileNormY - centerNorm.y) * worldPixels
                let nextScreenX = Double(bounds.midX) + (nextNormX - centerNorm.x) * worldPixels
                let nextScreenY = Double(bounds.midY) + (nextNormY - centerNorm.y) * worldPixels
                // Snap both tile edges to exact device pixels so tiles meet seamlessly with
                // sub-pixel (<0.33pt) geometric alignment relative to pins and route polylines.
                let x0 = floor(screenX * pixelScale) / pixelScale
                let y0 = floor(screenY * pixelScale) / pixelScale
                let x1 = ceil(nextScreenX * pixelScale) / pixelScale
                let y1 = ceil(nextScreenY * pixelScale) / pixelScale
                let frame = CGRect(
                    x: x0,
                    y: y0,
                    width: max(1.0, x1 - x0),
                    height: max(1.0, y1 - y0)
                )

                if let existing = tileViews[displayKey] {
                    existing.frame = frame
                    if existing.tag != 1 {
                        if let cached = Self.memoryCache.object(forKey: dataKey.cacheKey) {
                            existing.layer.contentsRect = CGRect(x: 0, y: 0, width: 1, height: 1)
                            existing.image = cached
                            existing.tag = 1
                        } else {
                            fetchTile(for: dataKey)
                        }
                    }
                } else {
                    let imgView = UIImageView(frame: frame)
                    imgView.contentMode = .scaleToFill
                    imgView.clipsToBounds = true
                    imgView.tag = 0
                    tileContainer.addSubview(imgView)
                    tileViews[displayKey] = imgView

                    if let cached = Self.memoryCache.object(forKey: dataKey.cacheKey) {
                        imgView.image = cached
                        imgView.tag = 1
                    } else {
                        applyParentPreviewIfAvailable(to: imgView, for: dataKey)
                        fetchTile(for: dataKey)
                    }
                }
            }
        }

        // Prune off-screen tile views and cancel stale downloads
        for (displayKey, view) in tileViews where !neededDisplayKeys.contains(displayKey) {
            view.removeFromSuperview()
            tileViews.removeValue(forKey: displayKey)
        }
        for (dataKey, task) in inFlightTasks where !neededDataKeys.contains(dataKey) {
            task.cancel()
            inFlightTasks.removeValue(forKey: dataKey)
        }

        layoutPins()
        CATransaction.commit()
    }

    private func layoutPins() {
        guard bounds.width > 1, bounds.height > 1 else { return }

        if routePolylineNorms.count >= 2 {
            let path = CGMutablePath()
            let firstPt = screenPoint(for: routePolylineNorms[0])
            path.move(to: firstPt)
            for idx in 1..<routePolylineNorms.count {
                path.addLine(to: screenPoint(for: routePolylineNorms[idx]))
            }
            routeCasingLayer.path = path
            routeStrokeLayer.path = path
        } else {
            routeCasingLayer.path = nil
            routeStrokeLayer.path = nil
        }

        for (idx, norm) in routeWaypointNorms.enumerated() where idx < routeWaypointViews.count {
            if idx == draggingWaypointIndex { continue }
            let pt = screenPoint(for: norm)
            routeWaypointViews[idx].center = pt
        }

        if showActivePin {
            let activePt = screenPoint(for: WebMercatorProjection.toNormalized(activeCoord))
            if activePin.isDirectional {
                activePin.center = activePt
            } else {
                activePin.center = CGPoint(x: activePt.x, y: activePt.y - activePin.bounds.height / 2.0)
            }
        }

        if let pending = pendingCoord {
            let pendingPt = screenPoint(for: WebMercatorProjection.toNormalized(pending))
            pendingPin.center = CGPoint(x: pendingPt.x, y: pendingPt.y - pendingPin.bounds.height / 2.0)
        }

        if isFreehandDrawing {
            freehandOverlay.refreshAnchorOverlay()
        }
    }

    private func applyParentPreviewIfAvailable(to imgView: UIImageView, for key: TileKey) {
        for delta in 1...3 {
            let pz = key.z - delta
            guard pz >= 2 else { break }
            let scale = 1 << delta
            let px = key.x / scale
            let py = key.y / scale
            let parentKey = TileKey(source: key.source, z: pz, x: px, y: py)
            if let parentImage = Self.memoryCache.object(forKey: parentKey.cacheKey) {
                imgView.image = parentImage
                let subX = CGFloat(key.x % scale) / CGFloat(scale)
                let subY = CGFloat(key.y % scale) / CGFloat(scale)
                let size = 1.0 / CGFloat(scale)
                imgView.layer.contentsRect = CGRect(x: subX, y: subY, width: size, height: size)
                return
            }
        }
    }

    private func tileURL(for key: TileKey) -> URL {
        switch key.source {
        case .globalStreet, .appleNative:
            return URL(string: "https://server.arcgisonline.com/ArcGIS/rest/services/World_Street_Map/MapServer/tile/\(key.z)/\(key.y)/\(key.x)")!
        case .globalOSM:
            return URL(string: "https://tile.openstreetmap.org/\(key.z)/\(key.x)/\(key.y).png")!
        case .globalSatellite:
            return URL(string: "https://server.arcgisonline.com/ArcGIS/rest/services/World_Imagery/MapServer/tile/\(key.z)/\(key.y)/\(key.x)")!
        }
    }

    private func fetchTile(for key: TileKey) {
        guard inFlightTasks[key] == nil else { return }
        let now = CFAbsoluteTimeGetCurrent()
        if let failedAt = failedTiles[key] {
            if now - failedAt < 15.0 {
                return
            }
            failedTiles.removeValue(forKey: key)
        }
        var req = URLRequest(url: tileURL(for: key))
        req.cachePolicy = .returnCacheDataElseLoad

        var createdTask: URLSessionDataTask?
        let task = Self.tileSession.dataTask(with: req) { [weak self] data, response, error in
            let wasCancelled = (error as? URLError)?.code == .cancelled
            let image: UIImage?
            if error == nil,
               let http = response as? HTTPURLResponse,
               (200...299).contains(http.statusCode),
               let data,
               let decoded = UIImage(data: data) {
                // Decompress off the main thread for smooth panning & zooming.
                image = decoded.preparingForDisplay() ?? decoded
            } else {
                image = nil
            }

            DispatchQueue.main.async {
                guard let self else { return }
                if self.inFlightTasks[key] === createdTask {
                    self.inFlightTasks.removeValue(forKey: key)
                }
                guard let image else {
                    if !wasCancelled {
                        if self.failedTiles.count > 500 {
                            self.failedTiles.removeAll()
                        }
                        self.failedTiles[key] = CFAbsoluteTimeGetCurrent()
                    }
                    return
                }
                self.failedTiles.removeValue(forKey: key)
                let pixelCost = Int(image.size.width * image.scale * image.size.height * image.scale * 4)
                Self.memoryCache.setObject(image, forKey: key.cacheKey, cost: max(1, pixelCost))
                let n = 1 << key.z
                for (displayKey, imgView) in self.tileViews
                where displayKey.source == key.source && displayKey.z == key.z && displayKey.y == key.y {
                    let wrappedX = ((displayKey.rawX % n) + n) % n
                    if wrappedX == key.x {
                        imgView.layer.contentsRect = CGRect(x: 0, y: 0, width: 1, height: 1)
                        imgView.image = image
                        imgView.tag = 1
                    }
                }
            }
        }
        createdTask = task
        inFlightTasks[key] = task
        task.resume()
    }
}

// MARK: - Pin Marker View

private final class PassthroughPinContainerView: UIView {
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let hit = super.hitTest(point, with: event)
        return hit === self ? nil : hit
    }
}

private final class MapPinView: UIView {
    enum Kind { case active, pending }

    private let kind: Kind
    private let rotatableContainer = UIView()
    private let pointerTipLayer = CAShapeLayer()
    private let badge = UIView()
    private let icon = UIImageView()
    private let stem = UIView()
    private(set) var isDirectional: Bool = false
    private var isRunningState = false
    private var currentHeadingDegrees: Double?

    private static let pinSymbolConfig = UIImage.SymbolConfiguration(pointSize: 15, weight: .bold)
    private static let headingSymbolConfig = UIImage.SymbolConfiguration(pointSize: 13.5, weight: .bold)

    init(kind: Kind) {
        self.kind = kind
        super.init(frame: CGRect(x: 0, y: 0, width: 38, height: 46))
        isUserInteractionEnabled = false

        stem.frame = CGRect(x: 17, y: 32, width: 4, height: 14)
        stem.layer.cornerRadius = 2
        stem.layer.borderWidth = 1
        stem.layer.borderColor = UIColor.white.cgColor
        addSubview(stem)

        rotatableContainer.frame = bounds
        addSubview(rotatableContainer)

        pointerTipLayer.strokeColor = UIColor.white.cgColor
        pointerTipLayer.lineWidth = 1.6
        pointerTipLayer.lineJoin = .round
        pointerTipLayer.isHidden = true
        rotatableContainer.layer.addSublayer(pointerTipLayer)

        badge.frame = CGRect(x: 2, y: 0, width: 34, height: 34)
        badge.layer.cornerRadius = 17
        badge.layer.borderWidth = 2.5
        badge.layer.borderColor = UIColor.white.cgColor
        badge.layer.shadowColor = UIColor.black.cgColor
        badge.layer.shadowOpacity = 0.28
        badge.layer.shadowRadius = 5
        badge.layer.shadowOffset = CGSize(width: 0, height: 3)
        rotatableContainer.addSubview(badge)

        icon.image = UIImage(systemName: "mappin", withConfiguration: Self.pinSymbolConfig)
        icon.tintColor = .white
        icon.contentMode = .center
        icon.frame = badge.bounds
        badge.addSubview(icon)

        setRunning(false)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func setRunning(_ isRunning: Bool) {
        isRunningState = isRunning
        let color: UIColor
        switch kind {
        case .active:
            color = isRunning ? UIColor(RelocTheme.emerald) : UIColor(RelocTheme.accent)
            if !isDirectional {
                icon.image = UIImage(systemName: isRunning ? "location.fill" : "mappin", withConfiguration: Self.pinSymbolConfig)
            }
        case .pending:
            color = UIColor(RelocTheme.amber)
        }
        badge.backgroundColor = color
        stem.backgroundColor = color
        pointerTipLayer.fillColor = color.cgColor
    }

    func setHeading(_ degrees: Double?) {
        guard kind == .active else { return }
        let wantDirectional = (degrees != nil)
        if wantDirectional != isDirectional {
            isDirectional = wantDirectional
            if wantDirectional {
                bounds = CGRect(x: 0, y: 0, width: 44, height: 44)
                stem.isHidden = true
                rotatableContainer.transform = .identity
                rotatableContainer.frame = bounds

                let tipPath = UIBezierPath()
                tipPath.move(to: CGPoint(x: 22, y: 0.5))
                tipPath.addLine(to: CGPoint(x: 16.5, y: 10.5))
                tipPath.addLine(to: CGPoint(x: 27.5, y: 10.5))
                tipPath.close()
                pointerTipLayer.path = tipPath.cgPath
                pointerTipLayer.isHidden = false

                badge.frame = CGRect(x: 7, y: 7, width: 30, height: 30)
                badge.layer.cornerRadius = 15
                icon.frame = badge.bounds
                icon.image = UIImage(systemName: "location.north.fill", withConfiguration: Self.headingSymbolConfig)
            } else {
                bounds = CGRect(x: 0, y: 0, width: 38, height: 46)
                stem.isHidden = false
                stem.frame = CGRect(x: 17, y: 32, width: 4, height: 14)
                rotatableContainer.transform = .identity
                rotatableContainer.frame = bounds
                pointerTipLayer.isHidden = true

                badge.frame = CGRect(x: 2, y: 0, width: 34, height: 34)
                badge.layer.cornerRadius = 17
                icon.frame = badge.bounds
                icon.image = UIImage(systemName: isRunningState ? "location.fill" : "mappin", withConfiguration: Self.pinSymbolConfig)
                currentHeadingDegrees = nil
            }
        }

        if let deg = degrees, deg.isFinite {
            let norm = (deg.truncatingRemainder(dividingBy: 360.0) + 360.0).truncatingRemainder(dividingBy: 360.0)
            let radians = CGFloat(norm * .pi / 180.0)
            let shouldAnimate = currentHeadingDegrees != nil
            currentHeadingDegrees = norm
            if shouldAnimate {
                UIView.animate(withDuration: 0.16, delay: 0, options: [.beginFromCurrentState, .curveEaseOut, .allowUserInteraction]) {
                    self.rotatableContainer.transform = CGAffineTransform(rotationAngle: radians)
                }
            } else {
                rotatableContainer.transform = CGAffineTransform(rotationAngle: radians)
            }
        }
    }
}

private final class RouteBadgeView: UIView {
    enum Role {
        case start
        case via(Int)
        case end
    }

    init(role: Role) {
        let size: CGFloat
        switch role {
        case .start, .end: size = 28
        case .via: size = 22
        }
        super.init(frame: CGRect(x: 0, y: 0, width: size, height: size))
        isUserInteractionEnabled = false
        layer.cornerRadius = size / 2.0
        layer.borderWidth = 2.0
        layer.borderColor = UIColor.white.cgColor
        layer.shadowColor = UIColor.black.cgColor
        layer.shadowOpacity = 0.25
        layer.shadowRadius = 4
        layer.shadowOffset = CGSize(width: 0, height: 2)

        switch role {
        case .start:
            backgroundColor = UIColor(RelocTheme.emerald)
            let img = UIImageView(frame: bounds)
            img.image = UIImage(systemName: "flag.fill", withConfiguration: UIImage.SymbolConfiguration(pointSize: 12, weight: .bold))
            img.tintColor = .white
            img.contentMode = .center
            addSubview(img)
        case .end:
            backgroundColor = UIColor(RelocTheme.crimson)
            let img = UIImageView(frame: bounds)
            img.image = UIImage(systemName: "flag.checkered", withConfiguration: UIImage.SymbolConfiguration(pointSize: 12, weight: .bold))
            img.tintColor = .white
            img.contentMode = .center
            addSubview(img)
        case .via(let number):
            backgroundColor = UIColor(RelocTheme.accent)
            let lbl = UILabel(frame: bounds)
            lbl.text = "\(number)"
            lbl.textColor = .white
            lbl.font = UIFont.monospacedDigitSystemFont(ofSize: 11, weight: .bold)
            lbl.textAlignment = .center
            addSubview(lbl)
        }
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        bounds.insetBy(dx: -10, dy: -10).contains(point)
    }
}
