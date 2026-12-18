//
//  MainViewModel.swift
//  Graphos
//
//  Created by Potatostore on 7/8/26.
//

import Foundation
import Photos
import Combine
import SwiftUI
import CoreGraphics

struct PhotoDetailContext: Identifiable {
    let photos: [DisplayPhoto]
    let initialIndex: Int
    var id: String { photos.indices.contains(initialIndex) ? photos[initialIndex].id : UUID().uuidString }
}

@MainActor
class MainViewModel: ObservableObject {
    private let permissionManager = PermissionManager()
    private let appStorageManager = AppStorageManager()
    private let photoIndexStorageManager = PhotoIndexStorageManager()
    private let localStorageManger = LocalStorageManger()
    private let photoToLabelService = PhotoToLabelService()
    private let nlpService = NLPService()
    private let appleIntelligenceManager = AppleIntelligenceManager()
    private let searchLogManager = SearchLogManager()

    @Published var displayPhotos: [DisplayPhoto] = []
    /// 제3자 감사(P0-1): @Published 제거 -> 인덱싱 중 장당 전체 SwiftUI 뷰 트리 재평가(리드로우 폭풍) 완전 제거
    private(set) var indexedRecords: [String: IndexedPhotoRecord] = [:]
    @Published var searchingPhotos: [DisplayPhoto]? = nil
    @Published var relatedSearchPhotos: [DisplayPhoto] = []
    @Published var activeFilterBadges: [String] = []
    @Published var isMetadataOnlySearch: Bool = false
    @Published var lastSearchHitsById: [String: HybridPhotoSearchEngine.SearchHit] = [:]
    @Published var editingPhoto: DisplayPhoto? = nil
    @Published var photoDetailContext: PhotoDetailContext? = nil
    // nil이면 "검색 결과 없음", 값이 있으면 Apple Intelligence 상태 때문에 검색 자체가
    // 불가능했던 것 - SearchingView가 이 둘을 구분해서 다른 안내를 보여줌
    @Published var searchUnavailableStatus: AppleIntelligenceStatus? = nil

    @Published var appStatus: AppStatus = .loading
    @Published var isSearching: Bool = false

    // 백그라운드 AI 인덱싱 실시간 상태 (스로틀링 적용: 최대 ~4Hz 갱신)
    @Published var isBackgroundIndexing: Bool = false
    @Published var indexedPhotoCount: Int = 0
    @Published var totalPhotoCount: Int = 0
    @Published var remainingToIndexCount: Int = 0

    private var indexingTask: Task<Void, Never>? = nil
    private var activeIndexingRunID: UUID? = nil
    private var activeSearchID: UUID? = nil
    private var pauseIndexingUntil: Date = .distantPast
    private var photoIndexById: [String: Int] = [:]
    private var cachedPhotosById: [String: DisplayPhoto] = [:]
    private var cachedSearchCandidates: [HybridPhotoSearchEngine.SearchCandidate] = []
    private var cachedTopLibraryTags: [(tag: String, count: Int)] = []

    private func rebuildPhotoCaches() {
        var idxMap = Dictionary<String, Int>(minimumCapacity: displayPhotos.count)
        var byIdMap = Dictionary<String, DisplayPhoto>(minimumCapacity: displayPhotos.count)
        var candidates: [HybridPhotoSearchEngine.SearchCandidate] = []
        candidates.reserveCapacity(displayPhotos.count)
        var counts: [String: Int] = [:]
        for (idx, photo) in displayPhotos.enumerated() {
            idxMap[photo.id] = idx
            byIdMap[photo.id] = photo
            let asset = photo.photo.asset
            candidates.append(
                HybridPhotoSearchEngine.SearchCandidate(
                    id: photo.id,
                    labels: photo.label.labels,
                    creationDate: asset.creationDate,
                    isScreenshot: asset.mediaSubtypes.contains(.photoScreenshot),
                    isFavorite: asset.isFavorite
                )
            )
            for raw in photo.label.labels {
                let tag = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !tag.isEmpty else { continue }
                counts[tag, default: 0] += 1
            }
        }
        photoIndexById = idxMap
        cachedPhotosById = byIdMap
        cachedSearchCandidates = candidates
        cachedTopLibraryTags = counts
            .sorted { lhs, rhs in
                if lhs.value != rhs.value { return lhs.value > rhs.value }
                return lhs.key < rhs.key
            }
            .map { (tag: $0.key, count: $0.value) }
    }

