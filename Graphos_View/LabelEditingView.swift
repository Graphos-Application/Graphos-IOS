//
//  LabelEditingView.swift
//  Graphos_UI
//
//  Created by Potatostore on 7/3/26.
//

import SwiftUI
import Photos

// 라벨 칩이 가로 폭을 넘기면 자동으로 다음 줄로 내려가는 iOS 표준 FlowLayout
private struct TagFlowLayout: Layout {
    var spacing: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var currentX: CGFloat = 0
        var currentY: CGFloat = 0
        var rowHeight: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if currentX + size.width > maxWidth, currentX > 0 {
                currentX = 0
                currentY += rowHeight + spacing
                rowHeight = 0
            }
            currentX += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
        return CGSize(width: maxWidth.isFinite ? maxWidth : currentX, height: currentY + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var currentX = bounds.minX
        var currentY = bounds.minY
        var rowHeight: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if currentX + size.width > bounds.maxX, currentX > bounds.minX {
                currentX = bounds.minX
                currentY += rowHeight + spacing
                rowHeight = 0
            }
            subview.place(at: CGPoint(x: currentX, y: currentY), proposal: ProposedViewSize(size))
            currentX += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}

struct LabelEditingView: View {
    @EnvironmentObject var mainViewModel: MainViewModel
    @Environment(\.dismiss) private var dismiss

    var photoOverride: DisplayPhoto? = nil

    @State private var newLabelText: String = ""
    @State private var workingLabels: [String] = []
    @State private var cachedLibraryTags: [String] = []

    private static let dateFormatter: DateFormatter = {
        let df = DateFormatter()
        df.locale = Locale(identifier: "ko_KR")
        df.dateFormat = "yyyy년 M월 d일 a h:mm"
        return df
    }()

    private var targetPhoto: DisplayPhoto? {
        photoOverride ?? mainViewModel.editingPhoto
    }

    private func filteredQuickSuggestions() -> [String] {
        let existing = Set(workingLabels.map { $0.lowercased() })
        return cachedLibraryTags.filter { !existing.contains($0.lowercased()) }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 20) {
                    // 1. 편집 대상 이미지 프리뷰 (잘림 방지를 위해 .fit + 은은한 프레임)
                    VStack(spacing: 8) {
                        ZStack {
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .fill(Color(.secondarySystemBackground))

                            if let editingPhoto = targetPhoto {
                                PhotoThumbnailView(
                                    photo: editingPhoto.photo,
                                    targetSize: CGSize(width: 360, height: 220),
                                    contentMode: .fit
                                )
                            } else {
                                Image(systemName: "photo")
                                    .font(.largeTitle)
                                    .foregroundColor(.secondary)
                            }
                        }
                        .frame(height: 200)
                        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))

                        if let date = targetPhoto?.photo.asset.creationDate {
                            Text(Self.dateFormatter.string(from: date))
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }
                    .padding(.horizontal, 16)

