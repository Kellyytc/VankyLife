import SwiftUI
import Combine

// ─────────────────────────────────────────────────────────────────────────────
// Today widgets: every section of the Today tab is a widget you can move, add or remove.
// Open it with the grid button at the top left of Today.
// Order and choices are saved on the phone.
//
// Main app target only.
// ─────────────────────────────────────────────────────────────────────────────

enum TodayModule: String, CaseIterable, Identifiable, Codable {
    case calories, celebrations, energy, fasting, ai, exercise, macros, meals,
         todo, events, shuttle, finance, weight, body, health
    var id: String { rawValue }

    var title: String {
        switch self {
        case .calories: "Calorie ring"
        case .celebrations: "Anniversaries"
        case .energy: "Energy"
        case .fasting: "Fasting clock"
        case .ai: "Ask Kelly AI"
        case .exercise: "Exercise bonus"
        case .macros: "Carbs, protein & fat"
        case .meals: "Today's meals"
        case .todo: "To-Do"
        case .events: "Upcoming events"
        case .shuttle: "BU Shuttle"
        case .finance: "Finance this month"
        case .weight: "Weight trend"
        case .body: "Body composition"
        case .health: "Apple Health"
        }
    }

    var icon: String {
        switch self {
        case .calories: "flame.fill"
        case .celebrations: "gift.fill"
        case .energy: "bolt.heart.fill"
        case .fasting: "timer"
        case .ai: "sparkles"
        case .exercise: "figure.run"
        case .macros: "chart.pie.fill"
        case .meals: "fork.knife"
        case .todo: "checklist"
        case .events: "calendar"
        case .shuttle: "bus.fill"
        case .finance: "dollarsign.circle.fill"
        case .weight: "scalemass.fill"
        case .body: "figure.stand"
        case .health: "heart.fill"
        }
    }

    var color: Color {
        switch self {
        case .calories, .exercise: .green
        case .celebrations: .pink
        case .energy: .mint
        case .fasting: .purple
        case .ai: .pink
        case .macros, .meals: .orange
        case .todo: .blue
        case .events: .indigo
        case .shuttle, .health: .red
        case .finance: .green
        case .weight: .blue
        case .body: .teal
        }
    }

    /// Shown only when there's something to show
    var note: String? {
        switch self {
        case .celebrations: "Only on anniversary days"
        case .exercise: "When Apple Health has active calories"
        case .meals: "Once you've logged a meal today"
        case .events: "When you have upcoming events"
        default: nil
        }
    }
}

@MainActor
final class TodayLayout: ObservableObject {
    static let shared = TodayLayout()

    @Published private(set) var order: [TodayModule]
    @Published private(set) var hidden: Set<TodayModule>

    private let orderKey = "today.order"
    private let hiddenKey = "today.hidden"

    var visible: [TodayModule] { order.filter { !hidden.contains($0) } }
    var removed: [TodayModule] { order.filter { hidden.contains($0) } }

    private init() {
        let d = UserDefaults.standard
        var o = (d.stringArray(forKey: orderKey) ?? []).compactMap(TodayModule.init(rawValue:))
        // widgets added in later versions go to the end
        for m in TodayModule.allCases where !o.contains(m) { o.append(m) }
        order = o
        var h = Set((d.stringArray(forKey: hiddenKey) ?? []).compactMap(TodayModule.init(rawValue:)))
        // carry over the earlier on/off switches
        for (m, key) in [(TodayModule.fasting, "today.widget.fasting"), (.shuttle, "today.widget.shuttle"), (.body, "today.widget.body")]
        where d.object(forKey: key) != nil {
            if !d.bool(forKey: key) { h.insert(m) }
            d.removeObject(forKey: key)
        }
        hidden = h
        save()
    }

    private func save() {
        UserDefaults.standard.set(order.map(\.rawValue), forKey: orderKey)
        UserDefaults.standard.set(hidden.map(\.rawValue), forKey: hiddenKey)
    }

    func hide(_ m: TodayModule) { hidden.insert(m); save() }

    /// Puts a removed widget back, at the bottom of Today.
    func show(_ m: TodayModule) {
        hidden.remove(m)
        order.removeAll { $0 == m }
        order.append(m)
        save()
    }

    /// Moves among the visible widgets; removed ones keep their spot in `order`.
    func moveVisible(from source: IndexSet, to destination: Int) {
        var v = visible
        v.move(fromOffsets: source, toOffset: destination)
        order = v + removed
        save()
    }

    func reset() {
        order = TodayModule.allCases
        hidden = []
        save()
    }
}

// MARK: - Edit screen

struct TodayWidgetsView: View {
    @ObservedObject private var layout = TodayLayout.shared
    @Environment(\.dismiss) private var dismiss
    @State private var confirmReset = false

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(layout.visible) { m in row(m) }
                        .onMove { layout.moveVisible(from: $0, to: $1) }
                        .onDelete { idx in
                            let items = idx.map { layout.visible[$0] }
                            withAnimation { items.forEach(layout.hide) }
                        }
                } header: {
                    Text("On Today")
                } footer: {
                    Text("Drag ≡ to change the order. Tap ⊖ to remove.")
                }

                if !layout.removed.isEmpty {
                    Section("More widgets") {
                        ForEach(layout.removed) { m in
                            HStack {
                                Button { withAnimation { layout.show(m) } } label: {
                                    Image(systemName: "plus.circle.fill").font(.title3)
                                        .foregroundStyle(.white, .green)
                                }
                                .buttonStyle(.plain)
                                row(m)
                            }
                        }
                    }
                }

                Section {
                    Button("Reset to default", role: .destructive) { confirmReset = true }
                }
            }
            .environment(\.editMode, .constant(.active))
            .navigationTitle("Today widgets")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .confirmationDialog("Show all widgets in the original order?", isPresented: $confirmReset, titleVisibility: .visible) {
                Button("Reset", role: .destructive) { withAnimation { layout.reset() } }
            }
        }
    }

    private func row(_ m: TodayModule) -> some View {
        HStack(spacing: 12) {
            Image(systemName: m.icon)
                .font(.subheadline).foregroundStyle(.white)
                .frame(width: 28, height: 28)
                .background(m.color.gradient)
                .clipShape(RoundedRectangle(cornerRadius: 7))
            VStack(alignment: .leading, spacing: 1) {
                Text(m.title)
                if let note = m.note { Text(note).font(.caption2).foregroundStyle(.secondary) }
            }
        }
    }
}
