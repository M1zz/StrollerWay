import SwiftUI
import CoreLocation
import PhotosUI
import UIKit

/// Everything a blockage report needs, held outside the sheet.
///
/// The draft lives in `MapScreen` rather than in this view's `@State` because
/// picking the detour means dismissing the sheet and going back to the map. If
/// the sheet owned the answers, walking out to the map to point at the lift
/// would throw away everything typed so far.
struct BlockageDraft {
    var coordinate: CLLocationCoordinate2D
    var placeName: String = ""
    var barriers: Set<Barrier> = [.steps]
    var stepCountText: String = ""
    var note: String = ""
    var detour: CLLocationCoordinate2D?
    var detourMinutesText: String = ""
    var detourNote: String = ""
    var photoPaths: [String] = []

    var stepCount: Int? { Int(stepCountText.trimmingCharacters(in: .whitespaces)) }
    var detourMinutes: Int? { Int(detourMinutesText.trimmingCharacters(in: .whitespaces)) }
}

/// Reporting a spot you can't get through. Aimed at thirty seconds, one-handed,
/// standing in front of the thing — so nothing below the barrier list is required.
struct BlockageReportSheet: View {

    @Binding var draft: BlockageDraft
    /// Hands control back to the map to point at the way around.
    let onPickDetour: () -> Void
    let onSave: () -> Void

    @Environment(\.dismiss) private var dismiss

    /// The ones that actually stop a stroller dead. The full list is behind a
    /// disclosure so the common case is three taps, not a scroll through eleven.
    private static let common: [Barrier] = [.steps, .stairsOverpass, .curbNoRamp, .elevatorOnly]
    private var rest: [Barrier] { Barrier.allCases.filter { !Self.common.contains($0) } }

    @State private var showAllBarriers = false
    @State private var pickerItems: [PhotosPickerItem] = []
    @State private var showCamera = false

    /// The nearest numbered entrance and how far off it is. Not watched — the
    /// location can't change while the form is up.
    private var anchor: (exit: StationExits.Exit, distance: CLLocationDistance)? {
        StationExits.shared.nearest(to: draft.coordinate)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    ForEach(Self.common) { barrier in
                        toggle(barrier)
                    }
                    DisclosureGroup("다른 것도 있어요", isExpanded: $showAllBarriers) {
                        ForEach(rest) { barrier in
                            toggle(barrier)
                        }
                    }
                } header: {
                    Text("무엇이 막고 있나요")
                }

                if draft.barriers.contains(.steps) || draft.barriers.contains(.stairsOverpass) {
                    Section {
                        TextField("예: 12", text: $draft.stepCountText)
                            .keyboardType(.numberPad)
                    } header: {
                        Text("몇 칸인가요 (선택)")
                    } footer: {
                        Text("세어서 적어주시면 다음 사람이 확인할 수 있어요. \"계단 많음\"은 확인할 수가 없어요.")
                    }
                }

