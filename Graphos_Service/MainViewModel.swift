//
//  MainViewModel.swift
//  Graphos
//
//  Created by Potatostore on 7/8/26.
//

import Foundation
import Photos
import Combine

struct PhotoDetailContext: Identifiable {
    let photos: [DisplayPhoto]
    let initialIndex: Int
    var id: String { photos.indices.contains(initialIndex) ? photos[initialIndex].id : UUID().uuidString }
}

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
    @Published var indexedRecords: [String: IndexedPhotoRecord] = [:]
    @Published var searchingPhotos: [DisplayPhoto]? = nil
    @Published var editingPhoto: DisplayPhoto? = nil
    @Published var photoDetailContext: PhotoDetailContext? = nil
    // nil이면 "검색 결과 없음", 값이 있으면 Apple Intelligence 상태 때문에 검색 자체가
    // 불가능했던 것 - SearchingView가 이 둘을 구분해서 다른 안내를 보여줌
    @Published var searchUnavailableStatus: AppleIntelligenceStatus? = nil

    @Published var appStatus: AppStatus = .loading
    @Published var isSearching: Bool = false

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
        let photos = currentGridPhotos
        guard let index = photos.firstIndex(where: { $0.id == photo.id }) else { return }
        photoDetailContext = PhotoDetailContext(photos: photos, initialIndex: index)
    }

    func liveLabels(for photoId: String) -> [String]? {
        displayPhotos.first(where: { $0.id == photoId })?.label.labels
    }

    func topLibraryTags(limit: Int = 10) -> [(tag: String, count: Int)] {
        var counts: [String: Int] = [:]
        for photo in displayPhotos {
            for raw in photo.label.labels {
                let tag = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !tag.isEmpty else { continue }
                counts[tag, default: 0] += 1
            }
        }
        return counts
            .sorted { lhs, rhs in
                if lhs.value != rhs.value { return lhs.value > rhs.value }
                return lhs.key < rhs.key
            }
            .prefix(limit)
            .map { (tag: $0.key, count: $0.value) }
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
        searchingPhotos?.removeAll { $0.id == id }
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
    
    func searchPhotos(prompt: String) async {
        let trimmedPrompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)

        guard !trimmedPrompt.isEmpty else {
            searchingPhotos = nil
            searchUnavailableStatus = nil
            return
        }

        isSearching = true
        searchUnavailableStatus = nil

        let photosById = Dictionary(uniqueKeysWithValues: displayPhotos.map { ($0.id, $0) })
        let candidates = displayPhotos.map {
            HybridPhotoSearchEngine.SearchCandidate(id: $0.id, labels: $0.label.labels)
        }
        let recordsSnapshot = indexedRecords

        // 1) 커스텀 Core ML SigLIP 2 모델이 번들에 탑재된 경우:
        //    100% 오프라인 SigLIP 2 임베딩 + Vision OCR + 수동 태그 하이브리드 검색 (Apple Intelligence 불필요)
        if isCoreMLSearchActive {
            let hits = await Task.detached(priority: .userInitiated) {
                let queryEmbedding = try? GraphosCoreMLModelProvider.shared.encodeSearchQuery(trimmedPrompt)
                return HybridPhotoSearchEngine.rank(
                    query: trimmedPrompt,
                    queryEmbedding: queryEmbedding,
                    candidates: candidates,
                    recordsById: recordsSnapshot
                )
            }.value

            searchingPhotos = hits.compactMap { photosById[$0.photoId] }
            isSearching = false
            return
        }

        // 2) Core ML 모델 파일이 아직 탑재되지 않은 상태:
        //    먼저 오프라인 OCR + 수동 태그 직접 검색을 실행하고, Apple Intelligence가 켜져 있으면
        //    기존 NLP 라벨 검색 결과를 병합함
        let directHits = await Task.detached(priority: .userInitiated) {
            HybridPhotoSearchEngine.rank(
                query: trimmedPrompt,
                queryEmbedding: nil,
                candidates: candidates,
                recordsById: recordsSnapshot
            )
        }.value
        let directMatches = directHits.compactMap { photosById[$0.photoId] }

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
            for photo in filterPhotos(target: target) where seenIds.insert(photo.id).inserted {
                merged.append(photo)
            }
        }

        searchingPhotos = merged
        isSearching = false
    }

    func resetSearch(){
        searchingPhotos = nil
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

        if let index = displayPhotos.firstIndex(where: { $0.id == id }) {
            var updatedPhoto = displayPhotos[index]
            updatedPhoto.label.labels = labels
            displayPhotos[index] = updatedPhoto
        }

        if var currentSearch = searchingPhotos,
           let searchIndex = currentSearch.firstIndex(where: { $0.id == id }) {
            var updatedPhoto = currentSearch[searchIndex]
            updatedPhoto.label.labels = labels
            currentSearch[searchIndex] = updatedPhoto
            searchingPhotos = currentSearch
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
