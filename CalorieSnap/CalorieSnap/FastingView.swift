import SwiftUI
import Combine
import UserNotifications

// ─────────────────────────────────────────────────────────────────────────────
// Intermittent fasting clock (16:8 by default; 14:10, 18:6 and 20:4 too) for Today.
//
// Tap "Start fast" after your last meal, "End fast" at your first meal. The clock shows
// how long you've fasted, when you can eat, and how long your eating window has left.
// Reminders: when the fast goal is reached, 30 min before the eating window closes,
// and when it closes. Forgot to tap? Change the start or end time afterwards.
//
// Main app target only.
// ─────────────────────────────────────────────────────────────────────────────

// MARK: - Model

struct FastRecord: Identifiable, Codable, Hashable {
    var id = UUID()
    var start: Date
    var end: Date
    var goalHours: Double
    var hours: Double { end.timeIntervalSince(start) / 3600 }
    var metGoal: Bool { hours >= goalHours - 0.01 }
}

@MainActor
final class FastingStore: ObservableObject {
    static let shared = FastingStore()

    static let plans: [Double] = [14, 16, 18, 20]

    @Published var goalHours: Double = 16 { didSet { save(); reschedule() } }
    @Published var fastStart: Date? { didSet { save() } }     // set while fasting
    @Published var eatStart: Date? { didSet { save() } }      // set while the eating window is open
    @Published var history: [FastRecord] = [] { didSet { save() } }

    private let key = "fasting_v1"
    private var loading = false

    private struct Saved: Codable {
        var goalHours: Double
        var fastStart: Date?
        var eatStart: Date?
        var history: [FastRecord]
    }

    private init() {
        loading = true
        if let d = UserDefaults.standard.data(forKey: key), let s = try? JSONDecoder().decode(Saved.self, from: d) {
            goalHours = s.goalHours; fastStart = s.fastStart; eatStart = s.eatStart; history = s.history
        }
        loading = false
    }

    private func save() {
        guard !loading else { return }
        let s = Saved(goalHours: goalHours, fastStart: fastStart, eatStart: eatStart, history: Array(history.prefix(200)))
        if let d = try? JSONEncoder().encode(s) { UserDefaults.standard.set(d, forKey: key) }
    }

    var eatHours: Double { 24 - goalHours }
    var planName: String { "\(Int(goalHours)):\(Int(eatHours))" }
    var isFasting: Bool { fastStart != nil }

    // MARK: Actions

    func startFast(at date: Date = Date()) {
        fastStart = min(date, Date())
        eatStart = nil
        reschedule()
    }

    func endFast(at date: Date = Date()) {
        guard let start = fastStart else { return }
        let end = max(min(date, Date()), start)
        history.insert(FastRecord(start: start, end: end, goalHours: goalHours), at: 0)
        fastStart = nil
        eatStart = end
        reschedule()
    }

    func cancelFast() { fastStart = nil; reschedule() }

    func setEatStart(_ date: Date) { eatStart = min(date, Date()); reschedule() }

    func delete(_ r: FastRecord) { history.removeAll { $0.id == r.id } }

    /// When the eating window has ended but no fast was started, this is when it should have begun.
    var suggestedFastStart: Date? {
        guard fastStart == nil, let eat = eatStart else { return nil }
        let close = eat.addingTimeInterval(eatHours * 3600)
        return close < Date() ? close : nil
    }

    /// Days in a row (ending today or yesterday) with a fast that met its goal.
    var streak: Int {
        let cal = Calendar.current
        let metDays = Set(history.filter(\.metGoal).map { cal.startOfDay(for: $0.end) })
        var day = cal.startOfDay(for: Date())
        if !metDays.contains(day) { day = cal.date(byAdding: .day, value: -1, to: day)! }
        var n = 0
        while metDays.contains(day) {
            n += 1
            day = cal.date(byAdding: .day, value: -1, to: day)!
        }
        return n
    }

