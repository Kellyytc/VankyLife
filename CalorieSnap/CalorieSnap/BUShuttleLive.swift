import SwiftUI
import Combine
import MapKit
import CoreLocation

// ─────────────────────────────────────────────────────────────────────────────
// BU Shuttle live: which stop is nearest to you, how far away the next bus is,
// how long until it arrives, and when to leave so you don't wait.
//
// Data comes from BU's TransLoc tracker (bu.transloc.com), the same source as BU's
// "Live View". Your location is only used on the phone to find the nearest stop.
//
// Main app target only. Uses ShopLocation (ShoppingView.swift) for your location.
// ─────────────────────────────────────────────────────────────────────────────

// MARK: - Models

struct ShuttleStop: Identifiable, Hashable {
    let id: Int
    let name: String
    let latitude: Double
    let longitude: Double
    var coordinate: CLLocationCoordinate2D { .init(latitude: latitude, longitude: longitude) }
    var location: CLLocation { CLLocation(latitude: latitude, longitude: longitude) }
}

struct ShuttleRoute: Identifiable, Hashable {
    let id: Int
    let name: String
    let colorHex: String?
    let stops: [ShuttleStop]
    let line: [CLLocationCoordinate2D]
    static func == (a: ShuttleRoute, b: ShuttleRoute) -> Bool { a.id == b.id }
    func hash(into h: inout Hasher) { h.combine(id) }
}

struct ShuttleVehicle: Identifiable {
    let id: Int
    let routeID: Int
    let name: String
    let latitude: Double
    let longitude: Double
    let speedMph: Double?
    var coordinate: CLLocationCoordinate2D { .init(latitude: latitude, longitude: longitude) }
    var location: CLLocation { CLLocation(latitude: latitude, longitude: longitude) }
}

struct ShuttleArrival: Identifiable {
    let id = UUID()
    let seconds: Int
    let vehicleID: Int?
    let estimated: Bool        // false = timetable time, no live bus behind it
}

// MARK: - TransLoc feed

@MainActor
enum TransLocFeed {
    static let base = "https://bu.transloc.com/Services/JSONPRelay.svc/"
    static let key = "8882812681"   // the public key TransLoc's own web map uses

