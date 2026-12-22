import Foundation
import WebKit
import SwiftUI

/// Shared app state: the analysis web view (kept alive across tabs), the watch sync, and sheets.
@MainActor
final class AppModel: NSObject, ObservableObject, WKScriptMessageHandler, WKNavigationDelegate, WKUIDelegate {
    @Published var stravaTarget: StravaTarget?
    @Published var planToWatch = false
    @Published var shareURL: ShareItem?
    /// A slow action in progress (backup, import, …): shown as a covering progress overlay
    @Published var busy: String?
    /// Short confirmation after an action, shown for a few seconds
    @Published var toast: String?
    private var toastTask: Task<Void, Never>?
    @Published var tab = 0
    /// Settings › Strava: show the To Strava button on runs (off by default)
    @Published var stravaEnabled = UserDefaults.standard.bool(forKey: "stravaEnabled") {
        didSet { UserDefaults.standard.set(stravaEnabled, forKey: "stravaEnabled"); pushStravaSetting() }
    }
    @Published var pageStatus = ""
    @Published var settings = PageSettings()
    @Published var shoes: [Shoe] = []
    @Published var shoeSports: [String] = []
    @Published var shoeDefaultKm = 400.0   // reminder for new shoes (Settings › Rules of thumb)
    @Published var editingShoe: Shoe?
    let sync = WatchSync()
    let store = TrainingStore.shared
    private(set) lazy var webView: WKWebView = makeWebView()
    private var pageReady = false

    struct StravaTarget: Identifiable { let id: String; var toStrava = false }
    struct ShareItem: Identifiable {
        let id = UUID(); let url: URL
        var what: String? = nil   // "Backup", "CSV file": confirmation after the share sheet closes
    }

    func showToast(_ text: String) {
        toast = text
        toastTask?.cancel()
        toastTask = Task { try? await Task.sleep(for: .seconds(4)); if !Task.isCancelled { toast = nil } }
    }
    /// Called when a share sheet closes: confirm whether the file was saved or sent.
    func shared(_ item: ShareItem, completed: Bool) {
        guard let what = item.what else { return }
        showToast(completed ? "\(what) saved." : "\(what) not saved (cancelled).")
    }
    /// Run a page command behind the progress overlay.
    func run(_ cmd: String, busy text: String) async {
        busy = text
        await pageCommand(cmd)
        if cmd != "backup" { busy = nil }   // the backup clears it when the ZIP is ready (or fails)
        else {
            Task { try? await Task.sleep(for: .seconds(120)); if busy == text { busy = nil } }   // safety net
        }
    }

    /// A pair of shoes as kept by the analysis page (window.appShoes / appSaveShoe / appDeleteShoe).
    struct Shoe: Identifiable, Equatable {
        var id = "", brand = "", model = "", name = "", from = "", display = ""
        var sports: [String] = ["RUNNING", "TRAIL_RUNNING", "TREADMILL_RUNNING"]
        var alertKm = 400.0, startKm = 0.0, km = 0.0
        var retired = false, runs = 0
        var last: String?
        init() {}
        init(_ d: [String: Any]) {
            id = d["id"] as? String ?? ""; brand = d["brand"] as? String ?? ""; model = d["model"] as? String ?? ""
            name = d["name"] as? String ?? ""; from = d["from"] as? String ?? ""; display = d["display"] as? String ?? ""
            sports = d["sports"] as? [String] ?? []; retired = d["retired"] as? Bool ?? false
            alertKm = (d["alertKm"] as? NSNumber)?.doubleValue ?? 0; startKm = (d["startKm"] as? NSNumber)?.doubleValue ?? 0
            km = (d["km"] as? NSNumber)?.doubleValue ?? 0; runs = (d["runs"] as? NSNumber)?.intValue ?? 0; last = d["last"] as? String
        }
        var values: [String: Any] {
            ["brand": brand, "model": model, "name": name, "from": from, "sports": sports, "alertKm": alertKm, "startKm": startKm, "retired": retired]
        }
    }

