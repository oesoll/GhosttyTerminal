import AppKit
import Carbon
import GhosttyKit
import IOSurface
import XCTest
@testable import GhosttyTerminal

/// 키를 넣은 때부터 그 글자가 화면 층(IOSurface)에 올라올 때까지를 잰다. 시험이 아니라 측정이라
/// GT_LATENCY_PROBE=1일 때만 돈다:
///
///     GT_LATENCY_PROBE=1 GT_PROBE_VARIANT=direct|preview|held swift test --filter LatencyProbeTests
///
/// direct는 프로그램을 터미널에 바로, preview는 에이전트 입력 미리 그리기를 켜고, held는 peer-hold attach를
/// 거쳐(GT_PROBE_HOLD=peer-hold 경로) 붙인다. 시스템에 키를 쏘지 않고 뷰의 keyDown을 직접 부르며, 창은 맨 뒤에
/// 두고 키 창으로 만들지 않는다 — 쓰고 있는 화면의 포커스와 입력을 건드리지 않는다.
///
/// 프로그램은 받은 글자를 곧바로 되돌려 쓰면서 첫 칸을 켰다 껐다 한다. 층의 contents가 바뀔 때마다 그 칸의
/// 픽셀을 읽어, "이 키의 에코가 담긴 프레임"이 언제 올라왔는지 가린다(미리 그리기 프레임과 구분된다).
@MainActor
final class LatencyProbeTests: XCTestCase {
    private struct Frame { let at: UInt64; let lit: Bool }
    private struct Key { let at: UInt64; let done: UInt64 }
    private var frames: [Frame] = []

    private func now() -> UInt64 { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }

