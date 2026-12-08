import SwiftUI
import Combine
import PhotosUI
import Vision
import Charts
import HealthKit

// ─────────────────────────────────────────────────────────────────────────────
// Body composition from the Fitdays scale, shown on the Today tab.
//
// How it gets in: in Fitdays, open a measurement → Share → pick Kelly Life (or Save, then
// tap + on the card and pick the image). The report is read on the
// phone (text recognition) and every number is pulled out: weight, BMI, body fat, muscle,
// visceral fat, BMR, body age… and the muscle/fat of each arm, leg and the trunk.
//
// Automatic part: Fitdays can write weight, BMI, body fat % and lean body mass into Apple
// Health (Fitdays → Me → Apple Health). Whenever Today opens, new readings from Health are
// added here by themselves. The per-body-part muscle/fat and the other numbers only exist in
// the Fitdays report, so those still come from importing its image.
//
// Main app target only.
// ─────────────────────────────────────────────────────────────────────────────

// MARK: - Model

enum BodySegment: String, Codable, CaseIterable, Identifiable {
    case leftArm, rightArm, trunk, leftLeg, rightLeg
    var id: String { rawValue }
    var title: String {
        switch self {
        case .leftArm: "Left Arm"
        case .rightArm: "Right Arm"
        case .trunk: "Trunk"
        case .leftLeg: "Left Leg"
        case .rightLeg: "Right Leg"
        }
    }
    var labels: [String] {
        switch self {
        case .leftArm: ["leftarm", "左上肢", "左臂"]
        case .rightArm: ["rightarm", "右上肢", "右臂"]
        case .trunk: ["trunk", "躯干"]
        case .leftLeg: ["leftleg", "左下肢", "左腿"]
        case .rightLeg: ["rightleg", "右下肢", "右腿"]
        }
    }
    /// Fitdays' normal range, as % of standard
    func standardRange(muscle: Bool) -> ClosedRange<Double> {
        if !muscle { return 80...160 }
        return (self == .leftArm || self == .rightArm) ? 80...120 : 90...110
    }
}

struct SegmentValue: Codable, Hashable {
    var kg: Double?
    var percent: Double?
    var estimated: Bool?     // % worked out from the other side because it couldn't be read
}

struct BodyScan: Identifiable, Codable, Hashable {
    var id = UUID()
    var date: Date
    var weight: Double?
    var bmi: Double?
    var bodyFat: Double?          // %
    var fatMass: Double?          // kg
    var muscleRate: Double?       // %
    var muscleMass: Double?       // kg
    var skeletalMuscle: Double?   // %
    var boneMass: Double?
    var protein: Double?          // %
    var bodyWater: Double?        // %
    var subcutaneousFat: Double?  // %
    var visceralFat: Double?
    var bodyAge: Double?
    var whr: Double?
    var bmr: Double?
    var fatFreeMass: Double?
    var idealWeight: Double?
    var targetWeight: Double?
    var bodyType: String?
    var muscle: [BodySegment: SegmentValue] = [:]
    var fat: [BodySegment: SegmentValue] = [:]
    var source: String?           // "Apple Health" for automatic readings, nil for a Fitdays report
    var fromHealth: Bool { source == "Apple Health" }

    var filledCount: Int {
        [weight, bmi, bodyFat, fatMass, muscleRate, muscleMass, visceralFat, bmr].compactMap { $0 }.count
    }
}

@MainActor
final class BodyScanStore: ObservableObject {
    static let shared = BodyScanStore()
    private let key = "bodyScans_v1"

    @Published var scans: [BodyScan] = [] {
        didSet { if let d = try? JSONEncoder().encode(scans) { UserDefaults.standard.set(d, forKey: key) } }
    }

    private init() {
        if let d = UserDefaults.standard.data(forKey: key),
           let s = try? JSONDecoder().decode([BodyScan].self, from: d) {
            scans = s.sorted { $0.date > $1.date }
        }
    }

    var latest: BodyScan? { scans.first }
    /// Newest scan that has the per-body-part numbers (from a Fitdays report)
    var latestWithSegments: BodyScan? { scans.first { !$0.muscle.isEmpty || !$0.fat.isEmpty } }

    /// Newest value of one measurement, and the one before it, across all scans.
    func trend(_ field: KeyPath<BodyScan, Double?>) -> (value: Double?, previous: Double?, date: Date?) {
        let withValue = scans.filter { $0[keyPath: field] != nil }
        return (withValue.first?[keyPath: field], withValue.dropFirst().first?[keyPath: field], withValue.first?.date)
    }

    /// Adds a scan (replacing one from the same measurement) and logs its weight on the weight chart.
    func add(_ scan: BodyScan) {
        scans.removeAll { old in
            let gap = abs(old.date.timeIntervalSince(scan.date))
            if gap < 60 { return true }
            // sharing the same report again replaces it (same day, same weight)
            if !scan.fromHealth, !old.fromHealth, Calendar.current.isDate(old.date, inSameDayAs: scan.date),
               let a = old.weight, let b = scan.weight, abs(a - b) < 0.06 { return true }
            // a full Fitdays report replaces the Apple Health copy of the same weigh-in
            return !scan.fromHealth && old.fromHealth && gap < 15 * 60
        }
        scans.append(scan)
        scans.sort { $0.date > $1.date }
        if let w = scan.weight {
            let already = WeightLog.loadAll().contains {
                abs($0.date.timeIntervalSince(scan.date)) < 30 * 60 && abs($0.weight - w) < 0.15
            }
            if !already { WeightLog.save(WeightLog(weight: w, date: scan.date, note: "Fitdays")) }
        }
    }