    /// Settings that live in the analysis page (read/written through window.appSettings / appSetSettings).
    struct PageSettings {
        var count = 0, isDemo = false, hrMaxFromProfile = false
        var hrMax = 0, hrRest = 0, aet = 0, ant = 0
        init() {}
        init(_ d: [String: Any]) {
            count = d["count"] as? Int ?? 0; isDemo = d["isDemo"] as? Bool ?? false
            hrMaxFromProfile = d["hrMaxFromProfile"] as? Bool ?? false
            hrMax = (d["hrMax"] as? NSNumber)?.intValue ?? 0; hrRest = (d["hrRest"] as? NSNumber)?.intValue ?? 0
            aet = (d["aet"] as? NSNumber)?.intValue ?? 0; ant = (d["ant"] as? NSNumber)?.intValue ?? 0
        }
    }

    override init() {
        super.init()
        store.upgradeSessionsIfNeeded()
        sync.onNewTrainings = { [weak self] _ in self?.importPending() }
    }

    private func makeWebView() -> WKWebView {
        let cfg = WKWebViewConfiguration()
        let ucc = WKUserContentController()
        ucc.add(WeakHandler(self), name: "libreflow")
        // hand the stored analysis data to the page before its script runs
        let stored = store.loadAnalysisStore() ?? ""
        let literal = (try? JSONSerialization.data(withJSONObject: [stored])).flatMap { String(data: $0, encoding: .utf8) } ?? "[\"\"]"
        ucc.addUserScript(WKUserScript(source: "window.__LIBREFLOW_STORE = \(literal)[0];", injectionTime: .atDocumentStart, forMainFrameOnly: true))
        cfg.userContentController = ucc
        let wv = WKWebView(frame: .zero, configuration: cfg)
        wv.navigationDelegate = self
        wv.uiDelegate = self   // show the page's alert() / confirm() as iOS alerts
        wv.isInspectable = true
        // privacy: the page may not load anything from the internet, except OpenStreetMap map tiles
        // (only requested when Settings › Privacy › Show map is on)
        WKContentRuleListStore.default().compileContentRuleList(
            forIdentifier: "no-network-but-map-tiles",
            encodedContentRuleList: #"[{"trigger":{"url-filter":"^(https?|wss?)://"},"action":{"type":"block"}},{"trigger":{"url-filter":"^https://tile\\.openstreetmap\\.org/"},"action":{"type":"ignore-previous-rules"}}]"#) { list, _ in
            if let list { wv.configuration.userContentController.add(list) }
            self.loadPage(wv)
        }
        return wv
    }

    private func loadPage(_ wv: WKWebView) {
        guard let url = Bundle.main.url(forResource: "index", withExtension: "html", subdirectory: "Web") else { return }
        wv.loadFileURL(url, allowingReadAccessTo: url.deletingLastPathComponent())
    }

