import CoreGraphics
import Foundation

/// One on-screen window, as the window server lists them (front to back).
public struct ScreenWindow: Equatable, Sendable {
    public var pid: Int32
    public var number: Int
    public var layer: Int
    public var bounds: CGRect
    public var alpha: Double
    public init(pid: Int32, number: Int, layer: Int, bounds: CGRect, alpha: Double = 1) {
        self.pid = pid; self.number = number; self.layer = layer; self.bounds = bounds; self.alpha = alpha
    }
}

/// What a click on the menu-bar ring does (Roman, 2026-11-26: "clicking the Boss icon near the
/// clock, I still cannot see the window"). macOS 26 refuses to activate an accessory app from a
/// status-item click, so "is Boss the active app" said no forever and the ring only ever tried to
/// show a window it could not raise. The answer now comes from what is on screen.
public enum WindowFront {
    /// Boss counts as "in front" when one of its windows is on screen and no other app's normal
    /// window covers any part of it. The menu bar, Dock and system overlays (other layers) don't count.
    public static func isUnobscured(ours: Set<Int>, pid: Int32, list: [ScreenWindow]) -> Bool {
        guard list.contains(where: { ours.contains($0.number) }) else { return false }
        // Any of ours (panel or chat) partly under another app's window: not in front.
        for (i, w) in list.enumerated() where ours.contains(w.number) {
            for o in list[..<i] where o.layer == 0 && o.pid != pid && o.alpha > 0.05 && o.bounds.intersects(w.bounds) {
                return false
            }
        }
        return true
    }

    public enum RingAction: Equatable, Sendable { case show, hide }

    /// Hidden, or covered by another app: bring it forward. Fully visible: hide it.
    public static func ringAction(panelVisible: Bool, unobscured: Bool) -> RingAction {
        panelVisible && unobscured ? .hide : .show
    }

    // MARK: Self-heal (Roman, 2026-11-29: "Boss doesn't work")
    // After a night of memory starvation the app kept running and took the ring click, but its panel
    // never reached the screen again; only a relaunch brought it back. Boss now checks that the panel
    // it just raised is really on screen and relaunches itself when it is not.

    public static func isOnScreen(_ number: Int, list: [ScreenWindow]) -> Bool {
        list.contains { $0.number == number }
    }

    public enum PanelHeal: Equatable, Sendable { case fine, relaunch, giveUp }

    /// Shown → fine. Missing → relaunch, unless Boss already relaunched for this within `gap`:
    /// a second relaunch would only loop, so say so instead.
    public static func afterShow(onScreen: Bool, lastRelaunch: Date?, now: Date, gap: TimeInterval = 600) -> PanelHeal {
        if onScreen { return .fine }
        if let last = lastRelaunch, now.timeIntervalSince(last) >= 0, now.timeIntervalSince(last) < gap { return .giveUp }
        return .relaunch
    }

    /// The relaunched instance opens its panel only when the relaunch was asked for just now
    /// (a stale request, e.g. from before a reboot, is ignored).
    public static func showAfterRelaunch(requestedAt: Date?, now: Date, window: TimeInterval = 60) -> Bool {
        guard let r = requestedAt else { return false }
        let age = now.timeIntervalSince(r)
        return age >= 0 && age < window
    }
}
