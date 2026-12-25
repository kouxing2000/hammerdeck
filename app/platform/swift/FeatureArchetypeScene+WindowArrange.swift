import SwiftUI

// Window-arrange archetype (snap AND modal -- they share the effect). One of the
// FeatureArchetype scenes; the core enum + dispatch live in
// FeatureArchetypeAnimation.swift.

/// One step in a window-arrange sequence: a normalized target rect plus the
/// display it lives on (0-based). Single-display samples leave `screen` at 0.
struct WindowArrangeMove {
    let rect: CGRect       // normalized within ITS display (origin top-left)
    let screen: Int        // which display (0-based); 0 for single-screen samples
    init(_ rect: CGRect, _ screen: Int = 0) { self.rect = rect; self.screen = screen }
}

/// The per-feature content the window-arrange scene plays: a sequence of moves
/// the window springs through, the display count to render, and an optional mode
/// legend. window_snap shows half/maximize snaps and a cross-screen throw across
/// two displays; window_modal shows a richer single-display sequence (snap +
/// center + resize + maximize + quarter) plus a "mode" chip -- same effect
/// family, different repertoire, so they share one scene.
struct WindowArrangeSample {
    let moves: [WindowArrangeMove]
    let screenCount: Int   // displays the scene renders side by side (1 or 2)
    let legend: String?    // non-nil => render a modal-mode chip (window_modal)

    /// window_snap: direct-hotkey halves + maximize, then THROW to the 2nd
    /// display (window_snap's marquee move -- the only sample that needs two
    /// screens). No quarter: window_snap has no quarter action (that's modal).
    static let snap = WindowArrangeSample(
        moves: [
            WindowArrangeMove(CGRect(x: 0,   y: 0, width: 0.5, height: 1)),       // left half
            WindowArrangeMove(CGRect(x: 0.5, y: 0, width: 0.5, height: 1)),       // right half
            WindowArrangeMove(CGRect(x: 0,   y: 0, width: 1,   height: 1)),       // maximize
            WindowArrangeMove(CGRect(x: 0.15, y: 0.15, width: 0.7, height: 0.7), 1), // throw to screen 2
        ],
        screenCount: 2,
        legend: nil)

    /// window_modal: the superset -- snap, then center, expand, maximize, quarter.
    /// Single display: its sample doesn't include a cross-screen move, and the
    /// legend chip is what distinguishes it. The legend (with key hints) marks
    /// the modal ENTRY and stays while the mode is active, mirroring the real
    /// feature's persistent legend banner.
    static let windowMode = WindowArrangeSample(
        moves: [
            WindowArrangeMove(CGRect(x: 0,    y: 0,   width: 0.5,  height: 1)),    // snap left
            WindowArrangeMove(CGRect(x: 0.27, y: 0.2, width: 0.46, height: 0.6)),  // center (floating)
            WindowArrangeMove(CGRect(x: 0.12, y: 0.1, width: 0.76, height: 0.8)),  // expand a step
            WindowArrangeMove(CGRect(x: 0,    y: 0,   width: 1,    height: 1)),    // maximize
            WindowArrangeMove(CGRect(x: 0.5,  y: 0,   width: 0.5,  height: 0.5)),  // top-right quarter
        ],
        screenCount: 1,
        legend: "Window Mode · H J K L · esc")
}

/// A stylized desktop -- one or two displays side by side -- with a single
/// window that springs through the sample's move sequence, looping. Shared by
/// window_snap (two displays; the last move THROWS the window to the 2nd) and
/// window_modal (single display). Plays only while `playing` (hover); at rest it
/// shows the first move (the calm frame). window_modal also shows a "mode" chip.
struct WindowArrangeArchetypeScene: View {
    let sample: WindowArrangeSample
    let playing: Bool

    @State private var step = 0

