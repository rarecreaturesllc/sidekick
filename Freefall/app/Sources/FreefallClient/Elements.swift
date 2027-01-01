import AppKit
import FreefallCore

/// Reads the target app's element table (`ax.elements`) with the same walk
/// `ax.query` uses (`AXSearch`), and re-reads one element before acting.
///
/// Privacy: only the app the capture is bound to (pid plus start time) is
/// read, never another app; password fields and what is under them are never
/// listed; elements whose top-left is not on the frame are skipped.
public enum ElementReader {
    /// Roles the model acts on directly (listed first).
    static let actionable: Set<String> = AXNode.textRoles.union(AXNode.pressRoles).union(["AXCell", "AXRow"])

    public static func snapshot(_ n: AXNode) -> ElementSnapshot? {
        let role = n.role
        guard !role.isEmpty, let f = n.frame else { return nil }  // gone, or not on screen
        let name = [n.title, n.label, n.string("AXPlaceholderValue") ?? "", n.identifier].joined(separator: "\u{1F}")
        return ElementSnapshot(role: role, name: name, frame: [Double(f.minX), Double(f.minY), Double(f.width), Double(f.height)],
                               enabled: n.enabled, pid: n.pid)
    }

    /// The numbered table for one frame: actionable and enabled first, at most `limit`.
    /// `budget`: seconds the walk may take; what it did not reach is cut.
    public static func table(of app: NSRunningApplication?, mapping: Mapping?, limit: Int = ElementOrdering.defaultLimit,
                             budget: TimeInterval? = nil) -> (entries: [ElementEntry<AXNode>], truncated: Bool)
    {
        let deadline = budget.map { ProcessInfo.processInfo.systemUptime + $0 }
        let (_, found) = AXSearch.collect(of: app, mapping: mapping, limit: limit * 3, maxNodes: 4000, deadline: deadline)
        let entries: [ElementEntry<AXNode>] = found.compactMap { node, info in
            guard let snap = snapshot(node) else { return nil }
            return ElementEntry(info: info, actionable: actionable.contains(info.role), snapshot: snap, ref: node)
        }
        let (numbered, cut) = ElementOrdering.numbered(entries, limit: limit)
        let ranOut = deadline.map { ProcessInfo.processInfo.systemUptime >= $0 } ?? false
        return (numbered, cut || ranOut || found.count >= limit * 3)
    }

    /// The entries a click at their centre would reach: the topmost window
    /// there belongs to `pid`. What sits in an open menu or popover hangs off
    /// the app's own window list and stays.
    static func visible(_ entries: [ElementEntry<AXNode>], pid: pid_t, in windows: Executor.WindowList?) -> [ElementEntry<AXNode>] {
        guard let windows else { return entries }
        return entries.filter { entry in
            if entry.info.layer == "menu" || entry.info.layer == "popover" { return true }
            guard let c = entry.snapshot.center else { return false }
            return windows.at(CGPoint(x: c.x, y: c.y))?.pid == pid
        }
    }
}
