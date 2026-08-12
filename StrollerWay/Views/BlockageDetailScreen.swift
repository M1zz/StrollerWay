import SwiftUI
import MapKit
import CoreLocation

/// One reported blockage: what's in the way, how to get around it, and whether
/// anyone has checked lately.
struct BlockageDetailScreen: View {

    let blockage: LocalBlockage

    @Environment(SyncCoordinator.self) private var sync
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL

    @State private var showReportSheet = false
    @State private var reportReason = ""

    var body: some View {
        NavigationStack {
            List {
                statusSection
                whatSection
                if !blockage.photoPaths.isEmpty { photoSection }
                if blockage.detourCoordinate != nil { detourSection }
                if !blockage.note.isEmpty { noteSection }
                confirmSection
                moderationSection
            }
            .navigationTitle(blockage.placeName.isEmpty ? "막힌 곳" : blockage.placeName)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("닫기") { dismiss() }
                }
            }
            .alert("신고 사유", isPresented: $showReportSheet) {
                TextField("무엇이 문제인가요", text: $reportReason)
                Button("보내기") {
                    sync.report(recordName: blockage.recordName, reason: reportReason)
                    reportReason = ""
                }
                Button("취소", role: .cancel) { reportReason = "" }
            }
        }
    }

    // MARK: - Sections

    /// Reads top-to-bottom as a verdict, because that is what someone standing at
    /// a junction with a pram needs first.
    @ViewBuilder
    private var statusSection: some View {
        Section {
            HStack(spacing: 12) {
                Image(systemName: blockage.looksResolved ? "checkmark.circle.fill" : "xmark.octagon.fill")
                    .font(.title)
                    .foregroundStyle(blockage.looksResolved ? .green : .red)
                VStack(alignment: .leading, spacing: 2) {
                    Text(blockage.looksResolved ? "지금은 지나갈 수 있대요" : "유모차로 못 지나가요")
                        .font(.headline)
                    Text(blockage.headline)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.vertical, 4)

            if blockage.isStale && !blockage.looksResolved {
                Label("확인된 지 6개월이 넘었어요. 그 사이 경사로가 생겼을 수도 있어요.",
                      systemImage: "clock.arrow.circlepath")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if !blockage.isCorroborated {
                Label("아직 한 사람만 제보한 곳이에요.", systemImage: "person")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var whatSection: some View {
        Section("무엇이 막고 있나요") {
            ForEach(blockage.barriers) { barrier in
                Label(barrier.label, systemImage: barrier.symbol)
            }
            if let stepCount = blockage.stepCount {
                LabeledContent("계단 수", value: "\(stepCount)칸")
            }
        }
    }

    @ViewBuilder
    private var detourSection: some View {
        Section {
            if let minutes = blockage.detourMinutes {
                LabeledContent("돌아가면", value: "약 \(minutes)분 더")
            }
            if !blockage.detourNote.isEmpty {
                Text(blockage.detourNote)
            }
            Button {
                openDetourInMaps()
            } label: {
                Label("지도 앱에서 우회 지점 열기", systemImage: "map")
            }
        } header: {
            Text("돌아가는 길")
        } footer: {
            Text("제보자가 찍어준 지점이에요. 실제 경로는 지도 앱에서 확인해주세요.")
        }
    }

    private var photoSection: some View {
        Section("사진") {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(blockage.photoPaths, id: \.self) { path in
                        if let image = PhotoStore.load(path) {
                            Image(uiImage: image)
                                .resizable()
                                .scaledToFill()
                                .frame(width: 160, height: 120)
                                .clipShape(RoundedRectangle(cornerRadius: 10))
                        }
                    }
                }
                .padding(.vertical, 4)
            }
            .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 4, trailing: 16))
        }
    }

    private var noteSection: some View {
        Section("제보자 한마디") {
            Text(blockage.note)
        }
    }

    /// The only question worth asking a passer-by, and the reason the data stays
    /// alive: a blockage is cheap to report once and expensive to keep true.
    private var confirmSection: some View {
        Section {
            ForEach(BlockageVoteKind.allCases, id: \.self) { kind in
                Button {
                    sync.vote(on: blockage, kind: kind)
                    dismiss()
                } label: {
                    Label(kind.label, systemImage: kind.symbol)
                }
            }
        } header: {
            Text("지금 가보셨나요")
        } footer: {
            Text("아직 그대로 \(blockage.stillThereCount) · 지나갈 수 있음 \(blockage.resolvedCount)")
        }
    }

    private var moderationSection: some View {
        Section {
            Button(role: .destructive) {
                showReportSheet = true
            } label: {
                Label("이 제보 신고하기", systemImage: "exclamationmark.bubble")
            }
            if !blockage.isMine && !blockage.authorID.isEmpty {
                Button(role: .destructive) {
                    sync.block(authorID: blockage.authorID)
                    dismiss()
                } label: {
                    Label("이 사용자 차단하기", systemImage: "person.slash")
                }
            }
        } footer: {
            Text(blockage.createdAt.formatted(date: .abbreviated, time: .omitted) + "에 제보됨")
        }
    }

    // MARK: - Helpers

    private func openDetourInMaps() {
        guard let detour = blockage.detourCoordinate else { return }
        let item = MKMapItem(placemark: MKPlacemark(coordinate: detour))
        item.name = blockage.placeName.isEmpty ? "우회 지점" : "\(blockage.placeName) 우회"
        item.openInMaps(launchOptions: [MKLaunchOptionsDirectionsModeKey: MKLaunchOptionsDirectionsModeWalking])
    }
}