    private var move: WindowArrangeMove { sample.moves[step % sample.moves.count] }

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width, h = geo.size.height
            let gap: CGFloat = 3          // window inset within its display
            let screenGap: CGFloat = 6    // gap between the two displays
            let n = max(1, sample.screenCount)
            let dispW = (w - screenGap * CGFloat(n - 1)) / CGFloat(n)
            let r = move.rect
            let s = min(max(move.screen, 0), n - 1)
            let dispX = CGFloat(s) * (dispW + screenGap)
            ZStack(alignment: .topLeading) {
                // the desktop(s)
                ForEach(0..<n, id: \.self) { i in
                    RoundedRectangle(cornerRadius: 6)
                        .fill(LinearGradient(colors: [.secondary.opacity(0.10), .secondary.opacity(0.04)],
                                             startPoint: .top, endPoint: .bottom))
                        .overlay(RoundedRectangle(cornerRadius: 6).stroke(.secondary.opacity(0.18), lineWidth: 1))
                        .frame(width: dispW, height: h)
                        .offset(x: CGFloat(i) * (dispW + screenGap), y: 0)
                }

                // the window that arranges (hops between displays on a throw)
                window
                    .frame(width: max(0, r.width * dispW - gap * 2),
                           height: max(0, r.height * h - gap * 2))
                    .offset(x: dispX + r.minX * dispW + gap, y: r.minY * h + gap)
                    .animation(.spring(response: 0.4, dampingFraction: 0.72), value: step)

                // modal indicator: the legend chip is PERSISTENT -- it marks the
                // feature as a modal keyboard layer (the thing that distinguishes
                // window_modal from window_snap), so it stays visible at rest too.
                if let legend = sample.legend {
                    modeChip(legend)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                        .padding(.bottom, 5)
                        .opacity(playing ? 1 : 0.9)
                }
            }
            .scaleEffect(playing ? 1 : 0.98)
            .opacity(playing ? 1 : 0.9)
            .animation(.spring(response: 0.35, dampingFraction: 0.7), value: playing)
        }
        .heartbeat(0.95, active: playing) { step += 1 }
        .onChange(of: playing) { isOn in
            if !isOn { step = 0 }   // reset to the first move (calm frame) at rest
        }
    }

    private func modeChip(_ text: String) -> some View {
        HStack(spacing: 3) {
            Image(systemName: "command").font(.system(size: 7, weight: .bold))
            Text(text).font(.system(size: 8, weight: .semibold))
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 6).padding(.vertical, 2)
        .background(Capsule().fill(Color.accentColor.opacity(0.9)))
    }

    private var window: some View {
        VStack(spacing: 0) {
            // title bar with traffic-light dots
            HStack(spacing: 3) {
                ForEach(0..<3, id: \.self) { _ in
                    Circle().fill(.secondary.opacity(0.5)).frame(width: 3, height: 3)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 4)
            .frame(height: 9)
            .background(Color.accentColor.opacity(0.28))
            Spacer(minLength: 0)
        }
        .background(
            RoundedRectangle(cornerRadius: 4).fill(Color.accentColor.opacity(0.14))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 4).stroke(Color.accentColor.opacity(0.7), lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 4))
    }
}

/// window_snap's "swap windows between displays": TWO displays, each holding its
/// own window; every beat the two windows EXCHANGE displays (and back). Distinct
/// from the single-window throw -- two windows crossing reads as a swap, not a move.
/// A dedicated scene because WindowArrangeArchetypeScene animates only one window.
struct WindowSwapArchetypeScene: View {
    let playing: Bool
    @State private var swapped = false

    // Each window sits inset within its display; the two are tinted differently so
    // the exchange is legible as they cross.
    private let inset = CGRect(x: 0.12, y: 0.15, width: 0.76, height: 0.7)

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width, h = geo.size.height
            let screenGap: CGFloat = 6
            let dispW = (w - screenGap) / 2
            let gap: CGFloat = 3
            let aDisplay = swapped ? 1 : 0
            let bDisplay = swapped ? 0 : 1
            let ax = CGFloat(aDisplay) * (dispW + screenGap) + inset.minX * dispW + gap
            let bx = CGFloat(bDisplay) * (dispW + screenGap) + inset.minX * dispW + gap
            ZStack(alignment: .topLeading) {
                ForEach(0..<2, id: \.self) { i in
                    RoundedRectangle(cornerRadius: 6)
                        .fill(LinearGradient(colors: [.secondary.opacity(0.10), .secondary.opacity(0.04)],
                                             startPoint: .top, endPoint: .bottom))
                        .overlay(RoundedRectangle(cornerRadius: 6).stroke(.secondary.opacity(0.18), lineWidth: 1))
                        .frame(width: dispW, height: h)
                        .offset(x: CGFloat(i) * (dispW + screenGap), y: 0)
                }
                miniWindow(.accentColor)
                    .frame(width: max(0, inset.width * dispW - gap * 2), height: max(0, inset.height * h - gap * 2))
                    .offset(x: ax, y: inset.minY * h + gap)
                    .animation(.spring(response: 0.45, dampingFraction: 0.72), value: swapped)
                miniWindow(.orange)
                    .frame(width: max(0, inset.width * dispW - gap * 2), height: max(0, inset.height * h - gap * 2))
                    .offset(x: bx, y: inset.minY * h + gap)
                    .animation(.spring(response: 0.45, dampingFraction: 0.72), value: swapped)
            }
            .scaleEffect(playing ? 1 : 0.98)
            .opacity(playing ? 1 : 0.9)
            .animation(.spring(response: 0.35, dampingFraction: 0.7), value: playing)
        }
        .heartbeat(0.95, active: playing) { swapped.toggle() }
        .onChange(of: playing) { isOn in if !isOn { swapped = false } }
    }
}

