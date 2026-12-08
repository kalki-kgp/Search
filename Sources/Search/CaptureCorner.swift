import AppKit
import SwiftUI
import WebKit

// What pages may use and who is using it: the camera, the microphone, the
// screen and your location, in one button beside the traffic lights (the
// fork's corner, on upstream's own capture states).
//
// WebKit says whether a page is capturing (Tab.capture, kept by upstream's
// CallWatch) but not with what. The page itself knows: every track it was
// handed carries the device's name. So getUserMedia and getDisplayMedia are
// wrapped in every frame, and each frame sends its live tracks back whenever
// the set changes. WebKit's states stay the word on whether a camera or a
// microphone is live; the page only names them, and says when it shares the
// screen or watches where you are, which WebKit doesn't report.
//
// Nothing runs while nothing is capturing: the wrapper waits for a page to
// ask, and the button stays grey until one has.

struct Device: Equatable {
    enum Kind: String { case camera, microphone, screen, location }
    let kind: Kind
    /// "FaceTime HD Camera", "MacBook Air Microphone": empty when the page
    /// never got a name for it.
    let label: String
    /// The frame that holds it, which is not always the tab's own site.
    let site: String
}

final class CaptureRelay: NSObject, WKScriptMessageHandler {
    static let name = "officeCapture"

    weak var tab: Tab?

    static let watch = """
    (function () {
      if (window.__officeCapture) return;
      window.__officeCapture = true;
      var md = navigator.mediaDevices;
      var geo = navigator.geolocation;
      var live = [];
      var watches = {}, asked = 0;
      function tell() {
        live = live.filter(function (t) { return t.readyState === 'live'; });
        var list = live.map(function (t) {
          return { kind: t.__officeScreen ? 'screen' : (t.kind === 'video' ? 'camera' : 'microphone'), label: t.label || '' };
        });
        if (asked > 0 || Object.keys(watches).length) list.push({ kind: 'location', label: '' });
        try { window.webkit.messageHandlers.\(name).postMessage(list); } catch (e) {}
      }
      if (geo) {
        var once = geo.getCurrentPosition, watch = geo.watchPosition, clear = geo.clearWatch;
        // After Stop Using Location the page gets no more of it until it
        // loads again: new asks are refused, answers still on the way dropped.
        var stopped = false, round = 0;
        function refuse(fail) {
          if (typeof fail !== 'function') return;
          setTimeout(function () {
            fail({ code: 1, message: 'User denied Geolocation', PERMISSION_DENIED: 1, POSITION_UNAVAILABLE: 2, TIMEOUT: 3 });
          }, 0);
        }
        geo.getCurrentPosition = function (ok, fail, options) {
          if (stopped) return refuse(fail);
          var done = false, mine = round;
          function settle(f) {
            return function () {
              if (mine !== round) return;
              if (!done) { done = true; asked--; tell(); }
              if (typeof f === 'function') return f.apply(this, arguments);
            };
          }
          asked++; tell();
          return once.call(geo, settle(ok), settle(fail), options);
        };
        geo.watchPosition = function (ok, fail, options) {
          if (stopped) { refuse(fail); return 0; }
          var id = watch.call(geo, ok, function (e) {
            if (e && e.code === 1 && watches[id]) { delete watches[id]; tell(); }
            if (typeof fail === 'function') return fail.apply(this, arguments);
          }, options);
          watches[id] = true; tell();
          return id;
        };
        geo.clearWatch = function (id) {
          clear.call(geo, id);
          if (watches[id]) { delete watches[id]; tell(); }
        };
        window.__officeStopLocation = function () {
          stopped = true; round++;
          Object.keys(watches).forEach(function (id) { clear.call(geo, +id); });
          watches = {}; asked = 0; tell();
          for (var i = 0; i < window.frames.length; i++) {
            try { window.frames[i].postMessage({ __officeStopLocation: 1 }, '*'); } catch (e) {}
          }
        };
        window.addEventListener('message', function (e) {
          if (e.source === window.parent && e.source !== window && e.data && e.data.__officeStopLocation === 1) {
            window.__officeStopLocation();
          }
        });
      }
      if (!md) return;
      function keep(stream, screen) {
        stream.getTracks().forEach(function (t) {
          if (live.indexOf(t) >= 0) return;
          t.__officeScreen = screen;
          live.push(t);
          t.addEventListener('ended', tell);
          var stop = t.stop;
          t.stop = function () { stop.call(t); tell(); };
        });
        tell();
        return stream;
      }
      ['getUserMedia', 'getDisplayMedia'].forEach(function (name) {
        var original = md[name];
        if (typeof original !== 'function') return;
        md[name] = function () {
          return original.apply(this, arguments).then(function (s) { return keep(s, name === 'getDisplayMedia'); });
        };
      });
    })();
    """

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let list = message.body as? [[String: Any]] else { return }
        let origin = message.frameInfo.securityOrigin
        let site = origin.host
        let frame = "\(origin.protocol)://\(origin.host):\(origin.port)|\(message.frameInfo.isMainFrame)"
        let devices = list.compactMap { entry -> Device? in
            guard let kind = (entry["kind"] as? String).flatMap(Device.Kind.init) else { return nil }
            return Device(kind: kind, label: entry["label"] as? String ?? "", site: site)
        }
        MainActor.assumeIsolated { tab?.heard(devices, from: frame) }
    }
}