    var indexingProgress: Double {
        guard totalPhotoCount > 0 else { return 1.0 }
        return min(max(Double(indexedPhotoCount) / Double(totalPhotoCount), 0), 1)
    }

    var isIndexingComplete: Bool {
        totalPhotoCount > 0 && remainingToIndexCount == 0 && !isBackgroundIndexing
    }

    var isCoreMLSearchActive: Bool {
        GraphosCoreMLModelProvider.shared.isAvailable
    }

    var activeSearchEngineLabel: String {
        if isCoreMLSearchActive {
            let provider = GraphosCoreMLModelProvider.shared
            return "Graphos 온디바이스 AI (\(provider.imageSize)px · 오프라인)"
        }
        return "기본 검색 (AI 모델 미탑재 · OCR/태그 활성)"
    }

    func ocrText(for photoId: String) -> String {
        indexedRecords[photoId]?.ocrText ?? ""
    }

    var currentGridPhotos: [DisplayPhoto] {
        searchingPhotos ?? displayPhotos
    }

    func openPhotoDetail(photo: DisplayPhoto) {
        if let exact = searchingPhotos {
            if let index = exact.firstIndex(where: { $0.id == photo.id }) {
                photoDetailContext = PhotoDetailContext(photos: exact, initialIndex: index)
                return
            }
            if let index = relatedSearchPhotos.firstIndex(where: { $0.id == photo.id }) {
                photoDetailContext = PhotoDetailContext(photos: relatedSearchPhotos, initialIndex: index)
                return
            }
        }
        guard let index = displayPhotos.firstIndex(where: { $0.id == photo.id }) else { return }
        photoDetailContext = PhotoDetailContext(photos: displayPhotos, initialIndex: index)
    }

    func liveLabels(for photoId: String) -> [String]? {
        guard let idx = photoIndexById[photoId], displayPhotos.indices.contains(idx) else { return nil }
        return displayPhotos[idx].label.labels
    }

    func topLibraryTags(limit: Int = 10) -> [(tag: String, count: Int)] {
        Array(cachedTopLibraryTags.prefix(limit))
    }

    func loadRecentSearchPrompts(limit: Int = 8) async -> [String] {
        let logs = await searchLogManager.loadAllSearchLogs()
        var seen: Set<String> = []
        var recent: [String] = []
        for log in logs.reversed() {
            let prompt = log.searchPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !prompt.isEmpty, seen.insert(prompt).inserted else { continue }
            recent.append(prompt)
            if recent.count >= limit { break }
        }
        return recent
    }

    // 사진 앱에서 이미 삭제된 사진은 목록과 저장된 라벨/임베딩에서 함께 제거
    func removePhoto(id: String) async {
        displayPhotos.removeAll { $0.id == id }
        rebuildPhotoCaches()
        searchingPhotos?.removeAll { $0.id == id }
        relatedSearchPhotos.removeAll { $0.id == id }
        lastSearchHitsById.removeValue(forKey: id)
        indexedRecords.removeValue(forKey: id)
        if let context = photoDetailContext {
            let remaining = context.photos.filter { $0.id != id }
            if remaining.isEmpty {
                photoDetailContext = nil
            } else if remaining.count != context.photos.count {
                let clampedIndex = min(context.initialIndex, remaining.count - 1)
                photoDetailContext = PhotoDetailContext(photos: remaining, initialIndex: clampedIndex)
            }
        }

        await appStorageManager.deleteLabels(id: id)
        await photoIndexStorageManager.deleteRecord(id: id)
    }
    
    init(){
        appStatus = .loading
    }

    func loadPhotos() async{
        let labels: [Label] = await appStorageManager.loadAllLabels()
        let photos: [Photo] = await localStorageManger.loadAllPhotos()
        _ = (labels, photos)
    }