/// A tinted mini window (title bar with traffic-light dots) -- the swap and
/// spread scenes, whose windows need a per-window tint.
@MainActor
private func miniWindow(_ tint: Color) -> some View {
    VStack(spacing: 0) {
        HStack(spacing: 3) {
            ForEach(0..<3, id: \.self) { _ in
                Circle().fill(.secondary.opacity(0.5)).frame(width: 3, height: 3)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 4).frame(height: 9)
        .background(tint.opacity(0.28))
        Spacer(minLength: 0)
    }
    .background(RoundedRectangle(cornerRadius: 4).fill(tint.opacity(0.14)))
    .overlay(RoundedRectangle(cornerRadius: 4).stroke(tint.opacity(0.7), lineWidth: 1))
    .clipShape(RoundedRectangle(cornerRadius: 4))
}

/// window_snap's "spread across displays": one app's windows (two apps' for the
/// picker action) sit stacked on the first display while the second is empty;
/// the spread sends half of them to the other display and tiles each display's
/// share side by side at the same size. At rest it shows the spread (where the
/// windows land, like the snap previews); playback starts stacked so the first
/// beat is the spread itself, not its reverse.
struct WindowSpreadArchetypeScene: View {
    /// 1 = "Spread this app"; 2 = the picker, two apps whose windows share
    /// each display's grid (tinted apart so the sharing reads).
    let apps: Int
    let playing: Bool

    nonisolated static let heartbeat = 1.3

    @State private var spread = true

    // Stacked: a cascade on display 0, the last one on top. Opaque bodies so
    // the cascade reads as a stack rather than a smear of outlines.
    private static let stacked: [CGRect] = (0..<4).map { i in
        CGRect(x: 0.10 + 0.09 * CGFloat(i), y: 0.06 + 0.10 * CGFloat(i), width: 0.55, height: 0.62)
    }
    // Spread: (display, rect within it). Windows 0,1 stay on display 0, 2,3 move.
    private static let slots: [(screen: Int, rect: CGRect)] = [
        (0, CGRect(x: 0,   y: 0, width: 0.5, height: 1)), (0, CGRect(x: 0.5, y: 0, width: 0.5, height: 1)),
        (1, CGRect(x: 0,   y: 0, width: 0.5, height: 1)), (1, CGRect(x: 0.5, y: 0, width: 0.5, height: 1)),
    ]

    private func tint(_ i: Int) -> Color { apps > 1 && i % 2 == 1 ? .orange : .accentColor }

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width, h = geo.size.height
            let screenGap: CGFloat = 6
            let dispW = (w - screenGap) / 2
            let gap: CGFloat = 3
            ZStack(alignment: .topLeading) {
                ForEach(0..<2, id: \.self) { i in
                    RoundedRectangle(cornerRadius: 6)
                        .fill(LinearGradient(colors: [.secondary.opacity(0.10), .secondary.opacity(0.04)],
                                             startPoint: .top, endPoint: .bottom))
                        .overlay(RoundedRectangle(cornerRadius: 6).stroke(.secondary.opacity(0.18), lineWidth: 1))
                        .frame(width: dispW, height: h)
                        .offset(x: CGFloat(i) * (dispW + screenGap), y: 0)
                }
                ForEach(0..<4, id: \.self) { i in
                    let slot = Self.slots[i]
                    let r = spread ? slot.rect : Self.stacked[i]
                    let dispX = CGFloat(spread ? slot.screen : 0) * (dispW + screenGap)
                    miniWindow(tint(i))
                        .background(RoundedRectangle(cornerRadius: 4).fill(Color(nsColor: .windowBackgroundColor)))
                        .frame(width: max(0, r.width * dispW - gap * 2), height: max(0, r.height * h - gap * 2))
                        .offset(x: dispX + r.minX * dispW + gap, y: r.minY * h + gap)
                }
            }
            .scaleEffect(playing ? 1 : 0.98)
            .opacity(playing ? 1 : 0.9)
            .animation(.spring(response: 0.35, dampingFraction: 0.7), value: playing)
        }
        // The spring lives at the TICK, so the stacked seed is silent (see heartbeat).
        .heartbeat(Self.heartbeat, active: playing, onStart: { spread = false }) {
            withAnimation(.spring(response: 0.5, dampingFraction: 0.78)) { spread.toggle() }
        }
        .onChange(of: playing) { isOn in
            if !isOn { withAnimation(.spring(response: 0.5, dampingFraction: 0.78)) { spread = true } }
        }
    }
}

