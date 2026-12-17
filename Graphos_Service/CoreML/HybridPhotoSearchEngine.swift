//
//  HybridPhotoSearchEngine.swift
//  Graphos
//
//  온디바이스 SigLIP 2 임베딩 코사인 유사도(Accelerate vDSP) + Vision OCR 텍스트 + 사용자 수동 태그
//  3중 하이브리드 검색 엔진 (100% 오프라인, 제3자 정밀 감사 P0/P1 전 항목 반영)
//  - P0-2 해결: 상위 꼬리를 제외한 강건 배경 통계(하위 75% Trimmed Mean/Std)로 다수 정답 쿼리(15~40%) 자폭 방지
//  - P0-3 해결: 문서 게이트 감점 후 adjustedVisualScore 기준으로 maxVisualScore/배경 통계 산출
//  - P0-4 해결: OCR IDF 문서 수>=20 + df/N<=0.20 비율 필터 + 다어절 "전체 포함 & 1개 이상 희귀" 완화
//  - P1-1~P1-5 해결: 명령형 어미 공용 제거, 1글자 문서 키워드 오탐 방지 + 누락 키워드 대폭 보강,
//                    한국어 복합어/띄어쓰기/원형보존 조사 매칭 + NFKC 정규화 + 1등 이상치 캡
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

    struct SearchCalibration: Sendable {
        let absFloor: Float
        let docSimFloor: Float
        let topDropMargin: Float

        nonisolated static func forEmbeddingDim(_ dim: Int) -> SearchCalibration {
            // SO400M/Large(>=1024d) 실측 v5/v6 분포 vs 경량 Base(<=768d) 분포 대응
            if dim >= 1024 {
                return SearchCalibration(absFloor: 0.120, docSimFloor: 0.132, topDropMargin: 0.026)
            } else {
                return SearchCalibration(absFloor: 0.116, docSimFloor: 0.128, topDropMargin: 0.028)
            }
        }
    }

    // 2글자 이상 문서/화면/학습 의도 키워드 (부분 일치 안전)
    private static let documentIntentSubstrings: [String] = [
        "영수증", "필기", "메모", "문서", "캡처", "노트", "악보", "타브", "공부",
        "수학", "행렬", "코드", "티켓", "쿠폰", "기프티콘", "시험", "과제", "레포트",
        "일정", "시간표", "달력", "명함", "간판", "메뉴", "메뉴판", "칠판", "화이트보드",
        "포스터", "화면", "모니터", "스크린샷", "스샷", "카톡", "카카오톡", "문자",
        "강의", "슬라이드", "논문", "교재", "전공서적", "회로도", "브레드보드", "도면",
        "차트", "그래프", "다이어그램", "여권", "신분증", "송장", "택배", "처방전",
        "계약서", "서류", "바코드", "지도", "노선도", "안내문", "공지",
        "pdf", "ppt", "note", "receipt", "screenshot", "screen", "code", "sheet", "text", "chart", "diagram"
    ]

    // 1~3자 짧거나 모호한 키워드는 단어 경계 정확 일치만 허용 ("산책"->"책", "표정"->"표", "글램핑"->"글", "table"->"tab" 오탐 차단)
    private static let documentIntentExactTokens: Set<String> = [
        "책", "표", "글", "qr", "doc", "tab"
    ]

    // 한국어 시각 묘사 문장 판별용 용언/관형형 토큰 (단순 "강남 스타벅스 영수증" 3명사 쿼리와 구분)
    private static let descriptiveVerbMarkers: [String] = [
        "있는", "하는", "되는", "먹는", "먹고", "입은", "입고", "들고", "타고",
        "찍은", "앉아", "서있", "걷는", "뛰는", "웃는", "보는", "쓰고", "자는", "노는"
    ]

    /// 안전한 조사 제거: 원형을 버리지 않고 2글자 이상 조사 우선 제거 + "고양이/떡볶이/제주도" 같은 명사 훼손 방어
    private nonisolated static func stripKoreanParticleStrict(_ token: String) -> String {
        let twoCharParticles = ["에서", "으로", "까지", "부터", "처럼", "에는", "에도", "에게", "이나"]
        for suffix in twoCharParticles {
            if token.hasSuffix(suffix), token.count - suffix.count >= 2 {
                return String(token.dropLast(suffix.count))
            }
        }
        // 1글자 조사는 4글자 이상이거나 비명사성 조사("은/는/을/를/의/와/과/만")일 때만 제거 ("고양이/떡볶이/제주도/테헤란로" 보호)
        let safeOneCharParticles = ["은", "는", "을", "를", "의", "와", "과", "만"]
        for suffix in safeOneCharParticles {
            if token.hasSuffix(suffix), token.count - suffix.count >= 2 {
                return String(token.dropLast(suffix.count))
            }
        }
        return token
    }

    private nonisolated static func normalizeForMatching(_ s: String) -> String {
        s.precomposedStringWithCompatibilityMapping // NFKC: 전각 ３Ｄ/ＡＢＣ -> 3d/abc 통일
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
    }

    /// OCR 문자열을 단어 집합(원형 + 안전 조사제거형)과 공백제거 컴팩트 문자열로 분해
    private nonisolated static func extractOcrWordSet(_ ocrNorm: String) -> Set<String> {
        let separators = CharacterSet.alphanumerics.inverted
        let raw = ocrNorm.components(separatedBy: separators).filter { $0.count >= 2 }
        var out = Set<String>()
        out.reserveCapacity(raw.count * 2)
        for w in raw {
            out.insert(w)
            let stem = stripKoreanParticleStrict(w)
            if stem.count >= 2, stem != w {
                out.insert(stem)
            }
        }
        return out
    }

    /// 정밀 OCR 토큰 매칭:
    /// - 원형 또는 안전 어간 정확 일치
    /// - 3글자 이상: 접두사 일치("스타벅스" in "스타벅스커피")
    /// - 4글자 이상: 접미사 일치("아메리카노" in "아이스아메리카노", "영수증" in "현금영수증") — 3자 "타이어" in "기타이어"는 여전히 차단!
    private nonisolated static func ocrMatchesToken(raw: String, stem: String, wordSet: Set<String>) -> Bool {
        if wordSet.contains(raw) || wordSet.contains(stem) { return true }
        let key = stem.count >= 3 ? stem : raw
        if key.count >= 3 {
            if wordSet.contains(where: { $0.hasPrefix(key) }) { return true }
        }
        if key.count >= 4 {
            if wordSet.contains(where: { $0.hasSuffix(key) }) { return true }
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
        // 1) encodeSearchQuery와 동일한 명령형 어미 제거 선적용 ("스타벅스 찾아줘" -> "스타벅스")
        let cleanedCommand = GraphosCoreMLModelProvider.cleanSearchCommand(query)
        let normalizedQuery = normalizeForMatching(cleanedCommand)
        guard !normalizedQuery.isEmpty else { return [] }

        let rawTokens = normalizedQuery
            .split(whereSeparator: { $0.isWhitespace || $0 == "," })
            .map(String.init)
            .filter { !$0.isEmpty }

        // 단순 3명사("강남 스타벅스 영수증")는 키워드 검색 유지, 용언/관형형 포함 또는 4어절 이상만 묘사 문장으로 분류
        let hasVerbMarker = rawTokens.contains(where: { tok in
            descriptiveVerbMarkers.contains(where: { tok.contains($0) })
        })
        let isDescriptiveSentence = hasVerbMarker || rawTokens.count >= 4

        // 1글자 키워드("책/표/글")는 단어 정확 일치만, 2글자+ 키워드는 부분 일치
        let isDocumentQuery = documentIntentSubstrings.contains(where: { normalizedQuery.contains($0) })
            || rawTokens.contains(where: { documentIntentExactTokens.contains($0) })

        // 원형과 안전 조사 제거형을 쌍으로 보존 ("고양이", "떡볶이" 훼손 방지)
        var tokenPairs: [(raw: String, stem: String)] = []
        var seenPairs = Set<String>()
        for raw in rawTokens where raw.count >= 2 {
            let stem = stripKoreanParticleStrict(raw)
            let key = "\(raw)|\(stem)"
            if seenPairs.insert(key).inserted {
                tokenPairs.append((raw, stem))
            }
        }

        // 복합어 띄어쓰기 불일치 해결용 공백 제거 쿼리 ("3d 프린터" -> "3d프린터", "아이스 아메리카노" -> "아이스아메리카노")
        let compactQuery = rawTokens.count >= 2 ? rawTokens.joined() : ""

        // 코퍼스 전체 OCR 기반 자동 희귀도(DF 비율) 계산 — N>=20부터만 적용해 소규모 보관함 전멸 버그(P0-4) 제거
        var ocrDocsCount = 0
        var docFreq: [String: Int] = [:]
        var ocrNormById: [String: String] = [:]
        var ocrWordSetsById: [String: Set<String>] = [:]
        if !tokenPairs.isEmpty {
            for item in candidates {
                guard let rawOcr = recordsById[item.id]?.ocrText, !rawOcr.isEmpty else { continue }
                ocrDocsCount += 1
                let norm = normalizeForMatching(rawOcr)
                ocrNormById[item.id] = norm
                let wordSet = extractOcrWordSet(norm)
                ocrWordSetsById[item.id] = wordSet
                if !isDescriptiveSentence {
                    for pair in tokenPairs where ocrMatchesToken(raw: pair.raw, stem: pair.stem, wordSet: wordSet) {
                        docFreq[pair.raw, default: 0] += 1
                    }
                }
            }
        }

        // 보관함 OCR 사진이 20장 이상일 때만 전체의 20%를 초과하는 흔한 단어를 비희귀(common)로 판정
        let isTokenRare: (String) -> Bool = { rawTok in
            guard ocrDocsCount >= 20 else { return true }
            let df = docFreq[rawTok, default: 0]
            return Float(df) / Float(ocrDocsCount) <= 0.20
        }
        let hasAtLeastOneRareToken = tokenPairs.contains(where: { isTokenRare($0.raw) })

        let queryDim = queryEmbedding?.count ?? 0
        let calibration = SearchCalibration.forEmbeddingDim(queryDim > 0 ? queryDim : 1152)

        var scored: [SearchHit] = []
        scored.reserveCapacity(candidates.count)

        // P0-3 수정: 반드시 문서 게이트 페널티 적용 후의 adjustedVisualScore로 maxVisualScore와 배경 분포를 집계!
        var adjustedVisualScores: [Float] = []
        adjustedVisualScores.reserveCapacity(candidates.count)
        var maxVisualScore: Float = -1.0

        for item in candidates {
            let record = recordsById[item.id]

            // 1) SigLIP 2 시각-텍스트 코사인 유사도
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
            }

            // 2) Vision OCR 정밀 텍스트 매칭
            let ocrNorm = ocrNormById[item.id] ?? (record?.ocrText.isEmpty == false ? normalizeForMatching(record!.ocrText) : "")
            let ocrWords = ocrWordSetsById[item.id] ?? []
            var ocrScore: Float = 0
            var ocrMatched = false
            if !ocrNorm.isEmpty {
                if isDescriptiveSentence {
                    if normalizedQuery.count >= 4, ocrNorm.contains(normalizedQuery) {
                        ocrScore = 0.22
                        ocrMatched = true
                    }
                } else if !tokenPairs.isEmpty, hasAtLeastOneRareToken {
                    let allWordsMatched = tokenPairs.allSatisfy { pair in
                        ocrMatchesToken(raw: pair.raw, stem: pair.stem, wordSet: ocrWords)
                    }
                    if allWordsMatched {
                        ocrScore = 0.18
                        ocrMatched = true
                    } else if compactQuery.count >= 4 {
                        // 복합어 띄어쓰기 차이("3d 프린터" vs "3D프린터", "아이스 아메리카노" vs "아이스아메리카노") 구제
                        if ocrWords.contains(where: { $0 == compactQuery || $0.hasPrefix(compactQuery) || $0.hasSuffix(compactQuery) }) {
                            ocrScore = 0.18
                            ocrMatched = true
                        }
                    }
                }
            }

            // 3) 사용자 수동 태그 매칭 (원형 토큰 우선 비교 -> "고양이/떡볶이" 정상 매칭)
            let lowerLabels = item.labels.map { normalizeForMatching($0) }
            var tagScore: Float = 0
            var tagMatched = false
            if !lowerLabels.isEmpty {
                if lowerLabels.contains(normalizedQuery) || (!compactQuery.isEmpty && lowerLabels.contains(compactQuery)) {
                    tagScore = 0.28
                    tagMatched = true
                } else if !isDescriptiveSentence,
                          !tokenPairs.isEmpty,
                          tokenPairs.allSatisfy({ pair in lowerLabels.contains(pair.raw) || lowerLabels.contains(pair.stem) }) {
                    tagScore = 0.20
                    tagMatched = true
                }
            }

            // 2.5) 문서/필기/스크린샷 오탐 이중 차단 게이트 (시각 프로토타입 + OCR 밀집도)
            var adjustedVisualScore = visualScore
            if hasVisual, !ocrMatched, !isDocumentQuery {
                var isVisualDocument = false
                if let docProto = documentPrototypeEmbedding,
                   let pVec = record?.vector,
                   docProto.count == queryDim,
                   pVec.count == queryDim {
                    var docSim: Float = 0
                    vDSP_dotpr(docProto, 1, pVec, 1, &docSim, vDSP_Length(queryDim))
                    if docSim >= calibration.docSimFloor && docSim > visualScore + 0.015 {
                        isVisualDocument = true
                    }
                }
                if isVisualDocument {
                    adjustedVisualScore -= 0.032
                } else if ocrNorm.count >= 45 {
                    adjustedVisualScore -= 0.024
                }
            }

            if hasVisual {
                adjustedVisualScores.append(adjustedVisualScore)
                if adjustedVisualScore > maxVisualScore {
                    maxVisualScore = adjustedVisualScore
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

        // P0-2 + P1-5 수정:
        // 1) 하위 75% Trimmed 배경 통계(정답 꼬리 제외)로 강건한 배경 mean/std 추정 -> 다수 정답 쿼리(15~40%) 자폭 원천 차단!
        // 2) 보관함 크기 N에 비례한 z = min(3.2, 2.2 + 0.28 * log10(N))로 5,000장+ 극단값 오탐 방어
        // 3) 1등 이상치 캡(min(maxVisualScore, 0.205) - margin)으로 단일 초근접샷이 2~20등 정답을 자르는 현상 방지
        let absFloor = calibration.absFloor
        var zFloor: Float = absFloor
        let n = adjustedVisualScores.count
        if n >= 12 {
            let sorted = adjustedVisualScores.sorted()
            let bgCount = max(8, Int(Double(n) * 0.75))
            let bgSlice = Array(sorted.prefix(bgCount))

            var bgMean: Float = 0
            vDSP_meanv(bgSlice, 1, &bgMean, vDSP_Length(bgCount))
            var sumSqDiff: Float = 0
            for v in bgSlice {
                let d = v - bgMean
                sumSqDiff += d * d
            }
            let bgStd = max(0.008, sqrt(sumSqDiff / Float(bgCount)))
            let z = Float(min(3.2, 2.2 + 0.28 * log10(Double(n))))
            zFloor = bgMean + z * bgStd

            // 1등이 확실히 absFloor를 넘을 때 zFloor가 1등 자체를 잘라 0건이 되지 않도록 상한 보호
            if maxVisualScore >= absFloor {
                zFloor = min(zFloor, maxVisualScore - 0.006)
            }
        }

        let cappedTopDrop = min(maxVisualScore, 0.205) - calibration.topDropMargin
        let visualFloor: Float = max(absFloor, cappedTopDrop, zFloor)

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
