import SwiftUI
import CoreLocation

/// Where a route is being planned from and to.
struct RoutePlan: Equatable {
    var origin: CLLocationCoordinate2D?
    var originLabel = ""
    var destination: CLLocationCoordinate2D?
    var destinationLabel = ""

    var isComplete: Bool { origin != nil && destination != nil }

    static func == (a: RoutePlan, b: RoutePlan) -> Bool {
        a.originLabel == b.originLabel && a.destinationLabel == b.destinationLabel
            && a.origin?.latitude == b.origin?.latitude
            && a.origin?.longitude == b.origin?.longitude
            && a.destination?.latitude == b.destination?.latitude
            && a.destination?.longitude == b.destination?.longitude
    }
}

/// The from/to strip that replaces the normal bottom bar while planning.
struct RoutePanel: View {
    let plan: RoutePlan
    let hasLocation: Bool
    let onPickOrigin: () -> Void
    let onUseMyLocation: () -> Void
    let onPickDestination: () -> Void
    let onSwap: () -> Void
    let onClose: () -> Void

    var body: some View {
        VStack(spacing: 8) {
            HStack {
                Text("길찾기").font(.subheadline.weight(.semibold))
                Spacer()
                Button {
                    onClose()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("길찾기 닫기")
            }

            field(symbol: "circle.circle", tint: .green,
                  placeholder: "출발지", label: plan.originLabel, action: onPickOrigin)

            field(symbol: "mappin.circle.fill", tint: .red,
                  placeholder: "도착지", label: plan.destinationLabel, action: onPickDestination)

            HStack(spacing: 12) {
                if hasLocation {
                    Button {
                        onUseMyLocation()
                    } label: {
                        Label("내 위치에서", systemImage: "location.fill").font(.caption)
                    }
                }
                Spacer()
                Button {
                    onSwap()
                } label: {
                    Label("바꾸기", systemImage: "arrow.up.arrow.down").font(.caption)
                }
                .disabled(!plan.isComplete)
            }
        }
        .padding(14)
        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 16))
    }

    private func field(symbol: String, tint: Color, placeholder: String,
                       label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: symbol).foregroundStyle(tint)
                Text(label.isEmpty ? placeholder : label)
                    .foregroundStyle(label.isEmpty ? .secondary : .primary)
                    .lineLimit(1)
                Spacer()
                Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(.background.opacity(0.6), in: RoundedRectangle(cornerRadius: 10))
        }
        .buttonStyle(.plain)
    }
}

/// What the router came back with.
///
/// The comparison is the product. "610 m, max 6%" on its own is a number; next
/// to "420 m, 18% and twelve steps" it is a decision someone can make.
enum RouteChoice { case stroller, nav }