    func testKeyToFrame() throws {
        let env = ProcessInfo.processInfo.environment
        try XCTSkipUnless(env["GT_LATENCY_PROBE"] != nil, "a measurement: set GT_LATENCY_PROBE=1")
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.accessory)
        try XCTSkipUnless(GhosttyRuntime.shared.isAvailable, "libghostty did not initialise")
        let variant = env["GT_PROBE_VARIANT"] ?? "direct"
        let dir = URL(fileURLWithPath: "/tmp/gtp-\(UUID().uuidString.prefix(6))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let log = dir.appendingPathComponent("log")
        let agent = dir.appendingPathComponent("agent.py")
        try #"""
        import os, sys, time, tty
        tty.setraw(0)
        log = open(sys.argv[1], 'a', buffering=1)
        os.write(1, '\x1b[2J\x1b[H\x1b[?25l\r\n\r\n› '.encode())
        os.write(1, '\x1b7\x1b[5;1HREADY\x1b8'.encode())
        lit = False
        quiet = bool(os.environ.get('PROBE_NOECHO'))
        while True:
            data = os.read(0, 64)
            if not data: break
            read = time.clock_gettime_ns(time.CLOCK_UPTIME_RAW)
            lit = not lit
            if not quiet:
                os.write(1, b'\x1b7\x1b[1;1H' + (b'\x1b[7m \x1b[0m' if lit else b' ') + b'\x1b8' + data)
            log.write('%d %d %d\n' % (read, time.clock_gettime_ns(time.CLOCK_UPTIME_RAW), len(data)))
        """#.write(to: agent, atomically: true, encoding: .utf8)

        var command = "python3 -u \(agent.path) \(log.path)"
        var held: [Int32] = []
        if variant == "held" {
            let hold = try XCTUnwrap(env["GT_PROBE_HOLD"], "GT_PROBE_HOLD=path/to/peer-hold")
            let sock = dir.appendingPathComponent("h.sock").path
            let start = Process()
            start.executableURL = URL(fileURLWithPath: hold)
            start.arguments = ["start", "--sock", sock, "--cols", "160", "--rows", "20", "--",
                               "/usr/bin/env", "python3", "-u", agent.path, log.path]
            let pipe = Pipe()
            start.standardOutput = pipe
            try start.run()
            start.waitUntilExit()
            let info = try JSONSerialization.jsonObject(with: pipe.fileHandleForReading.readDataToEndOfFile()) as? [String: Any]
            held = [info?["child"], info?["holder"]].compactMap { ($0 as? NSNumber)?.int32Value }
            command = "\(hold) attach --sock \(sock)"
        }
        defer { held.forEach { kill($0, SIGKILL) } }

        let size = NSSize(width: 1280, height: 320)
        let view = GhosttyTerminalView(
            launch: .init(command: command, workingDirectory: dir.path,
                          environment: variant == "preview" ? [GhosttyTerminalView.previewHint: "codex"]
                              : variant == "noecho" ? ["PROBE_NOECHO": "1"] : [:]),
            theme: .fallback, initialSize: size)
        view.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        window.orderBack(nil)
        window.makeFirstResponder(view)
        defer { view.terminate(); window.close() }
        XCTAssertTrue(wait { view.readText(lastLines: 20)?.contains("READY") == true }, "the program never started")
        XCTAssertFalse(window.isKeyWindow)
        // 앱에서는 키를 받는 터미널이 포커스 상태다(렌더 스레드 우선순위가 달라진다). 창을 키 창으로 만들지 않고
        // 엔진에만 알린다.
        if env["GT_PROBE_UNFOCUSED"] == nil, let surface = view.surface { ghostty_surface_set_focus(surface, true) }
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))

        let layer = try XCTUnwrap(view.layer)
        let scale = window.backingScaleFactor
        let x = Int(4 * scale), top = Int(7 * scale)
        let observation = layer.observe(\.contents, options: [.new]) { [weak self] layer, _ in
            let at = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
            MainActor.assumeIsolated {
                guard let self, let lit = Self.lit(layer.contents, x: x, top: top) else { return }
                self.frames.append(Frame(at: at, lit: lit))
            }
        }
        defer { observation.invalidate() }

        let codes: [(String, UInt16)] = [("1", 18), ("2", 19), ("3", 20), ("4", 21), ("5", 23), ("6", 22),
                                         ("7", 26), ("8", 28), ("9", 25)]
        var typed = 0
        func pass(_ count: Int, _ gap: ClosedRange<Double>) -> [Key] {
            var keys: [Key] = []
            for _ in 0..<count {
                let (text, code) = codes[typed % codes.count]
                typed += 1
                let event = NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber, context: nil, characters: text,
                    charactersIgnoringModifiers: text, isARepeat: false, keyCode: code)!
                let at = now()
                view.keyDown(with: event)
                keys.append(Key(at: at, done: now()))
                RunLoop.main.run(until: Date().addingTimeInterval(Double.random(in: gap)))
            }
            return keys
        }
        let passes: [(String, [Key])] = [
            ("typing 60-180ms", pass(85, 0.06...0.18)),
            ("fast 30ms", pass(40, 0.03...0.03)),
            ("sparse 0.7-1.2s", pass(15, 0.7...1.2)),
        ]
        RunLoop.main.run(until: Date().addingTimeInterval(0.6))

        // 프로그램의 기록: 읽은 때, 다 쓴 때, 읽은 바이트 수. 한 번에 여러 글자를 읽으면 칸은 한 번만 바뀐다.
        var reads: [(read: UInt64, wrote: UInt64, lit: Bool)] = []
        var readOfKey: [Int] = []
        for (index, line) in ((try? String(contentsOf: log, encoding: .utf8)) ?? "").split(separator: "\n").enumerated() {
            let parts = line.split(separator: " ").compactMap { UInt64($0) }
            guard parts.count == 3 else { continue }
            reads.append((parts[0], parts[1], index % 2 == 0))
            readOfKey += Array(repeating: reads.count - 1, count: Int(parts[2]))
        }
        let source = TISCopyCurrentKeyboardInputSource().takeRetainedValue()
        let sourceID = TISGetInputSourceProperty(source, kTISPropertyInputSourceID)
            .map { Unmanaged<CFString>.fromOpaque($0).takeUnretainedValue() as String } ?? "?"
        var report = "variant=\(variant) focused=\(env["GT_PROBE_UNFOCUSED"] == nil) input=\(sourceID) "
            + "keys=\(typed) bytes=\(readOfKey.count) reads=\(reads.count) frames=\(frames.count) scale=\(scale)\n"
        var offset = 0
        func ms(_ later: UInt64, _ earlier: UInt64) -> Double { (Double(later) - Double(earlier)) / 1e6 }
        func line(_ name: String, _ values: [Double]) -> String {
            guard !values.isEmpty else { return "    \(name): none\n" }
            let sorted = values.sorted()
            func q(_ p: Double) -> Double { sorted[min(sorted.count - 1, Int(p * Double(sorted.count)))] }
            return "    " + name.padding(toLength: 34, withPad: " ", startingAt: 0)
                + String(format: "p50 %6.2f  p90 %6.2f  p99 %6.2f  max %6.2f ms  (n=%d)\n",
                         q(0.5), q(0.9), q(0.99), sorted.last!, sorted.count)
        }
        for (name, keys) in passes {
            var handler: [Double] = [], toProgram: [Double] = [], programTurn: [Double] = []
            var firstChange: [Double] = [], echoAfterWrite: [Double] = [], total: [Double] = []
            var missed = 0
            for (index, key) in keys.enumerated() {
                handler.append(ms(key.done, key.at))
                if let first = frames.first(where: { $0.at >= key.at }) { firstChange.append(ms(first.at, key.at)) }
                guard offset + index < readOfKey.count else { missed += 1; continue }
                let read = reads[readOfKey[offset + index]]
                toProgram.append(ms(read.read, key.at))
                programTurn.append(ms(read.wrote, read.read))
                guard let echo = frames.first(where: { $0.at >= key.at && $0.lit == read.lit }),
                      ms(echo.at, key.at) < 1000 else { missed += 1; continue }
                echoAfterWrite.append(ms(echo.at, read.wrote))
                total.append(ms(echo.at, key.at))
            }
            offset += keys.count
            report += "  \(name)  (echo frame missing for \(missed))\n"
                + line("key handler on main", handler) + line("key -> program read", toProgram)
                + line("program read -> wrote", programTurn) + line("program wrote -> echo frame", echoAfterWrite)
                + line("key -> first changed frame", firstChange) + line("key -> echo frame (total)", total)
        }
        print(report)
        if let out = env["GT_PROBE_OUT"] {
            let handle = FileHandle(forWritingAtPath: out) ?? { FileManager.default.createFile(atPath: out, contents: nil); return FileHandle(forWritingAtPath: out)! }()
            handle.seekToEndOfFile()
            handle.write(report.data(using: .utf8)!)
            try? handle.close()
        }
    }

    /// 출력이 쏟아지는 동안 초당 몇 장을 그리고 CPU를 얼마나 쓰는가. 화면 동기를 느슨하게 고친 뒤에도
    /// 프레임 수가 화면 주사율에 묶여 있는지 본다. GT_PROBE_FLOOD_GAP_MS=10이면 10ms마다 한 줄(에이전트
    /// 스트리밍 흉내), 없으면 쉬지 않고 쓴다.
    func testFloodFrames() throws {
        let env = ProcessInfo.processInfo.environment
        try XCTSkipUnless(env["GT_LATENCY_PROBE"] != nil, "a measurement: set GT_LATENCY_PROBE=1")
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.accessory)
        try XCTSkipUnless(GhosttyRuntime.shared.isAvailable, "libghostty did not initialise")
        let dir = URL(fileURLWithPath: "/tmp/gtp-\(UUID().uuidString.prefix(6))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let gap = Double(env["GT_PROBE_FLOOD_GAP_MS"] ?? "0") ?? 0
        let program = dir.appendingPathComponent("flood.py")
        try #"""
        import os, sys, time
        gap = float(sys.argv[1]) / 1000
        os.write(1, b'READY\r\n')
        time.sleep(1.5)
        end, lines = time.time() + 3, 0
        while time.time() < end:
            os.write(1, (b'%06d ' % lines) + b'x' * 150 + b'\r\n')
            lines += 1
            if gap: time.sleep(gap)
        os.write(1, b'DONE %d\r\n' % lines)
        time.sleep(30)
        """#.write(to: program, atomically: true, encoding: .utf8)
        let size = NSSize(width: 1280, height: 640)
        let view = GhosttyTerminalView(launch: .init(command: "python3 -u \(program.path) \(gap)", workingDirectory: dir.path),
                                       theme: .fallback, initialSize: size)
        view.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        window.orderBack(nil)
        defer { view.terminate(); window.close() }
        XCTAssertTrue(wait { view.readText(lastLines: 40)?.contains("READY") == true }, "the program never started")
        if let surface = view.surface { ghostty_surface_set_focus(surface, true) }
        RunLoop.main.run(until: Date().addingTimeInterval(0.8))
        var count = 0
        let observation = try XCTUnwrap(view.layer).observe(\.contents, options: [.new]) { _, _ in
            MainActor.assumeIsolated { count += 1 }
        }
        defer { observation.invalidate() }
        func cpu() -> Double {
            var usage = rusage()
            getrusage(RUSAGE_SELF, &usage)
            return Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec)
                + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1e6
        }
        let before = cpu()
        var done: String?
        XCTAssertTrue(wait(12) {
            done = view.readText(lastLines: 3)?.split(separator: "\n").last { $0.hasPrefix("DONE ") }.map(String.init)
            return done != nil
        }, "the flood never finished")
        let report = String(format: "flood gap=%.0fms: %@ lines in 3 s, %d frames (%.0f/s), process cpu %.2f s\n",
                            gap, done?.dropFirst(5).description ?? "?", count, Double(count) / 3, cpu() - before)
        print(report)
        if let out = env["GT_PROBE_OUT"], let handle = FileHandle(forWritingAtPath: out) {
            handle.seekToEndOfFile()
            handle.write(report.data(using: .utf8)!)
            try? handle.close()
        }
    }

    /// 첫 칸(위에서 보든 아래에서 보든)이 켜져 있는가. 층의 contents가 IOSurface가 아니면 nil.
    private static func lit(_ contents: Any?, x: Int, top: Int) -> Bool? {
        guard let contents, CFGetTypeID(contents as CFTypeRef) == IOSurfaceGetTypeID() else { return nil }
        let surface = unsafeBitCast(contents as AnyObject, to: IOSurfaceRef.self)
        guard IOSurfaceLock(surface, .readOnly, nil) == KERN_SUCCESS else { return nil }
        defer { IOSurfaceUnlock(surface, .readOnly, nil) }
        let width = IOSurfaceGetWidth(surface), height = IOSurfaceGetHeight(surface)
        let row = IOSurfaceGetBytesPerRow(surface)
        guard x < width, top < height else { return nil }
        let base = IOSurfaceGetBaseAddress(surface).assumingMemoryBound(to: UInt8.self)
        func bright(_ y: Int) -> Bool {
            let pixel = base + y * row + x * 4
            return Int(pixel[0]) + Int(pixel[1]) + Int(pixel[2]) > 3 * 0x70
        }
        return bright(top) || bright(height - 1 - top)
    }

    private func wait(_ timeout: TimeInterval = 8, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        return condition()
    }
}