    /// 보관함 사진 + 저장된 임베딩/라벨을 즉시 로드하고, 미완료 사진은 최신순으로 백그라운드 인덱싱 시작
    /// - Returns: 인덱싱해야 할 사진이 1장 이상 있는지 여부
    @MainActor
    func prepareLibraryAndStartIndexing() async -> Bool {
        let fetchedPhotos = await localStorageManger.loadAllPhotos()
        guard !fetchedPhotos.isEmpty else {
            self.displayPhotos = []
            self.rebuildPhotoCaches()
            self.indexedRecords = [:]
            self.totalPhotoCount = 0
            self.indexedPhotoCount = 0
            self.remainingToIndexCount = 0
            self.isBackgroundIndexing = false
            return false
        }

        let activeIds = fetchedPhotos.map { $0.id }
        await appStorageManager.deleteOrphanedLabels(activatePhotoIds: activeIds)
        await photoIndexStorageManager.deleteOrphanedRecords(activePhotoIds: activeIds)

        let existingLabelsById = Dictionary(
            uniqueKeysWithValues: await appStorageManager.loadAllLabels().map { ($0.id, $0) }
        )
        let recordsById = Dictionary(
            uniqueKeysWithValues: await photoIndexStorageManager.loadAllRecords().map { ($0.id, $0) }
        )

        var builtDisplayPhotos: [DisplayPhoto] = []
        builtDisplayPhotos.reserveCapacity(fetchedPhotos.count)
        for photo in fetchedPhotos {
            let label = existingLabelsById[photo.id] ?? Label(id: photo.id)
            builtDisplayPhotos.append(DisplayPhoto(photo: photo, label: label))
        }

        self.displayPhotos = builtDisplayPhotos
        self.rebuildPhotoCaches()
        self.indexedRecords = recordsById
        _ = BackgroundIndexingCoordinator.shared.consumeBackgroundDirtyFlag()

        return startBackgroundIndexingIfNeeded(existingLabelsById: existingLabelsById)
    }

