import SwiftUI
import Combine

// Native archetype animations for the Feature Gallery -- a small, reusable set
// of looping SwiftUI "demo scenes" that SHOW what a feature does, rather than a
// hand-recorded clip per feature. Features collapse into a handful of archetypes,
// so a new feature inherits a fitting animation for free, and the scene lives in
// code (reviewable, restyle-proof) instead of a rotting asset.
//
// KEY PRINCIPLE: an archetype previews the visible EFFECT, not the trigger or
// the feature category. "Runs on a schedule" is not a preview -- a clock tells
// you nothing. So sleep/display-off show the SCREEN GOING DARK; countdown shows
// its actual progress strip. Group features by what the user SEES happen
// (a chooser pops, a window snaps, a banner slides, the screen darkens).
//
// This file is the DISPATCHER: the `FeatureArchetype` enum (id -> archetype, loop
// duration, scene), the per-action preview entry points, and the shared
// hover-gated `heartbeat`. Each scene lives in its own `FeatureArchetypeScene+*`
// file (Chooser, WindowArrange, Pointer, Banner, ScreenEffects, StatusCards,
// Text, OptionPreview) -- same split-by-domain shape as `Native+*.swift`.

/// The interaction shape a feature presents to the user. The Gallery plays the
/// matching looping scene, parameterized by per-feature content. `.none` = no
/// animation (feature has no visual moment worth showing; keep the static icon).
enum FeatureArchetype {
    case none
    case chooser(ChooserSample)             // a panel pops, arrow + enter (window/tab switch, palette, clipboard)
    case windowArrange(WindowArrangeSample) // a window rect rearranges: snap / resize / center (snap AND modal)
    case windowGrid                         // the focused window drops into a cell of a visible N×N grid (window_grid)
    case windowDeck                         // a screen's windows tile into a grid; one lifts to a centered hero (window_deck)
    case windowFan                        // a screen's windows fan against the screen edges, each keeping a full always-visible edge (window_fan)
    case windowRewind                       // a window springs back to its prior frame, undo-arrow badge + ghost (window_rewind)
    case banner(BannerSample)               // a notification/legend pill slides in from the top edge
    // Archetypes preview the visible EFFECT, not the trigger. A clock/ring would
    // only say "this runs on a schedule" -- meaningless. So sleep & display-off
    // show the screen going dark; countdown shows its actual progress strip.
    case screenOff(ScreenOffSample) // the screen dims to black (system sleep / display off)
    case countdownStrip             // a thin progress strip depletes along the screen edge
    case pointerPulse               // a crosshair + expanding rings pulse around the cursor (locate pointer)
    case pointerFollow              // a window moves and the cursor chases it (pointer follows moved window)
    case passwordReveal             // scrambling characters lock into a strong password, then "copied"
    case chart                      // per-app focus-time bars grow into a usage dashboard (usage stats)
    case memoryRoom                 // a room picture whose places light up one by one, each holding an app (memory room)
    case wallpaperSwap              // the desktop wallpaper crossfades to a fresh photo (bing daily)
    case textTransform(TextTransformSample) // selected text transforms in place (case change / strip formatting)
    case typeText(TypeTextSample)           // a generated string is typed out as keystrokes (insert date/time)

