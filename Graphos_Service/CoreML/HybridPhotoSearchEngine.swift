//
//  HybridPhotoSearchEngine.swift
//  Graphos
//
//  온디바이스 SigLIP 2 임베딩 코사인 유사도(Accelerate vDSP) + Vision OCR 텍스트 + 사용자 수동 태그
//  3중 하이브리드 검색 엔진 (100% 오프라인, Apple Intelligence 불필요)
//

import Foundation
import Accelerate

struct HybridPhotoSearchEngine {
    struct SearchCandidate: Sendable {
        let id: String
        let labels: [String]
    }

    struct SearchHit: Sendable {
        let photoId: String
        let totalScore: Float
        let visualScore: Float
        let ocrMatched: Bool
        let tagMatched: Bool
    }

    /// SigLIP 2 임베딩 코사인 유사도 + OCR 부분 일치 + 수동 태그 일치를 결합해 관련도 순으로 반환
    nonisolated static func rank(
        query: String,
        queryEmbedding: [Float]?,
        candidates: [SearchCandidate],
        recordsById: [String: IndexedPhotoRecord],
        maxResults: Int = 80
    ) -> [SearchHit] {
        let normalizedQuery = query
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        guard !normalizedQuery.isEmpty else { return [] }

        let tokens = normalizedQuery
            .split(whereSeparator: { $0.isWhitespace || $0 == "," })
            .map(String.init)
            .filter { !$0.isEmpty }

        let queryDim = queryEmbedding?.count ?? 0
        var scored: [SearchHit] = []
        scored.reserveCapacity(candidates.count)

        var visualScores: [Float] = []
        visualScores.reserveCapacity(candidates.count)
        var maxVisualScore: Float = -1.0

        for item in candidates {
            let record = recordsById[item.id]

            // 1) SigLIP 2 시각-텍스트 코사인 유사도 (L2 정규화 벡터 -> 내적 = 코사인 유사도)
            var visualScore: Float = 0
            var hasVisual = false
            if let qVec = queryEmbedding,
               let pVec = record?.vector,
               queryDim > 0,
               pVec.count == queryDim {
                var dot: Float = 0
                vDSP_dotpr(qVec, 1, pVec, 1, &dot, vDSP_Length(queryDim))
                visualScore = dot
                hasVisual = true
                visualScores.append(dot)
                if dot > maxVisualScore {
                    maxVisualScore = dot
                }
            }

            // 2) Vision OCR 텍스트 매칭 (영수증/기프티콘/문서/간판 등)
            let ocrLower = record?.ocrText.lowercased() ?? ""
            var ocrScore: Float = 0
            var ocrMatched = false
            if !ocrLower.isEmpty {
                if ocrLower.contains(normalizedQuery) {
                    ocrScore = 0.24
                    ocrMatched = true
                } else if !tokens.isEmpty {
                    let hitTokens = tokens.filter { $0.count >= 2 && ocrLower.contains($0) }
                    if !hitTokens.isEmpty {
                        ocrScore = 0.16 * (Float(hitTokens.count) / Float(tokens.count))
                        ocrMatched = true
                    }
                }
            }

            // 3) 사용자 수동/기존 태그 매칭 (LabelEditingView에서 직접 편집한 태그)
            let lowerLabels = item.labels.map { $0.lowercased() }
            var tagScore: Float = 0
            var tagMatched = false
            if !lowerLabels.isEmpty {
                if lowerLabels.contains(where: { $0 == normalizedQuery }) {
                    tagScore = 0.30
                    tagMatched = true
                } else if lowerLabels.contains(where: { $0.contains(normalizedQuery) }) {
                    tagScore = 0.22
                    tagMatched = true
                } else if !tokens.isEmpty {
                    let hitTokens = tokens.filter { token in
                        lowerLabels.contains(where: { $0 == token || $0.contains(token) })
                    }
                    if !hitTokens.isEmpty {
                        tagScore = 0.18 * (Float(hitTokens.count) / Float(tokens.count))
                        tagMatched = true
                    }
                }
            }

            if hasVisual || ocrMatched || tagMatched {
                scored.append(
                    SearchHit(
                        photoId: item.id,
                        totalScore: visualScore + ocrScore + tagScore,
                        visualScore: visualScore,
                        ocrMatched: ocrMatched,
                        tagMatched: tagMatched
                    )
                )
            }
        }

        // SigLIP 2 학습 분포(logit_scale≈110, logit_bias≈-16) 기반 정밀 컷오프:
        // - cosine < 0.098: 학습된 매칭 확률 < 0.4% (실제 관련 없는 노이즈 컷)
        // - maxVisualScore - 0.032: 1등 정답 대비 크게 떨어지는 약한 연관 사진(예: 3D프린터 검색 시 일반 회로/부품) 차단
        // - mean + 2.0 * std: 사용자 보관함 전체 분포 대비 통계적으로 유의미한 상위 사진만 통과
        var zFloor: Float = 0.098
        if visualScores.count >= 15 {
            var mean: Float = 0
            vDSP_meanv(visualScores, 1, &mean, vDSP_Length(visualScores.count))
            var sumSqDiff: Float = 0
            for v in visualScores {
                let d = v - mean
                sumSqDiff += d * d
            }
            let std = sqrt(sumSqDiff / Float(visualScores.count))
            zFloor = mean + 2.0 * std
        }

        let visualFloor: Float = max(0.098, maxVisualScore - 0.032, zFloor)

        let filtered = scored.filter { hit in
            if hit.ocrMatched || hit.tagMatched {
                return true
            }
            return queryEmbedding != nil && hit.visualScore >= visualFloor
        }

        return filtered
            .sorted { $0.totalScore > $1.totalScore }
            .prefix(maxResults)
            .map { $0 }
    }
}
