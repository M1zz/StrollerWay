import SwiftUI
import MapKit
import UIKit
import CoreLocation

/// The core loop: push the stroller, tap what's in the way, tag it at the end.
///
/// Design rule for this screen — one hand, glanceable, no typing required.
/// The other hand is on the stroller.
struct RecordingScreen: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(SyncCoordinator.self) private var sync

    @State private var recorder = WalkRecorder()
    @State private var camera: MapCameraPosition = .userLocation(fallback: .automatic)
    @State private var showTagging = false
    @State private var result: (coords: [Coord], length: CLLocationDistance, maxGrade: Double?, pins: [(Barrier, Coord)])?
    @State private var tooShort = false
    @State private var showPermissionAlert = false

    private let quickPins: [Barrier] = [.steps, .curbNoRamp, .narrow, .parkedObstacle, .brokenSurface, .steepSlope]

    var body: some View {
        NavigationStack {
            ZStack(alignment: .bottom) {
                Map(position: $camera) {
                    UserAnnotation()
                    MapPolyline(coordinates: recorder.coords.map(\.coordinate))
                        .stroke(.blue, style: StrokeStyle(lineWidth: 6, lineCap: .round, lineJoin: .round))
                    ForEach(Array(recorder.pins.enumerated()), id: \.offset) { _, pin in
                        Annotation(pin.barrier.label, coordinate: pin.coord.coordinate) {
                            Image(systemName: pin.barrier.symbol)
                                .font(.caption.bold())
                                .padding(7)
                                .background(.orange, in: Circle())
                                .foregroundStyle(.white)
                        }
                    }
                }
                .ignoresSafeArea(edges: .top)

                controls
            }
            .navigationTitle(statusTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("닫기") { recorder.cancel(); dismiss() }
                }
            }
            .sheet(isPresented: $showTagging) {
                if let result {
                    TaggingSheet(
                        coords: result.coords,
                        lengthMeters: result.length,
                        maxGrade: result.maxGrade,
                        prefilledBarriers: Array(Set(result.pins.map(\.0)))
                    ) { passability, barriers, note in
                        _ = sync.createSegment(coords: result.coords,
                                               passability: passability,
                                               barriers: barriers,
                                               note: note,
                                               photoPaths: [],
                                               maxGrade: result.maxGrade)
                        dismiss()
                    }
                }
            }
            .alert("조금만 더 걸어주세요", isPresented: $tooShort) {
                Button("계속 기록") { recorder.start() }
                Button("그만두기", role: .cancel) { recorder.cancel(); dismiss() }
            } message: {
                Text("20m 이상 걸어야 한 구간으로 저장할 수 있어요.")
            }
            .onChange(of: recorder.authorizationDenied) { _, denied in
                showPermissionAlert = denied
            }
            .alert("위치 권한이 필요해요", isPresented: $showPermissionAlert) {
                Button("설정 열기") {
                    if let url = URL(string: UIApplication.openSettingsURLString) {
                        UIApplication.shared.open(url)
                    }
                }
                Button("닫기", role: .cancel) { dismiss() }
            } message: {
                Text("걸으면서 길을 기록하려면 위치 접근을 허용해주세요.")
            }
        }
    }

    private var statusTitle: String {
        switch recorder.state {
        case .idle:      return "기록 준비"
        case .recording: return String(format: "%.0f m 기록 중", recorder.distance)
        case .paused:    return String(format: "일시정지 · %.0f m", recorder.distance)
        }
    }

    private var controls: some View {
        VStack(spacing: 14) {
            if recorder.state == .recording {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 10) {
                        ForEach(quickPins) { barrier in
                            Button {
                                recorder.pin(barrier)
                                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                            } label: {
                                Label(barrier.label, systemImage: barrier.symbol)
                                    .font(.footnote.weight(.medium))
                                    .padding(.horizontal, 14).padding(.vertical, 10)
                                    .background(.thinMaterial, in: Capsule())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal)
                }

                if recorder.currentAccuracy > 20 {
                    Label("GPS 신호가 약해요. 건물 사이를 벗어나면 정확해져요.",
                          systemImage: "antenna.radiowaves.left.and.right.slash")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            HStack(spacing: 12) {
                switch recorder.state {
                case .idle:
                    Button { recorder.start() } label: {
                        Label("기록 시작", systemImage: "record.circle")
                            .frame(maxWidth: .infinity).padding(.vertical, 14)
                    }
                    .buttonStyle(.borderedProminent)

                case .recording:
                    Button { recorder.pause() } label: {
                        Label("잠시 멈춤", systemImage: "pause.fill")
                            .frame(maxWidth: .infinity).padding(.vertical, 14)
                    }
                    .buttonStyle(.bordered)
                    Button { finish() } label: {
                        Label("완료", systemImage: "checkmark")
                            .frame(maxWidth: .infinity).padding(.vertical, 14)
                    }
                    .buttonStyle(.borderedProminent)

                case .paused:
                    Button { recorder.start() } label: {
                        Label("이어서", systemImage: "play.fill")
                            .frame(maxWidth: .infinity).padding(.vertical, 14)
                    }
                    .buttonStyle(.bordered)
                    Button { finish() } label: {
                        Label("완료", systemImage: "checkmark")
                            .frame(maxWidth: .infinity).padding(.vertical, 14)
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
            .padding(.horizontal)
        }
        .padding(.bottom, 10)
        .background(.regularMaterial)
    }

    private func finish() {
        if let outcome = recorder.finish() {
            result = outcome
            showTagging = true
        } else {
            tooShort = true
        }
    }
}

/// Tagging is deliberately factual first ("what did you see") and only then a
/// verdict ("how was it"), because the facts survive re-checking and verdicts don't.
struct TaggingSheet: View {
    let coords: [Coord]
    let lengthMeters: CLLocationDistance
    let maxGrade: Double?
    let prefilledBarriers: [Barrier]
    let onSave: (Passability, [Barrier], String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var passability: Passability = .easy
    @State private var barriers: Set<Barrier> = []
    @State private var note = ""

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent("길이", value: String(format: "%.0f m", lengthMeters))
                    if let maxGrade {
                        LabeledContent("최대 경사") {
                            HStack(spacing: 6) {
                                Text(String(format: "%.1f%%", maxGrade))
                                if GeoUtils.gradeIsSteep(maxGrade) {
                                    Image(systemName: "exclamationmark.triangle.fill")
                                        .foregroundStyle(.orange)
                                }
                            }
                        }
                    }
                } header: {
                    Text("측정값")
                } footer: {
                    if maxGrade != nil {
                        Text("기압계로 측정한 값이에요. 8%가 넘으면 유모차를 밀기 버거운 경사입니다.")
                    }
                }

                Section("무엇이 있었나요") {
                    ForEach(Barrier.allCases) { barrier in
                        Toggle(isOn: Binding(
                            get: { barriers.contains(barrier) },
                            set: { isOn in
                                if isOn {
                                    barriers.insert(barrier)
                                } else {
                                    barriers.remove(barrier)
                                }
                            }
                        )) {
                            Label(barrier.label, systemImage: barrier.symbol)
                        }
                    }
                }

                Section("유모차로 지나가기에는") {
                    Picker("", selection: $passability) {
                        ForEach(Passability.allCases, id: \.self) { Text($0.label).tag($0) }
                    }
                    .pickerStyle(.segmented)
                }

                Section {
                    TextField("예: 낮에는 배달 오토바이가 많아요", text: $note, axis: .vertical)
                        .lineLimit(2...5)
                } header: {
                    Text("한마디 (선택)")
                } footer: {
                    Text("개인정보나 다른 사람을 특정할 수 있는 내용은 적지 말아주세요.")
                }
            }
            .navigationTitle("이 구간 기록")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("취소") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("올리기") {
                        onSave(passability, Array(barriers), note.trimmingCharacters(in: .whitespacesAndNewlines))
                        dismiss()
                    }
                }
            }
            .onAppear {
                barriers = Set(prefilledBarriers)
                if let maxGrade, GeoUtils.gradeIsSteep(maxGrade) {
                    barriers.insert(.steepSlope)
                }
                passability = barriers.contains(.steps) ? .blocked
                            : barriers.isEmpty ? .easy : .caution
            }
        }
    }
}
