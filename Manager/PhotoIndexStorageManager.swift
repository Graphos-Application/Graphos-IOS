//
//  PhotoIndexStorageManager.swift
//  Graphos
//
//  SwiftData에 저장된 SigLIP 2 이미지 임베딩 및 OCR 텍스트 CRUD 관리
//

import Foundation
import SwiftData

struct IndexedPhotoRecord: Sendable {
    let id: String
    let modelSignature: String
    let vector: [Float]
    let ocrText: String
    /// 검색 시 매번 전체 라이브러리 NFKC/토큰화를 반복하지 않도록 생성 시 1회 캐싱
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

@MainActor
struct PhotoIndexStorageManager {
    private let modelContext: ModelContext = ModelContext(MainView.modelContainer)

    func loadAllRecords() async -> [IndexedPhotoRecord] {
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

    func upsertRecord(id: String, modelSignature: String, vector: [Float], ocrText: String) async {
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

    /// 다수 레코드를 단일 IN 쿼리 + 단일 SQLite 트랜잭션으로 일괄 저장 (N+1 fetch 및 장당 fsync 제거)
    func upsertRecordsBatch(_ records: [IndexedPhotoRecord]) async {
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

    func deleteRecord(id: String) async {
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

    func deleteOrphanedRecords(activePhotoIds: [String]) async {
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