    /// Resolve a feature's Gallery preview from its DECLARATION -- feature.json's
    /// `"preview": { "archetype": ..., "sample": ... }` -- rather than from its id.
    ///
    /// This was a `switch feature.id` over the whole catalog until 2026-07-28: a
    /// table of per-feature knowledge living in a Swift file nowhere near the
    /// feature, which its own comment already called a POC. Two OTHER tables of
    /// that exact shape (the timeline's category legend, the authoring skill's
    /// feature.json template) silently went stale in a single afternoon, so the
    /// shape was retired rather than repaired: a feature now names its own
    /// preview, in the same declarative file that names its category and
    /// capabilities, and a Lua-only feature that fits an existing archetype needs
    /// no Swift edit at all.
    ///
    /// What did NOT move: the sample PAYLOADS (mock chooser rows, demo glyphs,
    /// window move sequences). Those are presentation fixtures for an animation,
    /// not feature configuration -- putting them in feature.json would bury what a
    /// feature actually does under a pile of fake UI copy. So feature.json carries
    /// the binding, Swift carries the artwork.
    ///
    /// Deliberately NO archetype vocabulary in Lua. Enumerating these names on the
    /// Lua side would create a fifth list to keep in step, which is the failure
    /// this change exists to remove; manifest.lua validates only the SHAPE. An
    /// unknown archetype or sample therefore resolves to `.none`, and
    /// `testEveryGalleryFeatureHasAPreview` is what fails -- the gate already
    /// existed and is in the right place.
    static func of(_ feature: FeatureInfo) -> FeatureArchetype {
        guard let archetype = feature.previewArchetype else { return .none }
        let sample = feature.previewSample
        switch archetype {
        case "chooser":       return ChooserSample.named(sample).map { .chooser($0) } ?? .none
        case "windowArrange": return WindowArrangeSample.named(sample).map { .windowArrange($0) } ?? .none
        case "banner":        return BannerSample.named(sample).map { .banner($0) } ?? .none
        case "screenOff":     return ScreenOffSample.named(sample).map { .screenOff($0) } ?? .none
        case "textTransform": return TextTransformSample.named(sample).map { .textTransform($0) } ?? .none
        case "typeText":      return TypeTextSample.named(sample).map { .typeText($0) } ?? .none
        case "windowGrid":      return .windowGrid
        case "windowDeck":      return .windowDeck
        case "windowFan":       return .windowFan
        case "windowRewind":    return .windowRewind
        case "countdownStrip":  return .countdownStrip
        case "pointerPulse":    return .pointerPulse
        case "pointerFollow":   return .pointerFollow
        case "passwordReveal":  return .passwordReveal
        case "chart":           return .chart
        case "memoryRoom":      return .memoryRoom
        case "wallpaperSwap":   return .wallpaperSwap
        default:                return .none
        }
    }

    /// Seconds for one visible loop of this archetype's scene. MUST equal the
    /// scene's heartbeat interval x its cycle length -- the gallery's playback
    /// progress bar is anchored at hover-start and sweeps over this duration, so
    /// it hits 100% exactly when the scene restarts its loop. Keep in sync if a
    /// scene's `.heartbeat(...)` interval or cycle changes.
    var loopDuration: Double {
        switch self {
        case .none:                 return 0
        case .chooser(let s):       return 0.85 * Double(max(1, s.rows.count))   // step per row
        case .windowArrange(let s): return 0.95 * Double(max(1, s.moves.count))  // step per move
        case .windowGrid:           return WindowGridArchetypeScene.loopDuration  // heartbeat x cells
        case .windowDeck:           return WindowDeckArchetypeScene.loopDuration  // heartbeat x heroes
        case .windowFan:          return WindowFanArchetypeScene.loopDuration // scattered <-> fanned
        case .windowRewind:         return WindowRewindArchetypeScene.loopDuration  // away <-> home
        case .banner:               return 1.3 * 2     // slide in + out
        case .screenOff:            return 1.4 * 2     // dark + lit
        case .countdownStrip:       return 0.55 * 5    // cycle = 5 states
        case .pointerPulse:         return 0.4 * 6     // cycle = 6
        case .pointerFollow:        return 1.1 * 2     // two spots
        case .passwordReveal:       return 0.32 * 6    // cycle = 6
        case .chart:                return 1.6 * 2     // grow + reset
        case .memoryRoom:           return MemoryRoomArchetypeScene.loopDuration  // heartbeat x places
        case .wallpaperSwap:        return 1.9 * 2     // two wallpapers
        case .textTransform:        return 1.5 * 2     // before + after
        case .typeText(let s):      return 0.16 * Double(s.full.count + 6)  // heartbeat x (chars + hold)
        }
    }

    @MainActor @ViewBuilder
    func scene(playing: Bool) -> some View {
        switch self {
        case .none:                       EmptyView()
        case .chooser(let sample):        ChooserArchetypeScene(sample: sample, playing: playing)
        case .windowArrange(let sample):  WindowArrangeArchetypeScene(sample: sample, playing: playing)
        case .windowGrid:                 WindowGridArchetypeScene(playing: playing)
        case .windowDeck:                 WindowDeckArchetypeScene(playing: playing)
        case .windowFan:                WindowFanArchetypeScene(playing: playing)
        case .windowRewind:               WindowRewindArchetypeScene(playing: playing)
        case .banner(let sample):         BannerArchetypeScene(sample: sample, playing: playing)
        case .screenOff(let sample): ScreenOffArchetypeScene(sample: sample, playing: playing)
        case .countdownStrip:        CountdownStripArchetypeScene(playing: playing)
        case .pointerPulse:          PointerPulseArchetypeScene(playing: playing)
        case .pointerFollow:         PointerFollowArchetypeScene(playing: playing)
        case .passwordReveal:        PasswordRevealArchetypeScene(playing: playing)
        case .chart:                 UsageChartArchetypeScene(playing: playing)
        case .memoryRoom:            MemoryRoomArchetypeScene(playing: playing)
        case .wallpaperSwap:         WallpaperSwapArchetypeScene(playing: playing)
        case .textTransform(let s):  TextTransformArchetypeScene(sample: s, playing: playing)
        case .typeText(let s):       TypeKeystrokesArchetypeScene(playing: playing, full: s.full, caption: s.caption)
        }
    }
}