    /// 최신 사진부터 우선 인덱싱 (갤러리 이동/백그라운드 전환 시에도 중단되지 않고 계속 진행)
    @MainActor
    @discardableResult
    func startBackgroundIndexingIfNeeded(existingLabelsById: [String: Label]? = nil) -> Bool {
        if indexingTask != nil {
            return remainingToIndexCount > 0
        }

        let coreMLActive = isCoreMLSearchActive
        let currentSignature = coreMLActive
            ? GraphosCoreMLModelProvider.shared.modelSignature
            : "ocr_only_v2"

        // 최신 사진이 먼저 검색될 수 있도록 displayPhotos 역순(최신 -> 과거)으로 인덱싱
        let targetsToIndex: [DisplayPhoto] = displayPhotos.reversed().filter { item in
            let existingRecord = indexedRecords[item.id]
            if coreMLActive {
                guard let existingRecord else { return true }
                return existingRecord.modelSignature != currentSignature || existingRecord.vector.isEmpty
            } else {
                let hasLabel = (existingLabelsById?[item.id] != nil) || !item.label.labels.isEmpty
                return !hasLabel || existingRecord == nil
            }
        }

        totalPhotoCount = displayPhotos.count
        remainingToIndexCount = targetsToIndex.count
        indexedPhotoCount = max(0, totalPhotoCount - remainingToIndexCount)

        guard !targetsToIndex.isEmpty else {
            isBackgroundIndexing = false
            BackgroundIndexingCoordinator.shared.scheduleProcessingTaskIfNeeded(remainingCount: 0)
            return false
        }

        isBackgroundIndexing = true
        let labelService = photoToLabelService
        let labelStorage = appStorageManager
        let indexStorage = photoIndexStorageManager
        let isCompactCoreML = coreMLActive && GraphosCoreMLModelProvider.shared.isCompactModel
        let maxConcurrent = coreMLActive ? (isCompactCoreML ? 2 : 1) : 4
        let dbFlushBatchSize = 10

        let runID = UUID()
        activeIndexingRunID = runID

        indexingTask = Task { @MainActor [weak self] in
            guard let self else { return }
            var pendingDbWrites: [IndexedPhotoRecord] = []
            pendingDbWrites.reserveCapacity(dbFlushBatchSize)
            var localRemaining = self.remainingToIndexCount
            var localIndexed = self.indexedPhotoCount
            var lastProgressPublish = CFAbsoluteTimeGetCurrent()

            @MainActor
            func flushDbWrites() async {
                guard !pendingDbWrites.isEmpty else { return }
                let toWrite = pendingDbWrites
                pendingDbWrites.removeAll(keepingCapacity: true)
                await indexStorage.upsertRecordsBatch(toWrite)
            }

            @MainActor
            func publishProgressIfNeeded(force: Bool = false) {
                let now = CFAbsoluteTimeGetCurrent()
                if force || localRemaining == 0 || (now - lastProgressPublish) >= 0.25 {
                    self.remainingToIndexCount = localRemaining
                    self.indexedPhotoCount = localIndexed
                    lastProgressPublish = now
                }
            }

            defer {
                if self.activeIndexingRunID == runID {
                    self.indexingTask = nil
                    self.activeIndexingRunID = nil
                    self.isBackgroundIndexing = false
                }
                if !Task.isCancelled && localRemaining == 0 {
                    if !isCompactCoreML {
                        GraphosCoreMLModelProvider.shared.unloadImageModel()
                    }
                    BackgroundIndexingCoordinator.shared.scheduleProcessingTaskIfNeeded(remainingCount: 0)
                    BackgroundIndexingCoordinator.shared.endForegroundContinuationTask()
                }
            }

            var pending = targetsToIndex[...]

            struct PrefetchItem: Sendable {
                let id: String
                let photo: Photo
                let needsLegacy: Bool
                let isScreenshot: Bool
            }

            // 프리페치 파이프라인: 현재 배치가 ANE/Vision에서 추론되는 동안 다음 배치의 CGImage를 백그라운드에서 미리 디코드
            func popBatch() -> [PrefetchItem] {
                let batchCount = min(maxConcurrent, pending.count)
                var batch: [PrefetchItem] = []
                batch.reserveCapacity(batchCount)
                for _ in 0..<batchCount {
                    if let next = pending.popFirst() {
                        let needsLegacy = !coreMLActive && next.label.labels.isEmpty
                        let isScreenshot = next.photo.asset.mediaSubtypes.contains(.photoScreenshot)
                        batch.append(
                            PrefetchItem(
                                id: next.id,
                                photo: next.photo,
                                needsLegacy: needsLegacy,
                                isScreenshot: isScreenshot
                            )
                        )
                    }
                }
                return batch
            }

            func startPrefetch(_ batch: [PrefetchItem]) -> Task<[(PrefetchItem, LoadedPhotoFrame?)], Never> {
                Task.detached(priority: .utility) {
                    await withTaskGroup(of: (Int, LoadedPhotoFrame?).self) { group in
                        for (idx, item) in batch.enumerated() {
                            group.addTask {
                                guard !Task.isCancelled else { return (idx, nil) }
                                let maxDim: CGFloat = item.isScreenshot ? 1280 : 896
                                let frame = try? await item.photo.loadPhotoFrame(maxDimension: maxDim)
                                return (idx, frame)
                            }
                        }
                        var ordered = Array<LoadedPhotoFrame?>(repeating: nil, count: batch.count)
                        for await (idx, frame) in group {
                            ordered[idx] = frame
                        }
                        return zip(batch, ordered).map { ($0, $1) }
                    }
                }
            }

            let firstBatch = popBatch()
            var prefetchedTask: Task<[(PrefetchItem, LoadedPhotoFrame?)], Never>? = firstBatch.isEmpty ? nil : startPrefetch(firstBatch)

            while let activePrefetch = prefetchedTask, !Task.isCancelled {
                // 사용자가 검색 중이거나 직전 검색 직후에는 대형 모델 메모리 충돌 방지를 위해 잠시 양보
                if self.isSearching || Date() < self.pauseIndexingUntil {
                    await flushDbWrites()
                    publishProgressIfNeeded(force: true)
                    while (self.isSearching || Date() < self.pauseIndexingUntil), !Task.isCancelled {
                        try? await Task.sleep(nanoseconds: 200_000_000)
                    }
                }
                if Task.isCancelled {
                    activePrefetch.cancel()
                    break
                }

                let loadedBatch = await activePrefetch.value

                // 다음 배치를 즉시 프리페치 시작해 ANE 추론과 CPU/디스크 디코드를 완전 겹치기(overlap)
                let nextBatch = popBatch()
                prefetchedTask = nextBatch.isEmpty ? nil : startPrefetch(nextBatch)

                var legacyUpdated = false
                await withTaskGroup(of: (id: String, payload: PhotoIndexPayload, needsLegacy: Bool)?.self) { group in
                    for (item, frame) in loadedBatch {
                        group.addTask {
                            guard !Task.isCancelled, let frame else { return nil }
                            let payload = await labelService.indexLoadedFrame(
                                frame: frame,
                                useCoreML: coreMLActive,
                                needsLegacyLabels: item.needsLegacy,
                                isScreenshot: item.isScreenshot
                            )
                            return (item.id, payload, item.needsLegacy)
                        }
                    }

                    for await result in group {
                        if let result {
                            if result.needsLegacy,
                               let index = self.photoIndexById[result.id],
                               self.displayPhotos.indices.contains(index) {
                                self.displayPhotos[index].label.labels = result.payload.legacyLabels
                                await labelStorage.saveLabel(label: self.displayPhotos[index].label)
                                legacyUpdated = true
                            }

                            let record = IndexedPhotoRecord(
                                id: result.id,
                                modelSignature: currentSignature,
                                vector: result.payload.embedding,
                                ocrText: result.payload.ocrText
                            )
                            self.indexedRecords[result.id] = record
                            pendingDbWrites.append(record)
                            localRemaining = max(0, localRemaining - 1)
                            localIndexed = min(self.totalPhotoCount, localIndexed + 1)
                        } else if !Task.isCancelled {
                            // 취소로 인한 nil은 미완료로 유지해 BGProcessingTask가 이어서 처리하도록 보호
                            localRemaining = max(0, localRemaining - 1)
                            localIndexed = min(self.totalPhotoCount, localIndexed + 1)
                        }
                    }
                }

                if legacyUpdated {
                    self.rebuildPhotoCaches()
                }

                publishProgressIfNeeded()

                if pendingDbWrites.count >= dbFlushBatchSize {
                    await flushDbWrites()
                    publishProgressIfNeeded(force: true)
                }
            }

            prefetchedTask?.cancel()
            await flushDbWrites()
            publishProgressIfNeeded(force: true)
        }

        return true
    }

