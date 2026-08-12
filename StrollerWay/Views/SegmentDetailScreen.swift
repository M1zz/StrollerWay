import SwiftUI
import SwiftData
import MapKit
import UIKit

/// Where the community loop closes: read someone else's segment, say whether it
/// helped, propose a concrete fix, or publish a corrected version yourself.
struct SegmentDetailScreen: View {
    let segment: LocalSegment

    @Environment(\.dismiss) private var dismiss
    @Environment(SyncCoordinator.self) private var sync
    @Query private var allFeedback: [LocalFeedback]

    @State private var showImprovement = false
    @State private var showEditor = false
    @State private var showReport = false
    @State private var thanked = false

    private var feedback: [LocalFeedback] {
        allFeedback
            .filter { $0.segmentRecordName == segment.recordName }
            .sorted { $0.createdAt > $1.createdAt }
    }

    private var openProposals: [LocalFeedback] {
        feedback.filter { $0.kind == .needsWork && $0.appliedInVersionRecordName == nil }
    }

    var body: some View {
        NavigationStack {
            List {
                summarySection
                feedbackButtonsSection
                if !openProposals.isEmpty { proposalsSection }
                if !feedback.isEmpty { historySection }
                contributeSection
            }
            .navigationTitle("이 구간")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("닫기") { dismiss() } }
                ToolbarItem(placement: .topBarLeading) {
                    Menu {
                        Button("신고하기", systemImage: "flag") { showReport = true }
                        if !segment.isMine {
                            Button("이 사용자 글 숨기기", systemImage: "eye.slash", role: .destructive) {
                                sync.block(authorID: segment.authorID)
                                dismiss()
                            }
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                }
            }
            .sheet(isPresented: $showImprovement) {
                ImprovementSheet(segment: segment) { suggestion, passability, barriers in
                    sync.addFeedback(to: segment, kind: .needsWork,
                                     suggestion: suggestion,
                                     proposedPassability: passability,
                                     proposedBarriers: barriers)
                }
            }
            .sheet(isPresented: $showEditor) {
                EditSheet(segment: segment) { passability, barriers, note in
                    sync.publishEdit(on: segment, passability: passability,
                                     barriers: barriers, note: note)
                    dismiss()
                }
            }
            .confirmationDialog("신고 사유", isPresented: $showReport, titleVisibility: .visible) {
                ForEach(["사실과 다른 정보", "욕설·비방", "광고·스팸", "개인정보 노출"], id: \.self) { reason in
                    Button(reason) {
                        sync.report(recordName: segment.recordName, reason: reason)
                    }
                }
                Button("취소", role: .cancel) {}
            } message: {
                Text("접수된 내용은 24시간 안에 확인하고 조치합니다.")
            }
        }
    }

    // MARK: - Sections

    private var summarySection: some View {
        Section {
            Map(interactionModes: []) {
                MapPolyline(coordinates: segment.coords.map(\.coordinate))
                    .stroke(color, style: StrokeStyle(lineWidth: 6, lineCap: .round))
            }
            .frame(height: 150)
            .listRowInsets(EdgeInsets())

            LabeledContent("상태") {
                Text(segment.passability.label).foregroundStyle(color).fontWeight(.semibold)
            }
            LabeledContent("길이", value: String(format: "%.0f m", segment.lengthMeters))
            if let grade = segment.maxGradePercent {
                LabeledContent("최대 경사", value: String(format: "%.1f%%", grade))
            }

            if !segment.barriers.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text("확인된 것").font(.caption).foregroundStyle(.secondary)
                    FlowLayout(spacing: 8) {
                        ForEach(segment.barriers) { barrier in
                            Label(barrier.label, systemImage: barrier.symbol)
                                .font(.caption)
                                .padding(.horizontal, 10).padding(.vertical, 6)
                                .background(.quaternary, in: Capsule())
                        }
                    }
                }
                .padding(.vertical, 4)
            }

            if !segment.note.isEmpty {
                Text(segment.note).font(.callout)
            }

