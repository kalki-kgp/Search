import AppKit
import SwiftUI

// A tab's own media controls, on the tab itself: with something playing in
// it, or paused from here, the pointer on its icon slides the icon away and
// brings its pause and its volume in. The volume's slider opens beside its
// speaker while the pointer is on that. Across the top, down the side, and
// in the column of icons opened over the page.
//
// The pause is the player's (Player.swift: Tab.still and playAgain), so a
// tab paused here and the row at the foot of the sidebar say the same. The
// volume is a level of the tab's own (Tab.setVolume): nothing reaches the
// page until the slider is touched.

@MainActor
enum TabMedia {
    /// The level on every media element of the document, and on every one
    /// that starts playing after, in shadow roots and out of the page too:
    /// what plays meets it on its way through play().
    static func volume(_ level: CGFloat) -> String {
        let v = String(format: "%.3f", Double(level))
        return """
        (function (v) {
          window.__searchVol = v;
          if (!window.__searchPlays) {
            window.__searchPlays = true;
            var play = HTMLMediaElement.prototype.play;
            HTMLMediaElement.prototype.play = function () {
              if (typeof window.__searchVol === 'number') { try { this.volume = window.__searchVol; } catch (e) {} }
              return play.apply(this, arguments);
            };
          }
          document.querySelectorAll('video, audio').forEach(function (m) { try { m.volume = v; } catch (e) {} });
        })(\(v))
        """
    }

    /// Something to control: playing, or paused from a tab's controls or
    /// the player and waiting to play again.
    static func has(_ tab: Tab) -> Bool { tab.noisy || tab.stilled }

    static func speaker(_ tab: Tab) -> String {
        if tab.muted { return "speaker.slash.fill" }
        let level = tab.volume ?? 1
        if level < 0.01 { return "speaker.slash.fill" }
        if level < 0.4 { return "speaker.wave.1.fill" }
        return "speaker.wave.2.fill"
    }
}

/// The tab's icon, which gives way to its media controls under the pointer
/// while there is something to control.
struct MediaMark<Icon: View>: View {
    @ObservedObject var tab: Tab
    /// Room enough in the tab for them: a narrow one keeps its icon.
    var enabled = true
    @ViewBuilder var icon: Icon

    @State private var over = false

    private var shows: Bool { enabled && over && TabMedia.has(tab) }

    var body: some View {
        Group {
            if shows {
                TabMediaControls(tab: tab)
                    .transition(.scale(scale: 0.6, anchor: .leading).combined(with: .opacity))
            } else {
                icon
                    .transition(.scale(scale: 0.6, anchor: .leading).combined(with: .opacity))
            }
        }
        .contentShape(Rectangle())
        .onHover { over = $0 }
        .animation(Motion.settle, value: shows)
    }
}

/// Pause or play, and the speaker with its slider: each takes its own
/// click, never the tab's (CloseClick.claim).
struct TabMediaControls: View {
    @ObservedObject var tab: Tab
    /// The slider shown at once, not only under the pointer.
    var sliderOpen = false

    @State private var overVolume = false

    var body: some View {
        HStack(spacing: 2) {
            MediaButton(symbol: tab.stilled ? "play.fill" : "pause.fill", help: tab.stilled ? "Play" : "Pause") {
                if tab.stilled { tab.playAgain() } else { tab.still() }
            }
            HStack(spacing: 3) {
                MediaButton(symbol: TabMedia.speaker(tab), help: tab.muted ? "Unmute Tab" : "Mute Tab", weight: .regular) {
                    tab.toggleMute()
                }
                if overVolume || sliderOpen {
                    VolumeSlider(level: tab.volume ?? 1) { tab.setVolume($0) }
                        .frame(width: 48)
                        .opacity(tab.muted ? 0.45 : 1)
                        .transition(.opacity.combined(with: .scale(scale: 0.6, anchor: .leading)))
                }
            }
            .contentShape(Rectangle())
            .onHover { overVolume = $0 }
            .animation(Motion.settle, value: overVolume)
        }
        .animation(Motion.quick, value: tab.stilled)
    }
}

