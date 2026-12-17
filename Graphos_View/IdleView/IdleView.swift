//
//  IdleView.swift
//  Graphos_UI
//
//  Created by Potatostore on 5/18/26.
//

import SwiftUI
import Photos

// 헤더가 실제로 차지하는 높이를 측정해서 그리드 콘텐츠의 상단 여백으로 씀
private struct HeaderHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = nextValue()
    }
}

// 블러가 상태바/다이나믹 아일랜드 영역까지 뻗어나가도록 안전 영역 상단 높이를 측정
private struct SafeAreaTopKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = nextValue()
    }
}

struct IdleView: View {
    @EnvironmentObject var mainViewModel: MainViewModel

    @State var isSearching = false
    @State var searchQuery = ""
    @FocusState var isTextFieldFocused: Bool
    @State private var headerHeight: CGFloat = 0
    @State private var topSafeAreaInset: CGFloat = 0
    @State private var columnCount = 3
    private let headerFadeDistance: CGFloat = 20

    // iOS 기본 사진 앱 보관함 기준 1.5pt 정사각 간격
    private let gridSpacing: CGFloat = 1.5

    private static let monthYearFormatter: DateFormatter = {
        let df = DateFormatter()
        df.locale = Locale(identifier: "ko_KR")
        df.dateFormat = "yyyy년 M월"
        return df
    }()

    private var columns: [GridItem] {
        Array(repeating: GridItem(.flexible(), spacing: gridSpacing), count: columnCount)
    }

    private var subtitleText: String {
        let photos = mainViewModel.displayPhotos
        let count = photos.count
        guard count > 0 else { return "사진 없음" }

        let countText = "\(count.formatted())장"
        if let oldest = photos.first?.photo.asset.creationDate,
           let newest = photos.last?.photo.asset.creationDate {
            let start = Self.monthYearFormatter.string(from: oldest)
            let end = Self.monthYearFormatter.string(from: newest)
            if start == end {
                return "\(start) · \(countText)"
            }
            return "\(start) – \(end) · \(countText)"
        }
        return "\(count.formatted())장의 사진"
    }