    static func get(_ method: String, _ query: String = "") async throws -> Any {
        guard let url = URL(string: base + method + "?apiKey=" + key + query) else { throw URLError(.badURL) }
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 12)
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await URLSession.shared.data(for: req)
        if let http = response as? HTTPURLResponse, http.statusCode != 200 { throw URLError(.badServerResponse) }
        return try JSONSerialization.jsonObject(with: data)
    }

    // Field names differ in case between versions, so look them up loosely.
    static func value(_ d: [String: Any], _ keys: String...) -> Any? {
        for k in keys {
            if let v = d[k], !(v is NSNull) { return v }
            if let match = d.first(where: { $0.key.lowercased() == k.lowercased() }), !(match.value is NSNull) { return match.value }
        }
        return nil
    }
    static func double(_ d: [String: Any], _ keys: String...) -> Double? {
        for k in keys {
            if let v = value(d, k) {
                if let n = v as? NSNumber { return n.doubleValue }
                if let s = v as? String, let n = Double(s) { return n }
            }
        }
        return nil
    }
    static func int(_ d: [String: Any], _ keys: String...) -> Int? {
        for k in keys { if let v = double(d, k) { return Int(v) } }
        return nil
    }
    static func string(_ d: [String: Any], _ keys: String...) -> String? {
        for k in keys {
            if let s = value(d, k) as? String, !s.trimmingCharacters(in: .whitespaces).isEmpty { return s }
        }
        return nil
    }

    static func routes() async throws -> [ShuttleRoute] {
        var raw = (try? await get("GetRoutesForMapWithScheduleWithEncodedLine")) as? [[String: Any]]
        if raw == nil || raw!.isEmpty { raw = try await get("GetRoutesForMap") as? [[String: Any]] }
        return (raw ?? []).compactMap { r in
            guard let id = int(r, "RouteID", "RouteId") else { return nil }
            let name = string(r, "Description", "LongName", "RouteName", "ShortName", "Name") ?? "Route \(id)"
            if let visible = value(r, "IsVisibleOnMap") as? Bool, !visible { return nil }
            let stops: [ShuttleStop] = ((value(r, "Stops") as? [[String: Any]]) ?? []).compactMap { s in
                guard let sid = int(s, "RouteStopID", "RouteStopId", "StopID", "AddressID"),
                      let lat = double(s, "Latitude", "Lat"), let lon = double(s, "Longitude", "Lon", "Lng") else { return nil }
                let sname = string(s, "Description", "SignVerbiage", "Name", "Line1") ?? "Stop"
                return ShuttleStop(id: sid, name: sname, latitude: lat, longitude: lon)
            }
            let line = string(r, "EncodedPolyline").map(decodePolyline) ?? []
            return ShuttleRoute(id: id, name: name, colorHex: string(r, "MapLineColor", "Color"), stops: stops, line: line)
        }
    }

    static func vehicles() async throws -> [ShuttleVehicle] {
        let raw = try await get("GetMapVehiclePoints", "&isPublicMap=true") as? [[String: Any]] ?? []
        return raw.compactMap { v in
            guard let id = int(v, "VehicleID", "VehicleId"), let lat = double(v, "Latitude", "Lat"),
                  let lon = double(v, "Longitude", "Lon", "Lng") else { return nil }
            return ShuttleVehicle(id: id, routeID: int(v, "RouteID", "RouteId") ?? -1,
                                  name: string(v, "Name", "VehicleName") ?? "Bus \(id)",
                                  latitude: lat, longitude: lon, speedMph: double(v, "GroundSpeed", "Speed"))
        }
    }

    /// Arrival predictions for every stop of a route, keyed by stop id.
    static func arrivals(routeID: Int) async throws -> [Int: [ShuttleArrival]] {
        let raw = try await get("GetStopArrivalTimes", "&routeIds=\(routeID)&version=2") as? [[String: Any]] ?? []
        var out: [Int: [ShuttleArrival]] = [:]
        for entry in raw {
            guard let stopID = int(entry, "RouteStopID", "RouteStopId", "StopID") else { continue }
            let times = (value(entry, "Times") as? [[String: Any]]) ?? []
            let list: [ShuttleArrival] = times.compactMap { t in
                if let departed = value(t, "IsDeparted") as? Bool, departed { return nil }
                var secs = int(t, "Seconds", "SecondsToArrival")
                if secs == nil, let d = string(t, "EstimateTime", "ScheduledTime").flatMap(parseDotNetDate) {
                    secs = Int(d.timeIntervalSinceNow)
                }
                guard let s = secs, s > -60 else { return nil }
                let isEstimate = string(t, "EstimateTime") != nil || int(t, "VehicleId", "VehicleID") != nil
                return ShuttleArrival(seconds: max(0, s), vehicleID: int(t, "VehicleId", "VehicleID"), estimated: isEstimate)
            }
            out[stopID, default: []] += list
        }
        for k in out.keys { out[k]?.sort { $0.seconds < $1.seconds } }
        return out
    }

    /// "/Date(1731710000000-0500)/" → Date
    static func parseDotNetDate(_ s: String) -> Date? {
        guard let r = s.range(of: #"-?\d{10,}"#, options: .regularExpression), let ms = Double(s[r]) else { return nil }
        return Date(timeIntervalSince1970: ms / 1000)
    }

    /// Google's encoded polyline format, used for the route line.
    static func decodePolyline(_ str: String) -> [CLLocationCoordinate2D] {
        var coords: [CLLocationCoordinate2D] = []
        let bytes = Array(str.utf8)
        var i = 0, lat = 0, lon = 0
        func next() -> Int? {
            var result = 0, shift = 0
            while i < bytes.count {
                let b = Int(bytes[i]) - 63; i += 1
                result |= (b & 0x1F) << shift; shift += 5
                if b < 0x20 { return (result & 1) != 0 ? ~(result >> 1) : (result >> 1) }
            }
            return nil
        }
        while i < bytes.count {
            guard let dlat = next(), let dlon = next() else { break }
            lat += dlat; lon += dlon
            coords.append(.init(latitude: Double(lat) / 1e5, longitude: Double(lon) / 1e5))
        }
        return coords
    }
}

