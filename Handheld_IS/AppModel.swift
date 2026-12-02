import SwiftUI
import CoreLocation

/// A scene the user can pick: the CMR granule plus (once opened) its grid geometry.
struct SceneChoice: Identifiable, Equatable {
    let granule: Granule
    var id: String { granule.id }
    var label: String { granule.label }
}

@MainActor @Observable
final class AppModel {
    // settings (persisted)
    var halfM: Double = UserDefaults.standard.object(forKey: "halfM") as? Double ?? 500 {
        didSet { UserDefaults.standard.set(halfM, forKey: "halfM"); lastRequest = nil; if let l = lastFix { handleFix(l) } }
    }

    /// nil = Auto (newest scene covering the fix); otherwise a granule id.
    var selectedScene: String? = UserDefaults.standard.string(forKey: "selectedScene") {
        didSet {
            guard selectedScene != oldValue else { return }
            UserDefaults.standard.set(selectedScene, forKey: "selectedScene")
            switchScene()
        }
    }

    // state
    var signedIn = false
    var scenes: [SceneChoice] = []       // scenes near the current fix (from CMR)
    var covering: [String] = []          // ids of scenes with data at the current fix
    var displayMode: DisplayMode = .image
    var view: ViewResult?
    var gpsPixel: (x: Int, y: Int)?
    var gpsSpectrum: [Int16]?
    var touchPixel: (x: Int, y: Int)?
    var touchSpectrum: [Int16]?
    var status = "Waiting for GPS…"
    var lastLatencyMs: Double?
    var accuracyM: Double?
    var download: CloudDataSource.Progress?     // tile download in progress

    /// Wavelengths of the scene currently shown (scenes differ: AVIRIS-3 has 284 bands, AVIRIS-5 424).
    var currentWavelengths: [Double] = []
    var currentSceneLabel: String? {
        guard let id = view?.scene else { return nil }
        return scenes.first { $0.id == id }?.label ?? id
    }

    private var failures = 0                       // consecutive transient failures (timeouts, no network)
    private var retryTask: Task<Void, Never>?
    private let network = NetworkWatcher()
    let data = CloudDataSource()
    private let location = LocationService()
    private var lastFix: CLLocation?
    private var lastRequest: CLLocation?
    private var lastSearch: CLLocation?
    private var viewTask: Task<Void, Never>?
    private var pendingTouch: (x: Int, y: Int)?
    private var touchWorker: Task<Void, Never>?
    private var gpsTask: Task<Void, Never>?
    private var metas: [String: SceneMeta] = [:]

    init() {
        location.onFix = { [weak self] l in Task { @MainActor in self?.handleFix(l) } }
        location.onStatus = { [weak self] s in Task { @MainActor in self?.status = s } }
        network.onChange = { [weak self] ok in Task { @MainActor in if ok { self?.retryNow() } } }
        network.start()
        location.start()
        Task { [weak self] in
            #if DEBUG
            // Simulator testing: `SIMCTL_CHILD_EARTHDATA_TOKEN=… xcrun simctl launch …`
            if let t = ProcessInfo.processInfo.environment["EARTHDATA_TOKEN"] { await Earthdata.shared.setToken(t) }
            #endif
            let has = await Earthdata.shared.hasToken
            self?.signedIn = has
            await self?.data.setProgressHandler { [weak self] p in
                Task { @MainActor [weak self] in self?.download = p }
            }
        }
    }

    // MARK: Earthdata login
    func signIn(user: String, password: String) async throws {
        try await Earthdata.shared.signIn(user: user, password: password)
        signedIn = true
        recenter()
    }

    func setToken(_ t: String) async {
        await Earthdata.shared.setToken(t)
        signedIn = await Earthdata.shared.hasToken
        recenter()
    }

    func signOut() async {
        await Earthdata.shared.setToken(nil)
        signedIn = false
    }

    // MARK: robustness
    /// Retry immediately if the last attempt failed (network came back, app returned to foreground, ...).
    func retryNow() {
        guard failures > 0 || view == nil else { return }
        retryTask?.cancel(); retryTask = nil
        guard viewTask == nil, let l = lastFix else { return }
        requestView(l)
    }

    func appBecameActive() {
        location.start()
        retryNow()
    }

    /// Exponential backoff: 2, 4, 8, 15, 15 … seconds. Independent of GPS updates (a stationary phone gets none).
    private func scheduleRetry() {
        retryTask?.cancel()
        let delay = min(2.0 * pow(2.0, Double(max(failures - 1, 0))), 15)
        retryTask = Task {
            try? await Task.sleep(for: .seconds(delay))
            if Task.isCancelled { return }
            retryTask = nil
            if viewTask == nil, let l = lastFix { requestView(l) }
        }
    }

