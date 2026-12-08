import SwiftUI
import WebKit
import SafariServices

// ─────────────────────────────────────────────────────────────────────────────
// BU Shuttle (the BUS, incl. the 1BU "BU Bus" route) on the Today tab.
//
// The card finds the stop nearest to you, shows how far the next bus is, when it arrives
// and when to leave (BUShuttleLive.swift). "Live" opens BU's own TransLoc map.
//
// Main app target only.
// ─────────────────────────────────────────────────────────────────────────────

enum BUShuttleLinks {
    static let liveMap = URL(string: "https://bu.transloc.com/routes")!
    static let schedules = URL(string: "https://www.bu.edu/thebus/")!
}

// MARK: - Today card

struct BUShuttleCard: View {
    @ObservedObject private var live = BUShuttleLive.shared
    @State private var showMap = false
    @State private var showNext = false
    @State private var showSchedule = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                Text("🚌").font(.title2)
                    .frame(width: 40, height: 40)
                    .background(Color.red.opacity(0.12))
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                VStack(alignment: .leading, spacing: 2) {
                    Text(live.route?.name ?? "BU Shuttle").font(.headline).lineLimit(1)
                    Text(live.stop.map { "Stop: \($0.name)" } ?? serviceNote)
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
                Button { showSchedule = true } label: {
                    Image(systemName: "calendar").font(.subheadline)
                        .padding(9).background(Color.secondary.opacity(0.12)).clipShape(Circle())
                }
                .buttonStyle(.plain)
                Button { showMap = true } label: {
                    Label("Live", systemImage: "location.fill")
                        .font(.subheadline).fontWeight(.semibold)
                        .padding(.horizontal, 12).padding(.vertical, 8)
                        .background(Color.red).foregroundStyle(.white)
                        .clipShape(Capsule())
                }
                .buttonStyle(.plain)
            }

            // Live map right on the card (pinch to zoom, tap the corner button for full screen)
            ShuttleMap(interactive: false)
                .frame(height: 210)
                .clipShape(RoundedRectangle(cornerRadius: 12))
                .overlay(alignment: .topTrailing) {
                    Button { showNext = true } label: {
                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                            .font(.caption).padding(7)
                            .background(.ultraThinMaterial).clipShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .padding(8)
                }
                .overlay(alignment: .bottomLeading) {
                    if live.route != nil && live.routeVehicles.isEmpty && !live.loading {
                        Text("No buses on the route right now")
                            .font(.caption2).padding(.horizontal, 8).padding(.vertical, 4)
                            .background(.ultraThinMaterial).clipShape(Capsule()).padding(8)
                    }
                }

            // Next bus, walk and when to leave
            Button { showNext = true } label: {
                HStack(spacing: 10) {
                    if let a = live.advice {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(a.headline).font(.title3).fontWeight(.bold)
                                .foregroundStyle(a.urgent ? .red : .green)
                            Text(a.detail).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if let bus = nearestBus {
                            VStack(alignment: .trailing, spacing: 2) {
                                Text("Bus is").font(.caption2).foregroundStyle(.secondary)
                                Text(live.distanceText(bus)).font(.subheadline).fontWeight(.semibold)
                            }
                        }
                    } else {
                        Text(live.problem ?? (live.loading ? "Finding your stop…" : "No buses heading to your stop right now"))
                            .font(.subheadline).foregroundStyle(.secondary)
                        Spacer()
                    }
                    Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
                }
                .padding(10)
                .background(Color.secondary.opacity(0.08))
                .clipShape(RoundedRectangle(cornerRadius: 12))
            }
            .buttonStyle(.plain)
        }
        .padding()
        .background(.regularMaterial)
        .cornerRadius(16)
        .task {
            // keep the card fresh while Today is on screen
            while !Task.isCancelled {
                await live.refresh()
                try? await Task.sleep(for: .seconds(30))
            }
        }
        .fullScreenCover(isPresented: $showMap) { BUShuttleMapView() }
        .sheet(isPresented: $showNext) { BUShuttleNextView() }
        .sheet(isPresented: $showSchedule) { SafariView(url: BUShuttleLinks.schedules).ignoresSafeArea() }
    }

    private var nearestBus: Double? {
        live.routeVehicles.compactMap { live.distanceToStop($0) }.min()
    }

    /// A rough hint only; the live map shows what is actually running.
    private var serviceNote: String {
        let wd = Calendar.current.component(.weekday, from: Date())   // 1 = Sunday
        return (2...6).contains(wd) ? "1BU runs weekdays" : "1BU is a weekday route"
    }
}

// MARK: - Live map

struct BUShuttleMapView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var reloadToken = 0
    @State private var isLoading = true

    var body: some View {
        NavigationStack {
            ZStack {
                WebPage(url: BUShuttleLinks.liveMap, reloadToken: reloadToken, isLoading: $isLoading)
                    .ignoresSafeArea(edges: .bottom)
                if isLoading { ProgressView() }
            }
            .navigationTitle("BU Shuttle · Live")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        Button { reloadToken += 1 } label: { Label("Refresh", systemImage: "arrow.clockwise") }
                        Link(destination: BUShuttleLinks.schedules) { Label("Schedules (bu.edu)", systemImage: "calendar") }
                        Link(destination: BUShuttleLinks.liveMap) { Label("Open in Safari", systemImage: "safari") }
                    } label: { Image(systemName: "ellipsis.circle") }
                }
            }
        }
    }
}

/// The TransLoc page in a web view. Website data is kept, so your chosen route is remembered.
private struct WebPage: UIViewRepresentable {
    let url: URL
    let reloadToken: Int
    @Binding var isLoading: Bool

    func makeCoordinator() -> Coordinator { Coordinator(isLoading: $isLoading) }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        let view = WKWebView(frame: .zero, configuration: config)
        view.navigationDelegate = context.coordinator
        view.allowsBackForwardNavigationGestures = true
        view.load(URLRequest(url: url))
        context.coordinator.lastToken = reloadToken
        return view
    }

    func updateUIView(_ view: WKWebView, context: Context) {
        if context.coordinator.lastToken != reloadToken {
            context.coordinator.lastToken = reloadToken
            view.reload()
        }
    }

    @MainActor final class Coordinator: NSObject, WKNavigationDelegate {
        var isLoading: Binding<Bool>
        var lastToken = 0
        init(isLoading: Binding<Bool>) { self.isLoading = isLoading }
        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) { isLoading.wrappedValue = true }
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { isLoading.wrappedValue = false }
        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { isLoading.wrappedValue = false }
        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            isLoading.wrappedValue = false
        }
    }
}

/// bu.edu schedule pages in Safari's in-app viewer.
private struct SafariView: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context: Context) -> SFSafariViewController { SFSafariViewController(url: url) }
    func updateUIViewController(_ vc: SFSafariViewController, context: Context) {}
}
