import SwiftUI

/// What the map is currently showing.
///
/// The legend had grown to ten rows, which is a legend nobody reads. The fix is
/// not a smaller legend but a smaller map: default to the things that actually
/// stop you — a reported blockage and a road too steep to push up — and let
/// everything else be switched on when it's wanted.
///
/// Persisted, because this is a preference about how someone reads a map, not a
/// state of the current screen.
struct MapLayers: Equatable {

    /// Reported blockages and the detours around them.
    var blockages = true
    /// 25%+ roads. Not "hard", not "steep" — you are not getting up it.
    var impassableRoads = true
    /// 8–25%. Pushable if you're willing, which is why it's off by default:
    /// on a hillside it covers everything and buries the rest.
    var hardRoads = false
    /// Segments people have walked and tagged.
    var walkedSegments = false
    /// Subway entrances with no report yet.
    var uncheckedExits = false

    static let defaults = MapLayers()

    /// Anything switched on beyond the two "you can't get through" layers.
    var showsOptional: Bool { hardRoads || walkedSegments || uncheckedExits }

    // Stored as one string so a new layer can be added without a migration.
    // Unknown names are ignored, missing ones fall back to the default.
    init() {}

    init(storage: String) {
        guard !storage.isEmpty else { return }
        let on = Set(storage.split(separator: ",").map(String.init))
        blockages = on.contains("blockages")
        impassableRoads = on.contains("impassable")
        hardRoads = on.contains("hard")
        walkedSegments = on.contains("segments")
        uncheckedExits = on.contains("exits")
    }

    var storage: String {
        var on: [String] = []
        if blockages { on.append("blockages") }
        if impassableRoads { on.append("impassable") }
        if hardRoads { on.append("hard") }
        if walkedSegments { on.append("segments") }
        if uncheckedExits { on.append("exits") }
        // Never empty: an empty string means "never chosen" and would silently
        // restore the defaults on next launch.
        return on.isEmpty ? "none" : on.joined(separator: ",")
    }
}

/// The filter itself. Deliberately a short list with the two defaults at the
/// top, so the common case is reading two lines and closing it.
struct MapLayerSheet: View {

    @Binding var layers: MapLayers
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    row("막힌 곳", "제보된 계단·턱과 돌아가는 길",
                        systemImage: "xmark.octagon.fill", tint: .red,
                        isOn: $layers.blockages)
                    row("못 가는 길 (25%+)", "유모차로는 올라갈 수 없는 경사",
                        systemImage: "arrow.up.forward", tint: Color(red: 0.55, green: 0.07, blue: 0.18),
                        isOn: $layers.impassableRoads)
                } header: {
                    Text("지나갈 수 없는 곳")
                } footer: {
                    Text("표시가 없다고 갈 수 있다는 뜻은 아니에요. 아직 아무도 확인하지 않은 곳이 훨씬 많습니다.")
                }

                Section {
                    row("힘든 길 (8–25%)", "밀 수는 있지만 부담되는 경사",
                        systemImage: "arrow.up.right", tint: Color(red: 0.85, green: 0.62, blue: 0.16),
                        isOn: $layers.hardRoads)
                    row("사람들이 기록한 길", "걸으면서 남긴 구간과 태그",
                        systemImage: "figure.walk", tint: .green,
                        isOn: $layers.walkedSegments)
                    row("확인 안 된 지하철 출구", "아직 아무도 제보하지 않은 출구",
                        systemImage: "questionmark", tint: .secondary,
                        isOn: $layers.uncheckedExits)
                } header: {
                    Text("더 보기")
                } footer: {
                    Text("경사진 동네에서는 이 항목들이 화면을 가득 채워서, 기본으로는 꺼둡니다.")
                }
            }
            .navigationTitle("지도에 표시할 것")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("완료") { dismiss() }
                }
                ToolbarItem(placement: .cancellationAction) {
                    Button("기본값") { layers = .defaults }
                        .disabled(layers == .defaults)
                }
            }
        }
    }

    private func row(_ title: String, _ subtitle: String,
                     systemImage: String, tint: Color,
                     isOn: Binding<Bool>) -> some View {
        Toggle(isOn: isOn) {
            HStack(spacing: 10) {
                Image(systemName: systemImage)
                    .font(.footnote)
                    .foregroundStyle(tint)
                    .frame(width: 22)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title)
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }
}