    func delete(_ scan: BodyScan) {
        scans.removeAll { $0.id == scan.id }
        if scan.fromHealth {   // don't bring it straight back on the next sync
            var skipped = UserDefaults.standard.array(forKey: "bodyScans_skipped") as? [Double] ?? []
            skipped.append(scan.date.timeIntervalSince1970)
            UserDefaults.standard.set(skipped, forKey: "bodyScans_skipped")
        }
    }

    // MARK: Reports shared from Fitdays (Share → Kelly Life)

    private var importingShared = false

    /// Reads Fitdays reports that the share extension left in the App Group, then deletes them.
    func importShared() async {
        guard !importingShared,
              let base = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: "group.com.kelly.kellylife") else { return }
        let dir = base.appendingPathComponent("PendingBodyScans", isDirectory: true)
        guard let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil),
              !files.isEmpty else { return }
        importingShared = true
        defer { importingShared = false }
        for file in files.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            if let image = UIImage(contentsOfFile: file.path) {
                let when = (try? file.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? Date()
                if let scan = await FitdaysReader.read(image, fallbackDate: when) { add(scan) }
            }
            try? FileManager.default.removeItem(at: file)
        }
    }

    // MARK: Apple Health (written there by Fitdays)

    private let health = HKHealthStore()
    private var lastSync: Date?

    /// Adds weigh-ins from the last 60 days that Fitdays (or any scale) saved to Apple Health.
    func syncFromHealth() async {
        guard HKHealthStore.isHealthDataAvailable() else { return }
        if let last = lastSync, Date().timeIntervalSince(last) < 120 { return }
        lastSync = Date()

        let fatType = HKQuantityType(.bodyFatPercentage)
        let types: [HKQuantityType] = [HKQuantityType(.bodyMass), fatType, HKQuantityType(.leanBodyMass), HKQuantityType(.bodyMassIndex)]
        try? await health.requestAuthorization(toShare: [], read: Set(types))

        let since = Calendar.current.date(byAdding: .day, value: -60, to: Date())!
        func samples(_ type: HKQuantityType) async -> [HKQuantitySample] {
            let d = HKSampleQueryDescriptor(
                predicates: [.quantitySample(type: type, predicate: HKQuery.predicateForSamples(withStart: since, end: Date()))],
                sortDescriptors: [SortDescriptor(\.startDate, order: .reverse)], limit: 200)
            return (try? await d.result(for: health)) ?? []
        }
        let fats = await samples(fatType)
        guard !fats.isEmpty else { return }
        let weights = await samples(HKQuantityType(.bodyMass))
        let leans = await samples(HKQuantityType(.leanBodyMass))
        let bmis = await samples(HKQuantityType(.bodyMassIndex))
        func near(_ list: [HKQuantitySample], _ date: Date) -> HKQuantitySample? {
            list.filter { abs($0.startDate.timeIntervalSince(date)) < 10 * 60 }
                .min { abs($0.startDate.timeIntervalSince(date)) < abs($1.startDate.timeIntervalSince(date)) }
        }
        let skipped = Set((UserDefaults.standard.array(forKey: "bodyScans_skipped") as? [Double] ?? []).map { Int($0) })

        for f in fats.reversed() {
            let date = f.startDate
            if skipped.contains(Int(date.timeIntervalSince1970)) { continue }
            // already have this weigh-in (from Health or a Fitdays report)
            if scans.contains(where: { abs($0.date.timeIntervalSince(date)) < 15 * 60 }) { continue }
            var scan = BodyScan(date: date)
            scan.source = "Apple Health"
            scan.bodyFat = (f.quantity.doubleValue(for: .percent()) * 1000).rounded() / 10
            scan.weight = near(weights, date).map { ($0.quantity.doubleValue(for: .gramUnit(with: .kilo)) * 100).rounded() / 100 }
            scan.fatFreeMass = near(leans, date).map { ($0.quantity.doubleValue(for: .gramUnit(with: .kilo)) * 10).rounded() / 10 }
            scan.bmi = near(bmis, date).map { ($0.quantity.doubleValue(for: .count()) * 10).rounded() / 10 }
            if let w = scan.weight, let bf = scan.bodyFat { scan.fatMass = (w * bf).rounded() / 100 }
            add(scan)
        }
    }
}

// MARK: - Reading a Fitdays report image

enum FitdaysReader {
    struct Box: Sendable { let text: String; let rect: CGRect }   // image pixels, origin top-left

    /// Reads all text on the (very tall) report image, in slices so small numbers stay sharp.
    static func boxes(in image: UIImage) async -> [Box] {
        guard let cg = image.cgImage else { return [] }
        return await Task.detached(priority: .userInitiated) { () -> [Box] in
            let W = CGFloat(cg.width), H = CGFloat(cg.height)
            let sliceH = min(H, W * 1.3)
            let step = sliceH * 0.85
            var found: [Box] = []
            var top: CGFloat = 0
            while top < H {
                let h = min(sliceH, H - top)
                guard let slice = cg.cropping(to: CGRect(x: 0, y: top, width: W, height: h)) else { break }
                let request = VNRecognizeTextRequest()
                request.recognitionLevel = .accurate
                request.usesLanguageCorrection = false
                request.revision = VNRecognizeTextRequestRevision3
                request.recognitionLanguages = ["zh-Hans", "en-US"]
                try? VNImageRequestHandler(cgImage: slice, options: [:]).perform([request])
                for obs in request.results ?? [] {
                    guard let text = obs.topCandidates(1).first?.string else { continue }
                    let r = obs.boundingBox
                    let rect = CGRect(x: r.minX * W, y: top + (1 - r.maxY) * h, width: r.width * W, height: r.height * h)
                    // the slices overlap: skip text already read from the slice above
                    if found.contains(where: { $0.text == text && abs($0.rect.midY - rect.midY) < rect.height }) { continue }
                    found.append(Box(text: text, rect: rect))
                }
                if top + h >= H { break }
                top += step
            }
            return found.sorted { $0.rect.minY < $1.rect.minY }
        }.value
    }