                    // 2. 태그 추가 입력창 (쉼표로 여러 개 한 번에 추가 가능)
                    HStack(spacing: 8) {
                        HStack(spacing: 6) {
                            Image(systemName: "tag")
                                .font(.subheadline)
                                .foregroundColor(.secondary)

                            TextField("새 태그 입력 (쉼표로 여러 개 추가)", text: $newLabelText)
                                .submitLabel(.done)
                                .onSubmit(addLabel)

                            if !newLabelText.isEmpty {
                                Button {
                                    newLabelText = ""
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .font(.subheadline)
                                        .foregroundColor(.secondary)
                                }
                            }
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 10)
                        .background(
                            Color(.secondarySystemBackground),
                            in: RoundedRectangle(cornerRadius: 11, style: .continuous)
                        )

                        Button(action: addLabel) {
                            Image(systemName: "plus.circle.fill")
                                .font(.title2)
                                .foregroundColor(.accentColor)
                        }
                        .disabled(newLabelText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                    .padding(.horizontal, 16)

                    // 3. 등록된 태그 자동 줄바꿈 칩 그리드
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text("등록된 태그 (\(workingLabels.count))")
                                .font(.subheadline.weight(.semibold))
                                .foregroundColor(.secondary)

                            Spacer()

                            if !workingLabels.isEmpty {
                                Button("모두 지우기") {
                                    withAnimation(.easeInOut(duration: 0.2)) {
                                        workingLabels.removeAll()
                                    }
                                }
                                .font(.caption.weight(.medium))
                                .foregroundColor(.red)
                            }
                        }

                        if workingLabels.isEmpty {
                            Text("아직 등록된 태그가 없습니다. 위 입력창에서 직접 추가해 보세요.")
                                .font(.subheadline)
                                .foregroundColor(.secondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.vertical, 10)
                        } else {
                            TagFlowLayout(spacing: 8) {
                                ForEach(workingLabels, id: \.self) { label in
                                    HStack(spacing: 5) {
                                        Text(label)
                                            .font(.subheadline)
                                            .foregroundColor(.primary)

                                        Button {
                                            withAnimation(.easeInOut(duration: 0.18)) {
                                                workingLabels.removeAll { $0 == label }
                                            }
                                        } label: {
                                            Image(systemName: "xmark.circle.fill")
                                                .font(.caption)
                                                .foregroundColor(.secondary)
                                        }
                                    }
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 7)
                                    .background(Color(.tertiarySystemFill), in: Capsule())
                                }
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)

                    // 4. 보관함에서 자주 쓰인 태그 1탭 추가 (캐싱된 상위 태그 1회 필터링)
                    let suggestions = filteredQuickSuggestions()
                    if !suggestions.isEmpty {
                        VStack(alignment: .leading, spacing: 10) {
                            Text("보관함 자주 쓰는 태그")
                                .font(.subheadline.weight(.semibold))
                                .foregroundColor(.secondary)

                            TagFlowLayout(spacing: 8) {
                                ForEach(suggestions, id: \.self) { suggestion in
                                    Button {
                                        appendUniqueLabel(suggestion)
                                    } label: {
                                        HStack(spacing: 4) {
                                            Image(systemName: "plus")
                                                .font(.caption2.weight(.bold))
                                            Text(suggestion)
                                                .font(.subheadline)
                                        }
                                        .foregroundColor(.accentColor)
                                        .padding(.horizontal, 11)
                                        .padding(.vertical, 6)
                                        .background(Color.accentColor.opacity(0.1), in: Capsule())
                                    }
                                }
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 16)
                    }
                }
                .padding(.top, 12)
                .padding(.bottom, 24)
            }
            .scrollDismissesKeyboard(.interactively)
            .background(Color(.systemBackground))
            .navigationTitle("태그 편집")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("취소") {
                        closeEditor()
                    }
                }

                ToolbarItem(placement: .confirmationAction) {
                    Button("저장") {
                        addLabel()
                        let labelsToSave = workingLabels
                        if let photoId = targetPhoto?.id {
                            Task {
                                await mainViewModel.savePhotoLabels(id: photoId, labels: labelsToSave)
                            }
                        }
                        closeEditor()
                    }
                    .bold()
                }
            }
        }
        .onAppear {
            cachedLibraryTags = mainViewModel.topLibraryTags(limit: 12).map(\.tag)
            if let photo = targetPhoto {
                workingLabels = mainViewModel.liveLabels(for: photo.id) ?? photo.label.labels
            }
        }
    }

    private func closeEditor() {
        mainViewModel.editingPhoto = nil
        if mainViewModel.appStatus == .labelEditing {
            withAnimation(.easeInOut(duration: 0.25)) {
                mainViewModel.appStatus = .idle
            }
        }
        dismiss()
    }

    private func addLabel() {
        let parts = newLabelText
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        newLabelText = ""

        for part in parts {
            appendUniqueLabel(part)
        }
    }

    private func appendUniqueLabel(_ raw: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !workingLabels.contains(where: { $0.caseInsensitiveCompare(trimmed) == .orderedSame }) else {
            return
        }

        withAnimation(.spring(response: 0.28, dampingFraction: 0.8)) {
            workingLabels.append(trimmed)
        }
    }
}