    /// Longest fast that ended on each of the last 7 days (oldest first).
    var lastWeek: [(day: Date, hours: Double)] {
        let cal = Calendar.current
        let today = cal.startOfDay(for: Date())
        return (0..<7).reversed().map { back in
            let day = cal.date(byAdding: .day, value: -back, to: today)!
            let h = history.filter { cal.isDate($0.end, inSameDayAs: day) }.map(\.hours).max() ?? 0
            return (day, h)
        }
    }

    // MARK: Reminders

    private let ids = ["fast.goal", "fast.closeSoon", "fast.closed"]

    func reschedule() {
        guard !loading else { return }
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: ids)
        var items: [(String, Date, String, String)] = []
        if let start = fastStart {
            items.append(("fast.goal", start.addingTimeInterval(goalHours * 3600),
                          "\(Int(goalHours)) hours done 🎉", "Your fast is complete. Your \(Int(eatHours))-hour eating window can start."))
        } else if let eat = eatStart {
            let close = eat.addingTimeInterval(eatHours * 3600)
            items.append(("fast.closeSoon", close.addingTimeInterval(-30 * 60),
                          "Eating window closes in 30 min", "Last chance for a meal before your \(Int(goalHours))-hour fast."))
            items.append(("fast.closed", close,
                          "Time to start fasting", "Your eating window has closed. Open Kelly Life to start the fast timer."))
        }
        let future = items.filter { $0.1 > Date() }
        guard !future.isEmpty else { return }
        center.requestAuthorization(options: [.alert, .sound]) { granted, _ in
            guard granted else { return }
            for (id, date, title, body) in future {
                let content = UNMutableNotificationContent()
                content.title = title
                content.body = body
                content.sound = .default
                let trigger = UNTimeIntervalNotificationTrigger(timeInterval: max(1, date.timeIntervalSinceNow), repeats: false)
                center.add(UNNotificationRequest(identifier: id, content: content, trigger: trigger))
            }
        }
    }
}

// MARK: - Formatting

private func hms(_ seconds: TimeInterval) -> String {
    let s = max(0, Int(seconds))
    return String(format: "%d:%02d:%02d", s / 3600, (s % 3600) / 60, s % 60)
}

private func hm(_ seconds: TimeInterval) -> String {
    let m = max(0, Int(seconds / 60))
    return m >= 60 ? "\(m / 60)h \(m % 60)m" : "\(m)m"
}

private func clock(_ d: Date) -> String { d.formatted(date: .omitted, time: .shortened) }

// MARK: - The clock dial

/// A 24-hour dial: the fasting part of the day in purple, the eating window in green,
/// the progress of the current phase as a bright arc, and a dot at "now".
private struct FastingDial: View {
    let now: Date
    let phaseStart: Date
    let phaseLength: TimeInterval
    let fasting: Bool
    let fastHours: Double

    private let fastColor = Color.purple
    private let eatColor = Color.green

    /// Angle on a 24h dial (midnight at the top).
    private func fraction(_ d: Date) -> Double {
        let c = Calendar.current.dateComponents([.hour, .minute, .second], from: d)
        return (Double(c.hour ?? 0) * 3600 + Double(c.minute ?? 0) * 60 + Double(c.second ?? 0)) / 86400
    }

    var body: some View {
        let progress = min(max(now.timeIntervalSince(phaseStart) / phaseLength, 0), 1)
        // the full day pattern: a fast of fastHours followed by the eating window
        let fastBegin = fasting ? fraction(phaseStart) : fraction(phaseStart.addingTimeInterval(phaseLength))
        let fastSpan = fastHours / 24

        ZStack {
            // day pattern
            Circle().stroke(eatColor.opacity(0.18), lineWidth: 14)
            arc(from: fastBegin, span: fastSpan).stroke(fastColor.opacity(0.22), style: StrokeStyle(lineWidth: 14, lineCap: .butt))

            // current phase progress
            arc(from: fraction(phaseStart), span: progress * phaseLength / 86400)
                .stroke(fasting ? fastColor : eatColor, style: StrokeStyle(lineWidth: 14, lineCap: .round))

            // hour ticks
            ForEach(0..<24) { h in
                Capsule()
                    .fill(Color.secondary.opacity(h % 6 == 0 ? 0.7 : 0.3))
                    .frame(width: h % 6 == 0 ? 2 : 1, height: h % 6 == 0 ? 7 : 4)
                    .offset(y: -55)
                    .rotationEffect(.degrees(Double(h) / 24 * 360))
            }
            ForEach([0, 6, 12, 18], id: \.self) { h in
                Text(h == 0 ? "12a" : h == 12 ? "12p" : h == 6 ? "6a" : "6p")
                    .font(.system(size: 8)).foregroundStyle(.secondary)
                    .offset(x: 45 * sin(Double(h) / 24 * 2 * .pi), y: -45 * cos(Double(h) / 24 * 2 * .pi))
            }

            // now
            Circle().fill(.white).frame(width: 9, height: 9)
                .overlay(Circle().stroke(fasting ? fastColor : eatColor, lineWidth: 2))
                .offset(y: -68)
                .rotationEffect(.degrees(fraction(now) * 360))
        }
        .padding(7)
    }

