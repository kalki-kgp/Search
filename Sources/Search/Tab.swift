import Combine
import ImageIO
import SwiftUI
import WebKit

// One web view per tab, kept alive for as long as the tab is. Switching tabs
// takes the old view out of the window and puts the new one in — the page does
// not reload, does not lose its scroll position, and does not forget what you
// typed into it. That is the whole trick behind switching feeling instant.
//
// Kept alive, that is, while it is worth what it costs. A tab nobody has
// looked at for half an hour gives its view back (see `sleep(picture:)`) and
// keeps what it takes to come back exactly where it was.

enum Web {
    /// Where Search's own page scripts run, and where their messages come
    /// from: a world of their own beside the page's. They see the same page,
    /// and the page sees none of them — no variable of theirs, and no
    /// `window.webkit`, which Safari never shows a page and which sites read
    /// as an app's embedded web view rather than a browser. Google answered
    /// that with a CAPTCHA every few searches, and refused sign-ins as "not
    /// secure" (24 Sep 2026). Only Search's passkey patch has to stand in
    /// the page's own world, and nothing there leads back to it.
    @MainActor static let world = WKContentWorld.world(name: "Search")

    /// Every handler of Search's taken off a controller: in its own world,
    /// and in the page's, where they all were before 24 Sep 2026 — a tab
    /// opened by a link inherits its opener's configuration, handlers
    /// included, and registering a name twice is a hard crash.
    @MainActor static func release(_ controller: WKUserContentController) {
        for name in [ScrollRelay.name, VeilRelay.name, FormRelay.name, ImageRelay.name,
                     StoreRelay.name, PasskeyRelay.name, MiddleRelay.name, IconRelay.name,
                     CaptureRelay.name, Speed.name, ShieldRelay.name, TranslateRelay.name,
                     PressRelay.name] {
            controller.removeScriptMessageHandler(forName: name, contentWorld: world)
            controller.removeScriptMessageHandler(forName: name, contentWorld: .page)
        }
        controller.removeScriptMessageHandler(forName: HoveredLink.name, contentWorld: .defaultClient)
    }

    /// What every view says it is after "AppleWebKit … (KHTML, like Gecko)"
    /// — web tabs and extension views alike (see Extensions.init).
    ///
    /// The version is the Safari this Mac has, since its WebKit is the one
    /// every tab runs on. A fixed number went out of date with every macOS:
    /// a page told "Safari 26" by an engine that is Safari 18 sends what the
    /// engine can't run.
    static let userAgentName = "Version/\(safariVersion) Safari/605.1.15"

    private static var safariVersion: String {
        for path in ["/System/Cryptexes/App/System/Applications/Safari.app", "/Applications/Safari.app"] {
            if let version = Bundle(path: path)?.infoDictionary?["CFBundleShortVersionString"] as? String {
                return version
            }
        }
        // Safari can't be read: say the Safari this macOS shipped with, the
        // oldest its WebKit can be. Under-claiming gets a page older code
        // that still runs; over-claiming is what this avoids.
        //
        // This hardly ever runs. Safari can't be removed from modern macOS,
        // so reading the installed Safari above should always work. The
        // formula only matters if that read fails.
        //
        // From macOS 26 Safari shares its number; before, it was 3 ahead (14 -> 17, 15 -> 18).
        let os = ProcessInfo.processInfo.operatingSystemVersion.majorVersion
        return os >= 26 ? "\(os).0" : "\(os + 3).0"
    }

    /// One pool for every tab. The property is deprecated and said to do
    /// nothing now, but a configuration without it gets a pool of its own
    /// when its view is made — so every new tab started a web process from
    /// cold, fonts registered and all, on the main thread, before its page
    /// could begin: 41 to 59 ms from a bookmark or Return to the load
    /// starting, the window stuck meanwhile. Sharing one lets WebKit have
    /// the next process ready: 9 to 10 ms, for the same memory and the same
    /// number of processes (measured with ./bench bookmark URL new, 24 Sep 2026).
    /// It also carries Search's geolocation provider (see SiteLocation),
    /// which asks macOS nothing until a page you allowed wants a position.
    static let pool: WKProcessPool = {
        let pool = WKProcessPool()
        SiteLocation.provide(pool)
        return pool
    }()

    /// `space`: the space the tab belongs to, when it is not the one on
    /// screen — a parked row made ahead of time (see Spaces.swift).
    /// `store`: a shy tab's own, for one opened from it — a link followed
    /// out of a private page is still signed in to whatever that page was.
    static func configuration(shy: Bool = false, space: UUID? = nil, store: WKWebsiteDataStore? = nil) -> WKWebViewConfiguration {
        let config = WKWebViewConfiguration()
        // The real store, not the ephemeral one: staying signed in between
        // launches is the difference between a browser and a preview pane. A
        // shy tab gets its own store, which exists only while it does — its own
        // cookies, its own sign-ins, and nothing left behind when it closes.
        // With spaces on, each space's tabs share a store of that space's.
        config.websiteDataStore = store ?? (shy ? .nonPersistent() : MainActor.assumeIsolated { Spaces.store(for: space ?? Spaces.current) })
        // Web notifications go through the store (see Notifications.swift);
        // a private tab's is left without, and a page there is refused.
        if !shy { let kept = config.websiteDataStore; MainActor.assumeIsolated { SiteNotifications.shared.attach(kept) } }
        // Google's uploads over HTTP/2 (see Relay.swift).
        let fitted = config.websiteDataStore; MainActor.assumeIsolated { Relay.fit(fitted) }
        config.processPool = Web.pool
        // A test run's pretend camera and microphone (see ExtensionCapture).
        if #available(macOS 15.4, *), Store.testing { ExtensionCapture.mockDevices(config.preferences) }
        // Chrome extensions see every page but a private one, unless Settings
        // › Extensions says they may. The controller has to be there when the
        // view is made; it can't be added after.
        if #available(macOS 15.4, *), !shy || Store.settings.bool(forKey: "extensions.private") {
            MainActor.assumeIsolated { Extensions.attach(config) }
        }
        // Left alone, WKWebView says only "AppleWebKit … (KHTML, like Gecko)" —
        // no browser, no version. Google reads that as something it doesn't
        // recognise and serves the stripped-back page from a decade ago:
        // no side panel, no dark mode, none of the modern tabs. Naming a
        // version turns it into the same string Safari sends, and the modern
        // page comes back.
        config.applicationNameForUserAgent = Web.userAgentName
        config.allowsAirPlayForMediaPlayback = true
        // Off by default on macOS, which is why a full-screen button on a video
        // did nothing at all: the page asks, and WebKit refuses without a word.
        config.preferences.isElementFullscreenEnabled = true
        // On by default on macOS: a page could open a new tab, and take you
        // to it, whenever it liked — on load, on a timer. Off, window.open
        // works only from a click or a key, as Safari's pop-up blocking has
        // it; a sign-in window opened by its button still opens.
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        // Sound waits for a click, as everywhere; video too when Settings
        // says videos wait (Never Auto-Play, in Safari's words).
        config.mediaTypesRequiringUserActionForPlayback = Web.playback
        if Store.testing, !Store.measuring { config.preferences.inactiveSchedulingPolicy = .none }
        inspector(config.preferences)
        return config
    }

    /// What a page may not play until it is clicked or a key pressed: sound,
    /// and video as well with Settings › General › Videos wait for a click.
    static var playback: WKAudiovisualMediaTypes {
        Store.settings.bool(forKey: Preferences.waitsKey) ? .all : .audio
    }

    /// Every page view there is, for the bench.
    @MainActor static let pages = NSHashTable<PageView>.weakObjects()

    /// Closes a view's page now, as freeing the view would. The name is
    /// outside the public framework, so it is asked first.
    @MainActor static func close(_ web: WKWebView) {
        let close = NSSelectorFromString("_close")
        if web.responds(to: close) { web.perform(close) }
    }

    /// How long a view a tab let go of may stay in memory before its page
    /// is closed by hand (#1806): time for WebKit's own answers to the
    /// view's last calls, which hold it, to come back.
    static let heldGrace: TimeInterval = 2

    /// Closes the page of a view nobody should be using any more, if
    /// something still holds the view after `delay` (#1806). The view is
    /// never shown again: a tab builds a new one when it wakes.
    @MainActor static func close(_ web: WKWebView, ifHeldFor delay: TimeInterval) {
        weak let held = web
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            MainActor.assumeIsolated {
                if let held { close(held) }
            }
        }
    }

    /// Whether a view's page has been closed: it has no process any more.
    /// For the bench (Tests/closed_process.py).
    @MainActor static func closed(_ web: WKWebView) -> Bool {
        let key = "_webProcessIdentifier"
        guard web.responds(to: NSSelectorFromString(key)) else { return false }
        return (web.value(forKey: key) as? Int ?? 0) <= 0
    }

    /// WebKit's "developer extras": Inspect Element in a page's right-click
    /// menu, and the Web Inspector the View menu opens (see Inspector.swift).
    /// isInspectable alone only lets Safari's Develop menu reach the page.
    /// The name is outside the public framework, so it is asked first.
    static func inspector(_ preferences: WKPreferences, on: Bool = true) {
        Unlisted.set("_setDeveloperExtrasEnabled:", on: preferences, to: on)
    }

    /// A test run's pretend camera and microphone, so the capture corner can
    /// be tried without the real ones (`defaults write … capture.mock`).
    static func mockCapture(_ preferences: WKPreferences) {
        guard Store.world != nil, Store.settings.bool(forKey: "capture.mock") else { return }
        Unlisted.set("_setMockCaptureDevicesEnabled:", on: preferences, to: true)
    }
}

/// WKWebView can pause a page's media, but not mute it and let it keep
/// playing, the one thing a tab's own speaker does everywhere else. WebKit
/// has that mute one call down from the public framework: the one Safari's
/// own tabs use, the page's JavaScript none the wiser. The names are asked
/// for first, the way `inspector(_:on:)` above asks, and a WebKit without
/// them leaves the tab heard rather than falling over.
enum Muter {
    /// `_mediaMutedState` is a bitmask. Its low bit is the page's own
    /// sound, the only one a tab's speaker should touch: the others are the
    /// camera and the microphone, someone else's to turn off.
    static func set(_ muted: Bool, on web: WKWebView) {
        let get = NSSelectorFromString("_mediaMutedState")
        let set = NSSelectorFromString("_setPageMuted:")
        guard web.responds(to: get), web.responds(to: set) else { return }
        typealias Read = @convention(c) (AnyObject, Selector) -> UInt
        typealias Write = @convention(c) (AnyObject, Selector, UInt) -> Void
        let state = unsafeBitCast(web.method(for: get), to: Read.self)(web, get)
        unsafeBitCast(web.method(for: set), to: Write.self)(web, set, muted ? state | 1 : state & ~UInt(1))
    }
}

/// The page's player, told to stop or to go on — what the keyboard's ⏯ and
/// Control Centre tell it. WebKit takes that through the page's media
/// session where the page has one, so the player hears it as its own
/// pause. The names sit one call down from the public framework and are
/// asked for first, as `Muter` asks; the answer is whether there was a
/// player to tell, and no where WebKit hasn't the name at all.
enum Playback {
    static let pause = "_pauseNowPlayingMediaSession:"
    static let play = "_playPredominantOrNowPlayingMediaSession:"

    static func ask(_ web: WKWebView, _ name: String, then: @escaping (Bool) -> Void) {
        let selector = NSSelectorFromString(name)
        guard web.responds(to: selector) else { then(false); return }
        let answer: @convention(block) (Bool) -> Void = { told in
            DispatchQueue.main.async { then(told) }
        }
        typealias Ask = @convention(c) (AnyObject, Selector, @convention(block) (Bool) -> Void) -> Void
        unsafeBitCast(web.method(for: selector), to: Ask.self)(web, selector, answer)
    }
}

/// Sites you let play sound by themselves, from the site card: Safari's
/// per-site Allow All Auto-Play (#223). Every other site keeps the default,
/// sound waiting for a click. Remembered for the site, as its zoom is, and
/// never from a private tab. Settings › Videos wait for a click wins: with
/// it on, no site plays by itself.
///
/// WebKit takes it for each page as it loads, through the page's own
/// preferences, under a name outside the public framework — asked for
/// first, as `Muter` asks, so a WebKit without it only leaves the site
/// waiting for a click. Its values, checked on macOS 26: 0 the default,
/// 1 allow, 2 allow without sound, 3 deny. Allow lets video play whatever
/// `mediaTypesRequiringUserActionForPlayback` says, which is why the
/// global switch is asked here and not left to that.
enum Autoplay {
    private static func key(_ host: String) -> String { "autoplay." + host }

    static func allowed(_ host: String) -> Bool {
        Store.settings.bool(forKey: key(host))
    }

    /// Off keeps nothing, as a site at the usual zoom keeps nothing.
    static func set(_ on: Bool, for host: String) {
        if on {
            Store.settings.set(true, forKey: key(host))
        } else {
            Store.settings.removeObject(forKey: key(host))
        }
    }

    /// For a page about to load at `url`: allowed to play, or left alone.
    static func apply(to preferences: WKWebpagePreferences, for url: URL, shy: Bool) {
        guard !shy, let host = url.host(), allowed(host),
              !Store.settings.bool(forKey: Preferences.waitsKey) else { return }
        Unlisted.set("_setAutoplayPolicy:", on: preferences, to: 1)
    }
}

/// With Settings › Videos wait for a click, a click on a video that hasn't
/// started yet starts it, while it is still the click. A player that isn't
/// ready when it is clicked (YouTube's, for its first second or two in a
/// new tab) doesn't call play() then; it calls it a moment later, outside
/// the click, WebKit refuses that, and the player resets to 0:00 and
/// stays there — the click spent. So after the page's own handlers have
/// had the click, a video still paused and never played is played here.
///
/// The video is found by shape, not by any site's names: the nearest box
/// around what was clicked that holds one video and is about its size (a
/// player's controls sit over its video). A link's click is the link's.
/// Search's own world, so the page sees nothing; every frame, for embeds.
enum ClickPlay {
    static var on: Bool { Store.settings.bool(forKey: Preferences.waitsKey) }

    static let script = """
    (function () {
      function player(t) {
        for (var n = t; n && n !== document.body && n !== document.documentElement; n = n.parentElement) {
          if (n.tagName === 'VIDEO') return n;
          var all = n.getElementsByTagName('video');
          if (!all.length) continue;
          if (all.length > 1) return null;
          var v = all[0], a = n.getBoundingClientRect(), b = v.getBoundingClientRect();
          return a.width <= b.width * 1.25 + 40 && a.height <= b.height * 1.25 + 40 ? v : null;
        }
        return null;
      }
      function unstarted(v) { return v.paused && !v.ended && v.played.length === 0; }
      addEventListener('click', function (e) {
        var t = e.target;
        if (!e.isTrusted || e.button !== 0 || !t || t.nodeType !== 1 || t.closest('a[href]')) return;
        var v = player(t);
        if (!v || !unstarted(v)) return;
        // After the page's own handlers: one that played it is left alone.
        // WebKit still counts a timer set inside a click as the click.
        setTimeout(function () { if (unstarted(v)) v.play().catch(function () {}); }, 0);
      }, true);
    })();
    """
}