    var body: some View {
        NavigationStack {
            ZStack(alignment: .top) {
                Color(.systemBackground)
                    .ignoresSafeArea()

                Group {
                    if isSearching {
                        SearchingView(
                            isSearching: $isSearching,
                            searchQuery: $searchQuery,
                            mainViewModel: mainViewModel,
                            isTextFieldFocused: $isTextFieldFocused
                        )
                        .transition(.opacity)
                    } else if mainViewModel.displayPhotos.isEmpty {
                        ContentUnavailableView(
                            "보관함에 사진이 없습니다",
                            systemImage: "photo.on.rectangle.angled",
                            description: Text("사진 앱에 이미지가 추가되면 자동으로 표시됩니다.")
                        )
                        .padding(.top, headerHeight)
                    } else {
                        photoGrid
                    }
                }

                if !isSearching {
                    header
                }

                if !isSearching, mainViewModel.isBackgroundIndexing {
                    VStack {
                        Spacer()
                        backgroundIndexingPill
                            .padding(.horizontal, 16)
                            .padding(.bottom, 12)
                    }
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .background(
                GeometryReader { geometry in
                    Color.clear.preference(key: SafeAreaTopKey.self, value: geometry.safeAreaInsets.top)
                }
            )
            .onPreferenceChange(SafeAreaTopKey.self) { topSafeAreaInset = $0 }
            .toolbar(.hidden, for: .navigationBar)
        }
        .fullScreenCover(item: $mainViewModel.photoDetailContext) { context in
            PhotoDetailView(photos: context.photos, currentIndex: context.initialIndex)
                .environmentObject(mainViewModel)
        }
        .sheet(item: $mainViewModel.editingPhoto) { editingPhoto in
            LabelEditingView(photoOverride: editingPhoto)
                .environmentObject(mainViewModel)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
    }

    // 아이폰 기본 사진 앱처럼 타이틀이 고정된 채로 사진이 그 밑으로 스크롤되어 지나가며
    // 상단 블러가 경계선 없이 서서히 옅어지는 헤더
    private var header: some View {
        let solidHeight = topSafeAreaInset + headerHeight
        let totalHeight = solidHeight + headerFadeDistance

        return ZStack(alignment: .top) {
            Rectangle()
                .fill(.ultraThinMaterial)
                .mask(
                    LinearGradient(
                        stops: [
                            .init(color: .black, location: 0),
                            .init(color: .black, location: solidHeight / max(totalHeight, 1)),
                            .init(color: .clear, location: 1),
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
                .frame(height: totalHeight)
                .ignoresSafeArea(edges: .top)
                .allowsHitTesting(false)

            titleRow
        }
    }

    private var titleRow: some View {
        HStack(alignment: .center, spacing: 6) {
            VStack(alignment: .leading, spacing: 2) {
                Text("보관함")
                    .font(.largeTitle.bold())
                    .foregroundColor(.primary)

                Text(subtitleText)
                    .font(.subheadline.weight(.semibold))
                    .foregroundColor(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 8)

            if !mainViewModel.displayPhotos.isEmpty {
                Button {
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) {
                        columnCount = columnCount == 3 ? 5 : 3
                    }
                } label: {
                    Image(systemName: columnCount == 3 ? "square.grid.3x3" : "square.grid.2x2")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundColor(.primary)
                        .frame(width: 36, height: 36)
                        .background(.ultraThinMaterial, in: Circle())
                        .overlay(
                            Circle()
                                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
                        )
                        .frame(width: 40, height: 44)
                        .contentShape(Circle())
                }
                .accessibilityLabel(columnCount == 3 ? "5열로 보기" : "3열로 보기")
            }

            Button {
                withAnimation(.easeInOut(duration: 0.22)) {
                    isSearching = true
                    isTextFieldFocused = true
                }
            } label: {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundColor(.primary)
                    .frame(width: 36, height: 36)
                    .background(.ultraThinMaterial, in: Circle())
                    .overlay(
                        Circle()
                            .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
                    )
                    .frame(width: 40, height: 44)
                    .contentShape(Circle())
            }
            .accessibilityLabel("사진 검색")
        }
        .padding(.horizontal, 16)
        .padding(.top, 6)
        .padding(.bottom, 10)
        .background(
            GeometryReader { geometry in
                Color.clear.preference(key: HeaderHeightKey.self, value: geometry.size.height)
            }
        )
        .onPreferenceChange(HeaderHeightKey.self) { headerHeight = $0 }
    }

    private var photoGrid: some View {
        GeometryReader { geometry in
            let totalSpacing = gridSpacing * CGFloat(columnCount - 1)
            let cellSide = (geometry.size.width - totalSpacing) / CGFloat(columnCount)

            ScrollView {
                LazyVGrid(columns: columns, spacing: gridSpacing) {
                    ForEach(mainViewModel.displayPhotos) { photo in
                        PhotoGridCell(
                            photo: photo,
                            size: cellSide,
                            onOpen: { mainViewModel.openPhotoDetail(photo: photo) },
                            onEditTags: { mainViewModel.editingPhoto = photo },
                            onDeleted: { Task { await mainViewModel.removePhoto(id: photo.id) } }
                        )
                        .id(photo.id)
                    }
                }
                .padding(.top, headerHeight)
                .padding(.bottom, geometry.safeAreaInsets.bottom + 12)
            }
            // iOS 사진 앱처럼 처음부터 최신 사진(맨 아래)에 고정되며,
            // 다른 화면을 갔다 돌아와도 스크롤 위치가 튀지 않음
            .defaultScrollAnchor(.bottom)
        }
        .ignoresSafeArea(.container, edges: .bottom)
    }

    private var backgroundIndexingPill: some View {
        HStack(spacing: 10) {
            ProgressView()
                .controlSize(.small)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Text("백그라운드 AI 인덱싱 중")
                        .font(.caption.weight(.semibold))
                        .foregroundColor(.primary)
                    Text("\(mainViewModel.indexedPhotoCount.formatted())/\(mainViewModel.totalPhotoCount.formatted())장 (\(Int(mainViewModel.indexingProgress * 100))%)")
                        .font(.caption.weight(.medium))
                        .monospacedDigit()
                        .foregroundColor(.accentColor)
                }
                Text("완료된 최신 사진부터 검색 가능 · 백그라운드에서도 유지")
                    .font(.caption2)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(
            Capsule()
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
        )
        .shadow(color: Color.black.opacity(0.08), radius: 8, y: 3)
    }
}