extension Tab {
    /// Something on this page has the camera, the microphone, the screen or
    /// your location.
    var onAir: Bool {
        capture.any || devices.contains { $0.kind == .screen || $0.kind == .location }
    }

    /// What it has, by name: only what WebKit agrees is still live.
    var inUse: [Device] {
        devices.filter { device in
            switch device.kind {
            case .camera: return capture.camera != .none
            case .microphone: return capture.microphone != .none
            case .screen, .location: return true
            }
        }
    }
}

/// The corner: one button for what pages may use. Grey while nothing is, in
/// the colour of what is live while something is (green for a camera,
/// orange for a microphone, purple for the screen, as macOS marks them, and
/// blue for location). A click lists who has what, and what the site in
/// front has been allowed.
struct CaptureCorner: View {
    @ObservedObject var browser: Browser
    @State private var hovering = false

    static let width: CGFloat = 26

    var body: some View {
        let tabs = browser.capturingTabs
        Button { CaptureMenu.show(for: tabs, browser: browser) } label: {
            Image(systemName: tabs.isEmpty ? "hand.raised" : "hand.raised.fill")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(tint(tabs))
                .frame(width: Self.width, height: 26)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(hovering ? Palette.hover : .clear)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(tabs.isEmpty ? "Permissions" : tabs.map(CaptureMenu.summary).joined(separator: "\n"))
        .animation(Motion.quick, value: hovering)
    }

    private func tint(_ tabs: [Tab]) -> Color {
        if tabs.contains(where: { $0.capture.camera == .active }) { return .green }
        if tabs.contains(where: { $0.capture.microphone == .active }) { return .orange }
        if tabs.contains(where: { $0.devices.contains { $0.kind == .screen } }) { return .purple }
        if tabs.contains(where: { $0.devices.contains { $0.kind == .location } }) { return .blue }
        return Palette.muted
    }
}

@MainActor
enum CaptureMenu {
    private final class Action: NSObject {
        let run: () -> Void
        init(_ run: @escaping () -> Void) { self.run = run }
        @objc func fire() { run() }
    }

    private static var actions: [Action] = []

    /// "meet.google.com: FaceTime HD Camera, MacBook Air Microphone"
    static func summary(of tab: Tab) -> String {
        let site = tab.address?.host() ?? tab.title
        let names = named(tab).map(\.1)
        return names.isEmpty ? site : "\(site): \(names.joined(separator: ", "))"
    }

    /// Each kind the tab has, with the device's name when the page gave one.
    private static func named(_ tab: Tab) -> [(Device.Kind, String)] {
        var out: [(Device.Kind, String)] = []
        let known = tab.inUse
        func add(_ kind: Device.Kind, _ fallback: String, off: Bool) {
            let labels = known.filter { $0.kind == kind }.map(\.label).filter { !$0.isEmpty }
            let name = labels.isEmpty ? fallback : Array(Set(labels)).sorted().joined(separator: ", ")
            out.append((kind, off ? "\(name) (off)" : name))
        }
        if tab.capture.camera != .none { add(.camera, "Camera", off: tab.capture.camera == .muted) }
        if tab.capture.microphone != .none { add(.microphone, "Microphone", off: tab.capture.microphone == .muted) }
        if known.contains(where: { $0.kind == .screen }) { add(.screen, "Screen", off: false) }
        if known.contains(where: { $0.kind == .location }) { add(.location, "Location", off: false) }
        return out
    }