/// How far down its page a tab is. Its own object, watched by the fill in
/// the tab's pill alone: as part of the tab, every percent scrolled re-ran
/// everything that watches the tab — the page's stage, the buttons, the
/// row — two to four milliseconds of the window's time each, while WebKit
/// needed that thread to put the scrolled page on screen.
@MainActor
final class Reading: ObservableObject {
    @Published var value: Double = 0
}

/// The fill itself: the grey that grows from the left of the tab you are on
/// as you read down its page, in a width it is given.
struct ReadingFill: View {
    @ObservedObject var meter: Reading
    let width: CGFloat

    var body: some View {
        Rectangle()
            .fill(Palette.ink.opacity(0.055))
            .frame(width: width * meter.value)
            .animation(.easeOut(duration: 0.15), value: meter.value)
    }
}

@MainActor
final class Tab: ObservableObject, Identifiable {
    let id = UUID()

    /// The page. Built the first time anyone asks for it, not when the tab
    /// is — a session of twenty tabs coming back is twenty objects, not
    /// twenty web views and their processes fighting the first frame.
    var web: PageView {
        if let built { return built }
        let view = build()
        built = view
        return view
    }
    /// The web view if there is one yet, for the callers that must not be
    /// the reason there is.
    private(set) var built: PageView?
    /// How its page is to be made. A tab brought back from the last
    /// session has none until it is built: each configuration is a few
    /// WebKit objects (preferences, a content controller, the page's own
    /// preferences), and with hundreds of tabs that sleep all day they were
    /// most of what a tab cost. Only the store is decided at once, because
    /// it says where the tab's sign-ins are (from upstream 71146258).
    private var made: WKWebViewConfiguration?
    private var configuration: WKWebViewConfiguration {
        get {
            if let made { return made }
            let config = Web.configuration(shy: shy, store: store)
            made = config
            return config
        }
        set {
            made = newValue
            store = newValue.websiteDataStore
        }
    }
    let extensionReturn = ExtensionReturnNavigation()

    /// Whether its page was made with the extension controller in it — every
    /// ordinary tab, and a private one only when extensions were allowed
    /// there as it was made (a controller can't be added to a page later).
    @available(macOS 15.4, *)
    var carriesExtensions: Bool { configuration.webExtensionController != nil }
    /// Where its cookies and sign-ins are kept.
    private(set) var store: WKWebsiteDataStore
    /// Whoever handles navigation and windows for this page; applied when
    /// the page is built, whenever that is.
    weak var delegate: (WKNavigationDelegate & WKUIDelegate)? {
        didSet {
            built?.navigationDelegate = delegate
            built?.uiDelegate = uiDelegate(delegate)
        }
    }
    /// An extension's page answers WebKit's question about recording the
    /// screen itself (see ExtensionCapture); held here, as WebKit doesn't.
    private var pageDelegate: NSObject?

    private func uiDelegate(_ delegate: (WKNavigationDelegate & WKUIDelegate)?) -> WKUIDelegate? {
        guard #available(macOS 15.4, *), let pages = MainActor.assumeIsolated({ Extensions.pages }),
              made?.userContentController === pages else { return delegate }
        let made = pageDelegate as? ExtensionPageDelegate ?? ExtensionPageDelegate()
        made.next = delegate
        pageDelegate = made
        return made
    }
    /// The stylesheet a page not yet built is to be armed with.
    private var veils = ""

    @Published private(set) var title = ""
    @Published private(set) var address: URL?
    /// The address of the page that is actually on screen. `address` moves
    /// to where the tab is going as soon as a load starts, while the page
    /// and its certificate are still the old one's: what is said about the
    /// connection, and which passwords a sign-in box is offered, go by this
    /// one, set when the new page has arrived.
    @Published private(set) var committed: URL?
    var pageAddress: URL? { committed ?? address }

    func didCommit() {
        // A new document: whatever the old one waited for under its field
        // went with it.
        if let built { Passkeys.shared.forget(built) }
        if let url = built?.url, url.absoluteString != "about:blank" { committed = url }
        // Given to the bench for one site: another site takes it back.
        if agentDrives, let url = built?.url, url.absoluteString != "about:blank",
           Tab.site(of: url) != drivenSite { letAgentDrive(false) }
        // A page arrived after all: the address is its own again.
        if held != nil, let url = built?.url, url.absoluteString != "about:blank" {
            held = nil
            address = url
        }
        // Translating stays on from page to page (see Translate.swift).
        if translatesImages { built?.evaluateJavaScript(ImageTranslation.script, in: nil, in: Web.world) }
    }

    /// Translate Images in This Tab, from the permissions corner.
    private(set) var translatesImages = false
    private(set) var imageTranslation: ImageTranslation?

    func translateImages(_ on: Bool) {
        guard on != translatesImages else { return }
        translatesImages = on
        if on {
            imageTranslation = ImageTranslation(tab: self)
            if #available(macOS 15.0, *) { Translator.shared.forgetRefusals() }
            built?.evaluateJavaScript(ImageTranslation.script, in: nil, in: Web.world)
        } else {
            imageTranslation?.stop()
            imageTranslation = nil
            built?.evaluateJavaScript(ImageTranslation.off, in: nil, in: Web.world)
        }
    }

    /// An address the tab shows, and reports to extensions, without loading
    /// it (see ExtensionAuth.handOver). The page on screen stays. WebKit
    /// going back to that page's address as the cancelled load unwinds is not
    /// a move, so the observer below lets it pass. The page is WebKit's own
    /// current item, not `committed`, which a same-site load in progress has
    /// already moved on.
    private(set) var held: URL?
    private var heldOver: URL?

    func hold(_ url: URL) {
        held = url
        heldOver = built?.backForwardList.currentItem?.url
        address = url
        failure = nil
    }
    @Published private(set) var progress: Double = 0
    @Published private(set) var loading = false
    @Published private(set) var canGoBack = false
    @Published private(set) var canGoForward = false
    /// Set when the page never arrived — no host, no network, a refused
    /// connection. Shown in place of the page rather than in a dialog.
    @Published var failure: String? {
        didSet { if failure == nil { dead = false } }
    }
    /// How far down the page you are, nought to one. The tab's own pill fills
    /// with it. Kept apart from the rest of the tab (see Reading): it changes
    /// all the way down a page, and only the fill has any use for it.
    let meter = Reading()
    var reading: Double {
        get { meter.value }
        set { if meter.value != newValue { meter.value = newValue } }
    }

    /// True while the page has been stripped back to its article.
    @Published private(set) var reader = false

    /// Leaving reading mode reloads rather than putting the old markup back:
    /// restoring the HTML gives you a page that looks right and does nothing,
    /// because every listener the page had was thrown away with it.
    func toggleReader(_ done: @escaping (Bool) -> Void) {
        guard !isBlank else {
            done(false)
            return
        }
        guard !reader else {
            reader = false
            web.reload()
            done(true)
            return
        }
        web.evaluateJavaScript(Reader.script) { [weak self] answer, _ in
            let worked = (answer as? String) == "read"
            if worked { self?.reader = true }
            done(worked)
        }
    }

    /// The site's icon, for tabs set to wear one. From the cache the moment
    /// the tab has an address, and from the page a moment after it loads.
    @Published var icon: NSImage?

    /// The letter a pinned tab is reduced to, and what a tab shows in place of
    /// an icon it doesn't have yet.
    var monogram: String {
        // A file on this Mac has no host: its name's first letter.
        if let address, address.isFileURL {
            let name = address.lastPathComponent.trimmingCharacters(in: CharacterSet(charactersIn: "/."))
            return name.first.map { String($0).uppercased() } ?? "•"
        }
        let host = address?.host()?.replacingOccurrences(of: "www.", with: "") ?? ""
        return host.first.map { String($0).uppercased() } ?? "•"
    }

    func adoptIcon() {
        guard let site = address.flatMap(Favicons.site) else {
            icon = nil
            return
        }
        icon = Favicons.shared.cached(site)
    }

    /// True while the caret is in something on the page that takes typing.
    @Published var typing = false
    /// True while the page has taken over the screen.
    @Published var immersed = false

    /// True while this tab's page is out in the little window.
    @Published var floating = false

    /// A sideways swipe in progress, for the disc that shows it.
    @Published var pull: Pull?

    /// What a site opens at until you zoom it yourself: Settings › General ›
    /// Page zoom. Read from the file, not from the one object the window holds.
    static var defaultZoom: CGFloat {
        CGFloat(Store.settings.object(forKey: "pageZoom") as? Double ?? 1)
    }

    /// Remembered for the site, not for the tab: setting a paper's type to
    /// 125% once should be the last time you think about it. A site at the
    /// size every site starts at keeps nothing, and follows that size.
    func rememberZoom() {
        guard let host = address?.host(), !shy else { return }
        if abs(zoom - Tab.defaultZoom) < 0.01 {
            Store.settings.removeObject(forKey: "zoom." + host)
        } else {
            Store.settings.set(Double(zoom), forKey: "zoom." + host)
        }
    }

    func applyRememberedZoom() {
        guard let host = address?.host() else { return }
        let kept = (Store.settings.object(forKey: "zoom." + host) as? Double).map { CGFloat($0) }
            ?? Tab.defaultZoom
        guard abs(kept - web.pageZoom) > 0.004 else { return }
        web.pageZoom = kept
        zoom = kept
    }

    /// How much bigger the page is being drawn. Not a magnifying glass over
    /// the rendered page — the page is laid out again at this size, so text
    /// stays as sharp at 200% as it was at 100%.
    @Published private(set) var zoom: CGFloat = 1

    var onZoom: ((Tab, CGFloat) -> Void)?
    /// The resolved address under the pointer, or nil when it leaves a link.
    var onLink: ((Tab, String?) -> Void)?
    /// The page took the keys (see PageView.onKeys).
    var onKeys: ((Tab) -> Void)?

    /// True while something on the page is making noise, so the row can say
    /// which tab it is coming from.
    @Published var noisy = false
    /// Silenced by hand from its speaker or its menu: the page plays on and
    /// is not heard. WebKit keeps the mute on the view from one page to the
    /// next, so it is only set again on a view built new, as a sleeping tab
    /// wakes (see build()).
    @Published var muted = false
    /// An extension is recording from this tab's page (see RecordingIndicator).
    @Published var recording = false

    /// What `./bench early` asked to run first on this tab's next documents.
    var benchEarly: String?

    /// A script reading this page through the bench (see, read, seek, text):
    /// the tab shows the bench's flask while it does and for a few seconds
    /// after, so a page of yours is never read without your seeing it.
    @Published private(set) var agentLooking = false
    private var agentGone: DispatchWorkItem?

    func lookedAtByAgent() {
        if !agentLooking { agentLooking = true }
        agentGone?.cancel()
        let gone = DispatchWorkItem { [weak self] in self?.agentLooking = false }
        agentGone = gone
        DispatchQueue.main.asyncAfter(deadline: .now() + 4, execute: gone)
    }

    /// A tab of yours handed to the bench from its menu ("Let Agent Drive
    /// This Tab"): a script may act on it as on a tab it opened — click,
    /// type, run script, go, close. The bench's socket answers anything you
    /// run, so this is given a tab at a time, by hand, and for one site:
    /// it ends when the page goes to another site, when you take it back
    /// from the same menu, or when the bench is switched off. Never a
    /// private tab, never kept in the session.
    @Published private(set) var agentDrives = false
    /// The site it was given for (Vault.registrable of its host).
    private var drivenSite: String?

    /// Whether the tab can be given at all: an ordinary web page of yours.
    var canBeDriven: Bool {
        !shy && !bench && Tab.site(of: pageAddress) != nil
    }

    func letAgentDrive(_ on: Bool) {
        guard on, canBeDriven else {
            agentDrives = false
            drivenSite = nil
            // What a script asked to run first in it goes with the grant.
            if !bench { benchEarly = nil }
            return
        }
        drivenSite = Tab.site(of: pageAddress)
        agentDrives = true
    }

    private static func site(of url: URL?) -> String? {
        guard let url, let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = url.host(), !host.isEmpty
        else { return nil }
        return Vault.registrable(host)
    }

    /// Not `web`: a tab asleep is muted without being woken, and hears of
    /// it when its page is built again.
    func toggleMute() {
        muted.toggle()
        if let built { Muter.set(muted, on: built) }
    }

    /// True once the page has played audio, until the next navigation. The
    /// media controls stay on the tab even while the video is paused.
    @Published var hasMedia = false

    /// Per-tab volume, 0 to 1. Every media element on the page follows it.
    @Published var volume: CGFloat = 1

    /// WebKit's word on the camera and microphone, and the names the page's
    /// frames gave them (see Capture.swift).
    @Published private(set) var camera: WKMediaCaptureState = .none
    @Published private(set) var microphone: WKMediaCaptureState = .none
    @Published private(set) var devices: [Device] = []
    private var framesDevices: [String: [Device]] = [:]
    var onCapture: ((Tab) -> Void)?

    func heard(_ found: [Device], from frame: String) {
        framesDevices[frame] = found.isEmpty ? nil : found
        devices = framesDevices.keys.sorted().flatMap { framesDevices[$0] ?? [] }
        onCapture?(self)
    }

    /// A new document: the frames that named things are gone with the old one.
    func forgetDevices() {
        guard !framesDevices.isEmpty else { return }
        framesDevices = [:]
        devices = []
        onCapture?(self)
    }

    /// What the page hands back when you point at something and click it.
    var onPick: ((Tab, String, String, String) -> Void)?
    /// The page has a sign-in on it; the page has just sent one.
    var onSignIn: ((Tab) -> Void)?
    /// The caret has entered or left one of the sign-in boxes; where the box
    /// is, in the web view's points, or nil when it has left.
    var onField: ((Tab, CGRect?, Bool) -> Void)?
    /// The site the sign-in was sent from — not the one it landed on —
    /// then the name and the password, and whether that page came over
    /// plain http.
    var onCredentials: ((Tab, String, String, String, Bool) -> Void)?
    var onPickEnd: ((Tab) -> Void)?
    var onPickTrouble: ((Tab, String) -> Void)?
    /// Right-click landed on an image. WebKit's own menu offers to copy or
    /// download it and then, on at least some sites, does neither — see
    /// ImageMenu.swift for why this is built rather than patched.
    var onImageMenu: ((Tab, URL) -> Void)?
    /// Where the last image right-clicked came from (see ImageMenu.swift).
    var imageFrame: WKFrameInfo? { images.frame }
    var searchName: (() -> String?)?
    var onSearch: ((Tab, String) -> Void)?
    /// "Add to Search" was pressed on the Chrome Web Store page this tab shows.
    var onStoreAdd: ((Tab) -> Void)?
    /// The middle button was let go over a link. The browser opens it in a
    /// tab of its own beside this one, without leaving the page you are on.
    var onMiddleClick: ((Tab, URL) -> Void)?
    /// A page on this Mac's link to another file, clicked: here, or in a
    /// tab of its own for target="_blank" (see MiddleRelay).
    var onFileLink: ((Tab, URL, Bool) -> Void)?
    /// Sent where this tab's view can't go: from an extension's page to the
    /// web or another extension, or from the web to an extension's page.
    /// WebKit keeps each kind of view to its own pages, so the tab has to be
    /// swapped for one built for the address (see Browser.replace).
    var onCross: ((Tab, URL) -> Void)?
    /// The extension whose store page has its own "Add to Search" button in
    /// place — so the bar at the bottom of the window doesn't offer it twice.
    @Published var storePlaced: String?