    /// iOS may end the page's process while the app is in the background (memory). The page would come back blank
    /// or, after a reload, with the data handed over at app start. Build a fresh web view from the stored data instead;
    /// its didFinish hands over any trainings synced meanwhile.
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        guard webView === self.webView else { return }
        rebuildWebView()
    }

    private func rebuildWebView() {
        pageReady = false
        webView = makeWebView()
        objectWillChange.send()
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        pageReady = true
        showPageView(forTab: tab)
        pushStravaSetting()
        pushMapSetting()
        Task {
            await repairImported()
            importPending()
            await refreshSettings()
        }
    }

    /// Once: watch trainings handed over earlier but missing from the page's data (lost by a reload with an old copy
    /// of the data in app versions before 1.5.2) are handed over again. Trainings deleted on the page stay deleted;
    /// ones the page skips on purpose (e.g. a 1-minute accidental start) are skipped again, which is why this runs once.
    private func repairImported() async {
        let key = "importRepair1"
        guard !UserDefaults.standard.bool(forKey: key) else { return }
        let ids = store.importedIds().sorted()
        guard let missing = await call("return window.appMissing ? appMissing(ids) : null", ["ids": ids]) as? [String] else { return }
        store.forgetImported(missing)
        UserDefaults.standard.set(true, forKey: key)
    }

    /// Give the page every watch training it has not seen yet.
    func importPending() {
        guard pageReady else { return }
        let pending = store.pendingSessions()
        guard !pending.isEmpty,
              let arr = try? JSONSerialization.data(withJSONObject: pending.map(\.json)),
              let js = String(data: arr, encoding: .utf8) else { return }
        webView.evaluateJavaScript("appImport(\(js)); 0") { _, error in
            if error == nil { self.store.markImported(pending.map(\.id)) }
        }
    }

    // messages from the page: {cmd: "store"|"share"|"strava", …}
    func userContentController(_ ucc: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let m = message.body as? [String: Any], let cmd = m["cmd"] as? String else { return }
        switch cmd {
        case "store":
            store.saveAnalysisStore(m["text"] as? String ?? "")
            Task { await refreshShoes(); await refreshSettings() }   // keep the native Settings (shoe totals etc.) current
        case "rawPut":
            if let k = m["key"] as? String, let t = m["text"] as? String { store.putRaw(k, t) }
        case "rawGet":
            let text = (m["key"] as? String).flatMap { store.getRaw($0) }
            let req = (m["req"] as? NSNumber)?.intValue ?? 0
            Task { _ = try? await webView.callAsyncJavaScript("__rawReply(id, t)", arguments: ["id": req, "t": text ?? ""], contentWorld: .page) }
        case "rawDel":
            if let k = m["key"] as? String { store.deleteRaw(k) }
        case "rawClear":
            store.clearRaw()
        case "backup":
            let name = (m["name"] as? String ?? "libreflow-backup").replacingOccurrences(of: "/", with: "-")
            let summary = m["text"] as? String ?? "", store = self.store
            busy = "Making backup…"
            Task {
                let zip = await Task.detached { store.makeBackupZip(name: name, summary: summary) }.value   // keeps the progress overlay moving
                busy = nil
                if let zip {
                    let mb = ((try? zip.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) / 1_000_000
                    pageStatus = "Backup made: \(zip.lastPathComponent) (\(max(mb, 1)) MB)."
                    shareURL = ShareItem(url: zip, what: "Backup")
                } else {
                    pageStatus = "Could not make the backup."
                    showToast("Could not make the backup.")
                }
            }
        case "share":
            let name = (m["name"] as? String ?? "export.txt").replacingOccurrences(of: "/", with: "-")
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(name)
            try? (m["text"] as? String ?? "").write(to: url, atomically: true, encoding: .utf8)
            shareURL = ShareItem(url: url, what: name.hasSuffix(".csv") ? "CSV file" : "File")
        case "view":   // the page switched view itself (e.g. a run opened from All Runs)
            if let t = ["run": 0, "trends": 1, "runs": 2, "plan": 4][m["view"] as? String ?? ""], t != tab { tab = t }
        case "status":
            pageStatus = m["text"] as? String ?? ""
        case "planToWatch":
            planToWatch = true
        case "strava":
            if let id = m["id"] as? String { stravaTarget = StravaTarget(id: id, toStrava: m["toStrava"] as? Bool ?? false) }
        default: break
        }
    }

    // MARK: alert() and confirm() from the page

    private func presentAlert(_ message: String, cancellable: Bool, done: @escaping (Bool) -> Void) {
        let a = UIAlertController(title: nil, message: message, preferredStyle: .alert)
        if cancellable { a.addAction(UIAlertAction(title: "Cancel", style: .cancel) { _ in done(false) }) }
        a.addAction(UIAlertAction(title: "OK", style: cancellable && message.hasPrefix("Delete") ? .destructive : .default) { _ in done(true) })
        var top = UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first?.rootViewController
        while let p = top?.presentedViewController { top = p }
        guard let top else { done(false); return }
        top.present(a, animated: true)
    }
    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping () -> Void) {
        presentAlert(message, cancellable: false) { _ in completionHandler() }
    }
    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping (Bool) -> Void) {
        presentAlert(message, cancellable: true, done: completionHandler)
    }

    // MARK: calls into the page

    /// Settings › Privacy › Show map (default on): route on an OpenStreetMap map, or drawn without map tiles
    func pushMapSetting() {
        guard pageReady else { return }
        let on = UserDefaults.standard.object(forKey: "showMap") as? Bool ?? true
        webView.evaluateJavaScript("window.appSetMap && appSetMap(\(on)); 0")
    }

    func pushStravaSetting() {
        guard pageReady else { return }
        webView.evaluateJavaScript("window.appSetStrava && appSetStrava(\(stravaEnabled)); 0")
    }

    /// Show the page view that belongs to an app tab (0 Latest Activity, 1 Analysis, 2 All Activities, 4 Plan; 3 is Settings).
    func showPageView(forTab t: Int) {
        guard pageReady, let v = [0: "run", 1: "trends", 2: "runs", 4: "plan"][t] else { return }
        webView.evaluateJavaScript("showView('\(v)'); 0")
    }

    private func call(_ js: String, _ args: [String: Any] = [:]) async -> Any? {
        guard pageReady else { return nil }
        return try? await webView.callAsyncJavaScript(js, arguments: args, contentWorld: .page)
    }
    func refreshSettings() async {
        if let d = await call("return window.appSettings ? appSettings() : null") as? [String: Any] { settings = PageSettings(d) }
    }
    /// The next 7 days of the running plan as watch favorites (built by the analysis page).
    func planFavorites() async -> (sessions: [PlanFavorite], error: String?) {
        guard let d = await call("return window.appPlanFavorites ? appPlanFavorites() : null") as? [String: Any] else { return ([], "The running plan is not available.") }
        if let e = d["error"] as? String { return ([], e) }
        return ((d["sessions"] as? [[String: Any]] ?? []).compactMap(PlanFavorite.init), nil)
    }

    /// Settings › Routes › From a run: newest activities that have a GPS route in the raw data.
    struct RunChoice: Identifiable { var key: String, date: String, time: String, sport: String, km: Double; var id: String { key } }
    func routeRuns() async -> [RunChoice] {
        let list = (await call("return window.appRouteRuns ? appRouteRuns() : []") as? [[String: Any]] ?? []).compactMap { d -> RunChoice? in
            guard let k = d["key"] as? String else { return nil }
            return RunChoice(key: k, date: d["date"] as? String ?? "", time: d["time"] as? String ?? "", sport: d["sport"] as? String ?? "", km: (d["km"] as? NSNumber)?.doubleValue ?? 0)
        }
        let store = self.store   // reading ~150 raw files: off the main thread
        return await Task.detached { list.filter { store.getRaw($0.key)?.contains("\"route\":[[") == true } }.value
    }
    func runRoute(_ key: String) -> [[Double]]? {
        guard let t = store.getRaw(key), let o = try? JSONSerialization.jsonObject(with: Data(t.utf8)) as? [String: Any] else { return nil }
        return (o["route"] as? [[Any]])?.map { $0.map { ($0 as? NSNumber)?.doubleValue ?? .nan } }.filter { $0.count >= 3 && $0[1].isFinite && $0[2].isFinite }
    }

    // MARK: training zones (kept in the analysis page; see Settings › Training zones)
    struct Zones {
        var hr: [Int] = []          // 6 limits in bpm, ascending (zone n = hr[n-1] ... hr[n])
        var pace: [Int] = []        // 5 limits in s/km from slow to fast (zone 5 = faster than pace[4])
        var hrAuto = true, paceAuto = true
        var vdot: Double?
        var error: String?
        init() {}
        init(_ d: [String: Any]) {
            hr = (d["hr"] as? [NSNumber] ?? []).map(\.intValue)
            pace = (d["pace"] as? [NSNumber] ?? []).map(\.intValue)
            hrAuto = d["hrAuto"] as? Bool ?? true; paceAuto = d["paceAuto"] as? Bool ?? true
            vdot = (d["V"] as? NSNumber)?.doubleValue
            error = d["error"] as? String
        }
    }
    func loadZones() async -> Zones? {
        (await call("return window.appZones ? appZones() : null") as? [String: Any]).map(Zones.init)
    }
    /// nil = leave as is; .some(nil) = automatic; .some(limits) = set by hand. Returns the zones now in use (or an error).
    func setZones(hr: [Int]?? = nil, pace: [Int]?? = nil) async -> Zones? {
        var o: [String: Any] = [:]
        if let hr { o["hr"] = hr.map { $0 as Any } ?? NSNull() }
        if let pace { o["pace"] = pace.map { $0 as Any } ?? NSNull() }
        return (await call("return appSetZones(o)", ["o": o]) as? [String: Any]).map(Zones.init)
    }

    // MARK: rules of thumb (kept in the analysis page; see Settings › Rules of thumb)
    struct Thumb: Identifiable {
        var key: String, value: Double, def: Double, min: Double, max: Double, step: Double
        var unit: String, label: String, where_: String
        var id: String { key }
        init(_ d: [String: Any]) {
            func n(_ k: String) -> Double { (d[k] as? NSNumber)?.doubleValue ?? 0 }
            key = d["key"] as? String ?? ""; value = n("value"); def = n("def"); min = n("min"); max = n("max"); step = n("step")
            unit = d["unit"] as? String ?? ""; label = d["label"] as? String ?? ""; where_ = d["where"] as? String ?? ""
        }
    }
    /// The rules and their values, plus an error when the last change was refused.
    func loadThumb() async -> (rules: [Thumb], error: String?)? { thumb(await call("return window.appThumb ? appThumb() : null")) }
    /// values: key → number; nil = all back to the defaults.
    func setThumb(_ values: [String: Double]?) async -> (rules: [Thumb], error: String?)? {
        thumb(await call("return appSetThumb(o)", ["o": values.map { $0 as Any } ?? NSNull()]))
    }
    private func thumb(_ any: Any?) -> (rules: [Thumb], error: String?)? {
        guard let d = any as? [String: Any] else { return nil }
        return ((d["rules"] as? [[String: Any]] ?? []).map(Thumb.init), d["error"] as? String)
    }

    func applySettings(hrMax: Int? = nil, hrRest: Int? = nil, aet: Int? = nil, ant: Int? = nil) async {
        var o: [String: Any] = [:]
        if let hrMax { o["hrMax"] = hrMax }; if let hrRest { o["hrRest"] = hrRest }
        if let aet { o["aet"] = aet }; if let ant { o["ant"] = ant }
        if let d = await call("return appSetSettings(o)", ["o": o]) as? [String: Any] { settings = PageSettings(d) }
    }
    private func takeShoes(_ any: Any?) {
        guard let d = any as? [String: Any] else { return }
        shoeSports = d["sports"] as? [String] ?? []
        shoeDefaultKm = (d["alertDefault"] as? NSNumber)?.doubleValue ?? 400
        shoes = (d["shoes"] as? [[String: Any]] ?? []).map(Shoe.init)
    }
    func refreshShoes() async { takeShoes(await call("return window.appShoes ? appShoes() : null")) }
    func saveShoe(_ s: Shoe) async { takeShoes(await call("return appSaveShoe(id, v)", ["id": s.id, "v": s.values])) }
    func deleteShoe(_ id: String) async { takeShoes(await call("return appDeleteShoe(id)", ["id": id])) }

    func pageCommand(_ cmd: String) async {
        if let d = await call("return appCommand(c)", ["c": cmd]) as? [String: Any] { settings = PageSettings(d) }
    }
    /// Import files picked in Settings (backup / training-session JSON / Polar or Strava export ZIP).
    func importFiles(_ urls: [URL]) async {
        busy = urls.count == 1 ? "Importing \(urls[0].lastPathComponent)…" : "Importing \(urls.count) files…"
        pageStatus = ""
        defer { busy = nil; showToast(pageStatus.isEmpty ? "Import finished." : pageStatus) }
        var texts: [String] = []
        for u in urls {
            let ok = u.startAccessingSecurityScopedResource()
            defer { if ok { u.stopAccessingSecurityScopedResource() } }
            if u.pathExtension.lowercased() == "zip" {
                guard let d = try? Data(contentsOf: u) else { pageStatus = "Could not read \(u.lastPathComponent)."; continue }
                if d.count > 300_000_000 { pageStatus = "\(u.lastPathComponent) is very large (\(d.count / 1_000_000) MB). Make a backup on your Mac and import that instead."; continue }
                _ = await call("return appImportZip(b)", ["b": d.base64EncodedString()])
            } else if let t = try? String(contentsOf: u, encoding: .utf8) {
                texts.append(t)
            } else { pageStatus = "Could not read \(u.lastPathComponent)." }
        }
        if !texts.isEmpty { _ = await call("return appImport(t)", ["t": texts]) }
        await refreshSettings()
    }

    func deleteAllData() {
        store.deleteAll()
        RouteLibrary.shared.reset()
        webView.evaluateJavaScript("localStorage.clear(); 0")
        rebuildWebView()
    }
}

/// Avoids the retain cycle WKUserContentController -> handler.
final class WeakHandler: NSObject, WKScriptMessageHandler {
    weak var target: WKScriptMessageHandler?
    init(_ t: WKScriptMessageHandler) { target = t }
    func userContentController(_ c: WKUserContentController, didReceive m: WKScriptMessage) { target?.userContentController(c, didReceive: m) }
}
