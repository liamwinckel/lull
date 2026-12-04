import SwiftUI
import WebKit
import WidgetKit
import ARKit

/// The lamp itself: the same lava engine as the web version (GPU-rendered via WebGL),
/// running inside the app with native audio, haptics, motion, Health, widgets and Live Activities around it.
struct LampWebView: UIViewRepresentable {
    func makeCoordinator() -> LampBridge { LampBridge() }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []
        config.userContentController.add(WeakHandler(context.coordinator), name: "lull")
        config.websiteDataStore = .default()   // keeps presets, favourites and settings between launches

        let web = WKWebView(frame: .zero, configuration: config)
        web.isOpaque = false
        web.alpha = 0   // fades in once the lamp says it's ready
        web.backgroundColor = .black
        web.scrollView.backgroundColor = .black
        web.scrollView.isScrollEnabled = false
        web.scrollView.bounces = false
        web.scrollView.contentInsetAdjustmentBehavior = .never
        web.scrollView.minimumZoomScale = 1
        web.scrollView.maximumZoomScale = 1
        web.scrollView.bouncesZoom = false
        web.allowsLinkPreview = false
        context.coordinator.pinPageWhenKeyboardCloses(web)
        #if DEBUG
        if #available(iOS 16.4, *) { web.isInspectable = true }   // Safari > Develop can inspect the lamp
        #endif
        context.coordinator.webView = web
        AppState.shared.bridge = context.coordinator

        if let url = Bundle.main.url(forResource: "index", withExtension: "html", subdirectory: "Web") {
            web.loadFileURL(url, allowingReadAccessTo: url.deletingLastPathComponent())
        }
        return web
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}
}

/// WKUserContentController holds its handler strongly; this breaks the cycle.
final class WeakHandler: NSObject, WKScriptMessageHandler {
    weak var target: WKScriptMessageHandler?
    init(_ target: WKScriptMessageHandler) { self.target = target }
    func userContentController(_ c: WKUserContentController, didReceive message: WKScriptMessage) {
        target?.userContentController(c, didReceive: message)
    }
}

/// Receives messages from the lamp (see `nat(...)` in index.html) and hands them to the native features.
@MainActor
final class LampBridge: NSObject, WKScriptMessageHandler {
    weak var webView: WKWebView?
    private var sessionStart: Date?

    func run(_ js: String) {
        webView?.evaluateJavaScript(js, completionHandler: nil)
    }

    /// Typing a name scrolls the page up to show the field (WebKit does this even with scrolling off) and doesn't
    /// always scroll it back, leaving the menus shifted. When the keyboard goes, put the page back exactly in place.
    private var keyboardObservers: [NSObjectProtocol] = []
    func pinPageWhenKeyboardCloses(_ web: WKWebView) {
        let settle: (Notification) -> Void = { [weak web] _ in
            MainActor.assumeIsolated {
                guard let web else { return }
                let sv = web.scrollView
                if sv.zoomScale != 1 { sv.setZoomScale(1, animated: false) }
                if sv.contentOffset != .zero { sv.setContentOffset(.zero, animated: false) }
            }
        }
        let nc = NotificationCenter.default
        keyboardObservers = [
            nc.addObserver(forName: UIResponder.keyboardWillHideNotification, object: nil, queue: .main, using: settle),
            nc.addObserver(forName: UIResponder.keyboardDidHideNotification, object: nil, queue: .main, using: settle),
        ]
    }

