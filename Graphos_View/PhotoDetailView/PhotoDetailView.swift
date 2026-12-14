//
//  PhotoDetailView.swift
//  Graphos_UI
//
//  Created by Potatostore on 9/2/26.
//
//  아이폰 기본 사진 앱의 상세 화면 동작을 그대로 구현:
//  - 좌우 스와이프 넘김, 핀치/더블탭 확대, 아래로 당겨서 닫기
//  - 싱글 탭으로 상단 날짜·버튼 및 하단 필름스트립 토글 + 검정 몰입 배경 전환

import SwiftUI
import Photos

struct PhotoDetailView: View {
    @EnvironmentObject var mainViewModel: MainViewModel

    let photos: [DisplayPhoto]
    @State var currentIndex: Int

    @State private var dragOffset: CGFloat = 0
    @State private var isDragging = false
    @State private var isZoomedIn = false
    @State private var showChrome = true
    @State private var detailEditingPhoto: DisplayPhoto? = nil
    @State private var showPhotoInfo = false

    private static let dateFormatter: DateFormatter = {
        let df = DateFormatter()
        df.locale = Locale(identifier: "ko_KR")
        df.dateFormat = "yyyy년 M월 d일"
        return df
    }()

    private static let timeFormatter: DateFormatter = {
        let df = DateFormatter()
        df.locale = Locale(identifier: "ko_KR")
        df.dateFormat = "a h:mm"
        return df
    }()

    private var currentPhoto: DisplayPhoto? {
        photos.indices.contains(currentIndex) ? photos[currentIndex] : nil
    }

    private var currentLabels: [String] {
        guard let photo = currentPhoto else { return [] }
        return mainViewModel.liveLabels(for: photo.id) ?? photo.label.labels
    }

    private var tagSummaryText: String {
        let labels = currentLabels
        guard !labels.isEmpty else { return "태그 추가" }
        let preview = labels.prefix(2).joined(separator: ", ")
        if labels.count > 2 {
            return "\(preview) 외 \(labels.count - 2)"
        }
        return preview
    }

    private var dismissProgress: CGFloat {
        min(max(dragOffset, 0) / 360, 1)
    }

    private var dateTitleText: String {
        if let date = currentPhoto?.photo.asset.creationDate {
            return Self.dateFormatter.string(from: date)
        }
        return "\(currentIndex + 1) / \(photos.count)"
    }

    private var timeSubtitleText: String? {
        guard let date = currentPhoto?.photo.asset.creationDate else { return nil }
        return Self.timeFormatter.string(from: date)
    }