    static func key(_ s: String) -> String {
        s.lowercased().filter { !" .…-_:：".contains($0) }
    }

    static func number(_ s: String) -> Double? {
        guard let r = s.range(of: #"\d+(?:\.\d+)?"#, options: .regularExpression) else { return nil }
        return Double(s[r])
    }

    /// Turns the report's text into a BodyScan. Returns nil if it doesn't look like a Fitdays report.
    static func parse(_ boxes: [Box], fallbackDate: Date) -> BodyScan? {
        func labels(_ names: [String], prefix: Bool = false) -> [Box] {
            boxes.filter { b in
                let k = key(b.text)
                return names.contains { prefix ? k.hasPrefix($0) : k == $0 }
            }
        }
        /// The grid tiles put the number right under the label.
        /// The value straight under a label: the tile's own number, not the neighbouring tile's.
        func belowWithLabel(_ names: [String], prefix: Bool = false, wantsNumber: Bool = true) -> (Box, Box)? {
            for label in labels(names, prefix: prefix) {
                let h = max(label.rect.height, 8)
                let candidates = boxes.filter { b in
                    b.rect.midY > label.rect.maxY && b.rect.minY < label.rect.maxY + h * 4
                        && b.rect.maxX > label.rect.minX - label.rect.width * 0.6
                        && b.rect.minX < label.rect.maxX + label.rect.width * 0.6
                        && (wantsNumber ? number(b.text) != nil : (number(b.text) == nil && b.text.count > 2))
                }
                // closest underneath, counting sideways distance twice as much as height
                let best = candidates.min { a, b in
                    let da = abs(a.rect.midX - label.rect.midX) * 2 + (a.rect.minY - label.rect.maxY)
                    let db = abs(b.rect.midX - label.rect.midX) * 2 + (b.rect.minY - label.rect.maxY)
                    return da < db
                }
                if let best { return (best, label) }
            }
            return nil
        }
        func below(_ names: [String], prefix: Bool = false, wantsNumber: Bool = true) -> Box? {
            belowWithLabel(names, prefix: prefix, wantsNumber: wantsNumber)?.0
        }
        func value(_ names: [String], prefix: Bool = false) -> Double? {
            guard let found = belowWithLabel(names, prefix: prefix) else { return nil }
            return numberNear(found.0, x: found.1.rect.midX)
        }

        var scan = BodyScan(date: reportDate(boxes) ?? fallbackDate)
        scan.weight = value(["weight", "体重"])
        scan.bmi = value(["bmi"])
        scan.bodyFat = value(["bodyfat", "体脂率"])
        scan.fatMass = value(["fatmass", "脂肪量", "脂肪重量"])
        scan.muscleRate = value(["musclerate", "肌肉率"])
        scan.muscleMass = value(["musclemass", "肌肉量"])
        scan.skeletalMuscle = value(["skeletalmusc", "骨骼肌"], prefix: true)
        scan.boneMass = value(["bonemass", "骨量", "骨盐量"])
        scan.protein = value(["protein", "蛋白质"])
        scan.bodyWater = value(["bodywater", "水分", "体水分"])
        scan.subcutaneousFat = value(["subcutaneou", "皮下脂肪"], prefix: true)
        scan.visceralFat = value(["visceralfat", "内脏脂肪"])
        scan.bodyAge = value(["bodyage", "身体年龄"])
        scan.whr = value(["whr", "腰臀比"])
        scan.bmr = value(["bmr", "基础代谢"])
        scan.fatFreeMass = value(["fatfree", "去脂体重"], prefix: true)
        scan.idealWeight = value(["idealbody", "理想体重"], prefix: true)
        scan.bodyType = below(["bodytype", "体型"], wantsNumber: false)?.text
        // "Recommended target weight   57.0kg" sits on the same row
        if let t = boxes.first(where: { key($0.text).hasPrefix("recommendedtarget") }) {
            scan.targetWeight = boxes.first(where: {
                $0.rect.minX > t.rect.maxX && abs($0.rect.midY - t.rect.midY) < t.rect.height && number($0.text) != nil
            }).flatMap { number($0.text) }
        }

        // Segments. Each body part has a line like "• Standard | 2.2kg | 101.8%". They always come
        // in the same order (Left Arm, Right Arm, Trunk, Left Leg, Right Leg), first for Muscle then
        // for Fat, so read those lines in order. (The part names themselves often come out with the
        // little icon glued on, e.g. "G Left Arm", so they're only used as a back-up.)
        let segmentRows = segmentRowFrames(boxes)
        let order = BodySegment.allCases
        for (i, row) in segmentRows.prefix(10).enumerated() {
            var v = segmentValue(row.text)
            if v.percent == nil {
                // The % may have been read a little higher or lower than the rest of its line
                let h = row.maxY - row.minY
                let near = boxes.filter { $0.rect.midY > row.minY - h * 0.8 && $0.rect.midY < row.maxY + h * 0.8 }
                    .sorted { $0.rect.minX < $1.rect.minX }.map(\.text).joined(separator: " ")
                v.percent = segmentValue(near).percent
            }
            if i < 5 { scan.muscle[order[i]] = v } else { scan.fat[order[i - 5]] = v }
        }

        // Back-up: find each part's name and read the line under it
        if segmentRows.count < 10 {
            func isLabel(_ b: Box, _ seg: BodySegment) -> Bool {
                let k = key(b.text)
                return k.count <= 14 && seg.labels.contains { k.contains($0) }
            }
            for seg in BodySegment.allCases {
                let hits = boxes.filter { isLabel($0, seg) }
                for (i, label) in hits.prefix(2).enumerated() {
                    if i == 0 && scan.muscle[seg] != nil { continue }
                    if i == 1 && scan.fat[seg] != nil { continue }
                    let h = max(label.rect.height, 8)
                    let near = boxes.filter { b in
                        b.rect.midY > label.rect.minY && b.rect.minY < label.rect.maxY + h * 2.6
                            && b.rect.minX > label.rect.minX - h * 3
                            && !BodySegment.allCases.contains { isLabel(b, $0) }
                    }.sorted { $0.rect.minX < $1.rect.minX }
                    let v = segmentValue(near.map(\.text).joined(separator: " "))
                    guard v.kg != nil || v.percent != nil else { continue }
                    if i == 0 { scan.muscle[seg] = v } else { scan.fat[seg] = v }
                }
            }
        }
        // Last resort: a missing % is worked out from the other arm/leg (same standard), marked ≈
        func fillFromPartner(_ values: inout [BodySegment: SegmentValue]) {
            for (a, b) in [(BodySegment.leftArm, BodySegment.rightArm), (.leftLeg, .rightLeg)] {
                for (me, other) in [(a, b), (b, a)] {
                    guard var v = values[me], v.percent == nil, let kg = v.kg,
                          let o = values[other], let op = o.percent, let ok = o.kg, ok > 0 else { continue }
                    v.percent = (kg * op / ok * 10).rounded() / 10
                    v.estimated = true
                    values[me] = v
                }
            }
        }
        fillFromPartner(&scan.muscle)
        fillFromPartner(&scan.fat)

        // The header shows when the report was shared; the small time under the weight is
        // when you actually weighed in, so use that.
        if let measured = measurementTime(boxes, sharedAt: scan.date) { scan.date = measured }

        return scan.filledCount >= 3 ? scan : nil
    }

    /// Text grouped into lines (left to right), top to bottom.
    static func rows(_ boxes: [Box]) -> [String] { rowFrames(boxes).map(\.text) }

    /// The "• Standard | 2.4kg | 107.5%" lines, top to bottom (5 for Muscle, then 5 for Fat).
    static func segmentRowFrames(_ boxes: [Box]) -> [Row] {
        rowFrames(boxes).filter { row in
            let l = row.text.lowercased()
            let hasStatus = ["standard", "high", "low", "excellent", "insufficient", "normal", "标准", "偏高", "偏低", "正常", "不足"]
                .contains { l.contains($0) }
            // the % isn't required here: it's sometimes read on a slightly different line
            return hasStatus
                && row.text.range(of: #"\d+(?:\.\d+)?\s*kg"#, options: [.regularExpression, .caseInsensitive]) != nil
        }
    }

    /// Reads a report image: all the text, then a sharper second look at any body-part %
    /// that couldn't be read the first time.
    static func read(_ image: UIImage, fallbackDate: Date) async -> BodyScan? {
        let found = await boxes(in: image)
        guard var scan = parse(found, fallbackDate: fallbackDate) else { return nil }
        guard let cg = image.cgImage else { return scan }
        let rows = segmentRowFrames(found)
        let order = BodySegment.allCases
        for (i, row) in rows.prefix(10).enumerated() {
            let seg = order[i % 5]
            let muscle = i < 5
            guard let v = muscle ? scan.muscle[seg] : scan.fat[seg], v.percent == nil || v.estimated == true else { continue }
            if let p = await zoomedPercent(cg, row: row) {
                var fixed = v
                fixed.percent = p
                fixed.estimated = nil
                if muscle { scan.muscle[seg] = fixed } else { scan.fat[seg] = fixed }
            }
        }
        return scan
    }

    /// Crops the right half of one line, enlarges it 3×, and reads just the % there.
    private static func zoomedPercent(_ cg: CGImage, row: Row) async -> Double? {
        await Task.detached(priority: .userInitiated) { () -> Double? in
            let W = CGFloat(cg.width), H = CGFloat(cg.height)
            let h = max(row.maxY - row.minY, 10)
            let rect = CGRect(x: W * 0.5, y: max(0, row.minY - h * 0.7), width: W * 0.5,
                              height: min(H - max(0, row.minY - h * 0.7), h * 2.4)).integral
            guard rect.width > 4, rect.height > 4, let crop = cg.cropping(to: rect) else { return nil }
            let scale: CGFloat = 3
            let size = CGSize(width: rect.width * scale, height: rect.height * scale)
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            let big = UIGraphicsImageRenderer(size: size, format: format).image { ctx in
                UIColor.white.setFill(); ctx.fill(CGRect(origin: .zero, size: size))
                UIImage(cgImage: crop).draw(in: CGRect(origin: .zero, size: size))
            }
            guard let bigCG = big.cgImage else { return nil }
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.usesLanguageCorrection = false
            request.recognitionLanguages = ["en-US"]
            try? VNImageRequestHandler(cgImage: bigCG, options: [:]).perform([request])
            let text = (request.results ?? [])
                .sorted { $0.boundingBox.minX < $1.boundingBox.minX }
                .compactMap { $0.topCandidates(1).first?.string }
                .joined(separator: " ")
            // the number right before the %; "2.4kg" in the crop is skipped
            let afterKg = text.range(of: #"kg"#, options: .caseInsensitive).map { String(text[$0.upperBound...]) } ?? text
            guard let pct = afterKg.firstIndex(of: "%") else { return nil }
            let digits = String(afterKg[..<pct].map { $0 == "O" || $0 == "o" ? "0" : $0 }
                .filter { $0.isNumber || $0 == "." })
            var parts = digits.split(separator: ".", omittingEmptySubsequences: true)
            if parts.count > 2 { parts = [parts.dropLast().joined()[...], parts.last!] }
            guard let p = Double(parts.joined(separator: ".")), (20...600).contains(p) else { return nil }
            return p
        }.value
    }

    struct Row { let text: String; let minY: CGFloat; let maxY: CGFloat }

    static func rowFrames(_ boxes: [Box]) -> [Row] {
        var lines: [[Box]] = []
        for b in boxes.sorted(by: { $0.rect.midY < $1.rect.midY }) {
            if let first = lines.last?.first,
               abs(b.rect.midY - first.rect.midY) < max(b.rect.height, first.rect.height) * 0.6 {
                lines[lines.count - 1].append(b)
            } else {
                lines.append([b])
            }
        }
        return lines.map { line in
            Row(text: line.sorted { $0.rect.minX < $1.rect.minX }.map(\.text).joined(separator: " "),
                minY: line.map(\.rect.minY).min() ?? 0, maxY: line.map(\.rect.maxY).max() ?? 0)
        }
    }

    /// When text recognition glues two tiles' numbers into one box ("59.7% 42.4kg"),
    /// pick the number that sits closest to the label above it.
    static func numberNear(_ box: Box, x: CGFloat) -> Double? {
        let text = box.text as NSString
        let re = try! NSRegularExpression(pattern: #"\d+(?:\.\d+)?"#)
        let matches = re.matches(in: box.text, range: NSRange(location: 0, length: text.length))
        guard matches.count > 1, text.length > 0 else { return number(box.text) }
        let best = matches.min { a, b in
            func pos(_ m: NSTextCheckingResult) -> CGFloat {
                box.rect.minX + box.rect.width * CGFloat(m.range.location + m.range.length / 2) / CGFloat(text.length)
            }
            return abs(pos(a) - x) < abs(pos(b) - x)
        }
        return best.flatMap { Double(text.substring(with: $0.range)) }
    }

    static func segmentValue(_ text: String) -> SegmentValue {
        var v = SegmentValue()
        var afterKg = Substring(text)
        if let r = text.range(of: #"\d+(?:\.\d+)?\s*kg"#, options: [.regularExpression, .caseInsensitive]) {
            v.kg = number(String(text[r]))
            afterKg = text[r.upperBound...]
        }
        // The % often comes out broken up, e.g. "107. 5%" or "10 7.5%": join every digit between
        // the kg value and the % sign.
        if let pct = afterKg.firstIndex(of: "%") {
            let raw = afterKg[..<pct].map { $0 == "O" || $0 == "o" ? "0" : $0 }    // O read for 0
                .filter { $0.isNumber || $0 == "." || $0 == "," }
            let cleaned = String(raw).replacingOccurrences(of: ",", with: ".")
            var parts = cleaned.split(separator: ".", omittingEmptySubsequences: true)
            if parts.count > 2 { parts = [parts.dropLast().joined()[...], parts.last!] }
            if let p = Double(parts.joined(separator: ".")), (20...600).contains(p) { v.percent = p }
        }
        if v.percent == nil, let r = text.range(of: #"\d+(?:\.\d+)?\s*%"#, options: .regularExpression),
           let p = number(String(text[r])), (20...600).contains(p) {
            v.percent = p
        }
        return v
    }

    /// The "15:34" under the big weight number, on the day of the report.
    static func measurementTime(_ boxes: [Box], sharedAt: Date) -> Date? {
        for b in boxes.prefix(30) {
            let t = b.text.trimmingCharacters(in: .whitespaces)
            guard t.range(of: #"^\d{1,2}:\d{2}$"#, options: .regularExpression) != nil else { continue }
            let parts = t.split(separator: ":").compactMap { Int($0) }
            guard parts.count == 2, parts[0] < 24, parts[1] < 60 else { continue }
            let cal = Calendar.current
            guard var d = cal.date(bySettingHour: parts[0], minute: parts[1], second: 0, of: sharedAt) else { continue }
            if d > sharedAt.addingTimeInterval(60) { d = cal.date(byAdding: .day, value: -1, to: d) ?? d }   // weighed before midnight
            return d
        }
        return nil
    }

    /// "Nov.13,2026 17:38" on the report header.
    static func reportDate(_ boxes: [Box]) -> Date? {
        let pattern = #"([A-Za-z]{3})[a-z]*\.?\s*(\d{1,2}),\s*(\d{4})\s+(\d{1,2}):(\d{2})"#
        for b in boxes.prefix(25) {
            guard let r = b.text.range(of: pattern, options: .regularExpression) else { continue }
            let s = String(b.text[r])
            let f = DateFormatter()
            f.locale = Locale(identifier: "en_US_POSIX")
            for fmt in ["MMM.d,yyyy HH:mm", "MMM.dd,yyyy HH:mm", "MMM d,yyyy HH:mm", "MMM d, yyyy HH:mm"] {
                f.dateFormat = fmt
                if let d = f.date(from: s) { return d }
            }
        }
        return nil
    }
}

// MARK: - Colours

enum BodyLevel {
    case low, standard, high
    static func of(_ seg: BodySegment, _ v: SegmentValue?, muscle: Bool) -> BodyLevel? {
        guard let p = v?.percent else { return nil }
        let range = seg.standardRange(muscle: muscle)
        return p < range.lowerBound ? .low : (p > range.upperBound ? .high : .standard)
    }
    func color(muscle: Bool) -> Color {
        switch self {
        case .low: return .blue
        case .standard: return .green
        case .high: return muscle ? .teal : .red
        }
    }
    var label: String {
        switch self { case .low: "Low"; case .standard: "Standard"; case .high: "High" }
    }
}

// MARK: - Body figure

/// One body part, drawn in a 120 × 260 design space and scaled to fit.
/// Facing you, like Fitdays: the person's right side is on your left.
private struct BodyPartShape: Shape {
    enum Part { case head, neck, trunk, rightArm, leftArm, rightLeg, leftLeg, muscleLines }
    let part: Part

    func path(in rect: CGRect) -> Path {
        var p = Path()
        switch part {
        case .head:
            p.addEllipse(in: CGRect(x: 47, y: 5, width: 26, height: 32))
        case .neck:
            p.move(to: pt(54, 33)); p.addLine(to: pt(66, 33))
            p.addLine(to: pt(68, 47)); p.addLine(to: pt(52, 47)); p.closeSubpath()
        case .trunk:
            trunk(&p)
        case .rightArm: arm(&p, mirrored: false)
        case .leftArm: arm(&p, mirrored: true)
        case .rightLeg: leg(&p, mirrored: false)
        case .leftLeg: leg(&p, mirrored: true)
        case .muscleLines:
            // chest
            p.move(to: pt(44, 61)); p.addQuadCurve(to: pt(59, 70), control: pt(50, 72))
            p.move(to: pt(76, 61)); p.addQuadCurve(to: pt(61, 70), control: pt(70, 72))
            // centre line and abs
            p.move(to: pt(60, 70)); p.addLine(to: pt(60, 122))
            for y in [86.0, 98, 110] {
                p.move(to: pt(51, y)); p.addQuadCurve(to: pt(59, y), control: pt(55, y + 2))
                p.move(to: pt(61, y)); p.addQuadCurve(to: pt(69, y), control: pt(65, y + 2))
            }
            // shoulders
            p.move(to: pt(37, 60)); p.addQuadCurve(to: pt(30, 82), control: pt(30, 66))
            p.move(to: pt(83, 60)); p.addQuadCurve(to: pt(90, 82), control: pt(90, 66))
            // thighs and knees
            p.move(to: pt(47, 150)); p.addQuadCurve(to: pt(50, 194), control: pt(44, 172))
            p.move(to: pt(73, 150)); p.addQuadCurve(to: pt(70, 194), control: pt(76, 172))
            p.move(to: pt(44, 200)); p.addQuadCurve(to: pt(54, 200), control: pt(49, 204))
            p.move(to: pt(76, 200)); p.addQuadCurve(to: pt(66, 200), control: pt(71, 204))
            // calves
            p.move(to: pt(45, 212)); p.addQuadCurve(to: pt(47, 236), control: pt(42, 224))
            p.move(to: pt(75, 212)); p.addQuadCurve(to: pt(73, 236), control: pt(78, 224))
        }
        let s = min(rect.width / 120, rect.height / 260)
        let dx = rect.minX + (rect.width - 120 * s) / 2
        let dy = rect.minY + (rect.height - 260 * s) / 2
        return p.applying(CGAffineTransform(a: s, b: 0, c: 0, d: s, tx: dx, ty: dy))
    }

    private func pt(_ x: Double, _ y: Double) -> CGPoint { CGPoint(x: x, y: y) }

    private func trunk(_ p: inout Path) {
        p.move(to: pt(50, 44))
        p.addCurve(to: pt(36, 53), control1: pt(45, 45), control2: pt(39, 48))      // trapezius
        p.addCurve(to: pt(38, 74), control1: pt(37, 59), control2: pt(37, 67))      // to armpit
        p.addCurve(to: pt(44, 104), control1: pt(40, 86), control2: pt(44, 96))     // ribs to waist
        p.addCurve(to: pt(39, 132), control1: pt(44, 114), control2: pt(39, 122))   // hip
        p.addCurve(to: pt(60, 142), control1: pt(45, 138), control2: pt(54, 142))
        p.addCurve(to: pt(81, 132), control1: pt(66, 142), control2: pt(75, 138))
        p.addCurve(to: pt(76, 104), control1: pt(81, 122), control2: pt(76, 114))
        p.addCurve(to: pt(82, 74), control1: pt(76, 96), control2: pt(80, 86))
        p.addCurve(to: pt(84, 53), control1: pt(83, 67), control2: pt(83, 59))
        p.addCurve(to: pt(70, 44), control1: pt(81, 48), control2: pt(75, 45))
        p.closeSubpath()
    }

    private func arm(_ p: inout Path, mirrored: Bool) {
        func q(_ x: Double, _ y: Double) -> CGPoint { CGPoint(x: mirrored ? 120 - x : x, y: y) }
        p.move(to: q(35, 53))
        p.addCurve(to: q(27, 72), control1: q(30, 55), control2: q(28, 60))     // shoulder cap
        p.addCurve(to: q(23, 104), control1: q(26, 82), control2: q(24, 94))    // upper arm
        p.addCurve(to: q(20, 138), control1: q(22, 116), control2: q(20, 128))  // forearm
        p.addCurve(to: q(23, 153), control1: q(19, 145), control2: q(20, 152))  // hand
        p.addCurve(to: q(29, 140), control1: q(27, 154), control2: q(29, 148))
        p.addCurve(to: q(31, 106), control1: q(29, 128), control2: q(30, 116))  // inner forearm
        p.addCurve(to: q(37, 75), control1: q(32, 96), control2: q(35, 84))     // inner upper arm
        p.closeSubpath()
    }

    private func leg(_ p: inout Path, mirrored: Bool) {
        func q(_ x: Double, _ y: Double) -> CGPoint { CGPoint(x: mirrored ? 120 - x : x, y: y) }
        p.move(to: q(39, 133))
        p.addCurve(to: q(38, 178), control1: q(37, 148), control2: q(37, 164))  // outer thigh
        p.addCurve(to: q(42, 204), control1: q(39, 190), control2: q(41, 197))  // knee
        p.addCurve(to: q(41, 232), control1: q(44, 214), control2: q(40, 222))  // calf
        p.addCurve(to: q(45, 252), control1: q(42, 242), control2: q(44, 248))  // ankle
        p.addCurve(to: q(56, 256), control1: q(46, 257), control2: q(53, 258))  // foot
        p.addCurve(to: q(55, 249), control1: q(58, 254), control2: q(56, 251))
        p.addCurve(to: q(54, 228), control1: q(54, 243), control2: q(53, 236))  // inner calf
        p.addCurve(to: q(56, 204), control1: q(55, 220), control2: q(56, 212))  // inner knee
        p.addCurve(to: q(59, 160), control1: q(57, 190), control2: q(59, 174))  // inner thigh
        p.addLine(to: q(59.5, 143))
        p.addCurve(to: q(39, 133), control1: q(54, 142), control2: q(45, 139))
        p.closeSubpath()
    }
}

struct BodyFigure: View {
    let scan: BodyScan
    let muscleMode: Bool

    private func color(_ seg: BodySegment) -> Color {
        let values = muscleMode ? scan.muscle : scan.fat
        return BodyLevel.of(seg, values[seg], muscle: muscleMode)?.color(muscle: muscleMode) ?? .gray
    }

    private func part(_ shape: BodyPartShape.Part, _ seg: BodySegment) -> some View {
        let c = color(seg)
        return BodyPartShape(part: shape)
            .fill(LinearGradient(colors: [c.opacity(0.95), c.opacity(0.55)], startPoint: .top, endPoint: .bottom))
            .overlay(BodyPartShape(part: shape).stroke(Color.white.opacity(0.55), lineWidth: 0.8))
    }

    var body: some View {
        VStack(spacing: 6) {
            ZStack {
                BodyPartShape(part: .neck).fill(Color.secondary.opacity(0.3))
                BodyPartShape(part: .head).fill(Color.secondary.opacity(0.3))
                part(.rightLeg, .rightLeg)
                part(.leftLeg, .leftLeg)
                part(.rightArm, .rightArm)
                part(.leftArm, .leftArm)
                part(.trunk, .trunk)
                if muscleMode {
                    BodyPartShape(part: .muscleLines)
                        .stroke(Color.white.opacity(0.45), style: StrokeStyle(lineWidth: 0.9, lineCap: .round))
                }
            }
            .frame(width: 112, height: 236)
            .overlay(alignment: .bottomLeading) { Text("R").font(.system(size: 9, weight: .semibold)).foregroundStyle(.secondary) }
            .overlay(alignment: .bottomTrailing) { Text("L").font(.system(size: 9, weight: .semibold)).foregroundStyle(.secondary) }

            HStack(spacing: 8) {
                legend(.low)
                legend(.standard)
                legend(.high)
            }
        }
        .animation(.easeInOut(duration: 0.25), value: muscleMode)
    }

    private func legend(_ level: BodyLevel) -> some View {
        HStack(spacing: 3) {
            Circle().fill(level.color(muscle: muscleMode)).frame(width: 6, height: 6)
            Text(level.label).font(.system(size: 9)).foregroundStyle(.secondary)
        }
    }
}

// MARK: - Today card

struct BodyCompositionCard: View {
    @ObservedObject private var store = BodyScanStore.shared
    @State private var muscleMode = false
    @State private var showDetails = false
    @State private var pick: PhotosPickerItem?
    @State private var importing = false
    @State private var message: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Image(systemName: "figure.stand").foregroundStyle(.teal)
                Text("Body Composition").font(.headline)
                Spacer()
                if let s = store.latest {
                    Text(s.date.formatted(.dateTime.month(.abbreviated).day()) + (s.fromHealth ? " · Health" : ""))
                        .font(.caption).foregroundStyle(.secondary)
                }
                PhotosPicker(selection: $pick, matching: .images) {
                    Image(systemName: importing ? "hourglass" : "plus.circle.fill").font(.title3)
                }
                .disabled(importing)
            }

            if store.latest != nil {
              if let s = store.latestWithSegments {
                Picker("", selection: $muscleMode) {
                    Text("Fat").tag(false)
                    Text("Muscle").tag(true)
                }
                .pickerStyle(.segmented)

                HStack(alignment: .top, spacing: 14) {
                    BodyFigure(scan: s, muscleMode: muscleMode)
                    VStack(alignment: .leading, spacing: 7) {
                        ForEach(BodySegment.allCases) { seg in
                            segmentRow(seg, s)
                        }
                    }
                }
                if s.id != store.latest?.id {
                    Text("Body parts from your Fitdays report of \(s.date.formatted(.dateTime.month(.abbreviated).day())).")
                        .font(.caption2).foregroundStyle(.secondary)
                }
              }

                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 3), spacing: 8) {
                    metric("Body fat", \.bodyFat, "%", lowerIsBetter: true)
                    metric("Muscle", \.muscleRate, "%", lowerIsBetter: false)
                    metric("Weight", \.weight, "kg", lowerIsBetter: true)
                    metric("Fat mass", \.fatMass, "kg", lowerIsBetter: true)
                    metric("Muscle mass", \.muscleMass, "kg", lowerIsBetter: false)
                    metric("Visceral fat", \.visceralFat, "", lowerIsBetter: true)
                }

                Button { showDetails = true } label: {
                    HStack {
                        Text("All measurements & history").font(.subheadline)
                        Spacer()
                        Image(systemName: "chevron.right").font(.caption)
                    }
                }
            } else {
                Text("Turn on Apple Health in Fitdays to have weigh-ins appear here by themselves. For muscle and fat of each body part: in Fitdays, open a measurement → Share → Kelly Life.")
                    .font(.subheadline).foregroundStyle(.secondary)
            }

            if let message {
                Text(message).font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding()
        .background(.regularMaterial)
        .cornerRadius(16)
        .sheet(isPresented: $showDetails) { BodyCompositionDetailView() }
        .task {
            await store.importShared()
            await store.syncFromHealth()
        }
        .onChange(of: pick) { _, item in
            guard let item else { return }
            Task { await importReport(item) }
        }
    }

    private func segmentRow(_ seg: BodySegment, _ s: BodyScan) -> some View {
        let v = (muscleMode ? s.muscle : s.fat)[seg]
        let level = BodyLevel.of(seg, v, muscle: muscleMode)
        return HStack(spacing: 6) {
            Circle().fill(level?.color(muscle: muscleMode) ?? .gray).frame(width: 7, height: 7)
            Text(seg.title).font(.caption).frame(width: 64, alignment: .leading)
            Text(v?.kg.map { String(format: "%.1f kg", $0) } ?? "–").font(.caption).monospacedDigit()
                .frame(width: 46, alignment: .trailing)
            Text(v?.percent.map { String(format: (v?.estimated == true ? "≈" : "") + "%.0f%%", $0) } ?? "").font(.caption2).foregroundStyle(.secondary)
                .monospacedDigit()
        }
    }

    private func metric(_ title: String, _ field: KeyPath<BodyScan, Double?>, _ unit: String, lowerIsBetter: Bool) -> some View {
        let t = store.trend(field)
        let value = t.value, previous = t.previous
        return VStack(spacing: 2) {
            Text(title).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
            Text(value.map { formatted($0) + unit } ?? "–").font(.subheadline).fontWeight(.semibold).monospacedDigit()
            if let v = value, let p = previous, abs(v - p) >= 0.05 {
                let better = lowerIsBetter ? v < p : v > p
                Text((v > p ? "▲ " : "▼ ") + formatted(abs(v - p)))
                    .font(.caption2).foregroundStyle(better ? .green : .orange)
            } else {
                Text(" ").font(.caption2)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 6)
        .background(Color.secondary.opacity(0.08))
        .cornerRadius(10)
    }

    private func formatted(_ v: Double) -> String {
        v == v.rounded() && v >= 10 ? String(format: "%.0f", v) : String(format: "%.1f", v)
    }

    private func importReport(_ item: PhotosPickerItem) async {
        importing = true; message = "Reading report…"
        defer { importing = false; pick = nil }
        guard let data = try? await item.loadTransferable(type: Data.self), let image = UIImage(data: data) else {
            message = "Couldn't open that image."; return
        }
        guard let scan = await FitdaysReader.read(image, fallbackDate: Date()) else {
            message = "That doesn't look like a Fitdays report. Use Share → Save Image in Fitdays."; return
        }
        store.add(scan)
        let segs = scan.muscle.count + scan.fat.count
        message = "Added \(scan.date.formatted(date: .abbreviated, time: .shortened)) · \(scan.filledCount + segs) values read."
    }
}

// MARK: - Details & history

struct BodyCompositionDetailView: View {
    @ObservedObject private var store = BodyScanStore.shared
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                if let s = store.latest {
                    Section("Latest · \(s.date.formatted(date: .abbreviated, time: .shortened))") {
                        row("Weight", s.weight, "kg")
                        row("BMI", s.bmi, "")
                        row("Body fat", s.bodyFat, "%")
                        row("Fat mass", s.fatMass, "kg")
                        row("Subcutaneous fat", s.subcutaneousFat, "%")
                        row("Visceral fat", s.visceralFat, "")
                        row("Muscle rate", s.muscleRate, "%")
                        row("Muscle mass", s.muscleMass, "kg")
                        row("Skeletal muscle", s.skeletalMuscle, "%")
                        row("Fat-free mass", s.fatFreeMass, "kg")
                        row("Bone mass", s.boneMass, "kg")
                        row("Protein", s.protein, "%")
                        row("Body water", s.bodyWater, "%")
                        row("Waist-hip ratio", s.whr, "")
                        row("BMR", s.bmr, "kcal")
                        row("Body age", s.bodyAge, "")
                        row("Ideal weight", s.idealWeight, "kg")
                        row("Target weight", s.targetWeight, "kg")
                        if let t = s.bodyType {
                            LabeledContent("Body type", value: t)
                        }
                    }
                }

                if store.scans.count >= 2 {
                    Section("Body fat & muscle over time") {
                        Chart {
                            ForEach(store.scans) { s in
                                if let f = s.bodyFat {
                                    LineMark(x: .value("Date", s.date), y: .value("%", f), series: .value("Kind", "Body fat"))
                                        .foregroundStyle(.red)
                                    PointMark(x: .value("Date", s.date), y: .value("%", f)).foregroundStyle(.red)
                                }
                                if let m = s.muscleRate {
                                    LineMark(x: .value("Date", s.date), y: .value("%", m), series: .value("Kind", "Muscle"))
                                        .foregroundStyle(.teal)
                                    PointMark(x: .value("Date", s.date), y: .value("%", m)).foregroundStyle(.teal)
                                }
                            }
                        }
                        .chartForegroundStyleScale(["Body fat": Color.red, "Muscle": Color.teal])
                        .frame(height: 180)
                    }
                }

                Section("History") {
                    ForEach(store.scans) { s in
                        HStack {
                            VStack(alignment: .leading, spacing: 1) {
                                Text(s.date.formatted(date: .abbreviated, time: .shortened)).font(.subheadline)
                                Text(s.fromHealth ? "Apple Health" : "Fitdays report").font(.caption2).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Text([s.weight.map { String(format: "%.1f kg", $0) },
                                  s.bodyFat.map { String(format: "fat %.1f%%", $0) },
                                  s.muscleRate.map { String(format: "muscle %.1f%%", $0) }]
                                .compactMap { $0 }.joined(separator: " · "))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .onDelete { idx in idx.map { store.scans[$0] }.forEach(store.delete) }
                }
            }
            .navigationTitle("Body Composition")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
    }

    @ViewBuilder
    private func row(_ title: String, _ value: Double?, _ unit: String) -> some View {
        if let v = value {
            LabeledContent(title) {
                Text((v == v.rounded() && v >= 100 ? String(format: "%.0f", v) : String(format: "%.1f", v))
                     + (unit.isEmpty ? "" : " \(unit)")).monospacedDigit()
            }
        }
    }
}