    private static func item(_ title: String, symbol: String? = nil, _ run: @escaping () -> Void) -> NSMenuItem {
        let action = Action(run)
        actions.append(action)
        let item = NSMenuItem(title: title, action: #selector(Action.fire), keyEquivalent: "")
        item.target = action
        if let symbol { item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) }
        return item
    }

    private static func label(_ title: String, symbol: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        item.indentationLevel = 1
        return item
    }

    private static func heading(_ title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }

    static func show(for tabs: [Tab], browser: Browser) {
        actions = []
        let menu = NSMenu()
        menu.autoenablesItems = false
        if tabs.isEmpty {
            menu.addItem(heading("Nothing is using the camera, microphone, screen or location"))
        }
        for (i, tab) in tabs.enumerated() {
            if i > 0 { menu.addItem(.separator()) }
            let head = item(tab.address?.host() ?? tab.title) { browser.select(tab) }
            if let icon = tab.icon?.copy() as? NSImage {
                icon.size = NSSize(width: 16, height: 16)
                head.image = icon
            }
            head.toolTip = "Show this tab"
            menu.addItem(head)
            for (kind, name) in named(tab) {
                let symbol = switch kind {
                case .camera: "video"
                case .microphone: "mic"
                case .screen: "rectangle.inset.filled.on.rectangle"
                case .location: "location"
                }
                menu.addItem(label(name, symbol: symbol))
            }
            if tab.capture.camera != .none {
                let on = tab.capture.camera == .active
                menu.addItem(item(on ? "Turn Off Camera" : "Turn On Camera") { tab.pauseCamera(on) })
            }
            if tab.capture.microphone != .none {
                let on = tab.capture.microphone == .active
                menu.addItem(item(on ? "Mute Microphone" : "Unmute Microphone") { tab.pauseMicrophone(on) })
            }
            if tab.capture.any {
                let web = tab.web
                menu.addItem(item("Stop Sharing") {
                    web.setCameraCaptureState(.none) {}
                    web.setMicrophoneCaptureState(.none) {}
                })
            }
            if tab.inUse.contains(where: { $0.kind == .location }) {
                menu.addItem(item("Stop Using Location") {
                    tab.web.evaluateJavaScript("window.__officeStopLocation && window.__officeStopLocation()",
                                               in: nil, in: .page) { _ in }
                })
            }
        }
        if let url = browser.active?.address, let scheme = url.scheme, let host = url.host(), !host.isEmpty,
           ["http", "https"].contains(scheme.lowercased()) {
            menu.addItem(.separator())
            site(host, origin: Browser.origin(scheme, host, url.port ?? 0), browser: browser, into: menu)
        }
        menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
        actions = []
    }

    /// What the site in front has been allowed or refused, each one open to
    /// change through upstream's own store (CaptureChoices).
    private static func site(_ host: String, origin: String, browser: Browser, into menu: NSMenu) {
        menu.addItem(heading(host))
        let kinds: [(CaptureChoices.Kind, String)] = [
            (.camera, "video"), (.microphone, "mic"), (.location, "location"), (.notifications, "bell"),
        ]
        for (kind, symbol) in kinds {
            let choice = CaptureChoices.choice(kind, origin: origin)
            let row = NSMenuItem(title: "\(kind.title): \(choice.title)", action: nil, keyEquivalent: "")
            row.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            let sub = NSMenu()
            sub.autoenablesItems = false
            for (title, value, same) in [("Allow", true as Bool?, CaptureChoices.Choice.allow),
                                         ("Block", false, .refuse), ("Ask", nil, .ask)] {
                let option = item(title) { browser.setSitePermission(value, kind: kind, origin: origin) }
                option.state = choice == same ? .on : .off
                sub.addItem(option)
            }
            row.submenu = sub
            menu.addItem(row)
        }
    }
}