/// One symbol in a circle the size of the tab's cross, the cross's faint
/// disc behind it.
private struct MediaButton: View {
    let symbol: String
    let help: String
    var weight: Font.Weight = .semibold
    let act: () -> Void

    @State private var hovering = false

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: 8, weight: weight))
            .foregroundStyle(Palette.muted)
            .frame(width: 15, height: 15)
            .background(Palette.ink.opacity(hovering ? 0.12 : 0.07), in: Circle())
            .overlay { Press(act: act).frame(width: 19, height: 19) }
            .onHover { hovering = $0 }
            .help(help)
            .animation(Motion.quick, value: hovering)
    }
}

/// A thin track filled to the level: a click or a drag anywhere on it sets
/// it. No thumb: the track is the control, as light as the symbols beside it.
struct VolumeSlider: View {
    let level: CGFloat
    let set: (CGFloat) -> Void

    var body: some View {
        ZStack(alignment: .leading) {
            Capsule().fill(Palette.ink.opacity(0.09))
            GeometryReader { geo in
                Capsule().fill(Self.tint).frame(width: max(3, geo.size.width * level))
            }
        }
        .frame(height: 3)
        .frame(height: 15)
        .overlay { Drag(set: set) }
        .help("Volume \(Int((level * 100).rounded()))%")
    }

    private static let tint = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            ? NSColor(red: 0.4, green: 0.6, blue: 0.92, alpha: 1)
            : NSColor(red: 0.25, green: 0.48, blue: 0.85, alpha: 1)
    })
}

/// A view of AppKit's own for a press, as the cross's is (CloseClick): out
/// over the page, in the column opened from icons, a SwiftUI tap never came,
/// and the tab under it heard the press as its own.
private struct Press: NSViewRepresentable {
    let act: () -> Void

    func makeNSView(context: Context) -> Taker { Taker() }
    func updateNSView(_ view: Taker, context: Context) { view.act = act }

    final class Taker: NSView {
        var act: () -> Void = {}
        private var pressed = false

        override var mouseDownCanMoveWindow: Bool { false }

        override func hitTest(_ point: NSPoint) -> NSView? {
            guard let event = NSApp.currentEvent, event.type == .leftMouseDown,
                  event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty
            else { return nil }
            let hit = super.hitTest(point)
            if hit != nil { CloseClick.claim(event) }
            return hit
        }

        override func mouseDown(with event: NSEvent) {
            pressed = true
            CloseClick.claim(event)
        }

        override func mouseUp(with event: NSEvent) {
            guard pressed else { return }
            pressed = false
            CloseClick.letGo(event)
            if bounds.contains(convert(event.locationInWindow, from: nil)) { act() }
        }
    }
}

/// The slider's press and drag, taken the same way.
private struct Drag: NSViewRepresentable {
    let set: (CGFloat) -> Void

    func makeNSView(context: Context) -> Track { Track() }
    func updateNSView(_ view: Track, context: Context) { view.set = set }

    final class Track: NSView {
        var set: (CGFloat) -> Void = { _ in }

        override var mouseDownCanMoveWindow: Bool { false }

        override func hitTest(_ point: NSPoint) -> NSView? {
            guard let event = NSApp.currentEvent,
                  [.leftMouseDown, .leftMouseDragged, .leftMouseUp].contains(event.type)
            else { return nil }
            let hit = super.hitTest(point)
            if hit != nil, event.type == .leftMouseDown { CloseClick.claim(event) }
            return hit
        }

        override func mouseDown(with event: NSEvent) {
            CloseClick.claim(event)
            follow(event)
        }

        override func mouseDragged(with event: NSEvent) { follow(event) }

        override func mouseUp(with event: NSEvent) {
            CloseClick.letGo(event)
            follow(event)
        }

        private func follow(_ event: NSEvent) {
            guard bounds.width > 0 else { return }
            let x = convert(event.locationInWindow, from: nil).x
            set(max(0, min(1, x / bounds.width)))
        }
    }
}