    private let relay = ScrollRelay()
    private let veils_ = VeilRelay()
    private let forms = FormRelay()
    private let images = ImageRelay()
    private let shop = StoreRelay()
    private let iconChanges = IconRelay()
    private let middles = MiddleRelay()
    private let presses = PressRelay()
    private let passkeyRelay = PasskeyRelay()
    private let hovered = HoveredLink()
    private let capture = CaptureRelay()
    private let speed = Speed.Relay()
    private let translate = TranslateRelay()
    private let ears = AudioWatch()

    /// A tab that keeps nothing: its own cookies, no history, no place in the
    /// session. Signed in as nobody, and forgotten when it goes.
    let shy: Bool

    /// A tab a script opened through the bench, beside yours. Signed in as
    /// you, so it sees what you see — but never selected for you, never in
    /// the session or the history, and gone when the script is done.
    let bench: Bool

    /// The tab whose page opened this one, when a script did. Sign-in flows
    /// hand you back to it when they are done.
    var opener: Tab.ID?

    /// A window a page opened at a size of its own, or without a toolbar:
    /// a pop-up, not a link. It is named by its site, never by its title — a
    /// page that opens one can call it anything, "Sign in with Google" over
    /// somebody else's address included.
    var popup = false

    /// The sites of new tabs the pop-up guard refused this tab, the last
    /// few, for the bench: test runs only (see PopupGuard.swift).
    var refusedPopups: [String] = []
    /// The last press the page's frames reported, and the link it was on if
    /// any (PressRelay). Its time is when the report came in.
    var pressed: PopupGuard.Press?

    /// One letter, when the tab has been pinned. A pinned tab keeps its place
    /// at the head of the row and gives up its title for that letter — which
    /// is all you need for the five or six pages you keep open all day.
    @Published var pin: String?
    /// For a pin, the page it was pinned at: a double-click on it goes back
    /// there (Browser.goHome).
    var home: URL?
    /// For a pin, which of the pins it is, in every window (see Pins.swift).
    var pinID: UUID?
    /// For a pin, kept as a row under the squares rather than as a square:
    /// Arc's pinned list, below its favourites. Still a pin in every other
    /// way: put down by ⌘W, the same in every window, never in a group.
    /// Drawn as a square while Settings › Tabs › Pinned rows is off, or
    /// with the tabs across the top.
    @Published var listed = false

    /// The group that holds this ordinary tab in the sidebar.
    @Published var groupID: UUID?

    /// A name you gave it, in place of whatever the page calls itself. It
    /// stays through navigation: a tab you named is a tab you are keeping for
    /// a job, not for a page.
    @Published var name: String?

    /// When you last looked at it. The summon lists pages by this, because
    /// what you were just reading is what you are most likely to want back.
    private(set) var touched = Date()
    /// What the window it is in listens to in it (Browser.prepare): it goes
    /// with the tab.
    var subscriptions = Set<AnyCancellable>()

    /// What was typed into this blank tab's field and not sent, kept while
    /// another tab is in front: the field is one for every tab. Only ever in
    /// memory, and gone once the tab goes somewhere or closes.
    var draft = ""

    /// Set on a tab brought back from the last session and not yet opened. It
    /// has a name and an address in the row, and costs nothing until you go to
    /// it — which is the difference between a browser that starts in half a
    /// second with twenty tabs and one that doesn't.
    private(set) var pending: URL?

    /// For a tab put to sleep for not being looked at: the page's own history
    /// — the back list, the page, where it was scrolled to — handed to the
    /// view built to wake it, so it opens exactly where this one was left.
    private var memory: Any?
    /// The last picture of that page, compressed, for the moment it wakes.
    /// Kept in a file, so the hundreds a long run leaves cost the app none
    /// of its memory (see KeptPicture).
    private var picture: KeptPicture?
    /// That picture, over the stage while the page is rebuilt underneath it:
    /// coming back to a tab that slept starts from what you left, not white.
    @Published private(set) var cover: NSImage?

    private var watch: [NSKeyValueObservation] = []

    /// A tab that has never been anywhere shows the address field instead of a
    /// page. It still owns a web view — built now, warm by the time it's needed.
    var isBlank: Bool { address == nil }

    /// The title if the page has offered one, the address until it does. A tab
    /// that says nothing at all for the first second of every load is a tab you
    /// can't find your way back to.
    var label: String {
        if let name, !name.isEmpty { return name }
        if popup, let host = address?.host(), !host.isEmpty {
            return host.withoutWWW
        }
        if !title.isEmpty { return title }
        if let address { return Address.pretty(address) }
        return "New Tab"
    }

    init(shy: Bool = false, bench: Bool = false, configuration: WKWebViewConfiguration? = nil) {
        self.shy = shy
        self.bench = bench
        let configuration = configuration ?? Web.configuration(shy: shy)
        made = configuration
        store = configuration.websiteDataStore
    }

    /// A tab of space `space` whose configuration is made only when its
    /// page is: one brought back from the last session, most of which are
    /// never opened before the next quit.
    init(space: UUID) {
        shy = false
        bench = false
        store = Spaces.store(for: space)
    }