                Section {
                    // Offered, never applied silently. Snapping to the wrong exit
                    // sends the next person to the far side of a six-lane road,
                    // and only the person standing there can tell.
                    if let anchor, draft.placeName != anchor.exit.label {
                        Button {
                            draft.placeName = anchor.exit.label
                        } label: {
                            HStack {
                                Label(anchor.exit.label, systemImage: "tram.fill")
                                Spacer()
                                // The distance is the point: only the person
                                // standing there knows if 90 m means "that one".
                                Text("\(Int(anchor.distance.rounded()))m")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    TextField("예: 삼성역 5번 출구", text: $draft.placeName)
                        .textInputAutocapitalization(.never)
                } header: {
                    Text("여기가 어디인가요 (선택)")
                } footer: {
                    Text(anchor == nil
                         ? "출구 번호처럼 남들이 찾을 수 있는 이름이면 가장 좋아요."
                         : "가까운 지하철 출입구예요. 같은 이름으로 모이면 제보가 흩어지지 않아요.")
                }

                photoSection

                detourSection

                Section {
                    TextField("예: 유모차를 들고 내려가는 사람들이 많아요",
                              text: $draft.note, axis: .vertical)
                        .lineLimit(2...5)
                } header: {
                    Text("한마디 (선택)")
                } footer: {
                    Text("개인정보나 다른 사람을 특정할 수 있는 내용은 적지 말아주세요.")
                }
            }
            .navigationTitle("여기 막혀요")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("취소") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("올리기") {
                        draft.note = draft.note.trimmingCharacters(in: .whitespacesAndNewlines)
                        draft.placeName = draft.placeName.trimmingCharacters(in: .whitespacesAndNewlines)
                        onSave()
                        dismiss()
                    }
                    .disabled(draft.barriers.isEmpty)
                }
            }
        }
    }

    /// A photo settles in one glance what a paragraph argues about: whether there
    /// is a ramp, how many steps, whether the lift is signposted. It is also what
    /// lets someone confirm a report without going there.
    @ViewBuilder
    private var photoSection: some View {
        Section {
            if !draft.photoPaths.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(draft.photoPaths, id: \.self) { path in
                            thumbnail(path)
                        }
                    }
                    .padding(.vertical, 4)
                }
                .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 4, trailing: 16))
            }

            if UIImagePickerController.isSourceTypeAvailable(.camera) {
                Button {
                    showCamera = true
                } label: {
                    Label("사진 찍기", systemImage: "camera")
                }
            }

            PhotosPicker(selection: $pickerItems, maxSelectionCount: 3, matching: .images) {
                Label("앨범에서 고르기", systemImage: "photo.on.rectangle")
            }
        } header: {
            Text("사진 (선택)")
        } footer: {
            Text("사람 얼굴이나 차량 번호판이 크게 나오지 않게 찍어주세요.")
        }
        .onChange(of: pickerItems) { _, items in
            guard !items.isEmpty else { return }
            Task { await adopt(items) }
        }
        .fullScreenCover(isPresented: $showCamera) {
            CameraPicker { image in
                if let path = PhotoStore.save(image) { draft.photoPaths.append(path) }
            }
            .ignoresSafeArea()
        }
    }

    private func thumbnail(_ path: String) -> some View {
        ZStack(alignment: .topTrailing) {
            if let image = PhotoStore.load(path) {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
                    .frame(width: 84, height: 84)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
            }
            Button {
                draft.photoPaths.removeAll { $0 == path }
                PhotoStore.delete(path)
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.footnote)
                    .foregroundStyle(.white, .black.opacity(0.55))
            }
            .buttonStyle(.plain)
            .padding(3)
        }
    }

    /// Decoding happens off the main actor; only the finished path comes back.
    private func adopt(_ items: [PhotosPickerItem]) async {
        var paths: [String] = []
        for item in items {
            guard let data = try? await item.loadTransferable(type: Data.self),
                  let image = UIImage(data: data),
                  let path = PhotoStore.save(image)
            else { continue }
            paths.append(path)
        }
        draft.photoPaths.append(contentsOf: paths)
        pickerItems = []
    }

    /// The detour is the part that turns a complaint into directions, so it gets
    /// its own section and an explicit nudge rather than being buried in the note.
    @ViewBuilder
    private var detourSection: some View {
        Section {
            Button {
                onPickDetour()
            } label: {
                Label(draft.detour == nil ? "지도에서 우회 지점 찍기" : "우회 지점 다시 찍기",
                      systemImage: "arrow.triangle.turn.up.right.diamond")
            }

            if draft.detour != nil {
                TextField("몇 분쯤 더 걸리나요 (선택)", text: $draft.detourMinutesText)
                    .keyboardType(.numberPad)
                TextField("예: 3번 출구 엘리베이터로 올라가서 횡단보도",
                          text: $draft.detourNote, axis: .vertical)
                    .lineLimit(1...4)
                Button(role: .destructive) {
                    draft.detour = nil
                    draft.detourMinutesText = ""
                    draft.detourNote = ""
                } label: {
                    Label("우회 지점 지우기", systemImage: "trash")
                }
            }
        } header: {
            Text("돌아가는 길")
        } footer: {
            Text(draft.detour == nil
                 ? "여기가 제일 중요해요. \"막혀 있다\"만으로는 돌아설 뿐이지만, 어디로 돌아가면 되는지 알면 갈 수 있어요. 모르시면 비워두셔도 됩니다."
                 : "지도에 점선으로 이어져 표시돼요.")
        }
    }

    private func toggle(_ barrier: Barrier) -> some View {
        Toggle(isOn: Binding(
            get: { draft.barriers.contains(barrier) },
            set: { isOn in
                if isOn {
                    draft.barriers.insert(barrier)
                } else {
                    draft.barriers.remove(barrier)
                }
            }
        )) {
            Label(barrier.label, systemImage: barrier.symbol)
        }
    }
}
