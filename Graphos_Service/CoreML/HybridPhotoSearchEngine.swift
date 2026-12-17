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

    /// OCR 문자열을 공백·구두점 기준 단어 집합으로 분해 (부분 문자열 오탐 예: "기타이어"->"타이어" 원천 차단)
    private nonisolated static func extractOcrWordSet(_ ocrLower: String) -> Set<String> {
        let separators = CharacterSet.alphanumerics.inverted
        let raw = ocrLower.components(separatedBy: separators).filter { $0.count >= 2 }
        var out = Set<String>()
        out.reserveCapacity(raw.count * 2)
        for w in raw {
            out.insert(w)
            let stem = stripKoreanParticle(w)
            if stem.count >= 2 {
                out.insert(stem)
            }
        }
        return out
    }

    private nonisolated static func ocrMatchesToken(_ token: String, wordSet: Set<String>) -> Bool {
        if wordSet.contains(token) { return true }
        // 3글자 이상 브랜드/복합어 접두사("스타벅스" in "스타벅스커피")만 허용, 중간 부분문자열은 금지
        if token.count >= 3 {
            return wordSet.contains(where: { $0.hasPrefix(token) })
        }
        return false
    }

    /// SigLIP 2 임베딩 코사인 유사도 + 코퍼스 IDF 기반 OCR 정밀 일치 + 수동 태그 + 시각 문서 게이트 결합
    nonisolated static func rank(
        query: String,
        queryEmbedding: [Float]?,
        candidates: [SearchCandidate],
        recordsById: [String: IndexedPhotoRecord],
        documentPrototypeEmbedding: [Float]? = nil,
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

        // 코퍼스 전체 OCR 기반 자동 IDF(희귀도) 계산 — 단어 경계 매칭 + 하드코딩 불용어 제거
        var ocrDocsCount = 0
        var docFreq: [String: Int] = [:]
        var ocrWordSetsById: [String: Set<String>] = [:]
        if !stemTokens.isEmpty {
            for item in candidates {
                guard let ocr = recordsById[item.id]?.ocrText, !ocr.isEmpty else { continue }
                ocrDocsCount += 1
                let wordSet = extractOcrWordSet(ocr.lowercased())
                ocrWordSetsById[item.id] = wordSet
                if !isDescriptiveSentence {
                    for tok in stemTokens where ocrMatchesToken(tok, wordSet: wordSet) {
                        docFreq[tok, default: 0] += 1
                    }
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

            // 2) Vision OCR 정밀 텍스트 매칭 (단어 경계 일치 + 코퍼스 IDF 필터)
            //    - 중간 부분 문자열 오탐(예: "데이터이어" -> "타이어") 원천 차단
            //    - 3어절 이상 시각 묘사 문장: 원문 전체가 그대로 포함된 경우만 허용
            //    - 1~2어절 키워드 검색: 단어 경계(또는 3자+ 접두) 일치 + 높은 IDF일 때만 허용
            let ocrLower = record?.ocrText.lowercased() ?? ""
            let ocrWords = ocrWordSetsById[item.id] ?? []
            var ocrScore: Float = 0
            var ocrMatched = false
            if !ocrLower.isEmpty {
                if isDescriptiveSentence {
                    if normalizedQuery.count >= 4, ocrLower.contains(normalizedQuery) {
                        ocrScore = 0.22
                        ocrMatched = true
                    }
                } else if !rareKeywordTokens.isEmpty,
                          rareKeywordTokens.count == stemTokens.count,
                          rareKeywordTokens.allSatisfy({ ocrMatchesToken($0, wordSet: ocrWords) }) {
                    ocrScore = 0.18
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

            // 2.5) 문서/필기/스크린샷 오탐 이중 차단 게이트 (OCR 밀집도 + 시각 임베딩 프로토타입):
            //      검색어가 문서 의도도 아니고 OCR에도 안 걸렸다면,
            //      (a) 글자가 빽빽한 사진(>=45자) 또는
            //      (b) OCR이 덜 잡힌 손글씨/수학 필기라도 AI 자체가 "문서/필기"로 강하게 인식(docSim >= 0.132 & docSim > visualScore + 0.015)하면
            //      시각 사물("타이어", "기타" 등) 검색에 끼지 않도록 억제
            var adjustedVisualScore = visualScore
            if hasVisual, !ocrMatched, !isDocumentQuery {
                var isVisualDocument = false
                if let docProto = documentPrototypeEmbedding,
                   let pVec = record?.vector,
                   docProto.count == queryDim,
                   pVec.count == queryDim {
                    var docSim: Float = 0
                    vDSP_dotpr(docProto, 1, pVec, 1, &docSim, vDSP_Length(queryDim))
                    if docSim >= 0.132 && docSim > visualScore + 0.015 {
                        isVisualDocument = true
                    }
                }
                if isVisualDocument {
                    adjustedVisualScore -= 0.032
                } else if ocrLower.count >= 45 {
                    adjustedVisualScore -= 0.024
                }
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

        // SO400M-384 v5 Model Soup 실측 아이폰 사진 분포 기반 컷오프 (정답 평균 0.176 / 없는 검색어 최악 오답 0.1061 / 굿노트-타이어 0.061):
        // - absFloor = 0.120: 없는 검색어 최악 오답(0.1061) 대비 넉넉한 안전 마진(+0.014) 확보, 실전 정답(0.16~0.185) 100% 보존
        // - maxVisualScore - 0.026: 1등 정답 대비 크게 떨어지는 약한 연관 사진 차단
        // - mean + 2.6 * std: 사용자 보관함 전체 분포 대비 통계적으로 명확한 상위 사진만 통과
        let absFloor: Float = 0.120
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