    private func build() -> PageView {
        // Here rather than in Web.configuration: a tab's configuration is
        // made with the tab, often long before its page, and a site or an
        // extension can hand over one of its own.
        FrameRate.apply(to: configuration.preferences)
        let web = PageView(frame: .zero, configuration: configuration)
        // The trackpad pinch is WebKit's own: it magnifies what is on screen
        // and lets you move around inside it, the way pinching does everywhere
        // else on a Mac. ⌘+ and ⌘- are the other thing — they lay the page out
        // again at a bigger size — and both are worth having.
        web.allowsMagnification = true
        // WebKit's own two-finger swipe stays off. It drags the page across
        // the window with a picture of the last one behind it; ours is in
        // PageView, and it moves nothing but a disc.
        web.allowsBackForwardNavigationGestures = false
        Swipe.calm(web)
        web.onPull = { [weak self] pull in self?.pull = pull }
        web.onTouch = { [weak self] in self?.uncover() }
        web.onKeys = { [weak self] in if let self { self.onKeys?(self) } }
        web.searchName = { [weak self] in self?.searchName?() }
        web.onSearch = { [weak self] text in
            guard let self else { return }
            self.onSearch?(self, text)
        }
        web.holdForFirstFrame()
        // Pages follow the appearance of the window they are drawn in, and the
        // window follows Settings › Appearance — so a site that honours
        // prefers-color-scheme goes dark with the frame, and not otherwise.
        // Safari's Develop menu can reach it, and so can the page's own
        // Inspect Element — a configuration handed over by an opener included.
        if #available(macOS 13.3, *) { web.isInspectable = true }
        Web.pages.add(web)
        Web.inspector(web.configuration.preferences)
        Web.mockCapture(web.configuration.preferences)
        Whereabouts.shared.provide(for: web.configuration.processPool)
        web.navigationDelegate = delegate
        web.uiDelegate = uiDelegate(delegate)
        if #available(macOS 15.4, *) { ExtensionCapture.shared.watchScreen(web) }
        if !shy { PageNotifications.provide(web) }

        // Each name is cleared before being claimed — registering one twice is
        // a hard crash rather than an error. A tab opened by a link gets a
        // controller of its own (Browser's createWebViewWith), never its
        // opener's.
        let controller = web.configuration.userContentController
        Web.release(controller)
        controller.add(relay, contentWorld: Web.world, name: ScrollRelay.name)
        controller.add(veils_, contentWorld: Web.world, name: VeilRelay.name)
        controller.add(images, contentWorld: Web.world, name: ImageRelay.name)
        controller.add(shop, contentWorld: Web.world, name: StoreRelay.name)
        controller.add(iconChanges, contentWorld: Web.world, name: IconRelay.name)
        controller.add(forms, contentWorld: Web.world, name: FormRelay.name)
        controller.addScriptMessageHandler(passkeyRelay, contentWorld: Web.world, name: PasskeyRelay.name)
        hovered.tab = self
        controller.add(hovered, contentWorld: .defaultClient, name: HoveredLink.name)
        controller.add(middles, contentWorld: Web.world, name: MiddleRelay.name)
        controller.add(presses, contentWorld: Web.world, name: PressRelay.name)
        translate.tab = self
        controller.add(translate, contentWorld: Web.world, name: TranslateRelay.name)
        // These two patch the page's own functions (getUserMedia, play), so
        // they live in the page's world and are heard from there.
        controller.add(capture, contentWorld: .page, name: CaptureRelay.name)
        controller.add(speed, contentWorld: .page, name: Speed.name)
        controller.addScriptMessageHandler(ShieldRelay.shared, contentWorld: Web.world, name: ShieldRelay.name)
        Shield.shared.protect(controller)
        built = web
        // A tab muted before it went to sleep wakes muted.
        if muted { Muter.set(true, on: web) }
        arm(hiding: veils)

        watch = [
            web.observe(\.title, options: [.new]) { [weak self] _, _ in
                MainActor.assumeIsolated { self?.title = self?.built?.title ?? "" }
            },
            web.observe(\.url, options: [.new]) { [weak self] _, _ in
                MainActor.assumeIsolated {
                    guard let self, let fresh = self.built?.url else { return }
                    // about:blank is never a destination. Putting a pinned tab
                    // to sleep loads it deliberately to make WebKit give the
                    // page back — and letting that overwrite the address is how
                    // a pinned tab lost the only thing that could bring it
                    // back, and vanished from the session altogether.
                    guard fresh.absoluteString != "about:blank" else { return }
                    if self.held != nil {
                        if fresh == self.heldOver { return }
                        self.held = nil
                    }
                    // By site, port included: localhost:3000 to localhost:5173
                    // is another project, with another icon.
                    let moved = Favicons.site(fresh) != self.address.flatMap(Favicons.site)
                    self.address = fresh
                    // Within the same origin — history.pushState, a fragment —
                    // the page on screen is the one at the new address.
                    if let now = self.committed, now.scheme == fresh.scheme, now.host() == fresh.host(), now.port == fresh.port {
                        self.committed = fresh
                    }
                    if moved { self.adoptIcon() }
                }
            },
            web.observe(\.estimatedProgress, options: [.new]) { [weak self] _, _ in
                MainActor.assumeIsolated { self?.progress = self?.built?.estimatedProgress ?? 0 }
            },
            web.observe(\.isLoading, options: [.new]) { [weak self] _, _ in
                MainActor.assumeIsolated { self?.loading = self?.built?.isLoading ?? false }
            },
            web.observe(\.canGoBack, options: [.new]) { [weak self] _, _ in
                MainActor.assumeIsolated { self?.canGoBack = self?.built?.canGoBack ?? false }
            },
            web.observe(\.canGoForward, options: [.new]) { [weak self] _, _ in
                MainActor.assumeIsolated { self?.canGoForward = self?.built?.canGoForward ?? false }
            },
            web.observe(\.cameraCaptureState, options: [.new]) { [weak self] _, _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.camera = self.built?.cameraCaptureState ?? .none
                    self.onCapture?(self)
                }
            },
            web.observe(\.microphoneCaptureState, options: [.new]) { [weak self] _, _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.microphone = self.built?.microphoneCaptureState ?? .none
                    self.onCapture?(self)
                }
            },
        ]

        relay.tab = self
        veils_.tab = self
        forms.tab = self
        images.tab = self
        shop.tab = self
        capture.tab = self
        iconChanges.tab = self
        middles.tab = self
        presses.tab = self
        ears.watch(web) { [weak self] on in
            self?.noisy = on
            if on { self?.hasMedia = true }
        }
        return web
    }

    /// Between two fifths and three times, which is as far as a page is worth
    /// pushing in either direction.
    func magnify(to value: CGFloat) {
        let wanted = min(3, max(0.4, value))
        guard abs(wanted - web.pageZoom) > 0.004 else { return }
        web.pageZoom = wanted
        zoom = wanted
        rememberZoom()
        onZoom?(self, wanted)
    }

    func magnify(by factor: CGFloat) { magnify(to: web.pageZoom * factor) }

    /// ⌘0 undoes both kinds of zoom at once — whichever one you reached for —
    /// back to the size every site starts at.
    func resetZoom() {
        magnify(to: Tab.defaultZoom)
        guard web.magnification != 1 else { return }
        web.magnification = 1
        onZoom?(self, 1)
    }

    // MARK: - media

    func setVolume(_ value: CGFloat) {
        volume = max(0, min(1, value))
        let v = volume
        built?.evaluateJavaScript(
            "window.__searchVol=\(v);document.querySelectorAll('video, audio').forEach(function(m){m.volume=\(v)})"
        )
    }

    func togglePlayback() {
        guard hasMedia else { return }
        if noisy { pausePlayback() } else { resumePlayback() }
    }

    /// Stopped the way the keyboard's ⏯ stops it: the page's own player is
    /// asked to, where it has said it can be (a media session), and it then
    /// knows it is paused. A video paused behind its player's back is one
    /// the player may start again — YouTube's does, seconds later. Where
    /// WebKit has nothing to ask, the media itself is stopped as before.
    func pausePlayback(then done: ((Bool) -> Void)? = nil) {
        let web = web
        Store.interacted(with: web)
        Playback.ask(web, Playback.pause) { asked in
            if !asked { web.pauseAllMediaPlayback {} }
            done?(asked)
        }
    }

    func resumePlayback(then done: ((Bool) -> Void)? = nil) {
        Store.interacted(with: web)
        let web = web
        Playback.ask(web, Playback.play) { asked in
            if !asked {
                web.evaluateJavaScript(
                    "document.querySelectorAll('video, audio').forEach(function(m){if(m.paused)m.play().catch(function(){})})"
                )
            }
            done?(asked)
        }
    }

    // MARK: - taking things off the page

    /// What gets injected into the *next* document: the scroll reporter, the
    /// pointing mode, and this site's stylesheet of things you have hidden. The
    /// stylesheet goes in before the document has a body, so nothing is ever
    /// seen arriving and then leaving again.
    func arm(hiding css: String, for site: String? = nil) {
        veils = css
        guard let built else { return }
        let controller = built.configuration.userContentController
        controller.removeAllUserScripts()
        // A bench tab's `early` script, ahead of everything, the blocker's too.
        if let benchEarly {
            controller.addUserScript(WKUserScript(source: benchEarly, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .page))
        }
        controller.addUserScript(
            WKUserScript(source: ScrollRelay.script, injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: Web.world)
        )
        // At the start, so its pageshow runs ahead of the page's own
        // (see KeptScroll.swift).
        controller.addUserScript(
            WKUserScript(source: KeptScroll.script, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: Web.world)
        )
        controller.addUserScript(
            WKUserScript(source: Veiling.picker, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: Web.world)
        )
        controller.addUserScript(
            WKUserScript(source: FormRelay.script, injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: Web.world)
        )
        controller.addUserScript(
            WKUserScript(source: IconRelay.script, injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: Web.world)
        )
        if AutoScroll.on {
            controller.addUserScript(
                WKUserScript(source: AutoScroll.script, injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: Web.world)
            )
        }
        // Every frame: a swipe over an embedded map is the map's, and only the
        // map's own document can say so.
        controller.addUserScript(
            WKUserScript(source: Swipe.watch, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: Web.world)
        )
        // One script for both, every frame in Search's world: each script is
        // parsed and kept by every frame on its own. The pop-up guard's as a
        // script of its own added 5.5 MB to a page of 200 frames; inside this
        // one, nothing measurable (PopupGuard.swift).
        controller.addUserScript(
            WKUserScript(source: ImageRelay.watch + PressRelay.watch, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: Web.world)
        )
        // The store's "Add to Search" only where Search can add extensions.
        // Before macOS 15.4 it was drawn all the same, and pressing it did
        // nothing at all; Settings › Extensions says what they need instead.
        if #available(macOS 15.4, *) {
            controller.addUserScript(
                WKUserScript(source: StoreRelay.script, injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: Web.world)
            )
        }
        // Every frame, in the page's world: a call is often an embed on
        // someone else's page, and the watch wraps the page's own
        // getUserMedia (see Capture.swift).
        controller.addUserScript(
            WKUserScript(source: CaptureRelay.watch, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .page)
        )
        // Every frame: the tab's volume on every media element that starts
        // playing, embedded players too.
        controller.addUserScript(
            WKUserScript(source: Tab.volumeScript, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .page)
        )
        // Only while videos wait for a click; every frame, for embedded players.
        if ClickPlay.on {
            controller.addUserScript(
                WKUserScript(source: ClickPlay.script, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: Web.world)
            )
        }
        // Every frame: videos are embedded more often than not (see Speed.swift).
        if Speed.on {
            controller.addUserScript(
                WKUserScript(source: Speed.watch, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .page)
            )
        }
        // The blocker's scriptlets for where this document is going, if its
        // lists have any for it (see Shield.swift). The page's world: they
        // stand in for the page's own fetch and JSON.
        for script in Shield.shared.scripts(for: site ?? address?.host()) {
            controller.addUserScript(script)
        }
        // Only while Settings says so: off, pages get nothing at all.
        if HoveredLink.on {
            controller.addUserScript(WKUserScript(
                source: HoveredLink.script, injectionTime: .atDocumentStart,
                forMainFrameOnly: false, in: .defaultClient
            ))
        }
        // The main frame only: a middle-click on a link inside an ad iframe is
        // that frame's own business, and its link is not this tab's to open.
        controller.addUserScript(
            WKUserScript(source: MiddleRelay.watch, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: Web.world)
        )
        // Every frame, in the page's own world and ahead of its scripts: a
        // live player's speed nudges go through it (see LiveRate.swift).
        controller.addUserScript(
            WKUserScript(source: LiveRate.script, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .page)
        )
        // Every frame, in the page's own world: a page an extension lists
        // reaches it as chrome.runtime (see ExtensionExternal.swift).
        if let external = ExtensionExternal.script {
            controller.addUserScript(
                WKUserScript(source: external, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .page)
            )
        }
        // Passkeys stand in the page's own world — they replace the page's
        // functions — and reach Search through a bridge in Search's, off or on:
        // an extension's page script can carry the patch either way (see
        // Passkeys.swift and ExtensionShims.passkeys).
        if !FormRelay.passkeysOffered {
            controller.addUserScript(
                WKUserScript(source: FormRelay.withoutPasskeys, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .page)
            )
        } else {
            controller.addUserScript(
                WKUserScript(source: PasskeyRelay.page, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .page)
            )
        }
        controller.addUserScript(
            WKUserScript(source: PasskeyRelay.bridge, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: Web.world)
        )
        guard !css.isEmpty else { return }
        controller.addUserScript(
            WKUserScript(source: Veiling.style(css), injectionTime: .atDocumentStart, forMainFrameOnly: true, in: Web.world)
        )
    }

    /// The same stylesheet, for the page that is already up.
    func applyVeils(_ css: String) {
        built?.evaluateInSearch(Veiling.style(css))
    }

    func startPicking() { web.evaluateInSearch("window.__officeVeil && window.__officeVeil.on()") }
    func stopPicking() { web.evaluateInSearch("window.__officeVeil && window.__officeVeil.off()") }

    func foundSignIn() { onSignIn?(self) }

    /// From the page, in CSS pixels; passed on in points. Page zoom is the
    /// only scale between the two that matters here.
    /// `passwords`: a box of a sign-in with a password, not one only for
    /// passkeys.
    func fieldFocused(_ rect: CGRect?, passwords: Bool = true) {
        guard let rect else {
            onField?(self, nil, false)
            return
        }
        let zoom = built?.pageZoom ?? 1
        onField?(self, CGRect(
            x: rect.minX * zoom, y: rect.minY * zoom,
            width: rect.width * zoom, height: rect.height * zoom
        ), passwords)
    }

    /// A name and password the page has just sent — held, not yet offered.
    /// Whether the sign-in worked is only known afterwards: a page that
    /// comes back without a password box took it, one that still has the
    /// box refused it, and only the first is worth remembering.
    private var sent: (host: String, user: String, password: String, clear: Bool, at: Date)?

    func sentSignIn(user: String, password: String) {
        // The host now, while the page is still the sign-in page: a moment
        // later it may be somewhere else entirely, and that is not where
        // the password belongs.
        guard let host = pageAddress?.host()?.lowercased() else { return }
        let bare = host.withoutWWW
        sent = (bare, user, password, pageAddress?.scheme?.lowercased() == "http", Date())
    }

    /// The page has moved on — a new document has loaded, or the sign-in
    /// fields have gone. If a password went out recently and there is no
    /// longer a box for it, that is a sign-in that took.
    ///
    /// A new document is judged at once. Fields that a page removed by
    /// itself are given a moment first: a sign-in built into the page closes
    /// its form the instant you press the button and puts it back if the
    /// server says no — and offering in between is offering a password that
    /// may be wrong.
    func settleSignIn(navigated: Bool = true) {
        guard let sent else { return }
        guard Date().timeIntervalSince(sent.at) < 45 else {
            self.sent = nil
            return
        }
        guard navigated else {
            let stamp = sent.at
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                // Only if nothing newer went out in the meantime.
                guard let self, self.sent?.at == stamp else { return }
                self.settleSignIn(navigated: true)
            }
            return
        }
        web.evaluateInSearch("!!(window.__officeForms && window.__officeForms.hasPassword())") { [weak self] still in
            MainActor.assumeIsolated {
                guard let self, let sent = self.sent else { return }
                // The box is still there: a refused sign-in, or the second
                // step of one. Kept for a moment longer, in case the page is
                // still on its way.
                if (still as? Bool) == true { return }
                self.sent = nil
                self.onCredentials?(self, sent.host, sent.user, sent.password, sent.clear)
            }
        }
    }

    /// Puts a remembered name and password where a person would have typed
    /// them. Nothing is echoed back and nothing is written down here.
    /// `done`, when given, hears back `false` for the one case worth saying
    /// something about: the sign-in fields that were there a moment ago,
    /// when this was offered, are gone by the time it actually runs.
    /// With `onlyOn`, the page checks for itself, as the script runs, that it
    /// is still that origin, port and all: a document that changed after the
    /// last check on this side gets nothing (from upstream 86a67e11).
    func fill(user: String, password: String, onlyOn page: URL? = nil, done: ((Bool) -> Void)? = nil) {
        var origin = ""
        if let page {
            guard let known = Self.origin(of: page) else { done?(false); return }
            origin = known
        }
        web.evaluateInSearch(
            "(function(){ const origin = \(JS.literal(origin)); "
            + "if (origin && location.origin !== origin) return false; "
            + "return !!(window.__officeForms && window.__officeForms.fill(\(JS.literal(user)), \(JS.literal(password)))); })()"
        ) { result in
            done?((result as? Bool) ?? false)
        }
    }

    /// A page's origin as `location.origin` writes it: scheme, host, and a
    /// port only when it isn't the scheme's own.
    nonisolated static func origin(of url: URL?) -> String? {
        guard let url, let scheme = url.scheme?.lowercased(), let host = url.host(percentEncoded: true)?.lowercased(),
              !host.isEmpty
        else { return nil }
        let bracketed = host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
        let port = url.port.flatMap { (scheme == "https" && $0 == 443) || (scheme == "http" && $0 == 80) ? nil : $0 }
        return "\(scheme)://\(bracketed)" + (port.map { ":\($0)" } ?? "")
    }

    func picked(selector: String, label: String, note: String) {
        onPick?(self, selector, label, note)
    }

    /// Show one hidden thing while the pointer rests on its row in the list.
    func peek(_ selector: String, keeping css: String) {
        web.evaluateInSearch(
            "window.__officeVeil && window.__officeVeil.peek(\(JS.literal(css)), \(JS.literal(selector)))"
        )
    }

    func unpeek(_ css: String) {
        web.evaluateInSearch("window.__officeVeil && window.__officeVeil.unpeek(\(JS.literal(css)))")
    }

    func pickingEnded() { onPickEnd?(self) }
    func pickingFailed(_ reason: String) { onPickTrouble?(self, reason) }

    /// Called from the page, a few dozen times a second at most — the script
    /// already waits for a frame before it says anything.
    func scrolled(to y: Double, of ceiling: Double) {
        // In hundredths, and only when that changes. The page reports once a
        // frame while it scrolls — 120 times a second on a 120 Hz screen — and
        // each new value had the window redraw the tab's fill, a third of a
        // core on the thread WebKit needs to put the scrolled page on screen.
        let fraction = ceiling > 0 ? (min(1, max(0, y / ceiling)) * 100).rounded() / 100 : 0
        if fraction != reading { reading = fraction }
    }

    func go(to url: URL) {
        // Judged by the page it shows, not by how it was made: a tab an
        // extension's page opened with window.open is built from that
        // extension's configuration too. A tab with no page yet was just
        // built for where it is going, so it goes there.
        if let onCross, let here = built?.url ?? address,
           Browser.extensionHost(of: here) != Browser.extensionHost(of: url) {
            onCross(self, url)
            return
        }
        // Set straight away rather than waiting for the observer: the tab has to
        // stop being blank in the same frame the field disappears, or the empty
        // state flashes back for an instant on its way out.
        address = url
        held = nil
        title = ""
        failure = nil
        reading = 0
        reader = false
        typing = false
        immersed = false
        hasMedia = false
        volume = 1
        draft = ""
        // Sent somewhere new, a sleeping tab is simply awake again — with
        // nothing of where it was before to bring back.
        pending = nil
        memory = nil
        picture = nil
        cover = nil
        adoptIcon()
        // Not before Shield's lists are in, at launch (see Shield.whenReady).
        loadGeneration &+= 1
        let token = loadGeneration
        // And not before its store's session cookies of the last run are
        // back, or brought back after its network process ended while it
        // slept (SessionCookies.beforeLoad, from upstream e4e41ea6).
        let store = web.configuration.websiteDataStore
        SessionCookies.beforeLoad(in: store) {
            Shield.shared.whenReady { [weak self] in
                guard let self, self.loadGeneration == token else { return }
                self.web.open(url)
            }
        }
    }

    /// Brought back from the last session: everything the row needs to draw it,
    /// and nothing fetched.
    func restore(url: URL, title: String, name: String? = nil) {
        address = url
        self.title = title
        self.name = name
        pending = url
        adoptIcon()
    }

    /// True for a tab that has a place and an address but is holding no page —
    /// brought back from the last session, or put down with ⌘W while pinned.
    var asleep: Bool { pending != nil }

    /// ⌘W on a pinned tab. The letter keeps its place in the row and the
    /// address is remembered; everything the page was holding is let go, so a
    /// pin you are not reading costs a line in a file and nothing else.
    /// Given `home`, it is put down there instead of where it was: Arc's pin
    /// that goes back to its pinned page once closed (see Preferences.pinsGoHome).
    func rest(at home: URL? = nil) {
        guard let url = home ?? address else { return }
        // The title was the page it is leaving; the host stands in until the
        // pinned page is woken and names itself.
        if let home, address != home {
            address = home
            title = home.host ?? ""
        }
        pending = url
        memory = nil
        picture = nil
        reading = 0
        noisy = false
        stale = false
        pull = nil
        // Loading about:blank here looked like letting the page go, and
        // wasn't: WebKit keeps the document it just left in the back-forward
        // cache — alive, suspended, and still counted by its own origin as an
        // open tab. Coming back then started a second x.com beside a first
        // that would never answer, and the second waited for it until you
        // gave up and reloaded by hand. Only tearing the view down ends the
        // page; the next wake() builds a fresh one, and a fresh one boots.
        discard(closing: true)
    }

    /// Nobody has looked at this page for a while. Its view goes, as with a
    /// pin put down by hand, but its history and a picture of it stay: the
    /// view built to wake it opens the same page, at the same place, with
    /// Back still going back. What was typed and not sent is the one thing
    /// that can't come back, which is why the browser asks `unsaved` first.
    func sleep(picture: Data?) {
        guard let url = address, let built else { return }
        memory = built.interactionState
        // A private tab's stays in memory: nothing of one is written down.
        self.picture = picture.map { KeptPicture($0, inMemory: shy) }
        pending = url
        stale = false
        pull = nil
        discard()
    }

    // MARK: - coming back to where you were

    /// The longest video or recording on the page and how far into it you
    /// were, taken as the tab goes to sleep. The page's history brings back
    /// its scroll position but not this: a video at 2:07 came back at 0:00.
    private var place: (time: Double, length: Double)?
    /// Set on waking, for the first finished load to put the video back.
    private var placing: (time: Double, length: Double)?

    /// What the page's media is doing, read in Search's own world. One
    /// line per element: where it is, how long it is, whether it is heard.
    static let mediaProbe = """
    (function () {
      var out = [];
      document.querySelectorAll('video, audio').forEach(function (m) {
        var length = isFinite(m.duration) ? m.duration : -1;
        out.push({ t: m.currentTime || 0, d: length, e: m.ended,
                   heard: !m.paused && !m.ended && !m.muted && m.volume > 0 });
      });
      return JSON.stringify(out);
    })()
    """

    /// Asked just before sleeping: whether the page is playing sound
    /// WebKit's flag missed (it once said silent over a hidden tab playing
    /// aloud), and where its main video was. Nothing heard, nothing kept,
    /// for a page that can't answer.
    func listen(_ done: @escaping (_ heard: Bool) -> Void) {
        guard let built else { return done(false) }
        let muted = self.muted
        built.evaluateInSearch(Tab.mediaProbe) { [weak self] value in
            MainActor.assumeIsolated {
                guard let self,
                      let text = value as? String,
                      let list = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [[String: Any]]
                else { return done(false) }
                let heard = !muted && list.contains { $0["heard"] as? Bool == true }
                let main = list
                    .filter { ($0["d"] as? Double ?? -1) > 0 && $0["e"] as? Bool != true }
                    .max { ($0["d"] as? Double ?? 0) < ($1["d"] as? Double ?? 0) }
                if let main, let time = main["t"] as? Double, let length = main["d"] as? Double, time > 3 {
                    self.place = (time, length)
                } else {
                    self.place = nil
                }
                done(heard)
            }
        }
    }

    /// After a tab that slept has loaded again: its video back where it
    /// was. The player takes a moment to exist and to know its length, so
    /// the page looks for it a few times a second for up to fifteen, and
    /// moves only the element of the same length — not an advert or a
    /// preview that got there first.
    func returnToPlace() {
        guard let to = placing, let built else { return }
        placing = nil
        built.evaluateInSearch("""
        (function (time, length) {
          var tries = 0;
          (function look() {
            var found = null;
            document.querySelectorAll('video, audio').forEach(function (m) {
              if (isFinite(m.duration) && Math.abs(m.duration - length) < 2) found = m;
            });
            if (found && found.readyState >= 1) {
              if (Math.abs(found.currentTime - time) > 2) found.currentTime = time;
              return;
            }
            if (++tries < 60) setTimeout(look, 250);
          })();
        })(\(to.time), \(to.length))
        """)
    }

    // MARK: - how you use it

    /// How long you were away each time you came back to this tab, the last
    /// eight. Sleep reads these to tell a tab you keep returning to from
    /// one you opened once and left.
    private(set) var gaps: [TimeInterval] = []

    /// Coming back to this tab: `touched` still says when you left it.
    /// Flicking through tabs in under half a minute isn't being away.
    func cameBack() {
        let gap = unseenFor
        guard gap >= 30, !shy else { return }
        gaps.append(gap)
        if gaps.count > 8 { gaps.removeFirst() }
        if let host = address?.host() { Habits.note(gap, for: host) }
    }

    /// The last thing Sleep was told when it tried this tab — "asleep", or
    /// what kept it awake. For `./bench tabs`, and for you to ask.
    var sleepAnswer: String?

    /// A page moved to another space must use that space's cookies. WebKit
    /// binds the store when the view is made, so keep its restorable state
    /// and build the view again with the destination's store.
    func rehome(in space: UUID) {
        guard !shy, !bench, store !== Spaces.store(for: space) else { return }
        if let built {
            memory = built.isLoading ? nil : built.interactionState
            pending = address ?? built.url
            picture = nil
            cover = nil
            discard()
        }
        configuration = Web.configuration(space: space)
    }

    /// Settings › Videos wait for a click, changed: the page's next view
    /// is made the new way. One already made keeps what it was made with —
    /// WebKit fixes it then — until the tab closes or sleeps.
    func playbackChanged() {
        // One not made yet is made with what Settings says then.
        made?.mediaTypesRequiringUserActionForPlayback = Web.playback
    }

    /// Whether the page holds something typed and not yet sent — a draft, a
    /// half-filled form. A page that can't answer is treated as holding
    /// nothing: a PDF, an image, a page whose process has already gone.
    func unsaved(_ done: @escaping (Bool) -> Void) {
        guard let built else { return done(false) }
        built.evaluateInSearch(
            "!!(window.__officeForms && window.__officeForms.unsaved && window.__officeForms.unsaved())"
        ) { value in
            MainActor.assumeIsolated { done((value as? Bool) == true) }
        }
    }

    /// The page as it looks right now, compressed. Drawn by the page's own
    /// process, so a view that is off screen — every tab but the one you are
    /// on — can still be pictured. Nil when there is nothing to draw.
    func snapshot(_ done: @escaping (Data?) -> Void) {
        guard let built else { return done(nil) }
        built.takeSnapshot(with: nil) { image, _ in
            guard let image, let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
                return done(nil)
            }
            DispatchQueue.global(qos: .utility).async {
                let data = Tab.jpeg(cg)
                DispatchQueue.main.async { done(data) }
            }
        }
    }

    /// A small picture of the page for the tab switcher. A sleeping tab's
    /// comes from the picture kept for waking it; a tab brought back from
    /// last time and not opened yet has none, rather than a page built for it.
    func preview(width: CGFloat, _ done: @escaping (NSImage?) -> Void) {
        if let picture {
            DispatchQueue.global(qos: .userInitiated).async {
                let source = picture.bytes.flatMap { CGImageSourceCreateWithData($0 as CFData, nil) }
                let options = [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceThumbnailMaxPixelSize: Int(width * 2)
                ] as CFDictionary
                let thumbnail = source.flatMap { CGImageSourceCreateThumbnailAtIndex($0, 0, options) }
                DispatchQueue.main.async {
                    let image = thumbnail.map { NSImage(cgImage: $0, size: NSSize(width: $0.width, height: $0.height)) }
                    done(image)
                }
            }
            return
        }
        guard let built else { return done(nil) }
        let configuration = WKSnapshotConfiguration()
        configuration.snapshotWidth = NSNumber(value: Double(width))
        built.takeSnapshot(with: configuration) { image, _ in done(image) }
    }

    nonisolated private static func jpeg(_ image: CGImage) -> Data? {
        let data = NSMutableData()
        guard let out = CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(out, image, [kCGImageDestinationLossyCompressionQuality: 0.55] as CFDictionary)
        return CGImageDestinationFinalize(out) ? data as Data : nil
    }

    /// What the store page's own button should say: added, on its way, or
    /// free to add.
    func tellStore(installed: [String], busy: String?) {
        guard let built,
              let data = try? JSONSerialization.data(withJSONObject: ["installed": installed, "busy": busy.map { $0 as Any } ?? NSNull()]),
              let json = String(data: data, encoding: .utf8)
        else { return }
        built.evaluateInSearch("window.__officeStore && window.__officeStore.state(\(json))")
    }

    /// The picture comes off the moment there is something better under it
    /// — the page, painted — or you reach for the page yourself.
    func uncover(after delay: TimeInterval = 0) {
        guard let shown = cover else { return }
        guard delay > 0 else {
            cover = nil
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.cover === shown else { return }
            self.cover = nil
        }
    }

    /// The page as it was when its video went out to the floating window,
    /// over it while it lands (see Browser.land).
    func cover(with picture: NSImage) {
        cover = picture
    }

    /// That picture off, if it is still the one up.
    func uncover(_ picture: NSImage) {
        guard cover === picture else { return }
        cover = nil
    }

    /// Set when WebKit said the page's process went away while nobody was
    /// looking at the tab. Coming back to it loads the page again rather
    /// than showing the white that is left.
    var stale = false

    /// The process behind this page just died while it was the one on
    /// screen. `reload()`/`reloadFromOrigin()` lean on state the dead
    /// process was keeping — asking for the address back instead is the
    /// same trick `revive()` and the hollow branch of `reload()` already
    /// use, and the one that doesn't depend on anything the crash took with
    /// it. Tried twice: right after a process dies, WebKit doesn't always
    /// accept the very next load, which is what a reload that looks like it
    /// did nothing actually was.
    ///
    /// Not for ever, though. A page that takes its process down as it loads
    /// came straight back to die again, and the tab reloaded itself until
    /// Search was quit. Past two deaths a minute the page says so and waits
    /// for Try again (from upstream 328d0c6a, #849). Answers whether the page
    /// was asked for again.
    @discardableResult
    func recoverFromCrash(_ end: PageEnd = .unknown, at now: Date = Date()) -> Bool {
        guard let address else { return false }
        guard crashes.another(at: now) else {
            failure = end.message
            dead = true
            return false
        }
        failure = nil
        loadAndVerify(address)
        return true
    }

    /// How often this page's process has died lately (see CrashCount).
    private var crashes = CrashCount()

    /// Set while the failure up is the one recoverFromCrash gave up with:
    /// there is no process behind the page, so Try again asks for the
    /// address back rather than reloading what isn't there (see reload).
    private var dead = false

    /// `web.load`, checked a moment later rather than trusted outright: a
    /// load handed to WebKit right after a process just died, or as the
    /// very first thing a freshly-built view is asked to do, doesn't always
    /// take — no error, no navigation, just a view that goes on sitting on
    /// about:blank with nothing left to say so. Still there, or still
    /// answering for a process that's already gone, is asked once more.
    /// Which load is the latest: a wait for a window left over from an
    /// earlier one must not load over it.
    private var loadGeneration: UInt64 = 0

    private func loadAndVerify(_ url: URL, state: Any? = nil) {
        loadGeneration &+= 1
        let token = loadGeneration, view = web
        // Not before Shield's lists are in, at launch (see Shield.whenReady).
        // And not before its store's session cookies are back (see above).
        SessionCookies.beforeLoad(in: view.configuration.websiteDataStore) {
            Shield.shared.whenReady { [weak self] in
                self?.continueLoadAndVerify(url, state: state, view: view, token: token, waited: false)
            }
        }
    }

    private func continueLoadAndVerify(_ url: URL, state: Any?, view: PageView, token: UInt64, waited: Bool) {
        guard loadGeneration == token, built === view else { return }
        // Wait for the stage to take the view back before loading into it. A
        // page loaded while its view is off any window boots as a hidden tab,
        // and a site that holds everything until it is shown — x.com does,
        // right down to making no request at all — can then miss being shown a
        // moment later and sit on its placeholder for good. Coming back to a
        // pinned tab after ⌘W is exactly that: select() asks for the view back
        // and wakes the page in the same breath, one synchronous step ahead of
        // SwiftUI actually putting the view on screen. Bounded at about a
        // second, so a wake with no stage waiting for it still loads rather
        // than hanging on one that will never come.
        //
        // The view says when it has a window (PageView.whenInWindow) rather
        // than being asked every 20 ms: asked, a tab woken by ⌘1–⌘9 started
        // loading up to a timer's tick after the stage was ready for it, and
        // a tick that a busy main thread put off made it later.
        if view.window == nil, !waited {
            view.whenInWindow(within: 1) { [weak self, weak view] in
                guard let self, let view else { return }
                self.continueLoadAndVerify(url, state: state, view: view, token: token, waited: true)
            }
            return
        }
        // A tab that slept has its own history to go back to — the page, its
        // back list and its scroll position, in one. Anything else starts
        // from the address. A file does too: its history comes back without
        // the folder it may read, and showed nothing.
        if let state, !url.isFileURL {
            view.interactionState = state
        } else {
            view.open(url)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            // A page that has said why it isn't there (recoverFromCrash gave
            // up, or it never arrived) isn't asked for again behind that.
            guard let self, failure == nil else { return }
            guard built?.url?.absoluteString != "about:blank" else {
                web.open(url)
                return
            }
            web.evaluateJavaScript("document.readyState") { [weak self] _, error in
                MainActor.assumeIsolated {
                    guard let self, self.failure == nil, let error = error as NSError? else { return }
                    guard error.domain == WKErrorDomain,
                          error.code == WKError.webContentProcessTerminated.rawValue
                    else { return }
                    self.web.open(url)
                }
            }
        }
    }

    /// Coming back to a tab. A page whose process was taken away out of sight
    /// — memory pressure, a long sleep — comes back as a white rectangle, and
    /// WebKit does not always say so for a view that was out of its window.
    /// Asked anything at all, the page answers with one particular error, and
    /// the answer to that is to load it again.
    func revive() {
        if stale {
            stale = false
            recoverFromCrash()
            return
        }
        guard !isBlank, pending == nil, !loading, failure == nil else { return }
        // A view with no document behind an address: whatever emptied it, the
        // address is what to show, and reload alone would have nothing to do.
        if hollow, let address {
            web.open(address)
            return
        }
        web.evaluateJavaScript("document.readyState") { [weak self] _, error in
            MainActor.assumeIsolated {
                guard let self, let error = error as NSError? else { return }
                guard error.domain == WKErrorDomain,
                      error.code == WKError.webContentProcessTerminated.rawValue
                else { return }
                self.recoverFromCrash()
            }
        }
    }

    /// Opened for the first time since the app started, or coming back from
    /// ⌘W while pinned. Answers whether there was anything to wake — the
    /// caller's own `revive()`, right after this, is for a tab that went
    /// quiet a different way, and firing it too here raced this very load
    /// with a second one of its own for the same address.
    @discardableResult
    func wake() -> Bool {
        guard let url = pending else { return false }
        pending = nil
        failure = nil
        reading = 0
        reader = false
        typing = false
        immersed = false
        let state = memory
        memory = nil
        placing = place
        place = nil
        if let picture = picture?.bytes, let image = NSImage(data: picture) {
            cover = image
            // Whatever happens to the page, the picture doesn't outstay it.
            uncover(after: 4)
        }
        picture = nil
        loadAndVerify(url, state: state)
        return true
    }

    /// A tab opened by a link is not blank, even though WebKit hasn't started
    /// loading it yet. Saying so now keeps the empty state from flashing up in
    /// the frame between the tab appearing and the page committing.
    func setAddressOptimistically(_ url: URL) {
        address = url
        failure = nil
        adoptIcon()
    }

    /// A new tab again: where it was going turned out to be a file, not a
    /// page, and an address kept for it downloads the file once more
    /// whenever the tab is opened (see Browser.dropEmpty).
    func forget() {
        address = nil
        icon = nil
    }

    func touch() {
        touched = Date()
        touchedAwake = ProcessInfo.processInfo.systemUptime
    }

    /// The same moment on a clock that stops while the Mac sleeps. Sleep
    /// counts how long a tab has been left by this one: a night with the lid
    /// shut is not a night of not using it, and every tab reloading the next
    /// morning was exactly what it is for.
    private(set) var touchedAwake = ProcessInfo.processInfo.systemUptime

    /// How long the Mac has been awake since you last looked at this tab.
    var unseenFor: TimeInterval { ProcessInfo.processInfo.systemUptime - touchedAwake }

    /// True when the web view holds nothing — never loaded, or emptied —
    /// while the tab still names a page. The white page, in other words.
    var hollow: Bool {
        guard let built else { return address != nil }
        guard let there = built.url else { return address != nil }
        return there.absoluteString == "about:blank" && pending == nil && address != nil
    }

    /// A view that has lost its document is given the address back instead:
    /// there is nothing else for it to reload.
    func reload(fromOrigin: Bool = false) {
        // A pin put down with ⌘W has no view left to reload; waking it is
        // the reload.
        guard !wake() else { return }
        reader = false
        // Try again on a page that kept crashing: its process is gone, so
        // the address, checked as recoverFromCrash checks it.
        if dead, let address {
            failure = nil
            loadAndVerify(address)
            return
        }
        // A file is read again with the folder it may read (see open).
        if let address, hollow || address.isFileURL {
            web.open(address)
        } else if fromOrigin {
            web.reloadFromOrigin()
        } else {
            web.reload()
        }
    }
    func stop() { web.stopLoading() }
    /// Straight through, every time. A page that has to be fetched again is
    /// fetched again — nothing is kept behind to make that look otherwise.
    func back() { web.goBack() }
    func forward() { web.goForward() }

    /// Called when the tab is thrown away. Without it the view keeps running
    /// whatever the page left behind — timers, video, sockets.
    func close() {
        onZoom = nil
        onLink = nil
        onPick = nil
        onPickEnd = nil
        onSignIn = nil
        onField = nil
        onCredentials = nil
        discard(closing: true)
    }

    /// The view and everything listening to it, gone — timers, video,
    /// sockets, and the document WebKit would otherwise keep in its
    /// back-forward cache. The tab keeps its address; `web` builds again the
    /// next time anyone asks for it.
    /// `closing`: the tab is closed or put down for good, nothing of its
    /// page wanted any more, and the page is closed at once (see the end).
    private func discard(closing: Bool = false) {
        watch = []
        // The page still loading goes with its view, and what said so goes
        // first: its stopLoading below is heard by no one. Left set, a pin
        // put down mid-load spun on its row for good.
        if loading { loading = false }
        ears.stop()
        camera = .none
        microphone = .none
        forgetDevices()
        guard let web = built else { return }
        built = nil
        // A process too busy to hear the view go would outlive it (from
        // upstream b601de0e, #1264).
        Stuck.watch(web)
        Passkeys.shared.forget(web)
        let controller = web.configuration.userContentController
        Web.release(controller)
        controller.removeAllUserScripts()
        web.onPull = nil
        web.onTouch = nil
        web.onKeys = nil
        web.searchName = nil
        web.onSearch = nil
        web.stopLoading()
        // Detaching a view doesn't end capture while something still holds it.
        // Empty handlers, not nil: some WebKit builds (seen on macOS 14 and 15)
        // call the handler without checking it, and closing a tab crashed
        // (from upstream a9c030f8, #1031).
        web.setCameraCaptureState(.none) {}
        web.setMicrophoneCaptureState(.none) {}
        web.navigationDelegate = nil
        web.uiDelegate = nil
        SecureInput.resign(web)
        web.removeFromSuperview()
        SecureInput.scheduleRelease()
        // WebKit closes a page only when its view is freed, and a view let
        // go here can still be held a long while: by a call into the page
        // still waiting for its answer (going to sleep asks the page three
        // things, and each answer's closure holds the view), a picture being
        // taken, anything else that kept it. A page that doesn't answer — one
        // blocked or stuck — then never let go of its view, nor its view of
        // its process: closed and slept tabs left page processes of hundreds
        // of megabytes running for good (#1806). A view still there a moment
        // on has its page closed by hand: its process, with no page left,
        // ends (one too stuck to hear is ended by WebKit ten seconds later),
        // and whatever still waits on the page hears it is gone and lets the
        // view go. One freed by then went the usual way, untouched.
        //
        // A tab closed has nothing to wait for, and its page is closed now,
        // as Safari closes a tab's. Left to whatever let go of the view
        // last, that could be WebKit itself in the middle of drawing, and
        // Search crashed in WebKit's display link (⌘W over tabs still
        // loading; from upstream aa726777, #1863).
        if closing { Web.close(web) } else { Web.close(web, ifHeldFor: Web.heldGrace) }
    }

    /// Applies the tab's volume level to every media element, including
    /// ones that appear later or live inside shadow roots that call play().
    /// Only once the tab's slider has set one: until then a page's volume
    /// is its own, and every play() here put it back to full.
    static let volumeScript = """
    (function () {
      if (window.__searchPlays) return;
      window.__searchPlays = true;
      var play = HTMLMediaElement.prototype.play;
      HTMLMediaElement.prototype.play = function () {
        if (typeof window.__searchVol === 'number') this.volume = window.__searchVol;
        return play.apply(this, arguments);
      };
    })();
    """
}