    /// 앱이 백그라운드로 내려가거나 복귀할 때 인덱싱을 안전하게 유지/예약/재개
    @MainActor
    func handleScenePhaseChange(_ phase: ScenePhase) async {
        switch phase {
        case .background:
            if remainingToIndexCount > 0 || isBackgroundIndexing {
                // 1) 홈 화면 전환 직후 iOS 백그라운드 연장 시간 동안 인덱싱 계속 진행
                // 제3자 사후 검증(P1-5): onExpire에서는 cancel()만 호출하고 indexingTask 정리는 defer(runID 가드)에 일임
                BackgroundIndexingCoordinator.shared.beginForegroundContinuationTask { [weak self] in
                    self?.indexingTask?.cancel()
                    GraphosCoreMLModelProvider.shared.unloadImageModel()
                }
                // 2) 연장 시간 종료 후에도 iOS 유휴/충전 시간에 이어서 완료되도록 BGProcessingTask 예약
                BackgroundIndexingCoordinator.shared.scheduleProcessingTaskIfNeeded(remainingCount: remainingToIndexCount)
            }

        case .active:
            BackgroundIndexingCoordinator.shared.endForegroundContinuationTask()
            guard !displayPhotos.isEmpty else { return }

            // 제3자 감사(P1-2): BGProcessingTask가 실제로 새 레코드를 기록한 경우에만 전체 DB 재로딩
            if BackgroundIndexingCoordinator.shared.consumeBackgroundDirtyFlag() {
                let latestRecords = Dictionary(
                    uniqueKeysWithValues: await photoIndexStorageManager.loadAllRecords().map { ($0.id, $0) }
                )
                self.indexedRecords = latestRecords
            }

            if indexingTask == nil {
                startBackgroundIndexingIfNeeded()
            }

        default:
            break
        }
    }
    
    func searchPhotos(prompt: String) async {
        let trimmedPrompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)

        guard !trimmedPrompt.isEmpty else {
            resetSearch()
            return
        }

        let searchID = UUID()
        activeSearchID = searchID
        searchUnavailableStatus = nil

        let parsed = SearchQueryParser.parse(trimmedPrompt)
        let photosById = cachedPhotosById
        let candidates = cachedSearchCandidates
        let recordsSnapshot = indexedRecords

