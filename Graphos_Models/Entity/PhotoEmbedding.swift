//
//  PhotoEmbedding.swift
//  Graphos
//
//  온디바이스 SigLIP 2 이미지 임베딩 벡터(Float16 2B/dim 압축 저장 + 기존 Float32 무중단 호환)와
//  Vision OCR 텍스트를 SwiftData에 영구 저장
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

    // 4바이트 매직 헤더("GF16")로 Float16 저장을 식별 -> 기존 Float32 레코드와 100% 무중단 호환
    private nonisolated static let fp16Magic: [UInt8] = [0x47, 0x46, 0x31, 0x36]

    /// L2 정규화 벡터([-1, 1])를 Float16(2B/dim)으로 저장해 SQLite DB 크기·디스크 I/O·로드 시간을 50% 절감
    nonisolated static func encodeVector(_ vector: [Float]) -> Data {
        guard !vector.isEmpty else { return Data() }
        var f16 = [Float16](repeating: 0, count: vector.count)
        for i in 0..<vector.count {
            f16[i] = Float16(vector[i])
        }
        var data = Data(capacity: 4 + f16.count * MemoryLayout<Float16>.stride)
        data.append(contentsOf: fp16Magic)
        f16.withUnsafeBytes { data.append(contentsOf: $0) }
        return data
    }

    nonisolated static func decodeVector(_ data: Data) -> [Float] {
        guard !data.isEmpty else { return [] }
        // 신규 Float16 포맷 디코딩 (Data 슬라이스 안전을 위해 startIndex 기준 접근)
        let base = data.startIndex
        if data.count >= 6,
           data[base] == fp16Magic[0], data[base + 1] == fp16Magic[1],
           data[base + 2] == fp16Magic[2], data[base + 3] == fp16Magic[3] {
            let payloadBytes = data.count - 4
            let count = payloadBytes / MemoryLayout<Float16>.stride
            guard count > 0 else { return [] }
            var f16 = [Float16](repeating: 0, count: count)
            let payloadStart = base + 4
            _ = f16.withUnsafeMutableBytes { dest in
                data.copyBytes(to: dest, from: payloadStart..<(payloadStart + count * MemoryLayout<Float16>.stride))
            }
            var result = [Float](repeating: 0, count: count)
            for i in 0..<count {
                result[i] = Float(f16[i])
            }
            return result
        }

        // 기존 Float32 포맷 호환 디코딩
        let count = data.count / MemoryLayout<Float>.stride
        guard count > 0 else { return [] }
        var result = [Float](repeating: 0, count: count)
        _ = result.withUnsafeMutableBytes { dest in
            data.copyBytes(to: dest)
        }
        return result
    }
}