/// Whether the page is making noise.
///
/// WebKit knows, but only says so through a name that isn't part of the public
/// framework — so it is asked whether it answers to that name at all before
/// anyone listens, and the tab simply goes without the indicator if it doesn't.
final class AudioWatch: NSObject {
    private static let key = "_isPlayingAudio"

    private weak var web: WKWebView?
    private var tell: ((Bool) -> Void)?

    func watch(_ web: WKWebView, _ tell: @escaping (Bool) -> Void) {
        guard web.responds(to: NSSelectorFromString(AudioWatch.key)) else { return }
        self.web = web
        self.tell = tell
        web.addObserver(self, forKeyPath: AudioWatch.key, options: [.new], context: nil)
    }

    func stop() {
        guard let web, tell != nil else { return }
        web.removeObserver(self, forKeyPath: AudioWatch.key)
        tell = nil
        self.web = nil
    }

    override func observeValue(
        forKeyPath path: String?,
        of object: Any?,
        change: [NSKeyValueChangeKey: Any]?,
        context: UnsafeMutableRawPointer?
    ) {
        guard path == AudioWatch.key else { return }
        let on = (change?[.newKey] as? Bool) ?? false
        DispatchQueue.main.async { self.tell?(on) }
    }

    deinit { stop() }
}

/// The middle button on a link, as the page reports it.
///
/// A middle-click on a link opens it beside the tab you are on, in every
/// other browser, and WebKit leaves that to the browser: it tells the page
/// about the click and hands this app no navigation action for it at all, the
/// way it does for ⌘-click (and where it does report a button, it answers
/// with a mask — 1 left, 2 right, 4 middle — so a check for the middle button
/// as 2 would catch the right one). The page can see the click, though, so
/// the page is asked: its own `auxclick` for the middle button names the link
/// under the pointer, and from there it is an ordinary address to open.
///
/// Only the main frame, only a real link to somewhere this browser
/// would go, and only the middle button. A page's own handler runs as it
/// always did — this says where to, and changes nothing about the click.
///
/// Two things are checked before anything is opened. The event has to carry a
/// real click: a synthesized `auxclick` is not one, so a page that dispatches
/// its own does not get a tab per dispatch. And it has to be unclaimed — a
/// click a page has called `preventDefault` on is a click it has dealt with,
/// which is why this listens as the event comes back up rather than on the
/// way down, where nothing has answered yet.
final class MiddleRelay: NSObject, WKScriptMessageHandler {
    static let name = "officeMiddle"