    // MARK: GPS
    func handleFix(_ l: CLLocation) {
        lastFix = l
        accuracyM = l.horizontalAccuracy
        // Re-request the window when we leave the central part of the current one.
        let needNew = lastRequest.map { l.distance(from: $0) > max(0.25 * halfM, 10) } ?? true
        if needNew && viewTask == nil { requestView(l) }
        updateGPSPixel(l)
    }

    func recenter() {
        lastSearch = nil                          // also picks up scenes published since the last search
        viewTask?.cancel(); viewTask = nil; retryTask?.cancel(); retryTask = nil
        if let l = lastFix { lastRequest = nil; touchPixel = nil; touchSpectrum = nil; requestView(l) }
    }

    private func switchScene() {
        touchPixel = nil; touchSpectrum = nil; gpsSpectrum = nil
        lastRequest = nil
        viewTask?.cancel(); viewTask = nil
        if let l = lastFix { requestView(l) }
    }

    // MARK: scenes

    /// Refresh the list of nearby scenes from CMR when we have moved a few km (or on recenter).
    private func refreshScenes(_ l: CLLocation) async throws {
        if let s = lastSearch, l.distance(from: s) < 2000 { return }
        let found = try await CMR.search(lat: l.coordinate.latitude, lon: l.coordinate.longitude, radiusM: 5000)
        var choices = found.map { SceneChoice(granule: $0) }
        // Keep an explicitly chosen scene listed even when we have walked away from it.
        if let id = selectedScene, !choices.contains(where: { $0.id == id }), let old = scenes.first(where: { $0.id == id }) {
            choices.append(old)
        }
        scenes = choices
        lastSearch = l
    }

    private func meta(_ g: Granule) async throws -> SceneMeta {
        if let m = metas[g.id] { return m }
        let m = try await data.meta(g)
        metas[g.id] = m
        return m
    }

    private func requestView(_ l: CLLocation) {
        viewTask = Task {
            defer { if !Task.isCancelled { viewTask = nil } }
            do {
                try await refreshScenes(l)
                let lat = l.coordinate.latitude, lon = l.coordinate.longitude
                covering = scenes.filter { $0.granule.contains(lat: lat, lon: lon) }.map(\.id)
                let chosen = selectedScene.flatMap { id in scenes.first { $0.id == id } }
                guard let pick = chosen ?? scenes.first(where: { covering.contains($0.id) }) else {
                    view = nil; gpsSpectrum = nil; gpsPixel = nil; touchPixel = nil; touchSpectrum = nil
                    status = scenes.isEmpty ? "No AVIRIS-3/-5 data within 5 km" : "No AVIRIS data at your location (\(scenes.count) scenes nearby)"
                    failures = 0
                    lastRequest = l      // definitive answer: don't re-ask until we have moved
                    return
                }
                guard signedIn else { throw CloudError.notSignedIn }
                let t0 = Date()
                status = "Opening \(pick.label)…"
                let m = try await meta(pick.granule)
                let browse = await data.browseImage(pick.granule)
                if Task.isCancelled { return }
                var (fx, fy) = m.pixel(lat: lat, lon: lon)
                let preview = !m.contains(x: Int(fx.rounded(.down)), y: Int(fy.rounded(.down)))
                    || chosen != nil && !covering.contains(pick.id)
                if preview { fx = Double(m.width) / 2; fy = Double(m.height) / 2 }
                let v = try Self.window(m, browse: browse, cx: fx, cy: fy, halfM: halfM, origin: l, preview: preview)
                if Task.isCancelled { return }
                failures = 0; retryTask?.cancel(); retryTask = nil
                if view?.scene != v.scene { touchPixel = nil; touchSpectrum = nil; gpsSpectrum = nil }
                currentWavelengths = m.wavelengths
                view = v
                lastRequest = l
                status = pick.label + (v.preview ? " — preview (you're outside this scene)" : "")
                if v.preview {
                    // Not at the user's location: show the scene-centre spectrum as the "touched" point instead.
                    gpsPixel = nil; gpsSpectrum = nil
                    touch(x: Int(v.cx), y: Int(v.cy))
                } else {
                    gpsPixel = nil
                    updateGPSPixel(l)
                }
                lastLatencyMs = Date().timeIntervalSince(t0) * 1000
            } catch {
                if Task.isCancelled || error is CancellationError { return }
                if case CloudError.notSignedIn = error {
                    status = error.localizedDescription; failures = 0; return
                }
                if case CloudError.badLogin = error {
                    status = error.localizedDescription; failures = 0; signedIn = false; return
                }
                if error is HDF5Error {
                    status = error.localizedDescription; failures = 0; lastRequest = l; return
                }
                // Transient (timeout, no network, 5xx): keep what is on screen and retry on our own.
                failures += 1
                status = "Can't reach NASA Earthdata — retrying (attempt \(failures)): \(error.localizedDescription)"
                scheduleRetry()
            }
        }
    }