    var body: some View {
        ZStack {
            (showChrome ? Color(.systemBackground) : Color.black)
                .opacity(1 - dismissProgress * 0.75)
                .ignoresSafeArea()
                .animation(.easeInOut(duration: 0.2), value: showChrome)

            TabView(selection: $currentIndex) {
                ForEach(photos.indices, id: \.self) { index in
                    PhotoDetailPageView(
                        photo: photos[index].photo,
                        isZoomedIn: $isZoomedIn,
                        resetZoomToken: currentIndex,
                        onSingleTap: {
                            withAnimation(.easeInOut(duration: 0.2)) {
                                showChrome.toggle()
                            }
                        }
                    )
                    .tag(index)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
            .offset(y: max(dragOffset, 0))
            .scaleEffect(1 - dismissProgress * 0.14)
            .simultaneousGesture(dismissGesture)

            if showChrome {
                VStack(spacing: 0) {
                    topBar
                    Spacer()
                    bottomChrome
                }
                .opacity(1 - dismissProgress * 1.4)
                .transition(.opacity)
            }
        }
        .statusBarHidden(!showChrome || isDragging)
        .onChange(of: currentIndex) {
            isZoomedIn = false
        }
        .sheet(item: $detailEditingPhoto) { editingPhoto in
            LabelEditingView(photoOverride: editingPhoto)
                .environmentObject(mainViewModel)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $showPhotoInfo) {
            if let currentPhoto {
                PhotoInfoSheetView(
                    photo: currentPhoto.photo,
                    labels: currentLabels,
                    ocrText: mainViewModel.ocrText(for: currentPhoto.id),
                    onEditTags: {
                        showPhotoInfo = false
                        Task {
                            try? await Task.sleep(for: .milliseconds(250))
                            detailEditingPhoto = currentPhoto
                        }
                    }
                )
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
            }
        }
    }

    // 아래로 당기기(translation.height > 0)일 때만 닫기 제스처 작동
    private var dismissGesture: some Gesture {
        DragGesture(minimumDistance: 12)
            .onChanged { value in
                guard !isZoomedIn else { return }
                guard value.translation.height > 0,
                      value.translation.height > abs(value.translation.width) else { return }
                isDragging = true
                dragOffset = value.translation.height
            }
            .onEnded { value in
                guard isDragging else { return }

                if value.translation.height > 110 || value.predictedEndTranslation.height > 220 {
                    mainViewModel.photoDetailContext = nil
                } else {
                    withAnimation(.spring(response: 0.32, dampingFraction: 0.82)) {
                        dragOffset = 0
                    }
                    isDragging = false
                }
            }
    }

    private var topBar: some View {
        HStack(alignment: .center) {
            Button {
                mainViewModel.photoDetailContext = nil
            } label: {
                Image(systemName: "chevron.backward")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundColor(.primary)
                    .frame(width: 36, height: 36)
                    .background(.ultraThinMaterial, in: Circle())
                    .overlay(
                        Circle()
                            .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
                    )
                    .frame(width: 44, height: 44)
                    .contentShape(Circle())
            }
            .accessibilityLabel("닫기")

            Spacer()

            VStack(spacing: 1) {
                Text(dateTitleText)
                    .font(.subheadline.weight(.semibold))
                    .foregroundColor(.primary)
                    .lineLimit(1)

                if let timeSubtitleText {
                    Text(timeSubtitleText)
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }
            }

            Spacer()

            Button {
                showPhotoInfo = true
            } label: {
                Image(systemName: "info.circle")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundColor(.primary)
                    .frame(width: 36, height: 36)
                    .background(.ultraThinMaterial, in: Circle())
                    .overlay(
                        Circle()
                            .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
                    )
                    .frame(width: 44, height: 44)
                    .contentShape(Circle())
            }
            .accessibilityLabel("사진 정보")
        }
        .padding(.horizontal, 12)
        .padding(.top, 4)
        .padding(.bottom, 10)
        .background(
            Rectangle()
                .fill(.ultraThinMaterial)
                .mask(
                    LinearGradient(
                        colors: [.black, .black.opacity(0.88), .clear],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
                .ignoresSafeArea(edges: .top)
                .allowsHitTesting(false)
        )
    }

    // 하단 필름스트립 + 태그 바로가기 액션 바
    private var bottomChrome: some View {
        VStack(spacing: 8) {
            if photos.count > 1 {
                filmstripScrubber
            }

            HStack(spacing: 10) {
                if photos.count > 1 {
                    Text("\(currentIndex + 1) / \(photos.count)")
                        .font(.caption.weight(.medium))
                        .monospacedDigit()
                        .foregroundColor(.secondary)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .background(.ultraThinMaterial, in: Capsule())
                }

                Spacer(minLength: 4)

                Button {
                    guard let target = currentPhoto else { return }
                    detailEditingPhoto = target
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "tag.fill")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundColor(.accentColor)

                        Text(tagSummaryText)
                            .font(.subheadline.weight(.medium))
                            .foregroundColor(.primary)
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(.ultraThinMaterial, in: Capsule())
                    .overlay(
                        Capsule()
                            .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
                    )
                }
                .accessibilityLabel("태그 편집")

                Spacer(minLength: 4)

                Button {
                    guard let target = currentPhoto else { return }
                    detailEditingPhoto = target
                } label: {
                    Image(systemName: "pencil")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(.primary)
                        .frame(width: 34, height: 34)
                        .background(.ultraThinMaterial, in: Circle())
                        .overlay(
                            Circle()
                                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
                        )
                }
                .accessibilityLabel("태그 추가 및 수정")
            }
            .padding(.horizontal, 16)
        }
        .padding(.top, 10)
        .padding(.bottom, 8)
        .background(
            Rectangle()
                .fill(.ultraThinMaterial)
                .mask(
                    LinearGradient(
                        colors: [.clear, .black.opacity(0.9), .black],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
                .ignoresSafeArea(edges: .bottom)
                .allowsHitTesting(false)
        )
    }

    // 아이폰 기본 사진 앱 하단 필름스트립(미니 썸네일 바)
    private var filmstripScrubber: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 3) {
                    ForEach(photos.indices, id: \.self) { index in
                        let isSelected = index == currentIndex
                        PhotoThumbnailView(
                            photo: photos[index].photo,
                            targetSize: CGSize(width: 60, height: 80)
                        )
                        .frame(width: isSelected ? 34 : 22, height: isSelected ? 42 : 34)
                        .clipShape(RoundedRectangle(cornerRadius: isSelected ? 4 : 2))
                        .overlay(
                            RoundedRectangle(cornerRadius: isSelected ? 4 : 2)
                                .strokeBorder(Color.primary.opacity(isSelected ? 0.35 : 0), lineWidth: 1)
                        )
                        .padding(.horizontal, isSelected ? 6 : 0)
                        .id(index)
                        .onTapGesture {
                            withAnimation(.easeInOut(duration: 0.18)) {
                                currentIndex = index
                            }
                        }
                    }
                }
                .padding(.horizontal, 20)
                .frame(height: 46)
            }
            .onAppear {
                proxy.scrollTo(currentIndex, anchor: .center)
            }
            .onChange(of: currentIndex) {
                withAnimation(.easeOut(duration: 0.2)) {
                    proxy.scrollTo(currentIndex, anchor: .center)
                }
            }
        }
    }
}

private struct PhotoInfoSheetView: View {
    let photo: Photo
    let labels: [String]
    let ocrText: String
    let onEditTags: () -> Void
    @Environment(\.dismiss) private var dismiss