    weak var tab: Tab?

    static let watch = """
    (function () {
      if (window.__officeMiddle) return;
      window.__officeMiddle = true;
      // Heard on the way down, before the page's own handlers, since some
      // stop the event there — YouTube's links did, and a middle-click on
      // them opened nothing, only some of the time. Whether the page wanted
      // the click for itself is asked once they have all run: a page that
      // prevented it keeps it, as in Chrome.
      // The link is found now: once the event is over its path is empty.
      window.addEventListener('auxclick', function (e) {
        if (e.button !== 1 || !e.isTrusted) return;
        var href = link(e);
        if (!href) return;
        setTimeout(function () {
          if (!e.defaultPrevented) window.webkit.messageHandlers.officeMiddle.postMessage({ href: href });
        }, 0);
      }, true);
      // A page on this Mac linking to another file. WebKit lets a file page
      // read only its own folder, and drops a click on a link out of it
      // before Search is asked: the page stayed where it was, and only the
      // address typed in opened it. Search opens it the way it opens a typed
      // one. A plain click the page hasn't claimed, to a file, not a jump
      // within the page and not a download.
      if (location.protocol === 'file:') window.addEventListener('click', function (e) {
        if (e.button !== 0 || !e.isTrusted || e.defaultPrevented) return;
        if (e.metaKey || e.ctrlKey || e.altKey || e.shiftKey) return;
        var a = anchor(e);
        if (!a || a.hasAttribute('download')) return;
        var target = (a.getAttribute('target') || '').toLowerCase();
        if (['', '_self', '_top', '_parent', '_blank'].indexOf(target) < 0) return;
        var href = a.href;
        if (typeof href !== 'string' || href.indexOf('file:') !== 0) return;
        if (href.split('#')[0] === location.href.split('#')[0]) return;
        e.preventDefault();
        window.webkit.messageHandlers.officeMiddle.postMessage({ file: href, blank: target === '_blank' });
      }, false);
      function anchor(e) {
        var path = e.composedPath();
        for (var i = 0; i < path.length; i++) {
          var tag = path[i].tagName ? path[i].tagName.toLowerCase() : '';
          if (tag === 'a' || tag === 'area') return path[i];
        }
        return null;
      }
      function link(e) {
        // The path, not the parents: a link inside an open shadow root is
        // on it too. An <area> of an image map is a link, and so is an SVG
        // <a>, whose href is an object that holds the address as written.
        var path = e.composedPath();
        for (var i = 0; i < path.length; i++) {
          var el = path[i];
          var tag = el.tagName ? el.tagName.toLowerCase() : '';
          if (tag !== 'a' && tag !== 'area') continue;
          var href = el.href;
          if (href && typeof href === 'object') {
            try { href = href.baseVal ? new URL(href.baseVal, el.baseURI).href : ''; } catch (_) { href = ''; }
          }
          if (!href) continue;
          return href;
        }
        return '';
      }
    })();
    """

    func userContentController(
        _ controller: WKUserContentController,
        didReceive message: WKScriptMessage
    ) {
        // A file page's link to another file (see watch): only from a file
        // page's main frame, only to a file, which then gets the folder it
        // would have had typed in, and no more (WKWebView.open).
        if let body = message.body as? [String: Any], let file = body["file"] as? String {
            guard message.frameInfo.isMainFrame,
                  message.frameInfo.securityOrigin.protocol == "file",
                  let url = URL(string: file), url.isFileURL
            else { return }
            let blank = body["blank"] as? Bool ?? false
            MainActor.assumeIsolated { [weak self] in
                guard let self, let tab, tab.address?.isFileURL == true else { return }
                tab.onFileLink?(tab, url, blank)
            }
            return
        }
        guard let body = message.body as? [String: Any],
              message.frameInfo.isMainFrame,
              let href = body["href"] as? String,
              let url = URL(string: href),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https"
        else { return }
        MainActor.assumeIsolated { [weak self] in
            guard let self, let tab else { return }
            tab.onMiddleClick?(tab, url)
        }
    }
}

