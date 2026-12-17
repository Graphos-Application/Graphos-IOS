//
//  PhotoIndexStorageManager.swift
//  Graphos
//
//  SwiftData에 저장된 SigLIP 2 이미지 임베딩(Float16) 및 OCR 텍스트 CRUD 관리
//  P2 아키텍처 최적화: @ModelActor 백그라운드 액터로 분리해 5,000장+ 보관함의
//  초기 로드·Float16 디코딩·OCR 토큰 캐싱·배치 저장을 @MainActor(120Hz UI)에서 완전 격리
//

import Foundation
import SwiftData

struct IndexedPhotoRecord: Sendable {
    let id: String
    let modelSignature: String
    let vector: [Float]
    let ocrText: String
    /// 검색 시 매번 전체 라이브러리 NFKC/토큰화를 반복하지 않도록 백그라운드 로드/생성 시 1회 캐싱
    let normalizedOcrText: String
    let ocrWordSet: Set<String>

    nonisolated init(id: String, modelSignature: String, vector: [Float], ocrText: String) {
        self.id = id
        self.modelSignature = modelSignature
        self.vector = vector
        self.ocrText = ocrText
        if ocrText.isEmpty {
            self.normalizedOcrText = ""
            self.ocrWordSet = []
        } else {
            let norm = HybridPhotoSearchEngine.normalizeForMatching(ocrText)
            self.normalizedOcrText = norm
            self.ocrWordSet = HybridPhotoSearchEngine.extractOcrWordSet(norm)
        }
    }
}

@ModelActor
private actor PhotoIndexStorageActor {
    func loadAllRecords() -> [IndexedPhotoRecord] {
        let descriptor = FetchDescriptor<PhotoEmbedding>()
        let rows = (try? modelContext.fetch(descriptor)) ?? []
        return rows.map { row in
            IndexedPhotoRecord(
                id: row.id,
                modelSignature: row.modelSignature,
                vector: PhotoEmbedding.decodeVector(row.embeddingData),
                ocrText: row.ocrText
            )
        }
    }

    func upsertRecord(id: String, modelSignature: String, vector: [Float], ocrText: String) {
        let encoded = PhotoEmbedding.encodeVector(vector)
        var descriptor = FetchDescriptor<PhotoEmbedding>(
            predicate: #Predicate<PhotoEmbedding> { item in
                item.id == id
            }
        )
        descriptor.fetchLimit = 1

        if let existing = (try? modelContext.fetch(descriptor))?.first {
            existing.modelSignature = modelSignature
            existing.embeddingData = encoded
            existing.ocrText = ocrText
            existing.updatedAt = Date()
        } else {
            let newItem = PhotoEmbedding(
                id: id,
                modelSignature: modelSignature,
                embeddingData: encoded,
                ocrText: ocrText
            )
            modelContext.insert(newItem)
        }

        try? modelContext.save()
    }

    /// 다수 레코드를 백그라운드 컨텍스트에서 단일 IN 쿼리 + 단일 SQLite 트랜잭션으로 일괄 저장
    func upsertRecordsBatch(_ records: [IndexedPhotoRecord]) {
        guard !records.isEmpty else { return }
        let now = Date()
        let batchIds = records.map(\.id)
        let descriptor = FetchDescriptor<PhotoEmbedding>(
            predicate: #Predicate<PhotoEmbedding> { item in
                batchIds.contains(item.id)
            }
        )
        let existingRows = (try? modelContext.fetch(descriptor)) ?? []
        var existingById = Dictionary<String, PhotoEmbedding>(minimumCapacity: existingRows.count)
        for row in existingRows {
            existingById[row.id] = row
        }

        for rec in records {
            let encoded = PhotoEmbedding.encodeVector(rec.vector)
            if let existing = existingById[rec.id] {
                existing.modelSignature = rec.modelSignature
                existing.embeddingData = encoded
                existing.ocrText = rec.ocrText
                existing.updatedAt = now
            } else {
                let newItem = PhotoEmbedding(
                    id: rec.id,
                    modelSignature: rec.modelSignature,
                    embeddingData: encoded,
                    ocrText: rec.ocrText
                )
                modelContext.insert(newItem)
                existingById[rec.id] = newItem
            }
        }
        try? modelContext.save()
    }

    func deleteRecord(id: String) {
        var descriptor = FetchDescriptor<PhotoEmbedding>(
            predicate: #Predicate<PhotoEmbedding> { item in
                item.id == id
            }
        )
        descriptor.fetchLimit = 1

        if let existing = (try? modelContext.fetch(descriptor))?.first {
            modelContext.delete(existing)
            try? modelContext.save()
        }
    }

    func deleteOrphanedRecords(activePhotoIds: [String]) {
        let activeSet = Set(activePhotoIds)
        let descriptor = FetchDescriptor<PhotoEmbedding>()
        let rows = (try? modelContext.fetch(descriptor)) ?? []

        var changed = false
        for row in rows where !activeSet.contains(row.id) {
            modelContext.delete(row)
            changed = true
        }
        if changed {
            try? modelContext.save()
        }
    }
}

/// 기존 호출부 호환을 유지하면서 모든 SwiftData I/O를 백그라운드 @ModelActor로 위임하는 Sendable 파사드
struct PhotoIndexStorageManager: Sendable {
    private let actor: PhotoIndexStorageActor

    @MainActor
    init(modelContainer: ModelContainer = MainView.modelContainer) {
        self.actor = PhotoIndexStorageActor(modelContainer: modelContainer)
    }

    nonisolated func loadAllRecords() async -> [IndexedPhotoRecord] {
        await actor.loadAllRecords()
    }

    nonisolated func upsertRecord(id: String, modelSignature: String, vector: [Float], ocrText: String) async {
        await actor.upsertRecord(id: id, modelSignature: modelSignature, vector: vector, ocrText: ocrText)
    }

    nonisolated func upsertRecordsBatch(_ records: [IndexedPhotoRecord]) async {
        await actor.upsertRecordsBatch(records)
    }

    nonisolated func deleteRecord(id: String) async {
        await actor.deleteRecord(id: id)
    }

    nonisolated func deleteOrphanedRecords(activePhotoIds: [String]) async {
        await actor.deleteOrphanedRecords(activePhotoIds: activePhotoIds)
    }
}