// MARK: - Per-action preview (the trigger editor)

extension FeatureArchetype {
    /// What the trigger editor previews for one action: a scene of its own, or
    /// the feature's gallery loop. A pure lookup, so a test can list every
    /// action that falls back to the loop without rendering anything
    /// (testEveryActionPreviewIsDecided holds that list).
    enum ActionPreview {
        case pointerCenter(PointerCenterTarget)
        case windowGrid(cols: Int, rows: Int)
        case typeKeys
        case windowSwap
        case windowSpread(apps: Int)
        case windowArrange(WindowArrangeSample)
        case featureLoop
    }

    static func actionPreview(featureId: String, actionId: String) -> ActionPreview {
        switch (featureId, actionId) {
        // "Locate pointer" is the crosshair pulse (the feature archetype), but
        // each "Center pointer on ..." action is the cursor jumping to its
        // target's center -- one scene, told which target.
        case ("locate_pointer", "center"):               return .pointerCenter(.window)
        case ("locate_pointer", "center_active_screen"): return .pointerCenter(.activeScreen)
        case ("locate_pointer", "center_screen"):        return .pointerCenter(.mainScreen)
        case ("locate_pointer", "center_next_screen"):   return .pointerCenter(.nextScreen)
        // window_grid's 3x3 action IS the feature loop; the other two shapes
        // would preview a 3x3 grid there. The 6-cell grid is 3x2 on the wide
        // preview, as on a wide display.
        case ("window_grid", "grid_2x2"): return .windowGrid(cols: 2, rows: 2)
        case ("window_grid", "grid_6"):   return .windowGrid(cols: 3, rows: 2)
        // plain_paste's two actions diverge: "Paste as plain text" is the
        // strip-format effect (the feature archetype), but "Type clipboard as
        // keystrokes" types the clipboard out char-by-char -- a typing scene,
        // nothing to do with stripping styling.
        case ("plain_paste", "type"): return .typeKeys
        // "Swap windows between displays" is a two-window exchange, not a single
        // move -- its own scene (WindowArrangeArchetypeScene animates one window).
        case ("window_snap", "swap_screens"): return .windowSwap
        // Many windows to many displays, resized -- neither the one-window
        // arrange scene nor the two-window swap can show it.
        case ("window_snap", "spread_app"): return .windowSpread(apps: 1)
        case ("window_snap", "spread_apps"): return .windowSpread(apps: 2)
        default:
            if let sample = windowActionSample(featureId: featureId, actionId: actionId) {
                return .windowArrange(sample)
            }
            return .featureLoop
        }
    }

    /// Whether the (feature, action) pair is worth a preview frame in the trigger
    /// editor: an action with a scene of its own, or any feature with a
    /// non-`.none` archetype (which falls back to the feature-level loop).
    static func hasActionPreview(feature: FeatureInfo, actionId: String) -> Bool {
        if case .featureLoop = actionPreview(featureId: feature.id, actionId: actionId),
           case .none = of(feature) { return false }
        return true
    }

    /// A preview specialized to ONE action when it has a scene of its own;
    /// otherwise the feature's usual gallery loop. Lets the editor show "what
    /// THIS shortcut does".
    @MainActor @ViewBuilder
    static func actionScene(feature: FeatureInfo, actionId: String, playing: Bool) -> some View {
        switch actionPreview(featureId: feature.id, actionId: actionId) {
        case .pointerCenter(let target):  PointerCenterArchetypeScene(target: target, playing: playing)
        case .windowGrid(let c, let r):   WindowGridArchetypeScene(cols: c, rows: r, playing: playing)
        case .typeKeys:                   TypeKeystrokesArchetypeScene(playing: playing)
        case .windowSwap:                 WindowSwapArchetypeScene(playing: playing)
        case .windowSpread(let apps):     WindowSpreadArchetypeScene(apps: apps, playing: playing)
        case .windowArrange(let sample):  WindowArrangeArchetypeScene(sample: sample, playing: playing)
        case .featureLoop:                of(feature).scene(playing: playing)
        }
    }