/// A web view that reads the two-finger swipe for itself.
final class PageView: WKWebView {
    // MARK: - waiting for a window (upstream #1074)

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil, onWindow != nil else { return }
        // Not in this very step: the stage puts the view in its window and
        // only then gives it its size, and a page asked to load before that
        // starts out laid out at no size.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.window != nil else { return }
            self.arrived()
        }
    }

    /// What is to be done once the view is in a window, and which wait that
    /// is: a timer left over from an earlier wait is no bound for this one.
    private var onWindow: (() -> Void)?
    private var waits: UInt64 = 0

    /// `then`, once this view is in a window, or after `limit` seconds with
    /// none — a view nobody is going to show still has to load.
    func whenInWindow(within limit: TimeInterval, _ then: @escaping () -> Void) {
        waits &+= 1
        let wait = waits
        onWindow = then
        DispatchQueue.main.asyncAfter(deadline: .now() + limit) { [weak self] in
            guard let self, self.waits == wait else { return }
            self.arrived()
        }
    }

    private func arrived() {
        guard let then = onWindow else { return }
        onWindow = nil
        then()
    }

    /// The page's own right-click menu. WebKit puts extensions' items for the
    /// page in it itself; Search adding them again showed each one twice.
    override func willOpenMenu(_ menu: NSMenu, with event: NSEvent) {
        super.willOpenMenu(menu, with: event)
        // WebKit names it for a window, but a new window's page arrives here
        // as a new tab (Browser's createWebViewWith), so it says so. The tab
        // stays behind this one, as in Safari and Chrome, and as a ⌘-click's
        // does; with ⌥ held the item becomes one that goes to it, WebKit's
        // own, as it always was. Without a mouse's middle button, this is
        // the way to a tab in the background that needs no key held.
        if let index = menu.items.firstIndex(where: { $0.identifier?.rawValue == "WKMenuItemIdentifierOpenLinkInNewWindow" }) {
            let item = menu.items[index]
            if let front = item.copy() as? NSMenuItem {
                front.title = "Open Link in New Tab and Go to It"
                front.keyEquivalentModifierMask = .option
                front.isAlternate = true
                menu.insertItem(front, at: index + 1)
            }
            openLink = (item.target, item.action)
            item.title = "Open Link in New Tab"
            item.keyEquivalentModifierMask = []
            item.target = self
            item.action = #selector(openLinkBehind(_:))
        }
        // Copy Clean Link (#594): under WebKit's Copy Link, the same link
        // without its tracking parameters. On the page itself, under Reload,
        // only when the page's own address has some, as Safari does.
        if let index = menu.items.firstIndex(where: { $0.identifier?.rawValue == "WKMenuItemIdentifierCopyLink" }) {
            let item = menu.items[index]
            if let clean = item.copy() as? NSMenuItem {
                copyLink = (item.target, item.action)
                clean.title = "Copy Clean Link"
                clean.identifier = NSUserInterfaceItemIdentifier("SearchCopyCleanLink")
                clean.target = self
                clean.action = #selector(copyCleanLink(_:))
                menu.insertItem(clean, at: index + 1)
            }
        } else if let url, CleanLink.clean(url) != url,
                  let index = menu.items.firstIndex(where: { $0.identifier?.rawValue == "WKMenuItemIdentifierReload" }) {
            let clean = NSMenuItem(title: "Copy Clean Link", action: #selector(copyCleanPage(_:)), keyEquivalent: "")
            clean.identifier = NSUserInterfaceItemIdentifier("SearchCopyCleanLink")
            clean.target = self
            clean.representedObject = url
            menu.insertItem(clean, at: index + 1)
        }
        // The bench's linkmenu: the item it names is chosen as the menu
        // comes up, the way a hand would choose it, and the menu goes.
        if Store.testing, let title = PageView.picking {
            PageView.picking = nil
            RunLoop.main.perform(inModes: [.eventTracking, .default]) {
                if let index = menu.items.firstIndex(where: { $0.title == title }) { menu.performActionForItem(at: index) }
                menu.cancelTracking()
            }
        }
        if let item = menu.items.first(where: { $0.identifier?.rawValue == "WKMenuItemIdentifierSearchWeb" }),
           let name = searchName?() {
            webSearch = (item.target, item.action)
            selection = nil
            evaluateJavaScript(PageView.selected, in: nil, in: .defaultClient) { [weak self] result in
                self?.selection = (try? result.get()) as? String ?? ""
            }
            item.title = "Search with \(name)"
            item.target = self
            item.action = #selector(searchSelection(_:))
        }
    }

    /// The item the bench's linkmenu will choose in the next menu.
    static var picking: String?
    var searchName: (() -> String?)?
    var onSearch: ((String) -> Void)?
    private var selection: String?

    /// The words selected where the right-click was, read when the menu
    /// opens. The selection of a text field is its own, not the page's, so a
    /// field with the caret in it is asked first; a frame with the caret in it
    /// is looked into when it is of the same site. One of another site can't
    /// be, and gives nothing, so WebKit's own action takes the click, as it
    /// always did. A password field gives nothing either.
    static let selected = """
    (function read(doc) {
      var el = doc.activeElement;
      if (el && /^(IFRAME|FRAME)$/.test(el.tagName)) {
        try { return el.contentDocument ? read(el.contentDocument) : ''; } catch (e) { return ''; }
      }
      if (el && (el.tagName === 'TEXTAREA' || (el.tagName === 'INPUT' && el.type !== 'password'))) {
        try {
          var from = el.selectionStart, to = el.selectionEnd;
          if (typeof from === 'number' && typeof to === 'number' && to > from) return el.value.slice(from, to);
        } catch (e) {}
      }
      if (el && el.tagName === 'INPUT' && el.type === 'password') return '';
      var s = doc.getSelection();
      return s ? s.toString() : '';
    })(document)
    """
    private var webSearch: (target: AnyObject?, action: Selector?) = (nil, nil)

    /// WebKit's Open Link in New Window, handed on once the tab it makes is
    /// marked to stay behind. WebKit asks for that tab a moment later, from
    /// the page's process (Browser's createWebViewWith), so the mark lasts a
    /// second and is used up by the first tab asked for.
    private var openLink: (target: AnyObject?, action: Selector?) = (nil, nil)
    private var behindSince: Date?

    @objc private func openLinkBehind(_ item: NSMenuItem) {
        guard let action = openLink.action else { return }
        behindSince = Date()
        NSApp.sendAction(action, to: openLink.target, from: item)
    }

    /// Whether the tab being made now is the menu's, to stay behind.
    func takeBehind() -> Bool {
        defer { behindSince = nil }
        return behindSince.map { Date().timeIntervalSince($0) < 1 } ?? false
    }

    /// WebKit's Copy Link, for Copy Clean Link to clean what it copies.
    private var copyLink: (target: AnyObject?, action: Selector?) = (nil, nil)

    @objc private func copyCleanLink(_ item: NSMenuItem) {
        guard let action = copyLink.action else { return }
        let count = NSPasteboard.general.changeCount
        NSApp.sendAction(action, to: copyLink.target, from: item)
        CleanLink.rewrite(since: count)
    }

    @objc private func copyCleanPage(_ item: NSMenuItem) {
        guard let url = item.representedObject as? URL else { return }
        CleanLink.copy(url)
    }

    @objc private func searchSelection(_ item: NSMenuItem) {
        defer { selection = nil }
        guard let selection, !selection.isEmpty else {
            if let action = webSearch.action { NSApp.sendAction(action, to: webSearch.target, from: item) }
            return
        }
        let words = selection.trimmingCharacters(in: .whitespacesAndNewlines)
        if !words.isEmpty { onSearch?(words) }
    }

    /// Told where a sideways swipe has got to, and nil when there is none.
    var onPull: ((Pull?) -> Void)?
    /// Told the moment the page is reached for — a click, a scroll — so the
    /// picture of a tab waking up never stands between you and the page.
    var onTouch: (() -> Void)?
    /// Told when the keys come to this page, however they got here — a
    /// click, or Tab walked past the other page's last field. With two
    /// pages up it makes this one the focused page (Browser.prepare), which
    /// is safe only because a page can't ask for the keys itself: Search
    /// doesn't implement WebKit's focus request, so element.focus() and
    /// window.focus() never make this view first responder. If that is ever
    /// added, it must not do so for the page that isn't focused.
    var onKeys: (() -> Void)?

    override func becomeFirstResponder() -> Bool {
        let took = super.becomeFirstResponder()
        if took { onKeys?() }
        return took
    }

    override func mouseDown(with event: NSEvent) {
        onTouch?()
        pressedAt = ProcessInfo.processInfo.systemUptime
        super.mouseDown(with: event)
    }

    /// When the page was last pressed, as AppKit hands the press over: before
    /// the page hears of it, so always ahead of anything the page does with
    /// it. The pop-up guard's clock (PopupGuard.swift). The right button's
    /// press reaches the page only when it turns out a click, at its release
    /// (rightMouseUp): that is when it is set for it.
    private(set) var pressedAt: TimeInterval?

    // MARK: - a paused video filling the screen

    /// A video filling the screen and paused gets VisionKit's view laid over
    /// the whole page, a moment later: WebKit has looked into the frame on
    /// screen for text and a subject to lift (VKCImageAnalysisOverlayView).
    /// It has click recognizers of its own, and the one for a single click
    /// took every click, text under it or not: AppKit held the press back
    /// while it decided, the recognizer said yes, and the press never reached
    /// the page. The click that paused a YouTube video was the last the page
    /// heard: neither the video nor its play button played it again, only
    /// the space bar did. Hidden, it is out of the way of the clicks, and
    /// WebKit takes it away itself once the video plays. WebKit's switch
    /// for it (TextRecognitionInVideosEnabled) can't be turned off instead:
    /// the page's process asks all the same, and WebKit ends a process that
    /// asks for what is switched off, so the video's page crashed.
    private weak var hiddenAnalysis: NSView?

    override func didAddSubview(_ subview: NSView) {
        super.didAddSubview(subview)
        guard NSStringFromClass(type(of: subview)).hasPrefix("VKCImageAnalysisOverlayView") else { return }
        if fullscreenState != .notInFullscreen {
            subview.isHidden = true
            hiddenAnalysis = subview
        } else if subview === hiddenAnalysis {
            // The same view, back over a picture in the page: as WebKit has it.
            subview.isHidden = false
            hiddenAnalysis = nil
        }
    }

    /// The side buttons a mouse has for back and forward — button 3 and 4.
    /// No standard hands out that numbering; it's the X11 button order
    /// (0 left, 1 right, 2 middle, 3 back, 4 forward) that most mouse
    /// drivers settled on regardless, so it's what a mouse's own firmware
    /// is tuned to send.
    override func otherMouseDown(with event: NSEvent) {
        switch event.buttonNumber {
        case 3 where canGoBack: goBack()
        case 4 where canGoForward: goForward()
        default:
            pressedAt = ProcessInfo.processInfo.systemUptime
            super.otherMouseDown(with: event)
        }
    }

    /// Logi Options+ sends its Back/Forward buttons as a swipe, not buttons
    /// 3 and 4 — deltaX 1 for back, -1 for forward, as Safari reads it.
    override func swipe(with event: NSEvent) {
        if event.deltaX > 0, canGoBack { goBack() }
        else if event.deltaX < 0, canGoForward { goForward() }
        else { super.swipe(with: event) }
    }

    // MARK: - keys the page didn't use

    /// The keys lately handed to the page. WebKit sends a key the page didn't
    /// use back up the responder chain — the same event, a second time —
    /// where nothing takes it and macOS plays its "can't do that" sound.
    /// Editors that put the text in themselves (X's reply box, anything built
    /// on Draft.js) leave WebKit thinking their keys unused, and so does a
    /// game that moves on the arrows without saying so (#402). Safari keeps
    /// those quiet, and so does this view. The app's own shortcuts never get
    /// this far: its key monitor takes them before the page sees the key.
    ///
    /// Several, not the last one: WebKit answers a moment later, and keys
    /// pressed quickly — or held, repeating — arrive before the answer for
    /// the one before. Remembering only the last, every earlier key beeped.
    private var handed: [NSEvent] = []
    /// How many came back unused and were kept quiet, for the bench.
    static var quieted = 0

    override func keyDown(with event: NSEvent) {
        if let index = handed.firstIndex(where: { PageView.same($0, event) }) {
            handed.remove(at: index)
            PageView.quieted += 1
            return
        }
        handed.append(event)
        // A key the page did use never comes back: only the latest few are
        // kept, and none older than a couple of seconds.
        let now = event.timestamp
        handed.removeAll { now - $0.timestamp > 2 }
        if handed.count > 32 { handed.removeFirst(handed.count - 32) }
        super.keyDown(with: event)
    }

    /// The same key press: the event WebKit sends back is the one it was
    /// given, and no two presses share a timestamp.
    static func same(_ one: NSEvent, _ other: NSEvent) -> Bool {
        one === other || (one.timestamp == other.timestamp && one.keyCode == other.keyCode && one.type == other.type)
    }

    // MARK: - the first frame

    /// A web view that has never drawn is opaque white. In a dark window that
    /// is a flash of it between a link that opens a tab and the page arriving,
    /// so a fresh view starts unseen, over the window's own ground, and comes
    /// in once WebKit says there is something on it worth seeing.
    private(set) var unpainted = false

    /// WebKit says when the first frame is only through names outside the
    /// public framework, so it is asked whether it answers to them first. One
    /// that doesn't gets a view shown straight away, as before.
    func holdForFirstFrame() {
        guard Unlisted.set("_setObservedRenderingProgressEvents:", on: self, to: PageView.firstFrame) else { return }
        unpainted = true
        alphaValue = 0
    }

    /// In, quickly: the page is there, and the fade only covers the frame
    /// between WebKit laying it out and putting it on screen.
    func showFirstFrame() {
        guard unpainted else { return }
        unpainted = false
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.12
            animator().alphaValue = 1
        }
    }

    /// _WKRenderingProgressEventFirstVisuallyNonEmptyLayout — the moment
    /// Safari takes down the picture it shows while a page comes back.
    static let firstFrame: UInt = 1 << 1

    // MARK: - two fingers sideways

    private enum Axis { case across, down }

    private var sideways: CGFloat = 0
    private var gatheredX: CGFloat = 0
    private var gatheredY: CGFloat = 0
    private var axis: Axis?
    /// Which way the gesture set off, decided once and kept. Turning round
    /// mid-swipe pulls the disc back; it never becomes the other disc.
    private var back = true
    /// The page's word on whether this swipe is its own. Nil until it says.
    private var free: Bool?
    private var asked: Date?
    /// Already went somewhere, or was refused: nothing more this gesture.
    private var spent = false
    private var armedNow = false
    private var showing = false
    private var going = false
    private var pulls = 0
    /// Armed and held there: in a moment the disc becomes the list of pages
    /// that way, and moving the fingers up or down picks one (as in Dia).
    private var holding: DispatchWorkItem?
    private var stops: [Stop]?
    private var items: [WKBackForwardListItem] = []
    private var picked = 0
    /// How far the fingers have gone up (or down, below nought) since the
    /// last step through the list.
    private var climbed: CGFloat = 0
    /// Settings › General › Hold a swipe to pick from history. Off unless
    /// asked for; off, a held swipe is a swipe like any other.
    static var holdsHistory = false
    /// How long armed before the list, and how far up or down a step is.
    private static let hold: TimeInterval = 0.45
    private static let step: CGFloat = 22

    /// How far the fingers travel before letting go means it. It was 110,
    /// and going back took a long reach across the trackpad — "too far",
    /// people said; Safari goes on less.
    private static let arm: CGFloat = 70
    /// A quick flick goes too, short of that, as it does in Safari: at least
    /// this far, within `flickTime` of setting off.
    private static let flick: CGFloat = 30
    private static let flickTime: TimeInterval = 0.25
    /// Less than this and there is nothing to show yet — or nothing left to.
    private static let show: CGFloat = 6

    // MARK: - two fingers together

    // The pinch itself is WebKit's own: during the gesture it scales the
    // rendered layers on the GPU around the fingers and only lays the page
    // out again once they lift. Doing the same from here — a real change of
    // scale on every event — was measured at a few frames a second, and the
    // public `setMagnification(_:centeredAt:)` ignores its point and resets
    // the scroll besides, so the pinch stays with WebKit. What is handled
    // here is the one-shot gesture WebKit does not do well on its own.

    /// Two fingers, tapped twice: the block under them fills the width, the
    /// way Safari's smart zoom does; tapped again, the page is back at its
    /// own size with the same spot still under the fingers. The page picks
    /// the block — it is the only one that knows where a column ends.
    override func smartMagnify(with event: NSEvent) {
        guard allowsMagnification else {
            super.smartMagnify(with: event)
            return
        }
        let point = convert(event.locationInWindow, from: nil)
        let js = PageView.smart(x: point.x, y: point.y, scale: magnification, width: bounds.width)
        evaluateJavaScript(js) { [weak self] value, _ in
            MainActor.assumeIsolated {
                guard let self, let text = value as? String, let data = text.data(using: .utf8),
                      let zoom = try? JSONDecoder().decode(SmartZoom.self, from: data)
                else { return }
                self.setMagnification(zoom.scale, centeredAt: point)
                self.evaluateJavaScript("window.scrollTo(\(zoom.x), \(zoom.y))")
            }
        }
    }

    private struct SmartZoom: Decodable {
        var scale: CGFloat
        var x: CGFloat
        var y: CGFloat
    }

    /// Where a smart zoom should land: the scale that fits the block under
    /// the fingers to the width, and the scroll that puts it there with the
    /// tapped spot at the same height. Zoomed in already, it is the way back.
    /// Scroll positions are CSS pixels of the whole page — `window.scrollTo`
    /// moves the magnified view here even on a page whose own overflow is
    /// hidden — and they are read before the scale changes, since the
    /// change itself sends the scroll to the corner.
    static func smart(x: CGFloat, y: CGFloat, scale: CGFloat, width: CGFloat) -> String {
        """
        (function (x, y, s, W) {
          var ox = window.scrollX, oy = window.scrollY;
          var cx = x / s, cy = y / s;
          if (s > 1.05) {
            return JSON.stringify({ scale: 1, x: Math.max(0, ox + cx - x), y: Math.max(0, oy + cy - y) });
          }
          var el = document.elementFromPoint(cx, cy);
          if (!el) return null;
          // The innermost block wide enough to be a column of something — a
          // paragraph's column, a card, a feed — rather than the whole page's
          // layout, which is what walking up to a wide ancestor finds.
          var vw = W / s, best = null, enough = Math.max(240, vw * 0.2);
          for (var e = el; e && e !== document.documentElement; e = e.parentElement) {
            var r = e.getBoundingClientRect();
            if (r.width < 80 || r.height < 16) continue;
            var d = getComputedStyle(e).display;
            if (d === 'inline' || d === 'contents') continue;
            if (!best) best = r;
            if (r.width >= enough) { best = r; break; }
          }
          if (!best) best = el.getBoundingClientRect();
          var pad = 12;
          var target = Math.max(1, Math.min(3, W / (best.width + 2 * pad)));
          if (target < 1.15) target = Math.min(3, s * 2);
          return JSON.stringify({
            scale: target,
            x: Math.max(0, ox + best.left - pad),
            y: Math.max(0, oy + cy - y / target)
          });
        })(\(x), \(y), \(scale), \(width))
        """
    }

    /// A new swipe, by fingers or by the right button: whatever the last
    /// one left behind is cleared.
    private func begin() {
        sideways = 0
        gatheredX = 0
        gatheredY = 0
        axis = nil
        free = nil
        asked = nil
        spent = false
        armedNow = false
        showing = false
        holding?.cancel()
        holding = nil
        stops = nil
        items = []
        // A disc still on its way out belongs to the last gesture. It is
        // already invisible; it is only taken off the stage so the next
        // one arrives fresh rather than fading back in.
        pulls += 1
        if going {
            going = false
            onPull?(nil)
        }
    }

    override func scrollWheel(with event: NSEvent) {
        onTouch?()
        // The page gets every event first and scrolls as it always did. The
        // swipe is only read, never taken — except while its list is open,
        // when up and down are picking a page, not scrolling this one. The
        // gesture's end still reaches the page, which saw it begin.
        if stops == nil || event.phase == .ended || event.phase == .cancelled {
            super.scrollWheel(with: event)
        }
        // Only a live trackpad gesture — not its glide afterwards, and not a
        // mouse wheel, which has no beginning or end to speak of.
        guard event.momentumPhase == [] else { return }
        // And only while the Mac says a swipe may go between pages.
        guard Swipe.followsTheMac else { return }

        switch event.phase {
        case .mayBegin, .began:
            begin()
        case .changed:
            guard !spent else { return }
            if axis == nil {
                // A few points in, the gesture has shown which way it means
                // to go. Only a clearly sideways one is read further.
                gatheredX += abs(event.scrollingDeltaX)
                gatheredY += abs(event.scrollingDeltaY)
                sideways += event.scrollingDeltaX
                guard gatheredX + gatheredY > 6 else { return }
                axis = gatheredX > gatheredY * 1.3 ? .across : .down
                if axis == .down {
                    spent = true
                    return
                }
                back = sideways > 0
                // Nowhere to go that way: nothing to show, and nothing more
                // to read from this gesture.
                if back ? !canGoBack : !canGoForward {
                    spent = true
                    return
                }
                asked = Date()
                armSwipe()
                tell()
                return
            }
            sideways += event.scrollingDeltaX
            if stops != nil { climb(event) }
            tell()
        case .ended:
            release()
        case .cancelled:
            spent = true
            settle(nil)
        default:
            break
        }
    }

    // MARK: - the right button, held and drawn sideways

    // A mouse has no two-finger swipe, and its side buttons are often
    // spoken for (Mission Control, other windows). So the right button,
    // held and drawn left, goes back, and drawn right, forward, as in Opera
    // and Vivaldi. It is the trackpad's swipe in every other way: the same
    // `sideways`, the same disc, the same reach to arm it and quick flick,
    // the same taps under the hand.
    //
    // A Mac opens the page's menu as the right button goes down, and the
    // menu then holds every move until it closes; a drag could never be
    // seen. So the press is kept, and only if the mouse comes up without
    // having gone anywhere is it handed to WebKit, press and release
    // together, and the menu opens as it always did, a moment later.

    /// The right button's press, kept until it is a click or a drag.
    private var rightDown: NSEvent?
    /// This swipe is the mouse's: no page to ask, and no list to hold for,
    /// which would need the fingers to move up and down.
    private var byMouse = false
    /// How far the mouse may wander and the press still be a click.
    private static let still: CGFloat = 6

    /// The page's every frame told to listen to the wheel for a while
    /// (Swipe.watch): only a sideways gesture needs the page's word, and a
    /// page listening to the wheel all the time costs every scroll (from
    /// upstream bda2edfa).
    private func armSwipe() {
        let arm = "window.__officeSwipeArm && window.__officeSwipeArm(); true"
        let pick = NSSelectorFromString("_frames:")
        guard responds(to: pick) else {
            evaluateJavaScript(arm, in: nil, in: Web.world) { _ in }
            return
        }
        typealias Frames = @convention(c) (AnyObject, Selector, @escaping @convention(block) (AnyObject?) -> Void) -> Void
        let frames = unsafeBitCast(method(for: pick), to: Frames.self)
        frames(self, pick) { [weak self] root in
            MainActor.assumeIsolated {
                guard let self else { return }
                var nodes: [AnyObject] = root.map { [$0] } ?? []
                var seen = 0
                while let node = nodes.popLast(), seen < 200 {
                    seen += 1
                    if let info = node.value(forKey: "info") as? WKFrameInfo {
                        self.evaluateJavaScript(arm, in: info, in: Web.world) { _ in }
                    }
                    nodes += (node.value(forKey: "childFrames") as? [AnyObject]) ?? []
                }
                if seen == 0 { self.evaluateJavaScript(arm, in: nil, in: Web.world) { _ in } }
            }
        }
    }

    override func rightMouseDown(with event: NSEvent) {
        onTouch?()
        rightDown = event
        byMouse = true
        begin()
        // No page to ask: the mouse is free to go either way at once.
        free = true
    }

    override func rightMouseDragged(with event: NSEvent) {
        guard let down = rightDown else { return super.rightMouseDragged(with: event) }
        let dx = event.locationInWindow.x - down.locationInWindow.x
        let dy = event.locationInWindow.y - down.locationInWindow.y
        guard !spent else { return }
        if axis == nil {
            guard abs(dx) + abs(dy) > PageView.still else { return }
            axis = abs(dx) > abs(dy) * 1.3 ? .across : .down
            back = dx < 0
            if axis == .down || (back ? !canGoBack : !canGoForward) {
                spent = true
                return
            }
            asked = Date()
        }
        // Drawn left is back, as the trackpad's fingers drawn right are.
        sideways = -dx
        tell()
    }

    override func rightMouseUp(with event: NSEvent) {
        guard let down = rightDown else { return super.rightMouseUp(with: event) }
        rightDown = nil
        defer { byMouse = false }
        if axis == nil {
            // Never went anywhere: a right-click, the page's and its menu's.
            spent = true
            pressedAt = ProcessInfo.processInfo.systemUptime
            super.rightMouseDown(with: down)
            super.rightMouseUp(with: event)
            return
        }
        if axis == .across { release() } else { settle(nil) }
    }

    /// The page has said whether the swipe would scroll something.
    func answer(free yes: Bool) {
        guard axis != .down, !spent else { return }
        guard yes else {
            free = false
            spent = true
            settle(nil)
            return
        }
        guard free == nil else { return }
        free = true
        tell()
    }

    /// Only the distance in the direction it set off in. Past the origin the
    /// other way is just nought.
    private var travel: CGFloat { max(0, back ? sideways : -sideways) }

    private func tell() {
        if free == nil, let asked, Date().timeIntervalSince(asked) > 0.18 {
            // A page that never answers — a PDF, a page that failed to load —
            // still has to be leavable by hand.
            free = true
        }
        guard free == true else { return }

        let travel = travel
        // Drawn all the way back, the disc goes; drawn out again, it returns.
        // Nothing is decided until the fingers lift.
        guard travel >= PageView.show else {
            if showing { settle(nil) }
            return
        }

        let armed = travel >= PageView.arm
        if PageView.holdsHistory, !byMouse, stops == nil, armed != armedNow {
            holding?.cancel()
            holding = nil
            if armed {
                let hold = DispatchWorkItem { [weak self] in self?.openList() }
                holding = hold
                DispatchQueue.main.asyncAfter(deadline: .now() + PageView.hold, execute: hold)
            }
        }
        if armed != armedNow, stops == nil {
            // Two different taps: one for reaching it, a lighter one for
            // stepping back from it, so you know without looking that
            // letting go now is safe.
            NSHapticFeedbackManager.defaultPerformer.perform(
                armed ? .levelChange : .alignment, performanceTime: .now
            )
        }
        armedNow = armed
        settle(Pull(back: back, travel: travel, armed: armed, going: false, stops: stops, picked: picked))
    }

    /// Held long enough: the pages that way, nearest to the fingers — at the
    /// bottom going back, at the top going forward — and that one picked.
    private func openList() {
        holding = nil
        guard !spent, armedNow, stops == nil else { return }
        let list = back ? Array(backForwardList.backList.suffix(8)) : Array(backForwardList.forwardList.prefix(8))
        guard list.count >= 2 else { return }
        items = list
        stops = list.map { Stop(title: $0.title ?? "", url: $0.url) }
        picked = back ? list.count - 1 : 0
        climbed = 0
        NSHapticFeedbackManager.defaultPerformer.perform(.levelChange, performanceTime: .now)
        tell()
    }

    /// Through the list a step at a time, the list sliding with the fingers
    /// under a light that stays put, as in Dia: down brings the row above
    /// under it — further back, or nearer going forward — and up the row
    /// below. With natural scrolling the deltas run with the fingers,
    /// without it against them.
    private func climb(_ event: NSEvent) {
        guard let stops else { return }
        let sign: CGFloat = event.isDirectionInvertedFromDevice ? 1 : -1
        climbed += -sign * event.scrollingDeltaY
        var moved = false
        while climbed >= PageView.step, picked < stops.count - 1 {
            picked += 1
            climbed -= PageView.step
            moved = true
        }
        while climbed <= -PageView.step, picked > 0 {
            picked -= 1
            climbed += PageView.step
            moved = true
        }
        // At either end, the fingers going on further count for nothing.
        climbed = max(-PageView.step, min(PageView.step, climbed))
        if moved { NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now) }
    }

    private func release() {
        defer { spent = true }
        // Let go before the list came: it doesn't come now.
        holding?.cancel()
        holding = nil
        let flicked = !spent && free == true && travel >= PageView.flick
            && (asked.map { Date().timeIntervalSince($0) <= PageView.flickTime } ?? false)
        guard !spent, free == true, armedNow || flicked || stops != nil else {
            settle(nil)
            return
        }
        going = true
        settle(Pull(back: back, travel: travel, armed: true, going: true, stops: stops, picked: picked))
        if stops != nil, items.indices.contains(picked) {
            go(to: items[picked])
        } else if back {
            goBack()
        } else {
            goForward()
        }
        pulls += 1
        let mine = pulls
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.32) { [weak self] in
            guard let self, pulls == mine else { return }
            going = false
            settle(nil)
        }
    }

    private func settle(_ pull: Pull?) {
        if pull == nil {
            holding?.cancel()
            holding = nil
            stops = nil
            items = []
        }
        showing = pull != nil
        onPull?(pull)
    }

}