        // 0) 0ms 메타데이터 전용 패스트패스 ("작년 여름", "어제", "스크린샷", "즐겨찾기" 등) — TextEncoder 생략!
        if parsed.isMetadataOnly {
            let result = HybridPhotoSearchEngine.rankTwoTier(
                query: trimmedPrompt,
                parsedQuery: parsed,
                queryEmbedding: nil,
                candidates: candidates,
                recordsById: recordsSnapshot
            )
            guard !Task.isCancelled, activeSearchID == searchID else { return }
            searchingPhotos = result.exactMatches.compactMap { photosById[$0.photoId] }
            relatedSearchPhotos = []
            activeFilterBadges = result.parsedQuery.filterBadges
            isMetadataOnlySearch = true
            lastSearchHitsById = Dictionary(uniqueKeysWithValues: result.exactMatches.map { ($0.photoId, $0) })
            isSearching = false
            return
        }

        isSearching = true
        defer {
            if activeSearchID == searchID {
                isSearching = false
            }
        }
        let pauseSeconds: TimeInterval = (isCoreMLSearchActive && GraphosCoreMLModelProvider.shared.isCompactModel) ? 0.5 : 6.0
        pauseIndexingUntil = Date().addingTimeInterval(pauseSeconds)

        // 1) 커스텀 Core ML SigLIP 2 모델이 번들에 탑재된 경우:
        //    날짜/스크린샷/즐겨찾기 메타데이터 필터 + 정제된 순수 시맨틱 쿼리 SigLIP 2 + 2-Tier + Vision OCR + 태그
        if isCoreMLSearchActive {
            let semanticText = parsed.semanticQuery.isEmpty ? parsed.cleanedCommand : parsed.semanticQuery
            let result = await Task.detached(priority: .userInitiated) {
                let queryEmbedding = try? GraphosCoreMLModelProvider.shared.encodeSearchQuery(semanticText)
                let docPrototype = GraphosCoreMLModelProvider.shared.documentPrototypeEmbedding()
                return HybridPhotoSearchEngine.rankTwoTier(
                    query: trimmedPrompt,
                    parsedQuery: parsed,
                    queryEmbedding: queryEmbedding,
                    candidates: candidates,
                    recordsById: recordsSnapshot,
                    documentPrototypeEmbedding: docPrototype
                )
            }.value

            // Round-5 수정: 새 검색이나 취소(resetSearch)가 먼저 실행된 경우 이전 결과 덮어쓰기 차단
            guard !Task.isCancelled, activeSearchID == searchID else { return }
            searchingPhotos = result.exactMatches.compactMap { photosById[$0.photoId] }
            relatedSearchPhotos = result.relatedMatches.compactMap { photosById[$0.photoId] }
            activeFilterBadges = result.parsedQuery.filterBadges
            isMetadataOnlySearch = result.isMetadataOnly
            var hitMap = Dictionary<String, HybridPhotoSearchEngine.SearchHit>(
                minimumCapacity: result.exactMatches.count + result.relatedMatches.count
            )
            for hit in result.exactMatches { hitMap[hit.photoId] = hit }
            for hit in result.relatedMatches { hitMap[hit.photoId] = hit }
            lastSearchHitsById = hitMap
            isSearching = false
            return
        }

        // 2) Core ML 모델 파일이 아직 탑재되지 않은 상태:
        //    먼저 오프라인 메타데이터 + OCR + 수동 태그 직접 검색을 실행하고, Apple Intelligence가 켜져 있으면 병합
        let directResult = await Task.detached(priority: .userInitiated) {
            HybridPhotoSearchEngine.rankTwoTier(
                query: trimmedPrompt,
                parsedQuery: parsed,
                queryEmbedding: nil,
                candidates: candidates,
                recordsById: recordsSnapshot
            )
        }.value
        guard !Task.isCancelled, activeSearchID == searchID else { return }
        let directMatches = directResult.exactMatches.compactMap { photosById[$0.photoId] }
        relatedSearchPhotos = []
        activeFilterBadges = directResult.parsedQuery.filterBadges
        isMetadataOnlySearch = directResult.isMetadataOnly
        lastSearchHitsById = Dictionary(uniqueKeysWithValues: directResult.exactMatches.map { ($0.photoId, $0) })

        let availability = appleIntelligenceManager.checkAvailability()
        guard availability == .available else {
            if !directMatches.isEmpty {
                searchingPhotos = directMatches
                searchUnavailableStatus = nil
            } else {
                searchUnavailableStatus = availability
                searchingPhotos = []
            }
            isSearching = false
            return
        }

