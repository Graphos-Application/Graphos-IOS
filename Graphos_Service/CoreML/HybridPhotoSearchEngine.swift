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

    private static let koreanOcrStopwords: Set<String> = [
        "있는", "없는", "하는", "되는", "하고", "들고", "보고", "타고", "입고", "입은",
        "먹고", "먹는", "쓰고", "쓴", "찍은", "찍힌", "서있는", "앉아", "앉은", "걷는",
        "웃는", "사진", "이미지", "그림", "사람", "사람들", "남자", "여자", "친구", "아이",
        "모습", "장면", "배경", "풍경", "앞에", "뒤에", "옆에", "위에", "아래", "안에",
        "밖에", "에서", "으로", "같이", "함께", "같은", "다른", "많은", "작은", "좋은",
        "예쁜", "멋진", "검은", "하얀", "빨간", "파란", "노란", "초록"
    ]

    private static let visualSceneVerbs: Set<String> = [
        "있는", "없는", "들고", "타고", "입은", "입고", "먹는", "먹고",
        "찍은", "찍힌", "서있는", "앉은", "앉아", "걷는", "웃는", "하는", "보는", "보고"
    ]

    /// SigLIP 2 임베딩 코사인 유사도 + OCR 정밀 일치 + 수동 태그 일치를 결합해 관련도 순으로 반환
    nonisolated static func rank(
        query: String,
        queryEmbedding: [Float]?,
        candidates: [SearchCandidate],
        recordsById: [String: IndexedPhotoRecord],
        maxResults: Int = 40
    ) -> [SearchHit] {
        let normalizedQuery = query
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        guard !normalizedQuery.isEmpty else { return [] }

        let tokens = normalizedQuery
            .split(whereSeparator: { $0.isWhitespace || $0 == "," })
            .map(String.init)
            .filter { !$0.isEmpty }

        // "기타를 들고 있는 사람" 같은 시각 묘사 문장은 부분 OCR 단어("있는", "사람")로 메모지가 새지 않게 차단
        let isVisualSentence = tokens.count >= 3 || tokens.contains(where: { visualSceneVerbs.contains($0) })
        let meaningfulTokens = tokens.filter { $0.count >= 2 && !koreanOcrStopwords.contains($0) }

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

            // 2) Vision OCR 정밀 텍스트 매칭 (영수증/기프티콘/문서/간판 등)
            //    - 시각 묘사 문장: 전체 구문이 그대로 들어있는 경우에만 OCR 매칭 허용
            //    - 키워드 검색: 불용어를 제외한 핵심 토큰이 전부 포함된 경우에만 OCR 매칭 허용
            let ocrLower = record?.ocrText.lowercased() ?? ""
            var ocrScore: Float = 0
            var ocrMatched = false
            if !ocrLower.isEmpty {
                if ocrLower.contains(normalizedQuery) {
                    ocrScore = 0.24
                    ocrMatched = true
                } else if !isVisualSentence, !meaningfulTokens.isEmpty {
                    let allHit = meaningfulTokens.allSatisfy { ocrLower.contains($0) }
                    if allHit {
                        ocrScore = 0.16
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
                } else if !isVisualSentence, !meaningfulTokens.isEmpty {
                    let allHit = meaningfulTokens.allSatisfy { token in
                        lowerLabels.contains(where: { $0 == token || $0.contains(token) })
                    }
                    if allHit {
                        tagScore = 0.18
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

        // SigLIP 2 학습 분포(logit_scale≈110, logit_bias≈-16) 기반 고정밀 컷오프:
        // - cosine < 0.110: 약한 연관/배경 노이즈 차단
        // - maxVisualScore - 0.026: 1등 정답 대비 크게 떨어지는 유사 카테고리(예: 기타 사람 vs 타브 악보) 차단
        // - mean + 2.5 * std: 사용자 보관함 전체 분포 대비 최상위 유의미 사진만 통과
        let absFloor: Float = 0.110
        var zFloor: Float = absFloor
        if visualScores.count >= 15 {
            var mean: Float = 0
            vDSP_meanv(visualScores, 1, &mean, vDSP_Length(visualScores.count))
            var sumSqDiff: Float = 0
            for v in visualScores {
                let d = v - mean
                sumSqDiff += d * d
            }
            let std = sqrt(sumSqDiff / Float(visualScores.count))
            zFloor = mean + 2.5 * std
        }

        let visualFloor: Float = max(absFloor, maxVisualScore - 0.026, zFloor)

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
