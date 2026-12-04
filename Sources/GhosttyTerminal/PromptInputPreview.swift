import AppKit
import GhosttyKit

/// A visual echo for the two single-line agent prompts. Only the key handler writes
/// to the PTY. The preview lives in Ghostty's preedit layer, outside the VT buffer.
@MainActor
final class PromptInputPreview {
    weak var view: GhosttyTerminalView?
    private var timer: Timer?
    private var row = 0
    private var column = 0
    private var prefix = ""
    private var tail = ""
    private(set) var pending = ""
    private var expires: TimeInterval = 0
    private var resumeAfter: TimeInterval = 0

    init(_ view: GhosttyTerminalView) { self.view = view }

    func cancel(afterEditingCommand: Bool = false) {
        if afterEditingCommand {
            // A new key can arrive while Enter or an arrow is still changing the prompt.
            resumeAfter = ProcessInfo.processInfo.systemUptime + 0.35
        }
        guard timer != nil || !pending.isEmpty else { return }
        timer?.invalidate()
        timer = nil
        pending = ""
        if let surface = view?.surface { ghostty_surface_preedit(surface, nil, 0) }
    }

    func append(_ text: String) {
        guard ProcessInfo.processInfo.systemUptime >= resumeAfter,
              let view, let surface = view.surface,
              let kind = view.inputPreviewAgent,
              let pos = position(in: view), pos.x >= 2, pos.y > 0,
              !ghostty_surface_has_selection(surface) else { cancel(); return }
        if pending.isEmpty {
            guard let before = cells(surface, row: pos.y, from: 0, through: pos.x - 1),
                  let marker = before.first, marker == "❯" || marker == "›",
                  kind == "detect" || kind == (marker == "❯" ? "claude" : "codex"),
                  before.hasPrefix(String(marker) + " ") || (pos.x == 2 && before == String(marker)) else { return }
            // Both TUIs also use chevrons in pickers. Claude's editor sits below a
            // horizontal rule; Codex's composer follows a blank line.
            let above = cells(surface, row: pos.y - 1, from: 0, through: pos.cols - 1)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard let above, marker == "❯"
                    ? above.count >= 3 && above.allSatisfy({ $0 == "─" })
                    : above.isEmpty else { return }
            // Numbered choices are actions, even when they follow a divider.
            let tail = cells(surface, row: pos.y, from: 2, through: min(7, pos.cols - 1)) ?? ""
            if tail.first?.isNumber == true && tail.dropFirst().hasPrefix(". ") { return }
            row = pos.y
            column = pos.x
            prefix = before
            guard let rest = cells(surface, row: row, from: column, through: pos.cols - 1) else { return }
            self.tail = rest
        } else if !reconcile(surface, x: pos.x, y: pos.y, cols: pos.cols) {
            cancel()
            return
        }
        // Ghostty preedit is single-line. Leave wrapping and complex edits to the TUI.
        guard pos.x + pending.utf8.count + 1 < pos.cols else { cancel(); return }
        pending += text
        expires = ProcessInfo.processInfo.systemUptime + 0.45
        draw(surface)
        if timer == nil {
            let watch = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] timer in
                MainActor.assumeIsolated {
                    guard let self else { timer.invalidate(); return }
                    self.checkEcho()
                }
            }
            timer = watch
            RunLoop.main.add(watch, forMode: .common)
        }
    }

    private func checkEcho() {
        guard ProcessInfo.processInfo.systemUptime < expires, let view,
              let surface = view.surface, let pos = position(in: view) else { cancel(); return }
        let previous = column
        guard reconcile(surface, x: pos.x, y: pos.y, cols: pos.cols), !pending.isEmpty else {
            // The native hold normally cleared itself in the same render as the echo.
            // Clear explicitly as well when the agent replaced its text in place.
            cancel()
            return
        }
        if previous != column { draw(surface) }
    }

    private func reconcile(_ surface: ghostty_surface_t, x: Int, y: Int, cols: Int) -> Bool {
        let advanced = x - column
        guard y == row, advanced >= 0, advanced <= pending.utf8.count,
              cells(surface, row: row, from: 0, through: column - 1) == prefix else { return false }
        guard let rest = cells(surface, row: row, from: x, through: cols - 1) else { return false }
        guard advanced > 0 else { return rest == tail }
        let acknowledged = String(pending.prefix(advanced))
        guard cells(surface, row: row, from: column, through: x - 1) == acknowledged,
              let before = cells(surface, row: row, from: 0, through: x - 1) else { return false }
        pending.removeFirst(advanced)
        prefix = before
        column = x
        tail = rest
        return true
    }

    private func draw(_ surface: ghostty_surface_t) {
        pending.withCString { text in
            "".withCString { empty in
                ghostty_surface_preedit_hold(surface, text, UInt(pending.utf8.count), empty, 0)
            }
        }
    }

    private func position(in view: GhosttyTerminalView) -> (x: Int, y: Int, cols: Int)? {
        guard let surface = view.surface, view.isShown, !view.exited,
              view.window?.firstResponder === view, !view.hasMarkedText() else { return nil }
        let size = ghostty_surface_size(surface)
        guard size.columns > 2, size.rows > 0, size.cell_width_px > 0, size.cell_height_px > 0 else { return nil }
        var x = 0.0, y = 0.0, w = 0.0, h = 0.0
        ghostty_surface_ime_point(surface, &x, &y, &w, &h)
        // ime_point is at the horizontal centre and bottom of the cursor cell.
        let cell = view.cellSize
        let col = Int(floor(x / cell.width)), row = Int((y / cell.height).rounded()) - 1
        guard col >= 0, col < Int(size.columns), row >= 0, row < Int(size.rows) else { return nil }
        return (col, row, Int(size.columns))
    }

    private func cells(_ surface: ghostty_surface_t, row: Int, from: Int, through: Int) -> String? {
        let start = ghostty_point_s(tag: GHOSTTY_POINT_ACTIVE, coord: GHOSTTY_POINT_COORD_EXACT,
                                    x: UInt32(from), y: UInt32(row))
        var end = start
        end.x = UInt32(through)
        var result = ghostty_text_s()
        guard ghostty_surface_read_text(surface, .init(top_left: start, bottom_right: end, rectangle: false), &result) else { return nil }
        defer { ghostty_surface_free_text(surface, &result) }
        // Scrolling up can move an active cell out of the viewport.
        let cols = Int(ghostty_surface_size(surface).columns)
        guard result.tl_px_x >= 0, Int(result.offset_start) == row * cols + from else { return nil }
        guard let ptr = result.text else { return "" }
        return String(decoding: UnsafeRawBufferPointer(start: ptr, count: Int(result.text_len)), as: UTF8.self)
    }
}
