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

    private static let documentIntentKeywords: [String] = [
        "영수증", "필기", "메모", "문서", "캡처", "노트", "악보", "타브", "공부",
        "수학", "행렬", "코드", "책", "표", "글", "티켓", "쿠폰", "기프티콘",
        "시험", "과제", "레포트", "일정", "시간표", "달력", "명함", "간판", "메뉴",
        "pdf", "note", "doc", "receipt", "screen", "code", "tab", "sheet", "text"
    ]

    /// 한국어 조사 접미사 제거(어간 2글자 이상 유지) — OCR 키워드 매칭 정밀도 향상
    private nonisolated static func stripKoreanParticle(_ token: String) -> String {
        let suffixes = ["에서", "으로", "까지", "부터", "처럼", "은", "는", "이", "가", "을", "를", "의", "에", "로", "와", "과", "도", "만"]
        for suffix in suffixes {
            if token.hasSuffix(suffix) {
                let stem = String(token.dropLast(suffix.count))
                if stem.count >= 2 {
                    return stem
                }
            }
        }
        return token
    }

    /// SigLIP 2 임베딩 코사인 유사도 + 코퍼스 IDF 기반 OCR 정밀 일치 + 수동 태그 일치를 결합해 반환
    nonisolated static func rank(
        query: String,
        queryEmbedding: [Float]?,
        candidates: [SearchCandidate],
        recordsById: [String: IndexedPhotoRecord],
        maxResults: Int = 40
    ) -> [SearchHit] {
        let normalizedQuery = query
            .precomposedStringWithCanonicalMapping
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        guard !normalizedQuery.isEmpty else { return [] }

        let rawTokens = normalizedQuery
            .split(whereSeparator: { $0.isWhitespace || $0 == "," })
            .map(String.init)
            .filter { !$0.isEmpty }

        // 3어절 이상 시각 묘사 문장("기타를 들고 있는 사람" 등)은 원문 전체가 OCR에 그대로 들어있는 경우만 OCR 통과
        let isDescriptiveSentence = rawTokens.count >= 3
        let isDocumentQuery = documentIntentKeywords.contains(where: { normalizedQuery.contains($0) })
        let stemTokens = Array(
            Set(rawTokens.map { stripKoreanParticle($0) }.filter { $0.count >= 2 })
        )

        // 코퍼스 전체 OCR 기반 자동 IDF(희귀도) 계산 — 하드코딩 불용어 사전 없이 흔한 단어를 수학적으로 배제
        var ocrDocsCount = 0
        var docFreq: [String: Int] = [:]
        if !isDescriptiveSentence, !stemTokens.isEmpty {
            for item in candidates {
                guard let ocr = recordsById[item.id]?.ocrText, !ocr.isEmpty else { continue }
                ocrDocsCount += 1
                let lower = ocr.lowercased()
                for tok in stemTokens where lower.contains(tok) {
                    docFreq[tok, default: 0] += 1
                }
            }
        }

        // 흔한 단어(보관함 OCR 사진 중 >15%에 등장)는 IDF가 낮아 자동 제외됨
        let rareKeywordTokens: [String]
        if ocrDocsCount >= 10 {
            let totalF = Float(ocrDocsCount + 1)
            rareKeywordTokens = stemTokens.filter { tok in
                let df = Float(docFreq[tok, default: 0] + 1)
                let idf = log(totalF / df)
                return idf >= 1.85
            }
        } else {
            rareKeywordTokens = stemTokens
        }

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
            //    - 전체 검색어(2글자 이상)가 원문 그대로 포함된 경우: 희귀 구문이면 통과
            //    - 1~2어절 키워드 검색: 높은 IDF를 가진 희귀 핵심어가 전부 포함된 경우만 통과
            //    - 3어절 이상 시각 묘사 문장: 부분 단어 OCR 매칭 전면 차단 (메모지 오탐 방지)
            let ocrLower = record?.ocrText.lowercased() ?? ""
            var ocrScore: Float = 0
            var ocrMatched = false
            if !ocrLower.isEmpty {
                if normalizedQuery.count >= 2, ocrLower.contains(normalizedQuery) {
                    // 단일 흔한 단어("있는" 등)가 단독으로 전체 일치하는 것도 IDF로 방어
                    let isRareWholeQuery: Bool
                    if isDescriptiveSentence || ocrDocsCount < 10 || stemTokens.count > 1 {
                        isRareWholeQuery = true
                    } else if let only = stemTokens.first {
                        let df = Float(docFreq[only, default: 0] + 1)
                        isRareWholeQuery = log(Float(ocrDocsCount + 1) / df) >= 1.4
                    } else {
                        isRareWholeQuery = false
                    }
                    if isRareWholeQuery {
                        ocrScore = 0.22
                        ocrMatched = true
                    }
                } else if !isDescriptiveSentence,
                          !rareKeywordTokens.isEmpty,
                          rareKeywordTokens.count == stemTokens.count,
                          rareKeywordTokens.allSatisfy({ ocrLower.contains($0) }) {
                    ocrScore = 0.16
                    ocrMatched = true
                }
            }

            // 3) 사용자 수동 태그 매칭 (옛 Vision 자동 라벨의 부분 문자열 오탐 방지를 위해 정확 일치 우선)
            let lowerLabels = item.labels.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            var tagScore: Float = 0
            var tagMatched = false
            if !lowerLabels.isEmpty {
                if lowerLabels.contains(normalizedQuery) {
                    tagScore = 0.28
                    tagMatched = true
                } else if !isDescriptiveSentence,
                          !stemTokens.isEmpty,
                          stemTokens.allSatisfy({ tok in lowerLabels.contains(tok) }) {
                    tagScore = 0.20
                    tagMatched = true
                }
            }

            // 2.5) 밀집 텍스트 문서/필기(굿노트·메모·캡처) 오탐 억제:
            //      사진에 글자가 빽빽한데(>=45자) 검색어가 문서 의도도 아니고 OCR에도 안 걸렸다면
            //      시각 사물("타이어", "기타" 등) 검색에 필기/캡처가 끼지 않도록 소폭 감점
            var adjustedVisualScore = visualScore
            if hasVisual, !ocrMatched, !isDocumentQuery, ocrLower.count >= 45 {
                adjustedVisualScore -= 0.024
            }

            if hasVisual || ocrMatched || tagMatched {
                scored.append(
                    SearchHit(
                        photoId: item.id,
                        totalScore: adjustedVisualScore + ocrScore + tagScore,
                        visualScore: adjustedVisualScore,
                        ocrMatched: ocrMatched,
                        tagMatched: tagMatched
                    )
                )
            }
        }

        // SO400M-384 실측 분포 기반 고정밀 컷오프:
        // - absFloor = 0.112: 짧은 단일 명사("타이어" 0.117 등)는 살리면서 저신뢰 노이즈 차단
        // - maxVisualScore - 0.026: 1등 정답 대비 크게 떨어지는 약한 연관 사진 차단
        // - mean + 2.6 * std: 사용자 보관함 전체 분포 대비 통계적으로 명확한 상위 사진만 통과
        let absFloor: Float = 0.112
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
            zFloor = mean + 2.6 * std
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