    private static let fullDateFormatter: DateFormatter = {
        let df = DateFormatter()
        df.locale = Locale(identifier: "ko_KR")
        df.dateFormat = "yyyy년 M월 d일 (E) a h:mm"
        return df
    }()

    private var megapixelText: String {
        let mp = Double(photo.asset.pixelWidth * photo.asset.pixelHeight) / 1_000_000.0
        return String(format: "%.1f MP", mp)
    }

    var body: some View {
        NavigationStack {
            List {
                Section("사진 정보") {
                    if let date = photo.asset.creationDate {
                        infoRow(title: "촬영 일시", value: Self.fullDateFormatter.string(from: date))
                    }
                    infoRow(title: "해상도", value: "\(photo.asset.pixelWidth) × \(photo.asset.pixelHeight) (\(megapixelText))")
                    infoRow(
                        title: "비율",
                        value: photo.asset.pixelWidth >= photo.asset.pixelHeight ? "가로 사진" : "세로 사진"
                    )
                }

                Section {
                    if labels.isEmpty {
                        Text("등록된 태그가 없습니다.")
                            .foregroundColor(.secondary)
                    } else {
                        Text(labels.joined(separator: "  ·  "))
                            .font(.subheadline)
                            .foregroundColor(.primary)
                            .lineSpacing(4)
                    }

                    Button {
                        onEditTags()
                    } label: {
                        SwiftUI.Label("태그 편집하기", systemImage: "tag")
                    }
                } header: {
                    Text("등록된 태그 (\(labels.count))")
                }

                if !ocrText.isEmpty {
                    Section("인식된 텍스트 (OCR)") {
                        Text(ocrText)
                            .font(.subheadline)
                            .foregroundColor(.primary)
                            .textSelection(.enabled)
                            .lineSpacing(4)
                    }
                }
            }
            .navigationTitle("정보")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("완료") {
                        dismiss()
                    }
                }
            }
        }
    }

    private func infoRow(title: String, value: String) -> some View {
        HStack {
            Text(title)
                .foregroundColor(.secondary)
            Spacer()
            Text(value)
                .foregroundColor(.primary)
                .multilineTextAlignment(.trailing)
        }
        .font(.subheadline)
    }
}