struct RouteResultCard: View {
    let result: RouteGraph.Result
    @Binding var choice: RouteChoice
    let onStartAR: () -> Void
    let onEdit: () -> Void
    let onClose: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            switch result {
            case .ready(let stroller, let nav):
                header
                if !stroller.isStrollerPassable {
                    Label("이 구간엔 유모차가 갈 수 있는 길이 없어요. 아래는 그나마 나은 길이에요.",
                          systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.red)
                }
                Button { choice = .stroller } label: {
                    routeRow(title: stroller.isStrollerPassable ? "유모차가 갈 수 있는 길" : "그나마 나은 길",
                             route: stroller,
                             tint: stroller.isStrollerPassable ? .blue : .red,
                             selected: choice == .stroller)
                }
                .buttonStyle(.plain)

                if let nav {
                    Divider()
                    Button { choice = .nav } label: {
                        routeRow(title: "일반 길찾기", route: nav, tint: .secondary,
                                 selected: choice == .nav,
                                 extra: extraTime(direct: nav, recommended: stroller))
                    }
                    .buttonStyle(.plain)
                    Text(choice == .stroller
                         ? "회색 점선이 일반 길찾기예요. 눌러서 비교해보세요."
                         : "이 길은 위험한 지점에 표시가 붙어요.")
                        .font(.caption2).foregroundStyle(.secondary)
                    arButton
                } else if stroller.isStrollerPassable {
                    Text("가장 짧은 길이 곧 유모차가 갈 수 있는 길이에요.")
                        .font(.caption).foregroundStyle(.secondary)
                    arButton
                }

            case .offNetwork:
                message("출발지나 도착지가 길 위가 아니에요. 가까운 길 위로 옮겨주세요.",
                        symbol: "mappin.slash")
            case .tooFar:
                message("여기서는 경로를 찾지 못했어요. 좀 더 가까운 목적지로 나눠서 가보세요.",
                        symbol: "arrow.triangle.branch")
            case .unavailable:
                message("경로 데이터를 불러오지 못했어요.", symbol: "exclamationmark.triangle")
            }
        }
        .padding(14)
        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 16))
    }

    private var arButton: some View {
        Button(action: onStartAR) {
            Label("카메라로 안내 받기", systemImage: "camera.viewfinder")
                .font(.subheadline.weight(.semibold))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 10)
        }
        .buttonStyle(.borderedProminent)
        .clipShape(RoundedRectangle(cornerRadius: 12))
    }

    private var header: some View {
        HStack {
            Text("경로").font(.subheadline.weight(.semibold))
            Spacer()
            // Editing is one tap away but out of the way: once a route is on
            // screen the two address fields are just height between the answer
            // and the map it's drawn on.
            Button(action: onEdit) {
                Label("바꾸기", systemImage: "pencil").font(.caption)
            }
            .buttonStyle(.plain)
            Button { onClose() } label: {
                Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("경로 지우기")
        }
    }

    private func message(_ text: String, symbol: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: symbol).foregroundStyle(.secondary)
            Text(text).font(.caption)
            Spacer(minLength: 8)
            Button { onClose() } label: {
                Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
        }
    }

    /// A row that is also the way you choose a route: selecting one is how the
    /// map switches which line is solid and where the warning pins land, so the
    /// two options can be compared by looking rather than by reading numbers.
    private func routeRow(title: String, route: RouteGraph.Route, tint: Color,
                          selected: Bool, extra: String? = nil) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Capsule().fill(selected ? tint : tint.opacity(0.3))
                .frame(width: 4)
                .frame(maxHeight: .infinity)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(title)
                        .font(selected ? .subheadline.weight(.semibold) : .subheadline)
                        .foregroundStyle(selected ? .primary : .secondary)
                    if selected {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.caption2).foregroundStyle(tint)
                    }
                    Text("\(Int(route.metres.rounded()))m · \(route.minutes)분")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Text(summary(route))
                    .font(.caption)
                    .foregroundStyle(route.isStrollerPassable ? Color.secondary : Color.red)
                    .opacity(selected ? 1 : 0.6)
                if let extra {
                    Text(extra).font(.caption2).foregroundStyle(.secondary)
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private func summary(_ route: RouteGraph.Route) -> String {
        var parts: [String] = []
        if route.maxGrade >= 25 {
            parts.append("⚠ 최대 \(route.maxGrade)% — 유모차로는 못 올라가요")
        } else if route.maxGrade >= 8 {
            parts.append("최대 \(route.maxGrade)% · 힘든 구간 \(Int(route.steepMetres.rounded()))m")
        } else {
            parts.append("최대 \(route.maxGrade)% · 급한 오르막 없음")
        }
        if route.blockagesCrossed > 0 {
            parts.append("제보된 막힌 곳 \(route.blockagesCrossed)곳을 지나요")
        }
        return parts.joined(separator: "\n")
    }

    private func extraTime(direct: RouteGraph.Route, recommended: RouteGraph.Route) -> String? {
        let diff = recommended.minutes - direct.minutes
        guard diff != 0 else { return nil }
        return diff > 0 ? "추천 경로는 \(diff)분 더 걸려요" : "추천 경로가 \(-diff)분 더 빨라요"
    }
}

/// A small flag on the map saying what is wrong at this spot. Sits on whichever
/// route is currently selected, so switching routes visibly moves the warnings.
struct HazardBadge: View {
    let text: String
    let tint: Color

    var body: some View {
        Text(text)
            .font(.caption2.weight(.bold))
            .foregroundStyle(.white)
            .padding(.horizontal, 7)
            .padding(.vertical, 4)
            .background(tint, in: Capsule())
            .overlay(Capsule().strokeBorder(.white, lineWidth: 1.5))
            .shadow(radius: 2)
    }
}