    /// window_snap's per-action sample: the window RESTS in the action's end
    /// state (so the still frame already shows where it lands) and, while
    /// playing, pulses to a neutral box and back so the move reads. Returns nil
    /// for anything without a distinct window-rect end state (caller falls back).
    private static func windowActionSample(featureId: String,
                                           actionId: String) -> WindowArrangeSample? {
        guard featureId == "window_snap" else { return nil }
        let neutral = CGRect(x: 0.28, y: 0.28, width: 0.44, height: 0.44)
        func onScreen(_ target: CGRect) -> WindowArrangeSample {
            WindowArrangeSample(moves: [WindowArrangeMove(target), WindowArrangeMove(neutral)],
                                screenCount: 1, legend: nil)
        }
        switch actionId {
        case "left":       return onScreen(CGRect(x: 0,   y: 0,   width: 0.5, height: 1))
        case "right":      return onScreen(CGRect(x: 0.5, y: 0,   width: 0.5, height: 1))
        case "top":        return onScreen(CGRect(x: 0,   y: 0,   width: 1,   height: 0.5))
        case "bottom":     return onScreen(CGRect(x: 0,   y: 0.5, width: 1,   height: 0.5))
        case "toggle_max": return onScreen(CGRect(x: 0,   y: 0,   width: 1,   height: 1))
        case "screen_next":
            return WindowArrangeSample(
                moves: [WindowArrangeMove(neutral, 1), WindowArrangeMove(neutral, 0)],
                screenCount: 2, legend: nil)
        case "screen_prev":
            return WindowArrangeSample(
                moves: [WindowArrangeMove(neutral, 0), WindowArrangeMove(neutral, 1)],
                screenCount: 2, legend: nil)
        default:           return nil
        }
    }
}

// MARK: - Hover-gated heartbeat (shared by every scene)

/// A periodic tick that runs ONLY while `active` (card hover). The gallery shows
/// ~17 archetype cards at once; a free-running `Timer.publish` per card would
/// wake the main thread continuously even for paused (un-hovered) scenes. This
/// starts the timer on hover and tears it down on exit -- or when the card
/// scrolls off (`onDisappear`) -- so an idle gallery does zero animation work.
struct Heartbeat: ViewModifier {
    let interval: TimeInterval
    let active: Bool
    let onStart: (() -> Void)?
    let onTick: () -> Void

    @State private var cancellable: AnyCancellable?

    func body(content: Content) -> some View {
        content
            .onAppear { if active { start() } }
            .onDisappear { stop() }
            .onChange(of: active) { isOn in
                if isOn { start() } else { stop() }
            }
    }

    private func start() {
        stop()   // never stack two timers
        // Seed the story's FIRST frame before the first tick. Both entry paths
        // run through here, which is the whole point: a scene that seeded only
        // from onChange(of:) would never seed in the Feature Tour, which passes
        // a CONSTANT playing:true (onAppear is the only entry there).
        onStart?()
        cancellable = Timer.publish(every: interval, on: .main, in: .common)
            .autoconnect()
            .sink { _ in onTick() }
    }

    private func stop() {
        cancellable?.cancel()
        cancellable = nil
    }
}

extension View {
    /// Tick `onTick` every `interval` seconds, but only while `active` is true.
    ///
    /// `onStart` runs the moment playback begins (on appear-while-active AND on
    /// the false->true transition) -- the hook for seeding a scene at the START
    /// of its story. A scene whose calm resting frame is the story's END (a
    /// shown banner, filled bars, a window already restored) MUST use it, or
    /// its first visible beat runs the story backwards. Seed a bare state
    /// assignment here and keep the scene's animation on the TICK
    /// (`withAnimation` inside `onTick`), so the seed cannot animate: NO
    /// `.animation(_:value:)` may observe a seeded variable -- one that does
    /// re-animates the seed and undoes this (window_rewind's undo badge did
    /// exactly that, fading out at hover-in). Note this makes the seed silent
    /// with respect to the SCENE's own animations; an ancestor animation scoped
    /// to the same hover/playing flip is outside this guarantee.
    func heartbeat(_ interval: TimeInterval, active: Bool,
                   onStart: (() -> Void)? = nil,
                   onTick: @escaping () -> Void) -> some View {
        modifier(Heartbeat(interval: interval, active: active, onStart: onStart, onTick: onTick))
    }
}