// MARK: - Store

@MainActor
final class BUShuttleLive: ObservableObject {
    static let shared = BUShuttleLive()

    @Published var routes: [ShuttleRoute] = []
    @Published var routeID: Int? = UserDefaults.standard.object(forKey: "shuttle.route") as? Int {
        didSet { UserDefaults.standard.set(routeID, forKey: "shuttle.route"); walk = nil }
    }
    /// nil = always use the stop nearest to you
    @Published var pinnedStopID: Int? = UserDefaults.standard.object(forKey: "shuttle.stop") as? Int {
        didSet { UserDefaults.standard.set(pinnedStopID, forKey: "shuttle.stop"); walk = nil }
    }
    @Published var here: CLLocation?
    @Published var stop: ShuttleStop?
    @Published var walk: (seconds: Int, meters: Int)?
    @Published var vehicles: [ShuttleVehicle] = []
    @Published var arrivals: [ShuttleArrival] = []
    @Published var problem: String?
    @Published var updated: Date?
    @Published var loading = false

    private var routesLoaded: Date?
    private var walkFrom: (CLLocation, Int)?     // where the walk time was worked out, and to which stop

    var route: ShuttleRoute? { routes.first { $0.id == routeID } }
    var routeVehicles: [ShuttleVehicle] { vehicles.filter { $0.routeID == routeID } }

    func refresh() async {
        guard !loading else { return }
        loading = true
        defer { loading = false }
        do {
            if routes.isEmpty || Date().timeIntervalSince(routesLoaded ?? .distantPast) > 6 * 3600 {
                routes = try await TransLocFeed.routes().filter { !$0.stops.isEmpty }
                routesLoaded = Date()
                if route == nil {
                    // default to the BU Bus (1BU) route
                    routeID = routes.first { r in
                        let n = r.name.lowercased()
                        return n.contains("1bu") || n.contains("bu bus") || n == "bus"
                    }?.id ?? routes.first?.id
                }
            }
            guard let route else { problem = "No shuttle routes are running right now."; return }

            if ShopLocation.shared.canRemind {
                if let loc = await ShopLocation.shared.currentLocation(timeout: 6) { here = loc }
            } else {
                ShopLocation.shared.requestPermissions()
            }

            if let pinned = pinnedStopID, let s = route.stops.first(where: { $0.id == pinned }) {
                stop = s
            } else if let here {
                stop = route.stops.min { $0.location.distance(from: here) < $1.location.distance(from: here) }
            } else {
                stop = route.stops.first
            }

            async let v = TransLocFeed.vehicles()
            async let a = TransLocFeed.arrivals(routeID: route.id)
            vehicles = (try? await v) ?? []
            let all = (try? await a) ?? [:]
            arrivals = stop.flatMap { all[$0.id] } ?? []
            if arrivals.isEmpty, let stop { arrivals = roughArrivals(at: stop) }

            await updateWalk()
            problem = nil
            updated = Date()
        } catch {
            problem = "Couldn't reach BU's shuttle tracker. Use Live map instead."
        }
    }

    /// No predictions from TransLoc: guess from the buses on this route (straight-line distance).
    private func roughArrivals(at stop: ShuttleStop) -> [ShuttleArrival] {
        routeVehicles.map { v in
            let metres = v.location.distance(from: stop.location) * 1.3
            let speed = max((v.speedMph ?? 0) * 0.447, 4.5)        // at least ~10 mph in city traffic
            return ShuttleArrival(seconds: Int(metres / speed), vehicleID: v.id, estimated: true)
        }.sorted { $0.seconds < $1.seconds }
    }

