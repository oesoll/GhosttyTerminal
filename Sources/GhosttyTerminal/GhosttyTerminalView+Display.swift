import AppKit
import GhosttyKit

extension NSScreen {
    /// CoreGraphics가 이 화면을 부르는 번호(엔진의 프레임 시계가 따르는 값).
    var ghosttyDisplayID: UInt32? {
        (deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }
}

extension GhosttyTerminalView {
    /// 시험이 어느 화면이 전해졌는지 보려고 바꿔 끼운다.
    nonisolated(unsafe) static var setDisplayID: (ghostty_surface_t, UInt32) -> Void = { ghostty_surface_set_display_id($0, $1) }

    /// 엔진이 프레임을 그리는 박자(CVDisplayLink)를 이 창이 있는 화면에 맞춘다. 엔진은 표면을 만들 때 그 순간
    /// 켜져 있는 화면으로 박자를 잡고, 이 패키지는 그 뒤로 화면이 바뀌었다고 알린 적이 없었다. 그래서 창을 다른
    /// 화면으로 옮기거나 그 화면이 빠지면 엔진이 엉뚱한 화면의 박자(또는 박자 없이)로 그렸다(12/04, 화면이 꺼진
    /// 동안 만든 표면이 쏟아지는 출력에 초당 2,400장). Ghostty 앱도 창이 화면을 바꿀 때 같은 값을 넘긴다.
    func syncDisplay() {
        guard let surface, let id = window?.screen?.ghosttyDisplayID else { return }
        Self.setDisplayID(surface, id)
    }
}
