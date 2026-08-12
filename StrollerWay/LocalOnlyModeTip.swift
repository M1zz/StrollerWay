import SwiftUI
import TipKit

/// Explains why nothing is being shared right now — once, and only until the
/// user closes it. It was a permanent banner before, which sat on top of the
/// map controls and could not be dismissed.
///
/// The id varies with the reason, so closing "이 기기에만 저장" doesn't also
/// silence a later, different situation like a dropped connection.
/// (`reason`, not `status` — `Tip` already defines a `status` of its own.)
struct LocalOnlyModeTip: Tip {

    let reason: CloudKitService.Availability

    /// nil when syncing normally — there is nothing to explain.
    init?(_ reason: CloudKitService.Availability?) {
        guard let reason, reason != .available else { return nil }
        self.reason = reason
    }

    var id: String {
        switch reason {
        case .available:      return "local-only-none"
        case .notProvisioned: return "local-only-not-provisioned"
        case .noAccount:      return "local-only-no-account"
        case .unreachable:    return "local-only-unreachable"
        }
    }

    var title: Text {
        switch reason {
        case .available, .notProvisioned: return Text("이 기기에만 저장돼요")
        case .noAccount:                  return Text("iCloud에 로그인하면 함께 볼 수 있어요")
        case .unreachable:                return Text("지금은 iCloud에 연결할 수 없어요")
        }
    }

    var message: Text? {
        switch reason {
        case .available, .notProvisioned:
            return Text("기록과 수정은 모두 그대로 됩니다. 다른 사람에게 공유되지 않을 뿐이에요.")
        case .noAccount:
            return Text("로그인 전까지는 기록이 이 기기에만 저장됩니다.")
        case .unreachable:
            return Text("기록은 기기에 저장해뒀다가 연결되면 자동으로 올릴게요.")
        }
    }

    var image: Image? { Image(systemName: "iphone.and.arrow.forward") }
}