    private func updateWalk() async {
        guard let here, let stop else { walk = nil; return }
        if let wf = walkFrom, wf.1 == stop.id, wf.0.distance(from: here) < 40, walk != nil { return }
        walkFrom = (here, stop.id)
        let straight = here.distance(from: stop.location)
        let request = MKDirections.Request()
        request.source = MKMapItem(placemark: MKPlacemark(coordinate: here.coordinate))
        request.destination = MKMapItem(placemark: MKPlacemark(coordinate: stop.coordinate))
        request.transportType = .walking
        if let r = try? await MKDirections(request: request).calculate().routes.first {
            walk = (Int(r.expectedTravelTime), Int(r.distance))
        } else {
            walk = (Int(straight * 1.25 / 1.3), Int(straight * 1.25))   // ~1.3 m/s walking
        }
    }

    /// Distance from a bus to your stop.
    func distanceToStop(_ v: ShuttleVehicle) -> Double? { stop.map { v.location.distance(from: $0.location) } }

    // MARK: Advice

    struct Advice { let headline: String; let detail: String; let urgent: Bool }

    var advice: Advice? {
        guard let first = arrivals.first else { return nil }
        let walkSec = walk?.seconds ?? 0
        if let catchable = arrivals.first(where: { $0.seconds >= walkSec }) {
            let slack = catchable.seconds - walkSec
            let head = slack < 60 ? "Leave now" : "Leave in \(minutes(slack))"
            return Advice(headline: head,
                          detail: "Bus at your stop in \(minutes(catchable.seconds))" + (walk.map { " · \(minutes($0.seconds)) walk" } ?? ""),
                          urgent: slack < 120)
        }
        return Advice(headline: "Hurry", detail: "Next bus in \(minutes(first.seconds)), walk is \(minutes(walkSec))", urgent: true)
    }

    func minutes(_ s: Int) -> String { s < 60 ? "<1 min" : "\(Int((Double(s) / 60).rounded())) min" }
    func distanceText(_ m: Double) -> String {
        Measurement(value: m, unit: UnitLength.meters).formatted(.measurement(width: .abbreviated, usage: .road))
    }
}

// MARK: - Next bus screen

struct BUShuttleNextView: View {
    @ObservedObject private var live = BUShuttleLive.shared
    @Environment(\.dismiss) private var dismiss
    @State private var showLiveMap = false