            HStack(spacing: 4) {
                Image(systemName: segment.isCorroborated ? "checkmark.seal.fill" : "clock")
                    .foregroundStyle(segment.isCorroborated ? .green : .secondary)
                Text(segment.isCorroborated
                     ? "\(segment.helpfulCount)명이 확인했어요"
                     : "아직 확인이 더 필요해요")
                Spacer()
                Text("v\(segment.version) · \(segment.createdAt.formatted(.relative(presentation: .named)))")
                    .foregroundStyle(.secondary)
            }
            .font(.caption)
        }
    }

    private var feedbackButtonsSection: some View {
        Section {
            HStack(spacing: 12) {
                Button {
                    sync.addFeedback(to: segment, kind: .helpful)
                    thanked = true
                    UINotificationFeedbackGenerator().notificationOccurred(.success)
                } label: {
                    Label(thanked ? "고마워요!" : "도움이 됐어요", systemImage: "hand.thumbsup")
                        .frame(maxWidth: .infinity).padding(.vertical, 8)
                }
                .buttonStyle(.bordered)
                .disabled(thanked)

                Button {
                    showImprovement = true
                } label: {
                    Label("개선이 필요해요", systemImage: "pencil.and.scribble")
                        .frame(maxWidth: .infinity).padding(.vertical, 8)
                }
                .buttonStyle(.bordered)
            }
            .listRowInsets(EdgeInsets(top: 8, leading: 12, bottom: 8, trailing: 12))
        } footer: {
            Text("직접 걷지 않았어도 괜찮아요. 짧은 의견 하나가 다음 사람에게 도움이 됩니다.")
        }
    }

    private var proposalsSection: some View {
        Section("들어온 개선 제안 \(openProposals.count)건") {
            ForEach(openProposals) { proposal in
                VStack(alignment: .leading, spacing: 8) {
                    if !proposal.suggestion.isEmpty {
                        Text(proposal.suggestion).font(.callout)
                    }
                    if proposal.hasPatch {
                        HStack(spacing: 6) {
                            if let p = proposal.proposedPassability {
                                Text("→ \(p.label)").font(.caption.weight(.semibold))
                            }
                            ForEach(proposal.proposedBarriers) { barrier in
                                Text(barrier.label).font(.caption2)
                                    .padding(.horizontal, 8).padding(.vertical, 4)
                                    .background(.quaternary, in: Capsule())
                            }
                        }
                    }
                    Text(proposal.createdAt.formatted(.relative(presentation: .named)))
                        .font(.caption2).foregroundStyle(.secondary)

                    // Anyone can apply a proposal — not just the original author.
                    // The map belongs to whoever is walking it today.
                    if proposal.hasPatch {
                        Button("이 제안대로 반영하기") {
                            sync.publishEdit(
                                on: segment,
                                passability: proposal.proposedPassability ?? segment.passability,
                                barriers: proposal.proposedBarriers.isEmpty ? segment.barriers : proposal.proposedBarriers,
                                note: segment.note,
                                resolving: proposal
                            )
                            dismiss()
                        }
                        .font(.caption.weight(.semibold))
                        .buttonStyle(.borderless)
                    }
                }
                .padding(.vertical, 4)
            }
        }
    }

    private var historySection: some View {
        Section("모두의 기록") {
            ForEach(feedback.prefix(10)) { item in
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: item.kind == .helpful ? "hand.thumbsup.fill" : "pencil.and.scribble")
                        .foregroundStyle(item.kind == .helpful ? .green : .orange)
                        .font(.caption)
                        .padding(.top, 2)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.kind.label).font(.caption.weight(.medium))
                        if !item.suggestion.isEmpty {
                            Text(item.suggestion).font(.caption).foregroundStyle(.secondary)
                        }
                        if item.appliedInVersionRecordName != nil {
                            Label("반영됨", systemImage: "checkmark.circle.fill")
                                .font(.caption2).foregroundStyle(.green)
                        }
                    }
                }
            }
        }
    }

    private var contributeSection: some View {
        Section {
            Button {
                showEditor = true
            } label: {
                Label("내가 직접 고치기", systemImage: "square.and.pencil")
            }
        } footer: {
            Text("고쳐도 이전 기록은 사라지지 않아요. 새 버전으로 쌓이고, 언제든 되돌릴 수 있습니다.")
        }
    }

    private var color: Color {
        switch segment.passability {
        case .easy: .green
        case .caution: .orange
        case .blocked: .red
        }
    }
}

// MARK: - Improvement proposal

struct ImprovementSheet: View {
    let segment: LocalSegment
    let onSubmit: (String, Passability?, [Barrier]) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var includePatch = false
    @State private var passability: Passability = .caution
    @State private var barriers: Set<Barrier> = []

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("무엇이 달라졌거나 빠졌나요?", text: $text, axis: .vertical)
                        .lineLimit(3...8)
                } footer: {
                    Text("예: 지난주에 경사로가 새로 생겼어요 / 공사 중이라 지금은 못 지나가요")
                }

                Section {
                    Toggle("구체적인 수정안도 함께 보내기", isOn: $includePatch)
                    if includePatch {
                        Picker("바뀐 상태", selection: $passability) {
                            ForEach(Passability.allCases, id: \.self) { Text($0.label).tag($0) }
                        }
                        .pickerStyle(.segmented)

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
                } footer: {
                    if includePatch {
                        Text("수정안을 함께 보내면, 누구든 한 번의 탭으로 지도에 반영할 수 있어요.")
                    }
                }
            }
            .navigationTitle("개선 제안")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("취소") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("보내기") {
                        onSubmit(text.trimmingCharacters(in: .whitespacesAndNewlines),
                                 includePatch ? passability : nil,
                                 includePatch ? Array(barriers) : [])
                        dismiss()
                    }
                    .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !includePatch)
                }
            }
            .onAppear {
                passability = segment.passability
                barriers = Set(segment.barriers)
            }
        }
    }
}

// MARK: - Direct edit

struct EditSheet: View {
    let segment: LocalSegment
    let onSave: (Passability, [Barrier], String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var passability: Passability = .easy
    @State private var barriers: Set<Barrier> = []
    @State private var note = ""

    var body: some View {
        NavigationStack {
            Form {
                Section("유모차로 지나가기에는") {
                    Picker("", selection: $passability) {
                        ForEach(Passability.allCases, id: \.self) { Text($0.label).tag($0) }
                    }
                    .pickerStyle(.segmented)
                }
                Section("무엇이 있나요") {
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
                Section("한마디") {
                    TextField("메모", text: $note, axis: .vertical).lineLimit(2...5)
                }
            }
            .navigationTitle("v\(segment.version + 1) 로 고치기")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("취소") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("반영") {
                        onSave(passability, Array(barriers),
                               note.trimmingCharacters(in: .whitespacesAndNewlines))
                        dismiss()
                    }
                }
            }
            .onAppear {
                passability = segment.passability
                barriers = Set(segment.barriers)
                note = segment.note
            }
        }
    }
}

// MARK: - Small layout helper

struct FlowLayout: Layout {
    var spacing: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? .infinity
        var x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0
        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if x + size.width > width, x > 0 {
                x = 0; y += rowHeight + spacing; rowHeight = 0
            }
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
        return CGSize(width: width, height: y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize,
                       subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, rowHeight: CGFloat = 0
        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if x + size.width > bounds.maxX, x > bounds.minX {
                x = bounds.minX; y += rowHeight + spacing; rowHeight = 0
            }
            view.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}
