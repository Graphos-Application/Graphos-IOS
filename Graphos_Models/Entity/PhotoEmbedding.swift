//
//  PhotoEmbedding.swift
//  Graphos
//
//  온디바이스 SigLIP 2 이미지 임베딩 벡터와 Vision OCR 텍스트를 SwiftData에 영구 저장
//

import Foundation
import SwiftData

@Model
final class PhotoEmbedding {
    @Attribute(.unique) var id: String
    var modelSignature: String
    var embeddingData: Data
    var ocrText: String
    var updatedAt: Date

    init(
        id: String,
        modelSignature: String,
        embeddingData: Data,
        ocrText: String = "",
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.modelSignature = modelSignature
        self.embeddingData = embeddingData
        self.ocrText = ocrText
        self.updatedAt = updatedAt
    }

    nonisolated static func encodeVector(_ vector: [Float]) -> Data {
        vector.withUnsafeBytes { Data($0) }
    }

    nonisolated static func decodeVector(_ data: Data) -> [Float] {
        let count = data.count / MemoryLayout<Float>.stride
        guard count > 0 else { return [] }
        var result = [Float](repeating: 0, count: count)
        _ = result.withUnsafeMutableBytes { dest in
            data.copyBytes(to: dest)
        }
        return result
    }
}
