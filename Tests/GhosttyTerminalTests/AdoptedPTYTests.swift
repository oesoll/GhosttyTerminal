import AppKit
import Darwin
import XCTest
@testable import GhosttyTerminal

/// 빌린 PTY(peer-hold LEND의 표면 쪽). 시험이 holder 노릇을 한다: PTY를 열고 자식을 띄우고, 마스터 사본 하나를
/// 표면에 넘기고 제 것은 쥐고 있는다. 표면은 처음 화면 파일을 먼저 그리고, 읽은 것을 tee로 복사하고, 스트림이
/// 끝나면 onExit, 닫혀도(정리 포함) 자식을 죽이지 않아야 한다.
@MainActor
final class AdoptedPTYTests: XCTestCase {
    private static let python = FileManager.default.isExecutableFile(atPath: "/opt/homebrew/bin/python3")
        ? "/opt/homebrew/bin/python3" : "/usr/bin/python3"

    /// 새 PTY 위의 자식(제 세션의 리더, 그 PTY가 제어 터미널). 에이전트가 holder 아래에서 도는 모양.
    private func spawnOnPTY(_ code: String) -> (master: Int32, pid: pid_t) {
        var master: Int32 = -1, slave: Int32 = -1
        var size = winsize(ws_row: 24, ws_col: 80, ws_xpixel: 0, ws_ypixel: 0)
        precondition(openpty(&master, &slave, nil, nil, &size) == 0)
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        for target: Int32 in 0...2 { posix_spawn_file_actions_adddup2(&actions, slave, target) }
        posix_spawn_file_actions_addclose(&actions, master)
        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSID))
        let script = "import fcntl, termios, sys, time\nfcntl.ioctl(0, termios.TIOCSCTTY, 0)\n" + code
        let argv: [UnsafeMutablePointer<CChar>?] = [strdup(Self.python), strdup("-c"), strdup(script), nil]
        var pid: pid_t = 0
        let spawned = posix_spawn(&pid, Self.python, &actions, &attributes, argv, environ)
        precondition(spawned == 0)
        argv.forEach { free($0) }
        posix_spawn_file_actions_destroy(&actions)
        posix_spawnattr_destroy(&attributes)
        close(slave)
        return (master, pid)
    }

    private func waitForText(_ view: GhosttyTerminalView, timeout: TimeInterval = 5, _ predicate: (String) -> Bool) -> String {
        let deadline = Date().addingTimeInterval(timeout)
        var last = ""
        while Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            last = view.readText(lastLines: 200) ?? ""
            if predicate(last) { return last }
        }
        return last
    }

    private func drain(_ fd: Int32) -> String {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 65536)
        while true {
            let n = read(fd, &buffer, buffer.count)
            if n <= 0 { break }
            data.append(contentsOf: buffer[0..<n])
        }
        return String(decoding: data, as: UTF8.self)
    }

    private func alive(_ pid: pid_t) -> Bool {
        var status: Int32 = 0
        return waitpid(pid, &status, WNOHANG) == 0
    }

    func testAnAdoptedPTYShowsTheScreenFileThenLiveOutputCopiesWhatItReadsAndNeverKillsTheAgent() throws {
        _ = NSApplication.shared
        try XCTSkipUnless(GhosttyRuntime.shared.isAvailable, "libghostty did not initialise")
        let agent = spawnOnPTY("print('LIVE-1', flush=True)\ntime.sleep(30)")
        defer { kill(agent.pid, SIGKILL); close(agent.master) }
        let screenFile = FileManager.default.temporaryDirectory.appendingPathComponent("adopt-\(getpid()).screen")
        try Data("SNAPSHOT-0\r\n".utf8).write(to: screenFile)
        var pair: [Int32] = [-1, -1]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair), 0)
        defer { close(pair[0]); close(pair[1]) }
        _ = fcntl(pair[1], F_SETFL, fcntl(pair[1], F_GETFL) | O_NONBLOCK)

        let view = GhosttyTerminalView(
            launch: .init(command: nil, workingDirectory: NSHomeDirectory(),
                          adopted: .init(master: dup(agent.master), tee: pair[0], screenFile: screenFile.path)),
            theme: .fallback, initialSize: NSSize(width: 640, height: 320))
        XCTAssertFalse(view.failedToStart)
        let screen = waitForText(view) { $0.contains("LIVE-1") }
        let snapshot = try XCTUnwrap(screen.range(of: "SNAPSHOT-0"), screen)
        let live = try XCTUnwrap(screen.range(of: "LIVE-1"), screen)
        XCTAssertLessThan(snapshot.lowerBound, live.lowerBound, "the holder's screen comes before what the pty says")
        XCTAssertFalse(FileManager.default.fileExists(atPath: screenFile.path), "the screen file is deleted once drawn")

        // Keys go straight to the pty: the tty echo shows on screen and in the copy.
        XCTAssertTrue(view.write(Data("typed-2".utf8)))
        _ = waitForText(view) { $0.contains("typed-2") }
        let copy = drain(pair[1])
        XCTAssertTrue(copy.contains("LIVE-1") && copy.contains("typed-2"), copy)
        XCTAssertFalse(copy.contains("SNAPSHOT-0"), "the holder's own screen is not sent back")

        // Closing the surface, reaping included, leaves the agent to its holder.
        view.terminate(reapingAfter: 0.2)
        RunLoop.main.run(until: Date().addingTimeInterval(0.6))
        XCTAssertTrue(alive(agent.pid), "the agent died with the surface")
        XCTAssertEqual(write(agent.master, "x", 1), 1, "the holder's master copy still works")
    }

    func testReleasingKeepsTheScreenStopsReadingAndLeavesTheAgentToTheHolder() throws {
        _ = NSApplication.shared
        try XCTSkipUnless(GhosttyRuntime.shared.isAvailable, "libghostty did not initialise")
        // Prints a line on each line it reads, so the test can tell who reads the pty after the release.
        let agent = spawnOnPTY("print('UP-4', flush=True)\nfor line in sys.stdin:\n    print('GOT-' + line.strip(), flush=True)")
        defer { kill(agent.pid, SIGKILL); close(agent.master) }
        var pair: [Int32] = [-1, -1]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair), 0)
        defer { close(pair[0]); close(pair[1]) }
        let view = GhosttyTerminalView(
            launch: .init(command: nil, workingDirectory: NSHomeDirectory(),
                          adopted: .init(master: dup(agent.master), tee: pair[0], screenFile: nil)),
            theme: .fallback, initialSize: NSSize(width: 640, height: 320))
        defer { view.terminate() }
        var released = false, freed = false
        view.onPTYReleased = { released = true }
        view.onSurfaceFreed = { freed = true }
        _ = waitForText(view) { $0.contains("UP-4") }
        view.endProcess()
        _ = waitForText(view, timeout: 1) { _ in released }
        XCTAssertTrue(released, "no onPTYReleased after endProcess")
        XCTAssertTrue(alive(agent.pid), "endProcess signalled the holder's agent")
        // The holder (this test) reads the pty again: the agent's answer comes here, not to the frozen surface.
        _ = fcntl(agent.master, F_SETFL, fcntl(agent.master, F_GETFL) | O_NONBLOCK)
        _ = drain(agent.master)
        XCTAssertEqual(write(agent.master, "ping\n", 5), 5)
        var heard = ""
        let deadline = Date().addingTimeInterval(3)
        while !heard.contains("GOT-ping"), Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            heard += drain(agent.master)
        }
        XCTAssertTrue(heard.contains("GOT-ping"), heard)
        let scene = view.readText(lastLines: 50) ?? ""
        XCTAssertTrue(scene.contains("UP-4") && !scene.contains("GOT-ping"), scene)
        view.terminate()
        XCTAssertTrue(freed)
        XCTAssertTrue(alive(agent.pid))
    }

    func testTheEndOfTheStreamIsTheEndOfTheProcess() throws {
        _ = NSApplication.shared
        try XCTSkipUnless(GhosttyRuntime.shared.isAvailable, "libghostty did not initialise")
        let agent = spawnOnPTY("time.sleep(0.4)\nprint('BYE-3', flush=True)")
        defer { kill(agent.pid, SIGKILL); close(agent.master) }
        var pair: [Int32] = [-1, -1]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair), 0)
        defer { close(pair[0]); close(pair[1]) }
        let view = GhosttyTerminalView(
            launch: .init(command: nil, workingDirectory: NSHomeDirectory(),
                          adopted: .init(master: dup(agent.master), tee: pair[0], screenFile: nil)),
            theme: .fallback, initialSize: NSSize(width: 640, height: 320))
        defer { view.terminate() }
        var exited = false
        view.onExit = { _ in exited = true }
        let screen = waitForText(view) { _ in exited }
        XCTAssertTrue(exited, "no onExit after the agent ended: " + screen)
        XCTAssertTrue(screen.contains("BYE-3"), screen)
    }
}