    nonisolated func userContentController(_ c: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any], let type = body["type"] as? String else { return }
        Task { @MainActor in self.handle(type, body) }
    }

    private func sendStore() {
        run("window.__lullStore && window.__lullStore(\(Store.shared.stateJSON()))")
    }

    private func sendLockArt() {
        run("window.__lullLockArt && window.__lullLockArt(\(LockArt.shared.stateJSON()))")
    }

    private func num(_ v: Any?) -> Double { (v as? NSNumber)?.doubleValue ?? 0 }

    private func handle(_ type: String, _ b: [String: Any]) {
        switch type {
        case "ready":
            AppState.shared.lampReady = true
            if let w = webView, w.alpha < 1 {
                UIView.animate(withDuration: 0.9, delay: 0.35, options: [.curveEaseOut, .allowUserInteraction]) { w.alpha = 1 }
            }
            Motion.shared.onSample = { [weak self] x, y, z in
                self?.run(String(format: "window.__lullMotion && window.__lullMotion(%.3f,%.3f,%.3f)", x, y, z))
            }
            LullAudio.shared.onNote = { [weak self] v in
                self?.run(String(format: "window.__lullNote && window.__lullNote(%.2f)", v))
            }
            NowPlaying.shared.onToggle = { [weak self] on in self?.run("window.__lullSetSound && window.__lullSetSound(\(on))") }
            // Premium from the App Store: tell the lamp now, and again whenever it changes
            Store.shared.onChange = { [weak self] in self?.sendStore() }
            sendStore()
            // Lock Screen lava: keep the lamp's switch in step with recording and on/off
            LockArt.shared.onChange = { [weak self] in self?.sendLockArt() }
            sendLockArt()
            // Live Photo wallpaper: progress back to the lamp (filming / saving / saved / denied / failed)
            LiveWall.shared.onState = { [weak self] st in self?.run("window.__lullWall && window.__lullWall('\(st)')") }
            // set the wallpaper encoders up quietly once the lamp has settled, so the first save doesn't stall
            DispatchQueue.main.asyncAfter(deadline: .now() + 6) { LiveWall.shared.warmUp() }
            #if DEBUG
            // test builds: `LULL_WALL=<preset>` in the launch environment saves that Live wallpaper a few seconds in
            if let p = ProcessInfo.processInfo.environment["LULL_WALL"], let w = webView {
                DispatchQueue.main.asyncAfter(deadline: .now() + 4) { Task { await LiveWall.shared.save(from: w, preset: p) } }
            }
            // test builds: `LULL_JS=<script>` runs that script in the page a few seconds in (App Store screenshots)
            if let js = ProcessInfo.processInfo.environment["LULL_JS"] {
                DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in self?.run(js) }
            }
            #endif
            // the lava is drawn natively (Metal) underneath the page; the page goes see-through over it
            if let w = webView, LavaRenderer.shared.view == nil {
                LavaRenderer.shared.attach(to: w)
                LavaRenderer.shared.js = { [weak self] s in self?.run(s) }
                if LavaRenderer.shared.view != nil {
                    w.backgroundColor = .clear; w.scrollView.backgroundColor = .clear
                    run("window.__lullMetalReady && window.__lullMetalReady()")
                }
            }
            #if DEBUG
            run("window.__lullMetalDev && window.__lullMetalDev()")   // debug builds: show the Metal lamp preview button
            #endif
            // sound switched natively (island button, sleep timer): keep the lamp's sound switch in step
            LullAudio.shared.onPlayingChanged = { [weak self] on in self?.run("window.__lullSetSound && window.__lullSetSound(\(on))") }

        case "mf":
            LavaRenderer.shared.frame(b)

        case "scene":
            LavaRenderer.shared.setScene(b)

        case "glide":
            LavaRenderer.shared.glide(b)

        case "dissolve":
            LavaRenderer.shared.dissolve(waitScene: (b["wait"] as? Bool) ?? false, waitFrame: (b["waitFrame"] as? Bool) ?? false)

        case "frameTex":
            LavaRenderer.shared.setFrame(b)

        case "metalOn":
            LavaRenderer.shared.setOn(b["on"] as? Bool ?? false)

        case "fx":
            LullAudio.shared.fx(b["k"] as? String ?? "plip", size: Float(num(b["s"])), merge: b["m"] as? Bool ?? false,
                                y: Float(num(b["y"])), style: b["st"] as? String ?? "chime", vol: Float(num(b["v"])))

        case "breath":
            LullAudio.shared.breath(gain: Float(num(b["g"])), freq: Float(num(b["f"])))

        case "haptic":
            Haptics.shared.play(b["k"] as? String ?? "light")

        case "motion":
            (b["on"] as? Bool ?? false) ? Motion.shared.start() : Motion.shared.stop()

        case "audio":
            LullAudio.shared.update(
                on: b["on"] as? Bool ?? true, volume: Float(num(b["volume"])), ambVol: Float(num(b["ambVol"])),
                scape: b["scape"] as? String ?? "drone", music: b["music"] as? String ?? "off",
                musicVol: Float(num(b["musicVol"])), hz: num(b["hz"]), hzVol: Float(num(b["hzVol"])))

        case "phase":
            LullAudio.shared.breathPhase(Int(num(b["ph"])))

        case "lockart":
            // Premium only (the lamp shows the paywall first; this is the backstop for release builds)
            #if DEBUG
            let allowed = true
            #else
            let allowed = Store.shared.premium
            #endif
            guard allowed else { sendLockArt(); break }
            if b["refresh"] as? Bool == true, let w = webView { Task { await LockArt.shared.record(from: w) } }
            else { LockArt.shared.setEnabled(b["on"] as? Bool ?? false, web: webView) }

        case "wallpaper":
            #if DEBUG
            let ok = true
            #else
            let ok = Store.shared.premium
            #endif
            if ok, let w = webView { let p = b["preset"] as? String ?? "lamp"; Task { await LiveWall.shared.save(from: w, preset: p) } }

        case "wallWarm":
            LiveWall.shared.warmUp()

        case "metal":
            // debug-only proof of concept: the lamp drawn natively with Metal, on top of the web lamp
            #if DEBUG
            guard let w = webView, !w.subviews.contains(where: { $0 is MetalLampOverlay }),
                  let ov = MetalLampOverlay(frame: w.bounds, payload: b) else { break }
            ov.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            ov.onShowWeb = { [weak self] web in self?.run("window.__lullHold = \(!web)") }
            ov.onClose = { [weak self] in self?.run("window.__lullHold = false") }
            w.addSubview(ov)
            run("window.__lullHold = true")   // the web lamp rests while Metal draws, so they don't share the GPU
            #endif

        case "ar":
            // "View in your room": the lamp placed on a real table through the camera (ARKit, all on-device)
            #if DEBUG
            let canPreview = true      // test builds: show the 3D lamp without the camera where AR isn't available (simulator)
            #else
            let canPreview = false
            #endif
            if #available(iOS 18.0, *), ARWorldTrackingConfiguration.isSupported || canPreview, let root = webView?.window?.rootViewController {
                var top = root; while let p = top.presentedViewController { top = p }
                let vc = ARLampViewController(payload: b, preview: !ARWorldTrackingConfiguration.isSupported)
                vc.modalPresentationStyle = .overFullScreen   // keeps the page live underneath: it runs the wax for the room
                vc.modalTransitionStyle = .crossDissolve       // the room melts in and out, like everything else
                vc.js = { [weak self] s in self?.run(s) }
                vc.onClose = { [weak self] in self?.run("window.__lullAREnd && window.__lullAREnd()") }
                top.present(vc, animated: true) { [weak self] in self?.run("window.__lullARMode && window.__lullARMode(true)") }
            } else {
                run("window.__lullAREnd && window.__lullAREnd()")   // back to the view you were in
                if #available(iOS 18.0, *) {
                    run("window.__lullToast && window.__lullToast('View in your room needs an iPhone with AR')")
                } else {
                    run("window.__lullToast && window.__lullToast('View in your room needs iOS 18 or later')")
                }
            }

        case "arf":
            // one frame of the lamp's wax for the room
            if #available(iOS 18.0, *) { ARLampViewController.current?.feed(b) }

        case "log":
            #if DEBUG
            NSLog("LULLJS %@", (b["msg"] as? String) ?? "")      // test builds: the page's test scripts report here
            #endif

        case "chime":
            LullAudio.shared.chime()

        case "sleep":
            let at = num(b["at"])
            LullAudio.shared.sleepAt = at > 0 ? Date(timeIntervalSince1970: at / 1000) : nil

        case "session":
            let name = b["name"] as? String ?? "Session"
            if (b["state"] as? String) == "start" {
                sessionStart = Date()
                let end = Date().addingTimeInterval(num(b["minutes"]) * 60)
                LiveSession.shared.start(name: name, end: end)
                NowPlaying.shared.session = name
                Health.shared.requestAccessIfNeeded()
            } else {
                LiveSession.shared.end()
                NowPlaying.shared.session = nil
                if let s = sessionStart, Date().timeIntervalSince(s) >= 30 { Health.shared.logMindful(from: s, to: Date()) }
                sessionStart = nil
            }

        case "buy":
            let plan = b["plan"] as? String
            let id = plan == "life" ? Store.lifetime : plan == "month" ? Store.monthly : Store.yearly
            Task { let r = await Store.shared.buy(id); self.run("window.__lullStoreResult && window.__lullStoreResult('buy','\(r.rawValue)')") }

        case "restore":
            Task { let on = await Store.shared.restore(); self.run("window.__lullStoreResult && window.__lullStoreResult('restore','\(on ? "success" : "none")')") }

        case "redeem":
            Store.shared.redeemCode()

        case "open":
            if let s = b["url"] as? String, let url = URL(string: s), url.scheme == "https" { UIApplication.shared.open(url) }

        case "premium":
            // test builds: the lamp's own state counts too (test codes, Reset test). App Store builds: only Apple's answer.
            #if DEBUG
            let on = b["on"] as? Bool ?? false
            if on != LullShared.premium { LullShared.premium = on; WidgetCenter.shared.reloadAllTimelines() }
            #endif
            break

        case "reminder":
            Reminders.set(on: b["on"] as? Bool ?? false, hour: Int(num(b["hour"])), minute: Int(num(b["minute"])))

        case "theme":
            let p = LullShared.Palette(name: b["name"] as? String ?? "", hot: b["hot"] as? String ?? "#ff6a3d",
                                       cool: b["cool"] as? String ?? "#ffb347", liqTop: b["liqTop"] as? String ?? "#0b0306",
                                       liqBot: b["liqBot"] as? String ?? "#3a0a12")
            if p != LullShared.palette { LullShared.palette = p; WidgetReloader.reloadSoon() }
            LiveSession.shared.palette = p
            WatchSync.shared.send(name: p.name, hot: p.hot, cool: p.cool, liqTop: p.liqTop, liqBot: p.liqBot)   // the watch follows

        default: break
        }
    }
}

/// Widgets refresh at most every few seconds (theme changes can come quickly while browsing).
enum WidgetReloader {
    private static var pending = false
    static func reloadSoon() {
        guard !pending else { return }
        pending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { pending = false; WidgetCenter.shared.reloadAllTimelines() }
    }
}