/// window_rewind: "undo the last window change". A single window springs from a
/// snapped/displaced spot BACK to its home rect; an undo-arrow badge flashes at the
/// moment it returns, with a faint dashed ghost marking where it just came from --
/// so the return reads as UNDO, not just another arrangement. That restore IS the
/// whole feature (put back what a snap/swap/deck move just did), so the scene loops
/// the away<->home rewind. Plays only while `playing` (hover); at rest it shows the
/// window settled at home (the restored, calm frame). Static loopDuration so the
/// gallery playback bar tracks the two-beat cycle, as in the grid/deck scenes.
struct WindowRewindArchetypeScene: View {
    let playing: Bool

    // nonisolated for the same reason as the grid/deck scenes: read by the
    // nonisolated FeatureArchetype.loopDuration.
    nonisolated static let heartbeat = 1.1
    nonisolated static let loopDuration = heartbeat * 2   // away <-> home

    // home = the restored resting frame; away = where a snap/move had thrown it.
    private let home = CGRect(x: 0.24, y: 0.22, width: 0.52, height: 0.56)
    private let away = CGRect(x: 0.05, y: 0.09, width: 0.40, height: 0.46)

    @State private var atHome = true

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width, h = geo.size.height
            let gap: CGFloat = 3
            let r = atHome ? home : away
            ZStack(alignment: .topLeading) {
                RoundedRectangle(cornerRadius: 6)
                    .fill(LinearGradient(colors: [.secondary.opacity(0.10), .secondary.opacity(0.04)],
                                         startPoint: .top, endPoint: .bottom))
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(.secondary.opacity(0.18), lineWidth: 1))

                // ghost of where it just was -- fades in as the window snaps home,
                // so the return reads as "undo" rather than just another move.
                RoundedRectangle(cornerRadius: 4)
                    .strokeBorder(.secondary.opacity(0.45),
                                  style: StrokeStyle(lineWidth: 1, dash: [3, 2]))
                    .frame(width: max(0, away.width * w - gap * 2),
                           height: max(0, away.height * h - gap * 2))
                    .offset(x: away.minX * w + gap, y: away.minY * h + gap)
                    .opacity(atHome ? 1 : 0)

                // the window springing home (and back out again next beat), with the
                // undo badge shown at the moment of return.
                window
                    .frame(width: max(0, r.width * w - gap * 2),
                           height: max(0, r.height * h - gap * 2))
                    .offset(x: r.minX * w + gap, y: r.minY * h + gap)
                    .overlay(
                        Image(systemName: "arrow.uturn.backward")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(.white)
                            .padding(5)
                            .background(Circle().fill(Color.accentColor.opacity(0.9)))
                            .opacity(atHome ? 1 : 0)
                            .scaleEffect(atHome ? 1 : 0.6)
                    )
            }
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .scaleEffect(playing ? 1 : 0.98)
            .opacity(playing ? 1 : 0.9)
            .animation(.spring(response: 0.35, dampingFraction: 0.7), value: playing)
        }
        // Start AWAY so the FIRST beat is the window springing HOME -- the undo
        // this feature IS. Starting from the restored calm frame made the first
        // motion the window being thrown out, i.e. the undo in reverse.
        //
        // ALL THREE elements (window, ghost, badge) animate from the tick, and
        // none carries an .animation(_:value: atHome): the ghost and badge used
        // to keep bespoke curves, but those observe the seeded variable, so the
        // seed made the undo badge fade+shrink away at hover-in -- a miniature
        // of the very backwards-story artifact this fix exists to kill. One
        // spring for all three keeps the seed silent by construction.
        .heartbeat(Self.heartbeat, active: playing, onStart: { atHome = false }) {
            withAnimation(.spring(response: 0.4, dampingFraction: 0.72)) { atHome.toggle() }
        }
        .onChange(of: playing) { isOn in
            // Animated: the rest-settle is a real transition the user watches
            // (the window sliding home as the pointer leaves), not a seed.
            if !isOn { withAnimation(.spring(response: 0.4, dampingFraction: 0.72)) { atHome = true } }
        }
    }

    private var window: some View {
        VStack(spacing: 0) {
            HStack(spacing: 3) {
                ForEach(0..<3, id: \.self) { _ in
                    Circle().fill(.secondary.opacity(0.5)).frame(width: 3, height: 3)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 4).frame(height: 9)
            .background(Color.accentColor.opacity(0.28))
            Spacer(minLength: 0)
        }
        .background(RoundedRectangle(cornerRadius: 4).fill(Color.accentColor.opacity(0.14)))
        .overlay(RoundedRectangle(cornerRadius: 4).stroke(Color.accentColor.opacity(0.7), lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 4))
    }
}


// `preview.sample` name -> payload. Rationale for the split (and for returning
// nil rather than a default) lives once, on FeatureArchetype.of.
extension WindowArrangeSample {
    static func named(_ name: String?) -> WindowArrangeSample? {
        switch name {
        case "snap": return .snap
        case "windowMode": return .windowMode
        default: return nil
        }
    }
}
