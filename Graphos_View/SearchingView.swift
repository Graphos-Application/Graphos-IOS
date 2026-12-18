import SwiftUI
import UIKit

struct SearchingView: View {
    @Binding var isSearching: Bool
    @Binding var searchQuery: String

    @ObservedObject var mainViewModel: MainViewModel

    @FocusState.Binding var isTextFieldFocused: Bool
    @State private var recentQueries: [String] = []
    @State private var cachedTopTags: [(tag: String, count: Int)] = []
    @State private var searchTask: Task<Void, Never>? = nil
    @State private var activeQuery: String = ""
    @State private var showScoreBadges: Bool = true
    @State private var showRelatedPhotos: Bool = false

    // IdleView와 동일한 1.5pt 정사각 3열 간격으로 통일
    private let gridSpacing: CGFloat = 1.5
    private let columnCount = 3

    private var columns: [GridItem] {
        Array(repeating: GridItem(.flexible(), spacing: gridSpacing), count: columnCount)
    }

    private let suggestedCategories: [(title: String, icon: String)] = [
        ("강아지", "pawprint.fill"),
        ("고양이", "cat.fill"),
        ("바다 노을", "sun.horizon.fill"),
        ("음식", "fork.knife"),
        ("커피", "cup.and.saucer.fill"),
        ("영수증", "doc.text.fill"),
        ("밤거리", "moon.stars.fill"),
        ("풍경", "mountain.2.fill")
    ]

    var body: some View {
        VStack(spacing: 0) {
            searchBar
            if mainViewModel.isBackgroundIndexing || mainViewModel.remainingToIndexCount > 0 {
                indexingStatusBanner
            }
            Divider()
                .opacity(0.35)
            resultsContent
        }
        .background(Color(.systemBackground))
        .task {
            cachedTopTags = mainViewModel.topLibraryTags(limit: 10)
            recentQueries = await mainViewModel.loadRecentSearchPrompts()
        }
        .onDisappear {
            searchTask?.cancel()
            searchTask = nil
        }
    }

