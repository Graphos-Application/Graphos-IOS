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
