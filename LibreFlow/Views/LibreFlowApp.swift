import SwiftUI
import WebKit

@main
struct LibreFlowApp: App {
    @StateObject private var model = AppModel()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            TabView(selection: $model.tab) {
                AnalysisView(tag: 0, title: "Latest Activity")
                    .tabItem { Label("Latest Activity", systemImage: "figure.run") }.tag(0)
                AnalysisView(tag: 1, title: "Analysis")
                    .tabItem { Label("Analysis", systemImage: "chart.xyaxis.line") }.tag(1)
                AnalysisView(tag: 4, title: "Running Plan")
                    .tabItem { Label("Running Plan", systemImage: "calendar") }.tag(4)
                AnalysisView(tag: 2, title: "All Activities")
                    .tabItem { Label("All Activities", systemImage: "list.bullet") }.tag(2)
                SettingsView()
                    .tabItem { Label("Settings", systemImage: "gearshape") }.tag(3)
            }
            .onChange(of: model.tab) { _, t in model.showPageView(forTab: t) }
            // back in the foreground (possibly days later): let the page recompute what depends on today's date
            .onChange(of: scenePhase) { _, p in if p == .active { model.webView.evaluateJavaScript("window.appResume && appResume(); 0") } }
            .environmentObject(model)
            .environmentObject(model.sync)
            .environmentObject(StravaClient.shared)
            // a sheet attached here sits outside the .environmentObject scope above: pass the objects explicitly
            .sheet(item: $model.stravaTarget) { t in
                StravaExportView(trainingId: t.id, toStrava: t.toStrava).environmentObject(model).environmentObject(StravaClient.shared)
            }
            .sheet(item: $model.shareURL) { s in ShareSheet(items: [s.url]) { done in model.shared(s, completed: done) } }
            .overlay { BusyOverlay(text: model.busy, detail: model.pageStatus) }
            .overlay(alignment: .top) { ToastView(text: model.toast) }
            .animation(.easeInOut(duration: 0.2), value: model.busy)
            .animation(.easeInOut(duration: 0.25), value: model.toast)
            .sheet(isPresented: $model.planToWatch) { PlanToWatchView().environmentObject(model).environmentObject(model.sync) }
        }
    }
}

/// One of the four page tabs. They share a single web view, which moves into the visible tab.
struct AnalysisView: View {
    let tag: Int
    let title: String
    @EnvironmentObject var model: AppModel

    var body: some View {
        NavigationStack {
            WebSlot(webView: model.webView, active: model.tab == tag)
                .ignoresSafeArea(edges: .bottom)
                .navigationTitle(title)
                .navigationBarTitleDisplayMode(.inline)
                .syncControls(logButton: true)
        }
    }
}

/// Container that takes the shared web view as soon as its tab is the active one.
struct WebSlot: UIViewRepresentable {
    let webView: WKWebView
    let active: Bool
    func makeUIView(context: Context) -> UIView { UIView() }
    func updateUIView(_ v: UIView, context: Context) {
        v.subviews.filter { $0 !== webView }.forEach { $0.removeFromSuperview() }   // e.g. an old web view after "Delete all data"
        guard active, webView.superview !== v else { return }
        webView.removeFromSuperview()
        webView.frame = v.bounds
        webView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        v.addSubview(webView)
    }
}

struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]
    var done: ((Bool) -> Void)? = nil
    func makeUIViewController(context: Context) -> UIActivityViewController {
        let c = UIActivityViewController(activityItems: items, applicationActivities: nil)
        c.completionWithItemsHandler = { _, completed, _, _ in done?(completed) }
        return c
    }
    func updateUIViewController(_ c: UIActivityViewController, context: Context) {}
}

/// Covers the screen while a slow action runs, so a tap visibly did something.
struct BusyOverlay: View {
    let text: String?
    let detail: String
    var body: some View {
        if let text {
            ZStack {
                Color.black.opacity(0.25).ignoresSafeArea()
                VStack(spacing: 12) {
                    ProgressView().controlSize(.large)
                    Text(text).font(.headline)
                    if !detail.isEmpty { Text(detail).font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center) }
                }
                .padding(24).frame(maxWidth: 300)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
            }
            .transition(.opacity)
        }
    }
}

/// Short confirmation at the top of the screen.
struct ToastView: View {
    let text: String?
    var body: some View {
        if let text {
            let problem = text.hasPrefix("Could") || text.contains("not saved")
            Label(text, systemImage: problem ? "exclamationmark.circle.fill" : "checkmark.circle.fill")
                .font(.subheadline).padding(.horizontal, 16).padding(.vertical, 10)
                .background(.regularMaterial, in: Capsule())
                .shadow(radius: 4).padding(.top, 8).padding(.horizontal)
                .transition(.move(edge: .top).combined(with: .opacity))
        }
    }
}