    private var searchBar: some View {
        HStack(spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundColor(.secondary)

                TextField("사진, 사물, 장소, 텍스트 검색", text: $searchQuery)
                    .focused($isTextFieldFocused)
                    .submitLabel(.search)
                    .foregroundColor(.primary)
                    .onSubmit {
                        submitSearch(searchQuery)
                    }

                if !searchQuery.isEmpty {
                    Button {
                        searchTask?.cancel()
                        searchTask = nil
                        searchQuery = ""
                        activeQuery = ""
                        showRelatedPhotos = false
                        mainViewModel.resetSearch()
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 16))
                            .foregroundColor(.secondary)
                    }
                    .accessibilityLabel("검색어 지우기")
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12, style: .continuous))

            Button("취소") {
                searchTask?.cancel()
                searchTask = nil
                withAnimation(.easeOut(duration: 0.2)) {
                    isSearching = false
                    searchQuery = ""
                    activeQuery = ""
                    showRelatedPhotos = false
                    isTextFieldFocused = false
                    mainViewModel.resetSearch()
                }
            }
            .font(.body)
            .foregroundColor(.accentColor)
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .padding(.bottom, 10)
        .background(.ultraThinMaterial)
    }

    private func submitSearch(_ query: String) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        searchTask?.cancel()
        activeQuery = trimmed
        showRelatedPhotos = false
        isTextFieldFocused = false
        searchTask = Task {
            await mainViewModel.searchPhotos(prompt: trimmed)
        }
        Task {
            await mainViewModel.saveSearchLog(searchPrompt: trimmed, searchDate: Date())
            recentQueries = await mainViewModel.loadRecentSearchPrompts()
        }
    }

    @ViewBuilder
    private var resultsContent: some View {
        if mainViewModel.isSearching {
            Spacer()
            VStack(spacing: 10) {
                ProgressView()
                Text("사진을 찾는 중...")
                    .font(.subheadline)
                    .foregroundColor(.secondary)
            }
            Spacer()
        } else if let results = mainViewModel.searchingPhotos {
            let related = mainViewModel.relatedSearchPhotos
            if !mainViewModel.activeFilterBadges.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(mainViewModel.activeFilterBadges, id: \.self) { badge in
                            HStack(spacing: 4) {
                                Image(systemName: filterBadgeIcon(badge))
                                    .font(.system(size: 11, weight: .semibold))
                                Text(badge)
                                    .font(.caption.weight(.semibold))
                            }
                            .foregroundColor(.accentColor)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(Color.accentColor.opacity(0.12), in: Capsule())
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 10)
                    .padding(.bottom, 4)
                }
            }
            if results.isEmpty && related.isEmpty {
                Spacer()
                if let status = mainViewModel.searchUnavailableStatus {
                    VStack(spacing: 12) {
                        Image(systemName: "apple.intelligence")
                            .font(.system(size: 38))
                            .foregroundColor(.secondary)
                        Text(status.unavailableMessage)
                            .font(.subheadline)
                            .multilineTextAlignment(.center)
                            .foregroundColor(.secondary)
                            .padding(.horizontal, 32)
                            .lineSpacing(3)

                        if status == .notEnabled {
                            Button {
                                if let url = URL(string: UIApplication.openSettingsURLString) {
                                    UIApplication.shared.open(url)
                                }
                            } label: {
                                Text("설정으로 이동")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundColor(.white)
                                    .padding(.horizontal, 20)
                                    .padding(.vertical, 10)
                                    .background(Color.accentColor, in: Capsule())
                            }
                            .padding(.top, 4)
                        }
                    }
                } else {
                    ContentUnavailableView(
                        "검색 결과가 없습니다",
                        systemImage: "photo.on.rectangle.angled",
                        description: Text(
                            (!mainViewModel.isMetadataOnlySearch && mainViewModel.remainingToIndexCount > 0)
                                ? "아직 \(mainViewModel.remainingToIndexCount.formatted())장이 백그라운드에서 인덱싱 중이에요. 인덱싱이 완료된 사진만 검색되므로 잠시 후 다시 시도해 보세요."
                                : "다른 단어나 날짜·분위기로 검색해 보세요."
                        )
                    )
                }
                Spacer()
            } else {
                GeometryReader { geometry in
                    let totalSpacing = gridSpacing * CGFloat(columnCount - 1)
                    let cellSide = max(1, (geometry.size.width - totalSpacing) / CGFloat(columnCount))
                    let autoExpandRelated = results.isEmpty && !related.isEmpty

                    ScrollView {
                        if !results.isEmpty {
                            HStack {
                                Text(activeQuery.isEmpty
                                     ? "검색 결과 \(results.count.formatted())장"
                                     : "‘\(activeQuery)’ 검색 결과 \(results.count.formatted())장")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundColor(.secondary)
                                    .lineLimit(1)
                                Spacer()
                                if !mainViewModel.isMetadataOnlySearch {
                                    Button {
                                        showScoreBadges.toggle()
                                    } label: {
                                        Text(showScoreBadges ? "점수 숨기기" : "점수 보기")
                                            .font(.caption.weight(.medium))
                                            .foregroundColor(.accentColor)
                                    }
                                }
                            }
                            .padding(.horizontal, 16)
                            .padding(.vertical, 10)

                            photoResultGrid(photos: results, cellSide: cellSide, showBadges: showScoreBadges && !mainViewModel.isMetadataOnlySearch)
                        }

                        if !related.isEmpty {
                            if autoExpandRelated {
                                HStack {
                                    Text("비슷한 관련 사진 \(related.count.formatted())장")
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundColor(.secondary)
                                        .lineLimit(1)
                                    Spacer()
                                    Button {
                                        showScoreBadges.toggle()
                                    } label: {
                                        Text(showScoreBadges ? "점수 숨기기" : "점수 보기")
                                            .font(.caption.weight(.medium))
                                            .foregroundColor(.accentColor)
                                    }
                                }
                                .padding(.horizontal, 16)
                                .padding(.vertical, 10)

                                photoResultGrid(photos: related, cellSide: cellSide, showBadges: showScoreBadges)
                            } else {
                                VStack(spacing: 10) {
                                    Button {
                                        withAnimation(.easeInOut(duration: 0.2)) {
                                            showRelatedPhotos.toggle()
                                        }
                                    } label: {
                                        HStack(spacing: 6) {
                                            Image(systemName: showRelatedPhotos ? "chevron.up" : "plus.circle.fill")
                                                .font(.subheadline.weight(.semibold))
                                            Text(showRelatedPhotos
                                                 ? "관련 사진 접기"
                                                 : "관련 사진 \(related.count.formatted())장 더보기")
                                                .font(.subheadline.weight(.semibold))
                                        }
                                        .foregroundColor(.accentColor)
                                        .frame(maxWidth: .infinity)
                                        .padding(.vertical, 11)
                                        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                                    }
                                    .padding(.horizontal, 16)
                                    .padding(.top, 14)

                                    if showRelatedPhotos {
                                        photoResultGrid(photos: related, cellSide: cellSide, showBadges: showScoreBadges)
                                    }
                                }
                            }
                        }

                        Spacer()
                            .frame(height: geometry.safeAreaInsets.bottom + 12)
                    }
                    .scrollDismissesKeyboard(.interactively)
                }
                .ignoresSafeArea(.container, edges: .bottom)
            }
        } else {
            discoveryHome
        }
    }

    @ViewBuilder
    private func photoResultGrid(photos: [DisplayPhoto], cellSide: CGFloat, showBadges: Bool) -> some View {
        LazyVGrid(columns: columns, spacing: gridSpacing) {
            ForEach(photos) { photo in
                ZStack(alignment: .topLeading) {
                    PhotoGridCell(
                        photo: photo,
                        size: cellSide,
                        onOpen: { mainViewModel.openPhotoDetail(photo: photo) },
                        onEditTags: { mainViewModel.editingPhoto = photo },
                        onDeleted: { Task { await mainViewModel.removePhoto(id: photo.id) } }
                    )
                    if showBadges, let hit = mainViewModel.lastSearchHitsById[photo.id] {
                        searchHitBadge(hit)
                            .padding(4)
                            .allowsHitTesting(false)
                    }
                }
            }
        }
    }

    private func filterBadgeIcon(_ badge: String) -> String {
        if badge == "스크린샷" { return "iphone" }
        if badge == "즐겨찾기" { return "heart.fill" }
        return "calendar"
    }

    private func searchHitBadge(_ hit: HybridPhotoSearchEngine.SearchHit) -> some View {
        let label: String
        let tint: Color
        if hit.ocrMatched {
            label = String(format: "OCR · %.2f", hit.visualScore)
            tint = .orange
        } else if hit.tagMatched {
            label = String(format: "TAG · %.2f", hit.visualScore)
            tint = .purple
        } else {
            label = String(format: "AI %.3f", hit.visualScore)
            tint = .blue
        }
        return Text(label)
            .font(.system(size: 9, weight: .bold, design: .monospaced))
            .foregroundColor(.white)
            .padding(.horizontal, 5)
            .padding(.vertical, 2)
            .background(tint.opacity(0.85), in: Capsule())
    }

    private var indexingStatusBanner: some View {
        HStack(spacing: 8) {
            ProgressView()
                .controlSize(.mini)
            Text("AI 인덱싱 진행 중 (\(mainViewModel.indexedPhotoCount.formatted())/\(mainViewModel.totalPhotoCount.formatted())장) · 완료된 사진만 검색됩니다")
                .font(.caption)
                .monospacedDigit()
                .foregroundColor(.secondary)
                .lineLimit(1)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 7)
        .background(Color(.secondarySystemBackground))
    }

    private var discoveryHome: some View {
        let topTags = cachedTopTags

        return ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(mainViewModel.isCoreMLSearchActive ? Color.green : Color.orange)
                        .frame(width: 7, height: 7)
                    Text(mainViewModel.activeSearchEngineLabel)
                        .font(.caption.weight(.medium))
                        .foregroundColor(.secondary)
                    Spacer()
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 10, style: .continuous))

                if !recentQueries.isEmpty {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("최근 검색")
                            .font(.subheadline.weight(.semibold))
                            .foregroundColor(.secondary)

                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 8) {
                                ForEach(recentQueries, id: \.self) { query in
                                    Button {
                                        searchQuery = query
                                        submitSearch(query)
                                    } label: {
                                        HStack(spacing: 5) {
                                            Image(systemName: "clock.arrow.circlepath")
                                                .font(.caption)
                                                .foregroundColor(.secondary)
                                            Text(query)
                                                .font(.subheadline)
                                                .foregroundColor(.primary)
                                        }
                                        .padding(.horizontal, 12)
                                        .padding(.vertical, 7)
                                        .background(Color(.secondarySystemBackground), in: Capsule())
                                    }
                                }
                            }
                        }
                    }
                }

                VStack(alignment: .leading, spacing: 10) {
                    Text("추천 검색")
                        .font(.subheadline.weight(.semibold))
                        .foregroundColor(.secondary)

                    LazyVGrid(
                        columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)],
                        spacing: 10
                    ) {
                        ForEach(suggestedCategories, id: \.title) { item in
                            Button {
                                searchQuery = item.title
                                submitSearch(item.title)
                            } label: {
                                HStack(spacing: 10) {
                                    Image(systemName: item.icon)
                                        .font(.system(size: 14, weight: .semibold))
                                        .foregroundColor(.accentColor)
                                        .frame(width: 28, height: 28)
                                        .background(Color.accentColor.opacity(0.12), in: Circle())

                                    Text(item.title)
                                        .font(.subheadline.weight(.medium))
                                        .foregroundColor(.primary)
                                        .lineLimit(1)

                                    Spacer()
                                }
                                .padding(.horizontal, 12)
                                .padding(.vertical, 10)
                                .background(
                                    Color(.secondarySystemBackground),
                                    in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                                )
                            }
                        }
                    }
                }

                if !topTags.isEmpty {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("보관함 인기 태그")
                            .font(.subheadline.weight(.semibold))
                            .foregroundColor(.secondary)

                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 8) {
                                ForEach(topTags, id: \.tag) { entry in
                                    Button {
                                        searchQuery = entry.tag
                                        submitSearch(entry.tag)
                                    } label: {
                                        HStack(spacing: 5) {
                                            Text("#\(entry.tag)")
                                                .font(.subheadline.weight(.medium))
                                                .foregroundColor(.primary)
                                            Text("\(entry.count)")
                                                .font(.caption.weight(.semibold))
                                                .monospacedDigit()
                                                .foregroundColor(.secondary)
                                        }
                                        .padding(.horizontal, 12)
                                        .padding(.vertical, 7)
                                        .background(Color(.tertiarySystemFill), in: Capsule())
                                    }
                                }
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 16)
            .padding(.bottom, 24)
        }
        .scrollDismissesKeyboard(.interactively)
    }
}