        let availableLabels = Set(displayPhotos.flatMap { $0.label.labels.map { $0.lowercased() } }).sorted()

        var merged = directMatches
        var seenIds = Set(directMatches.map(\.id))

        if let target = await nlpService.convertPromptToSearchTargetLabels(prompt: trimmedPrompt, availableLabels: availableLabels) {
            guard !Task.isCancelled, activeSearchID == searchID else { return }
            let eligibleIds = Set(
                candidates
                    .filter { HybridPhotoSearchEngine.matchesHardMetadata($0, parsed: parsed) }
                    .map(\.id)
            )
            for photo in filterPhotos(target: target)
            where eligibleIds.contains(photo.id) && seenIds.insert(photo.id).inserted {
                merged.append(photo)
            }
        }

        guard !Task.isCancelled, activeSearchID == searchID else { return }
        searchingPhotos = merged
        isSearching = false
    }

    func resetSearch(){
        activeSearchID = nil
        searchingPhotos = nil
        relatedSearchPhotos = []
        activeFilterBadges = []
        isMetadataOnlySearch = false
        lastSearchHitsById = [:]
        searchUnavailableStatus = nil
        isSearching = false
    }

    // 라이브러리 라벨 목록을 넘겨서 모델이 그대로 골라 쓰게 해도, 드물게 단수/복수형이
    // 어긋난 라벨을 내놓을 수 있어(예: "bottles" vs 저장된 "bottle") 마지막 안전장치로
    // 끝의 "s" 하나 정도는 허용하고 비교함
    private func normalizedForMatch(_ label: String) -> String {
        label.hasSuffix("s") && label.count > 3 ? String(label.dropLast()) : label
    }

    func filterPhotos(target: SearchTargetLabel) -> [DisplayPhoto]{
        let excludedLabels = Set(target.excludedLabels.map { normalizedForMatch($0.lowercased()) })
        let includedLabels = target.includedLabels.map { normalizedForMatch($0.lowercased()) }

        return self.displayPhotos.filter{photo in
            let photoLabels = Set(photo.label.labels.map { normalizedForMatch($0.lowercased()) })

            if !excludedLabels.isDisjoint(with: photoLabels) { return false }

            if !includedLabels.isEmpty {
                return includedLabels.contains { photoLabels.contains($0) }
            }

            return true
        }
    }

    func savePhotoLabels(id: String, labels: [String]) async {
        await appStorageManager.updateLabels(id: id, labels: labels)

        if let index = photoIndexById[id], displayPhotos.indices.contains(index) {
            var updatedPhoto = displayPhotos[index]
            updatedPhoto.label.labels = labels
            displayPhotos[index] = updatedPhoto
            rebuildPhotoCaches()
        }

        if var currentSearch = searchingPhotos,
           let searchIndex = currentSearch.firstIndex(where: { $0.id == id }) {
            var updatedPhoto = currentSearch[searchIndex]
            updatedPhoto.label.labels = labels
            currentSearch[searchIndex] = updatedPhoto
            searchingPhotos = currentSearch
        }

        if let relIndex = relatedSearchPhotos.firstIndex(where: { $0.id == id }) {
            var updatedPhoto = relatedSearchPhotos[relIndex]
            updatedPhoto.label.labels = labels
            relatedSearchPhotos[relIndex] = updatedPhoto
        }

        if editingPhoto?.id == id {
            editingPhoto = nil
        }
    }

    func saveEditingPhotoLabels(_ labels: [String]) async {
        guard let editingPhoto = self.editingPhoto else { return }
        await savePhotoLabels(id: editingPhoto.id, labels: labels)
    }
    
    // 검색 결과가 있었는지, Apple Intelligence를 쓸 수 있었는지와 상관없이 사용자가 실제로
    // 검색을 시도한 문장을 기록함 - searchPhotos와 같은 기준으로 앞뒤 공백을 자르고 빈 검색은 제외
    func saveSearchLog(searchPrompt: String, searchDate: Date) async {
        let trimmedPrompt = searchPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedPrompt.isEmpty else { return }

        await searchLogManager.saveSearchLog(searchLog: SearchLog(searchDate: searchDate, searchPrompt: trimmedPrompt))
    }

}