    /// Crop the browse image (same pixel grid as the reflectance) to a square window around (cx, cy).
    private static func window(_ m: SceneMeta, browse: UIImage?, cx: Double, cy: Double, halfM: Double,
                               origin: CLLocation, preview: Bool) throws -> ViewResult {
        let half = max(Int((halfM / m.pixelSize).rounded()), 8)
        let px0 = max(0, min(Int(cx) - half, m.width - 2 * half)), py0 = max(0, min(Int(cy) - half, m.height - 2 * half))
        let w = min(2 * half, m.width), h = min(2 * half, m.height)
        let scale = max(1, 512 / max(w, h))
        var img = UIImage()
        if let cg = browse?.cgImage, cg.width == m.width, cg.height == m.height,
           let crop = cg.cropping(to: CGRect(x: px0, y: py0, width: w, height: h)) {
            img = UIImage(cgImage: crop)
        } else if let cg = browse?.cgImage {
            // Browse image at a different resolution: scale the crop rectangle.
            let sx = Double(cg.width) / Double(m.width), sy = Double(cg.height) / Double(m.height)
            if let crop = cg.cropping(to: CGRect(x: Double(px0) * sx, y: Double(py0) * sy, width: Double(w) * sx, height: Double(h) * sy)) {
                img = UIImage(cgImage: crop)
            }
        }
        let c = m.geo(x: Double(px0) + Double(w) / 2, y: Double(py0) + Double(h) / 2)
        return ViewResult(image: img, scene: m.scene, px0: px0, py0: py0, w: w, h: h, scale: scale, cx: cx, cy: cy,
                          pixelSize: m.pixelSize, originLat: origin.coordinate.latitude, originLon: origin.coordinate.longitude,
                          centerLat: c.lat, centerLon: c.lon,
                          headingDeg: m.gridNorthBearing(x: Double(px0) + Double(w) / 2, y: Double(py0) + Double(h) / 2),
                          covering: [], preview: preview)
    }

    /// Position of the live GPS fix inside the current window, using the exact window geometry
    /// (including grid-north rotation) so it lines up with the map layers.
    private func updateGPSPixel(_ l: CLLocation) {
        guard let v = view, !v.preview, let g = scenes.first(where: { $0.id == v.scene })?.granule,
              let m = metas[v.scene] else { return }
        let p = m.pixel(lat: l.coordinate.latitude, lon: l.coordinate.longitude)
        let px = Int(p.x.rounded(.down)), py = Int(p.y.rounded(.down))
        guard px >= v.px0, px < v.px0 + v.w, py >= v.py0, py < v.py0 + v.h else { gpsPixel = nil; return }
        if gpsPixel?.x == px && gpsPixel?.y == py { return }
        gpsPixel = (px, py)
        gpsTask?.cancel()
        gpsTask = Task {
            if let s = try? await spectrumFor(g, x: px, y: py), view?.scene == v.scene, !Task.isCancelled { gpsSpectrum = s }
        }
    }

    // MARK: touch (latest-wins, one request in flight)
    func touch(x: Int, y: Int) {
        guard let v = view, let g = scenes.first(where: { $0.id == v.scene })?.granule else { return }
        if x < 0 || y < 0 { return }
        touchPixel = (x, y)
        pendingTouch = (x, y)
        guard touchWorker == nil else { return }
        touchWorker = Task {
            defer { touchWorker = nil }
            while let p = pendingTouch {
                pendingTouch = nil
                if let s = try? await spectrumFor(g, x: p.x, y: p.y), view?.scene == v.scene { touchSpectrum = s }
            }
        }
    }

    private func spectrumFor(_ g: Granule, x: Int, y: Int) async throws -> [Int16] {
        if let s = await data.cachedSpectrum(g, x: x, y: y) { return s }
        let t0 = Date()
        let s = try await data.spectrum(g, x: x, y: y)
        lastLatencyMs = Date().timeIntervalSince(t0) * 1000
        return s
    }
}