/// Carries the page's scroll position back to its tab.
///
/// A content controller holds its handlers strongly, so this stands between the
/// two rather than the tab registering itself — otherwise a closed tab is kept
/// alive by the very page it was told to stop showing.
final class ScrollRelay: NSObject, WKScriptMessageHandler {
    static let name = "officeScroll"

    weak var tab: Tab?

    func userContentController(
        _ controller: WKUserContentController,
        didReceive message: WKScriptMessage
    ) {
        guard let body = message.body as? [String: Any] else { return }
        if let side = body["side"] as? String {
            MainActor.assumeIsolated { tab?.web.answer(free: side == "free") }
            return
        }
        guard let y = body["y"] as? Double,
              let ceiling = body["max"] as? Double
        else { return }
        MainActor.assumeIsolated { tab?.scrolled(to: y, of: ceiling) }
    }

    /// Reports passively, and at most ten times a second while the page
    /// scrolls, with the last place always told once it stops. Once a
    /// frame, it woke the page's script, read the page's height (a layout,
    /// on a page that had just changed) and sent a message to the app's
    /// main thread 60 to 120 times a second for a fill that moves in
    /// hundredths and eases over 0.15 s anyway, and is off unless asked for.
    static let script = """
    (function () {
      var waiting = false, last = 0;
      function tell() {
        var root = document.documentElement;
        var y = window.scrollY || root.scrollTop || 0;
        var ceiling = Math.max(1, (root.scrollHeight || 0) - window.innerHeight);
        window.webkit.messageHandlers.\(name).postMessage({ y: y, max: ceiling });
      }
      window.addEventListener('scroll', function () {
        if (waiting) return;
        waiting = true;
        var wait = Math.max(0, 100 - (Date.now() - last));
        setTimeout(function () {
          requestAnimationFrame(function () { waiting = false; last = Date.now(); tell(); });
        }, wait);
      }, { passive: true });
      tell();
    })();
    """
}



extension WKWebView {
    /// An address, or a file on this Mac. WebKit reads a file only when told
    /// which folder the page may read from, and loads nothing at all
    /// otherwise: an .html double-clicked in the Finder, once Search is the
    /// Mac's browser, opened a tab that stayed empty.
    func open(_ url: URL) {
        if url.isFileURL {
            // Its folder, for the pictures and styles beside it — unless the
            // folder is the home folder, the disk or a volume, where the
            // file alone is what was opened.
            let folder = url.deletingLastPathComponent().standardizedFileURL
            let home = FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL
            let tooWide = folder == home || ["/", "/Users", "/Volumes"].contains(folder.path)
                || folder.deletingLastPathComponent().path == "/Volumes"
            loadFileURL(url, allowingReadAccessTo: tooWide ? url : WKWebView.readRoot(folder, home: home))
        } else {
            load(URLRequest(url: url))
        }
    }

    /// A static site's pages in a folder of their own reach for their
    /// styles and pictures one or two folders up (lessons/one.html and
    /// ../assets/style.css), as Safari and Chrome show them (#1342): the
    /// page may read up to two folders above its own, never as far as the
    /// home folder, a folder directly in it (Documents, Desktop, Downloads,
    /// Library…), the disk, a volume or a folder at the disk's top.
    static func readRoot(_ folder: URL, home: URL) -> URL {
        func broad(_ candidate: URL) -> Bool {
            let parent = candidate.deletingLastPathComponent()
            return candidate.path == home.path || parent.path == home.path || candidate.pathComponents.count <= 3
                || parent.path == "/Volumes"
        }
        var root = folder
        for _ in 0..<2 {
            let up = root.deletingLastPathComponent().standardizedFileURL
            guard up.path != root.path, !broad(up) else { break }
            root = up
        }
        return root
    }

    /// JavaScript run in Search's own world (see Web.world), where its page
    /// scripts are, answered the way `evaluateJavaScript` answers: the value,
    /// or nil for none or an error.
    func evaluateInSearch(_ js: String, then: ((Any?) -> Void)? = nil) {
        evaluateJavaScript(js, in: nil, in: Web.world) { result in
            then?(try? result.get())
        }
    }
}

enum JS {
    /// A Swift string written as a JavaScript string literal, quotes and
    /// all, safe to put in a script whatever it holds: JSON's own escaping.
    static func literal(_ text: String) -> String {
        let data = try? JSONSerialization.data(withJSONObject: [text])
        let array = data.flatMap { String(data: $0, encoding: .utf8) } ?? "[\"\"]"
        return String(array.dropFirst().dropLast())
    }
}

/// A page's process dying again and again: made again twice a minute at
/// most, then left as it is. Without a limit, a page that takes its process
/// down as it loads reloads for ever.
struct CrashCount {
    private var times: [Date] = []

    /// One more death. Answers whether making the page again is still worth it.
    mutating func another(at now: Date = Date()) -> Bool {
        times = times.filter { now.timeIntervalSince($0) < 60 } + [now]
        return times.count <= 2
    }

    var gaveUp: Bool { times.count > 2 }
}

/// Why WebKit says a page's process went away: its private
/// `_WKProcessTerminationReason`, given to
/// `_webView:webContentProcessDidTerminateWithReason:` (see Dialogs.swift).
/// `unknown` is a WebKit that gives no reason, through the public callback.
enum PageEnd: Int {
    case unknown = -1
    case memory = 0
    case processor = 1
    case asked = 2
    case crash = 3

    init(webKit reason: Int) { self = PageEnd(rawValue: reason) ?? .crash }

    /// For the log: what to look for there the next time a page gives up.
    var name: String {
        switch self {
        case .unknown: return "no reason given"
        case .memory: return "memory limit"
        case .processor: return "CPU limit"
        case .asked: return "on request"
        case .crash: return "crash"
        }
    }

    /// Over the page, once it has stopped being made again.
    var message: String {
        switch self {
        case .memory: return "This page kept running out of memory."
        default: return "This page kept crashing."
        }
    }
}
