//
//  AppStorageManager.swift
//  Graphos
//
//  Created by Potatostore on 7/15/26.
//  Round-5 최적화: 공유 mainContext 사용 + updateLabels 중복 insert 제거
//

import SwiftData
import Foundation

@MainActor
struct AppStorageManager {
    private var modelContext: ModelContext { MainView.modelContainer.mainContext }

    func loadAllLabels() async -> [Label] {
        let fetchDescriptor = FetchDescriptor<Label>()
        return (try? modelContext.fetch(fetchDescriptor)) ?? []
    }

    private func fetchExistingLabel(id: String) -> Label? {
        var fetchDescriptor = FetchDescriptor<Label>(
            predicate: #Predicate<Label> { label in
                label.id == id
            }
        )
        fetchDescriptor.fetchLimit = 1
        return (try? modelContext.fetch(fetchDescriptor))?.first
    }

    func findByPhotoId(id: String) async -> Label {
        fetchExistingLabel(id: id) ?? Label(id: id)
    }

    func saveLabel(label: Label) async {
        if fetchExistingLabel(id: label.id) == nil {
            modelContext.insert(label)
        }
        try? modelContext.save()
    }

    func updateLabels(id: String, labels: [String]) async {
        if let existing = fetchExistingLabel(id: id) {
            existing.labels = labels
        } else {
            let newLabel = Label(id: id, labels: labels)
            modelContext.insert(newLabel)
        }
        try? modelContext.save()
    }

    func deleteLabels(id: String) async {
        if let existing = fetchExistingLabel(id: id) {
            modelContext.delete(existing)
            try? modelContext.save()
        }
    }

    func deleteOrphanedLabels(activatePhotoIds: [String]) async {
        let allLabels = await loadAllLabels()
        let photoIds = Set(activatePhotoIds)
        let orphanedLabels = allLabels.filter { !photoIds.contains($0.id) }
        guard !orphanedLabels.isEmpty else { return }

        for label in orphanedLabels {
            modelContext.delete(label)
        }
        try? modelContext.save()
    }
}