    private func arc(from start: Double, span: Double) -> some Shape {
        Circle().trim(from: 0, to: max(0.0001, min(span, 1))).rotation(.degrees(start * 360 - 90))
    }
}

// MARK: - Today card

struct FastingClockCard: View {
    @ObservedObject private var store = FastingStore.shared
    @State private var editing: EditTarget?
    @State private var showHistory = false

    enum EditTarget: String, Identifiable { case fastStart, fastEnd, eatStart; var id: String { rawValue } }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            TimelineView(.periodic(from: .now, by: 1)) { context in
                content(now: context.date)
            }
            weekBars
        }
        .padding()
        .background(.regularMaterial)
        .cornerRadius(16)
        .sheet(item: $editing) { target in FastingTimeEditor(target: target) }
        .sheet(isPresented: $showHistory) { FastingHistoryView() }
    }

    private var header: some View {
        HStack(spacing: 8) {
            Image(systemName: "timer").foregroundStyle(.purple)
            Text("Fasting").font(.headline)
            Menu {
                Picker("Plan", selection: $store.goalHours) {
                    ForEach(FastingStore.plans, id: \.self) { h in Text("\(Int(h)):\(Int(24 - h))").tag(h) }
                }
            } label: {
                HStack(spacing: 2) {
                    Text(store.planName).font(.caption).fontWeight(.semibold)
                    Image(systemName: "chevron.down").font(.system(size: 8, weight: .bold))
                }
                .padding(.horizontal, 8).padding(.vertical, 3)
                .background(Color.purple.opacity(0.15)).foregroundStyle(.purple)
                .clipShape(Capsule())
            }
            Spacer()
            if store.streak > 0 {
                Text("🔥 \(store.streak)").font(.caption).fontWeight(.semibold).foregroundStyle(.orange)
            }
            Menu {
                if store.isFasting {
                    Button { editing = .fastStart } label: { Label("Change start time", systemImage: "clock.arrow.circlepath") }
                    Button(role: .destructive) { store.cancelFast() } label: { Label("Cancel this fast", systemImage: "xmark") }
                } else if store.eatStart != nil {
                    Button { editing = .eatStart } label: { Label("Change when I ate", systemImage: "clock.arrow.circlepath") }
                    Button { editing = .fastEnd } label: { Label("Start fast at a past time", systemImage: "clock.badge.checkmark") }
                } else {
                    Button { editing = .fastEnd } label: { Label("Start fast at a past time", systemImage: "clock.badge.checkmark") }
                }
                Button { showHistory = true } label: { Label("History", systemImage: "list.bullet") }
            } label: {
                Image(systemName: "ellipsis.circle").font(.title3).foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private func content(now: Date) -> some View {
        let goal = store.goalHours * 3600
        let eat = store.eatHours * 3600

        if let start = store.fastStart {
            let elapsed = now.timeIntervalSince(start)
            let done = elapsed >= goal
            HStack(spacing: 16) {
                ZStack {
                    FastingDial(now: now, phaseStart: start, phaseLength: goal, fasting: true, fastHours: store.goalHours)
                    VStack(spacing: 1) {
                        Text(done ? "Done" : "Fasting").font(.caption2).foregroundStyle(.secondary)
                        Text(hms(elapsed)).font(.system(.title3, design: .rounded)).fontWeight(.bold).monospacedDigit()
                            .minimumScaleFactor(0.6).lineLimit(1)
                        Text("\(Int(min(elapsed / goal, 9.99) * 100))%").font(.caption2).foregroundStyle(.purple)
                    }
                    .frame(width: 76)
                }
                .frame(width: 150, height: 150)

                VStack(alignment: .leading, spacing: 8) {
                    if done {
                        Text("You can eat 🎉").font(.headline).foregroundStyle(.green)
                        Text("Goal reached at \(clock(start.addingTimeInterval(goal)))")
                            .font(.caption).foregroundStyle(.secondary)
                    } else {
                        Text("\(hm(goal - elapsed)) to go").font(.headline)
                        Text("Eat at \(clock(start.addingTimeInterval(goal)))").font(.caption).foregroundStyle(.secondary)
                    }
                    Text("Started \(clock(start))").font(.caption).foregroundStyle(.secondary)
                    Button { withAnimation { store.endFast() } } label: {
                        Text(done ? "End fast" : "End early")
                            .font(.subheadline).fontWeight(.semibold)
                            .frame(maxWidth: .infinity).padding(.vertical, 8)
                            .background(done ? Color.green : Color.secondary.opacity(0.2))
                            .foregroundStyle(done ? .white : .primary)
                            .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
        } else if let eatStart = store.eatStart, now.timeIntervalSince(eatStart) < eat {
            let left = eat - now.timeIntervalSince(eatStart)
            HStack(spacing: 16) {
                ZStack {
                    FastingDial(now: now, phaseStart: eatStart, phaseLength: eat, fasting: false, fastHours: store.goalHours)
                    VStack(spacing: 1) {
                        Text("Eating window").font(.caption2).foregroundStyle(.secondary)
                        Text(hms(left)).font(.system(.title3, design: .rounded)).fontWeight(.bold).monospacedDigit()
                            .minimumScaleFactor(0.6).lineLimit(1)
                        Text("left").font(.caption2).foregroundStyle(.green)
                    }
                    .frame(width: 76)
                }
                .frame(width: 150, height: 150)

                VStack(alignment: .leading, spacing: 8) {
                    Text("Eating window open").font(.headline).foregroundStyle(.green)
                    Text("Closes at \(clock(eatStart.addingTimeInterval(eat)))").font(.caption).foregroundStyle(.secondary)
                    if let last = store.history.first {
                        Text("Last fast: \(String(format: "%.1f", last.hours)) h \(last.metGoal ? "✓" : "")")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    startButton("Start fast now") { store.startFast() }
                }
            }
        } else {
            // Not fasting and no open eating window
            HStack(spacing: 16) {
                ZStack {
                    FastingDial(now: now, phaseStart: now, phaseLength: goal, fasting: true, fastHours: store.goalHours)
                    VStack(spacing: 2) {
                        Text("Ready").font(.caption2).foregroundStyle(.secondary)
                        Text(store.planName).font(.system(.title2, design: .rounded)).fontWeight(.bold)
                    }
                }
                .frame(width: 150, height: 150)

                VStack(alignment: .leading, spacing: 8) {
                    if let suggested = store.suggestedFastStart {
                        Text("Eating window closed").font(.headline)
                        Text("It closed at \(clock(suggested)).").font(.caption).foregroundStyle(.secondary)
                        startButton("Start from \(clock(suggested))") { store.startFast(at: suggested) }
                        Button("Start from now") { withAnimation { store.startFast() } }
                            .font(.caption)
                    } else {
                        Text("Not fasting").font(.headline)
                        Text("Start after your last meal. Done after \(Int(store.goalHours)) h, at \(clock(now.addingTimeInterval(goal))).")
                            .font(.caption).foregroundStyle(.secondary)
                        startButton("Start fast") { store.startFast() }
                    }
                }
            }
        }
    }

    private func startButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button { withAnimation { action() } } label: {
            Text(title).font(.subheadline).fontWeight(.semibold)
                .frame(maxWidth: .infinity).padding(.vertical, 8)
                .background(Color.purple).foregroundStyle(.white)
                .clipShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    /// Last 7 days: hours fasted against the goal line.
    private var weekBars: some View {
        let week = store.lastWeek
        let top = max(store.goalHours + 2, week.map(\.hours).max() ?? 0)
        return HStack(alignment: .bottom, spacing: 6) {
            ForEach(Array(week.enumerated()), id: \.offset) { _, d in
                VStack(spacing: 3) {
                    ZStack(alignment: .bottom) {
                        RoundedRectangle(cornerRadius: 3).fill(Color.secondary.opacity(0.12)).frame(height: 34)
                        RoundedRectangle(cornerRadius: 3)
                            .fill(d.hours >= store.goalHours - 0.01 ? Color.purple : Color.purple.opacity(0.4))
                            .frame(height: max(d.hours > 0 ? 3 : 0, 34 * d.hours / top))
                    }
                    Text(d.day.formatted(.dateTime.weekday(.narrow))).font(.system(size: 9)).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
            }
        }
        .overlay(alignment: .bottom) {
            // goal line
            GeometryReader { g in
                Rectangle().fill(Color.purple.opacity(0.5)).frame(height: 1)
                    .offset(y: 34 - 34 * store.goalHours / top)
                    .frame(width: g.size.width)
            }
            .frame(height: 34)
            .padding(.bottom, 14)
            .allowsHitTesting(false)
        }
    }
}

// MARK: - Fix a time

private struct FastingTimeEditor: View {
    let target: FastingClockCard.EditTarget
    @ObservedObject private var store = FastingStore.shared
    @Environment(\.dismiss) private var dismiss
    @State private var date = Date()

    var body: some View {
        NavigationStack {
            Form {
                DatePicker(label, selection: $date, in: Date().addingTimeInterval(-3 * 86400)...Date(),
                           displayedComponents: [.date, .hourAndMinute])
                    .datePickerStyle(.graphical)
            }
            .navigationTitle(label)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        switch target {
                        case .fastStart, .fastEnd: store.startFast(at: date)
                        case .eatStart: store.setEatStart(date)
                        }
                        dismiss()
                    }
                }
            }
            .onAppear {
                switch target {
                case .fastStart: date = store.fastStart ?? Date()
                case .eatStart: date = store.eatStart ?? Date()
                case .fastEnd: date = store.suggestedFastStart ?? Date()
                }
            }
        }
        .presentationDetents([.large])
    }

    private var label: String {
        switch target {
        case .fastStart: "Fast started at"
        case .fastEnd: "Start fast from"
        case .eatStart: "First meal at"
        }
    }
}

// MARK: - History

private struct FastingHistoryView: View {
    @ObservedObject private var store = FastingStore.shared
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                if !store.history.isEmpty {
                    Section {
                        let met = store.history.filter(\.metGoal).count
                        let avg = store.history.map(\.hours).reduce(0, +) / Double(store.history.count)
                        LabeledContent("Fasts", value: "\(store.history.count)")
                        LabeledContent("Goal reached", value: "\(met) (\(Int(Double(met) / Double(store.history.count) * 100))%)")
                        LabeledContent("Average", value: String(format: "%.1f h", avg))
                        LabeledContent("Longest", value: String(format: "%.1f h", store.history.map(\.hours).max() ?? 0))
                        LabeledContent("Current streak", value: "\(store.streak) day\(store.streak == 1 ? "" : "s")")
                    }
                }
                Section("Fasts") {
                    if store.history.isEmpty {
                        Text("Finished fasts show here.").foregroundStyle(.secondary)
                    }
                    ForEach(store.history) { r in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(r.end.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day()))
                                    .font(.subheadline)
                                Text("\(clock(r.start)) → \(clock(r.end))").font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Text(String(format: "%.1f h", r.hours)).monospacedDigit()
                                .foregroundStyle(r.metGoal ? .purple : .secondary)
                            Image(systemName: r.metGoal ? "checkmark.circle.fill" : "circle")
                                .foregroundStyle(r.metGoal ? .purple : .secondary)
                        }
                    }
                    .onDelete { idx in idx.map { store.history[$0] }.forEach(store.delete) }
                }
            }
            .navigationTitle("Fasting history")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
    }
}