    var body: some View {
        NavigationStack {
            List {
                Section { map.frame(height: 260).listRowInsets(EdgeInsets()) }

                if let p = live.problem {
                    Section { Label(p, systemImage: "exclamationmark.triangle").foregroundStyle(.orange) }
                }

                if let stop = live.stop {
                    Section {
                        if let a = live.advice {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(a.headline).font(.title2).fontWeight(.bold)
                                    .foregroundStyle(a.urgent ? .red : .green)
                                Text(a.detail).font(.subheadline).foregroundStyle(.secondary)
                            }
                            .padding(.vertical, 4)
                        } else if live.problem == nil {
                            Text("No buses heading to this stop right now.").foregroundStyle(.secondary)
                        }
                        LabeledContent("Your stop", value: stop.name)
                        if let w = live.walk {
                            LabeledContent("Walk", value: "\(live.minutes(w.seconds)) · \(live.distanceText(Double(w.meters)))")
                        }
                    }

                    if !live.arrivals.isEmpty {
                        Section("Arriving at \(stop.name)") {
                            ForEach(live.arrivals.prefix(4)) { a in
                                HStack {
                                    Image(systemName: a.estimated ? "dot.radiowaves.left.and.right" : "clock")
                                        .foregroundStyle(a.estimated ? .green : .secondary)
                                    Text(live.minutes(a.seconds)).font(.headline).monospacedDigit()
                                    Spacer()
                                    Text(Date().addingTimeInterval(Double(a.seconds)).formatted(date: .omitted, time: .shortened))
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }

                    if !live.routeVehicles.isEmpty {
                        Section("Buses on \(live.route?.name ?? "route")") {
                            ForEach(live.routeVehicles.sorted { (live.distanceToStop($0) ?? 0) < (live.distanceToStop($1) ?? 0) }) { v in
                                HStack {
                                    Text("🚌")
                                    Text(v.name)
                                    Spacer()
                                    if let d = live.distanceToStop(v) {
                                        Text("\(live.distanceText(d)) from your stop").font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }
                    }
                }

                Section("Settings") {
                    Picker("Route", selection: Binding(get: { live.routeID ?? -1 }, set: { live.routeID = $0; live.pinnedStopID = nil; reload() })) {
                        ForEach(live.routes) { Text($0.name).tag($0.id) }
                    }
                    Picker("Stop", selection: Binding(get: { live.pinnedStopID ?? -1 }, set: { live.pinnedStopID = $0 == -1 ? nil : $0; reload() })) {
                        Text("Nearest to me").tag(-1)
                        ForEach(live.route?.stops ?? []) { Text($0.name).tag($0.id) }
                    }
                    Button { showLiveMap = true } label: { Label("BU's live map", systemImage: "map") }
                }

                if let u = live.updated {
                    Section { Text("Updated \(u.formatted(date: .omitted, time: .standard)) · refreshes every 15 s").font(.caption).foregroundStyle(.secondary) }
                }
            }
            .navigationTitle("BU Shuttle")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
                ToolbarItem(placement: .topBarLeading) {
                    if live.loading { ProgressView() } else { Button { reload() } label: { Image(systemName: "arrow.clockwise") } }
                }
            }
            .task {
                while !Task.isCancelled {
                    await live.refresh()
                    try? await Task.sleep(for: .seconds(15))
                }
            }
            .fullScreenCover(isPresented: $showLiveMap) { BUShuttleMapView() }
        }
    }

    private func reload() { Task { await live.refresh() } }

    private var map: some View { ShuttleMap(interactive: true) }
}

/// The live shuttle map: you, your stop, the route line and every bus on it.
/// Used on the Today card (small, pinch to zoom) and on the full Next-bus screen.
struct ShuttleMap: View {
    @ObservedObject private var live = BUShuttleLive.shared
    var interactive: Bool
    @State private var camera: MapCameraPosition = .automatic

    var body: some View {
        Map(position: $camera, interactionModes: interactive ? .all : [.zoom]) {
            UserAnnotation()
            if let line = live.route?.line, line.count > 1 {
                MapPolyline(coordinates: line).stroke(Color.red.opacity(0.7), lineWidth: interactive ? 4 : 3)
            } else if let stops = live.route?.stops, stops.count > 1 {
                MapPolyline(coordinates: stops.map(\.coordinate)).stroke(Color.red.opacity(0.5), lineWidth: 2)
            }
            ForEach(live.route?.stops ?? []) { s in
                if s.id != live.stop?.id {
                    Annotation("", coordinate: s.coordinate) {
                        Circle().fill(.white).frame(width: 7, height: 7).overlay(Circle().stroke(.red, lineWidth: 1.5))
                    }
                }
            }
            if let stop = live.stop {
                Annotation(interactive ? stop.name : "", coordinate: stop.coordinate) {
                    Image(systemName: "mappin.circle.fill").font(interactive ? .title : .title3).foregroundStyle(.white, .red)
                }
            }
            ForEach(live.routeVehicles) { v in
                Annotation("", coordinate: v.coordinate) {
                    Text("🚌").font(interactive ? .title3 : .body).padding(3)
                        .background(.white).clipShape(Circle()).shadow(radius: 2)
                }
            }
        }
        .mapControls { if interactive { MapUserLocationButton() } }
        .animation(.easeInOut(duration: 0.6), value: live.vehicles.map(\.latitude))
    }
}
