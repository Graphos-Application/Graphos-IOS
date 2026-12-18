//
//  HybridPhotoSearchEngine.swift
//  Graphos
//
//  Round-7 전면 아키텍처 업그레이드:
//  - PhotoKit 네이티브 메타데이터 통합 (creationDate / isScreenshot / isFavorite, 0-마이그레이션)
//  - 0ms 메타데이터 전용 패스트패스 ("작년 여름", "어제", "스크린샷", "즐겨찾기")
//  - Apple Photos 방식 2-Tier 결과 (exactMatches 최대 300장 + 접힘형 relatedMatches 최대 60장)
//  - 전체 보관함 Q50/Q16 배경 통계 (날짜/스크린샷 필터 시 통계 자폭 차단)
//  - strongCount 조건부 top3VisualScore Adaptive Top-Drop + OOD zMax>=2.65 게이트
//  - 3-Tier isScreenshot 문서 게이트 (-0.032 / -0.026 / -0.018@80자, 이중 감점 차단)
//  - OCR/토큰화 4대 P0 사각지대 완전 해결 (1글자 명사 보호, 카테고리 메타명사 분리, iOS UI 불용어 30종, 희귀 부분/묘사문 소프트 부스트)
//

import Foundation
import Accelerate

struct HybridPhotoSearchEngine {
    struct SearchCandidate: Sendable {
        let id: String
        let labels: [String]
        let creationDate: Date?
        let isScreenshot: Bool
        let isFavorite: Bool

        nonisolated init(
            id: String,
            labels: [String],
            creationDate: Date? = nil,
            isScreenshot: Bool = false,
            isFavorite: Bool = false
        ) {
            self.id = id
            self.labels = labels
            self.creationDate = creationDate
            self.isScreenshot = isScreenshot
            self.isFavorite = isFavorite
        }
    }

    struct SearchHit: Sendable {
        let photoId: String
        let totalScore: Float
        let visualScore: Float
        let ocrMatched: Bool
        let tagMatched: Bool

        nonisolated init(
            photoId: String,
            totalScore: Float,
            visualScore: Float,
            ocrMatched: Bool,
            tagMatched: Bool
        ) {
            self.photoId = photoId
            self.totalScore = totalScore
            self.visualScore = visualScore
            self.ocrMatched = ocrMatched
            self.tagMatched = tagMatched
        }
    }

    struct SearchResult: Sendable {
        let exactMatches: [SearchHit]
        let relatedMatches: [SearchHit]
        let parsedQuery: ParsedSearchQuery
        let isMetadataOnly: Bool

        nonisolated init(
            exactMatches: [SearchHit],
            relatedMatches: [SearchHit],
            parsedQuery: ParsedSearchQuery,
            isMetadataOnly: Bool
        ) {
            self.exactMatches = exactMatches
            self.relatedMatches = relatedMatches
            self.parsedQuery = parsedQuery
            self.isMetadataOnly = isMetadataOnly
        }
    }

    struct SearchCalibration: Sendable {
        let absFloor: Float
        let docSimFloor: Float
        let topDropMargin: Float

        nonisolated init(absFloor: Float, docSimFloor: Float, topDropMargin: Float) {
            self.absFloor = absFloor
            self.docSimFloor = docSimFloor
            self.topDropMargin = topDropMargin
        }

        nonisolated static func forEmbeddingDim(_ dim: Int) -> SearchCalibration {
            // Round-6/7 실측 OOD/Doc 분포 기반 3단계 정밀 캘리브레이션:
            // - SO400M(>=1152d): TruePos 0.174 / MaxFP 0.103
            // - Large(1024d):    TruePos 0.169 / MaxFP 0.081~0.087 (Margin +0.083~+0.087)
            // - Base(<=768d):    TruePos 0.153 / MaxFP 0.098~0.104 (Margin +0.051~+0.054)
            if dim >= 1152 {
                return SearchCalibration(absFloor: 0.120, docSimFloor: 0.130, topDropMargin: 0.028)
            } else if dim >= 1024 {
                return SearchCalibration(absFloor: 0.112, docSimFloor: 0.124, topDropMargin: 0.032)
            } else {
                return SearchCalibration(absFloor: 0.114, docSimFloor: 0.124, topDropMargin: 0.030)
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

    // 다어절 OCR 매칭 시 실제 문서 본문에 찍히지 않는 카테고리 메타 명사 ("스타벅스 영수증" -> 본문은 "스타벅스" + "매출전표")
    private static let ocrCategoryMetaTokens: Set<String> = [
        "영수증", "필기", "메모", "문서", "캡처", "노트", "악보", "타브",
        "간판", "메뉴판", "화면", "스크린샷", "스샷", "카톡", "카카오톡",
        "문자", "슬라이드", "교재", "전표", "서류", "티켓", "쿠폰", "기프티콘",
        "명함", "포스터", "안내문", "공지", "사진", "이미지", "receipt", "note", "screenshot"
    ]

    // iOS 상태바/네비게이션 크롬 OCR 불용어 (단독 희귀 판정 제외; 단 "배터리/설정/알림/메시지" 등 검색 가능한 기능 명사는 보존!)
    private static let iosUIStopwords: Set<String> = [
        "오전", "오후", "lte", "5g", "wifi", "완료", "취소", "뒤로",
        "닫기", "공유", "편집", "삭제", "저장", "복사", "전송", "보내기",
        "확인", "다음", "이전", "사진", "오늘", "어제", "am", "pm"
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
        // 1글자 조사는 비명사성 조사("은/는/을/를/의/와/과/만")일 때만 제거 ("고양이/떡볶이/제주도/테헤란로" 보호)
        let safeOneCharParticles = ["은", "는", "을", "를", "의", "와", "과", "만"]
        for suffix in safeOneCharParticles {
            if token.hasSuffix(suffix), token.count - suffix.count >= 2 {
                return String(token.dropLast(suffix.count))
            }
        }
        return token
    }

    nonisolated static func normalizeForMatching(_ s: String) -> String {
        s.precomposedStringWithCompatibilityMapping // NFKC: 전각 ３Ｄ/ＡＢＣ -> 3d/abc 통일
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
    }

    /// OCR 문자열을 단어 집합(원형 + 안전 조사제거형)으로 분해 (IndexedPhotoRecord 생성 시 1회 캐싱)
    nonisolated static func extractOcrWordSet(_ ocrNorm: String) -> Set<String> {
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

    /// 기존 단일 배열 시그니처 호환 래퍼 (Tier 1 exactMatches 반환)
    nonisolated static func rank(
        query: String,
        queryEmbedding: [Float]?,
        candidates: [SearchCandidate],
        recordsById: [String: IndexedPhotoRecord],
        documentPrototypeEmbedding: [Float]? = nil,
        maxResults: Int = 300
    ) -> [SearchHit] {
        rankTwoTier(
            query: query,
            parsedQuery: nil,
            queryEmbedding: queryEmbedding,
            candidates: candidates,
            recordsById: recordsById,
            documentPrototypeEmbedding: documentPrototypeEmbedding,
            maxExactResults: maxResults,
            maxRelatedResults: 0
        ).exactMatches
    }

    /// Round-7 2-Tier + 네이티브 PhotoKit 메타데이터 + Adaptive Top-Drop + 4대 OCR 사각지대 보완 하이브리드 검색 엔진
    nonisolated static func rankTwoTier(
        query: String,
        parsedQuery: ParsedSearchQuery? = nil,
        queryEmbedding: [Float]?,
        candidates: [SearchCandidate],
        recordsById: [String: IndexedPhotoRecord],
        documentPrototypeEmbedding: [Float]? = nil,
        maxExactResults: Int = 300,
        maxRelatedResults: Int = 60,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> SearchResult {
        let parsed = parsedQuery ?? SearchQueryParser.parse(query, now: now, calendar: calendar)

        // 0) 0ms 메타데이터 전용 패스트패스 ("작년 여름", "어제", "스크린샷", "즐겨찾기" 등)
        if parsed.isMetadataOnly {
            let matched = candidates.filter { item in
                matchesHardMetadata(item, parsed: parsed)
            }
            .sorted { lhs, rhs in
                (lhs.creationDate ?? .distantPast) > (rhs.creationDate ?? .distantPast)
            }
            .prefix(maxExactResults)
            .map { item in
                SearchHit(
                    photoId: item.id,
                    totalScore: 1.0,
                    visualScore: 0.0,
                    ocrMatched: false,
                    tagMatched: false
                )
            }
            return SearchResult(
                exactMatches: Array(matched),
                relatedMatches: [],
                parsedQuery: parsed,
                isMetadataOnly: true
            )
        }

        let effectiveSemantic = parsed.semanticQuery.isEmpty ? parsed.cleanedCommand : parsed.semanticQuery
        let normalizedQuery = normalizeForMatching(effectiveSemantic)
        guard !normalizedQuery.isEmpty else {
            return SearchResult(exactMatches: [], relatedMatches: [], parsedQuery: parsed, isMetadataOnly: false)
        }

        let rawTokens = normalizedQuery
            .split(whereSeparator: { $0.isWhitespace || $0 == "," })
            .map(String.init)
            .filter { !$0.isEmpty }

        // P0 Blind Spot #1: 1글자 핵심 명사("꽃/차/빵/집/눈/개/책/별/산/강/물/비") 탈락 추적
        let droppedShortToken = rawTokens.contains(where: { $0.count == 1 })

        // 단순 3명사("강남 스타벅스 영수증")는 키워드 검색 유지, 용언/관형형 포함 또는 4어절 이상만 묘사 문장으로 분류
        let hasVerbMarker = rawTokens.contains(where: { tok in
            descriptiveVerbMarkers.contains(where: { tok.contains($0) })
        })
        let isDescriptiveSentence = hasVerbMarker || rawTokens.count >= 4

        // 1글자 키워드("책/표/글")는 단어 정확 일치만, 2글자+ 키워드는 부분 일치
        let isDocumentQuery = documentIntentSubstrings.contains(where: { normalizedQuery.contains($0) })
            || rawTokens.contains(where: { documentIntentExactTokens.contains($0) })
            || parsed.requireScreenshot
            || parsed.preferScreenshot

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

        // P0 Blind Spot #2: 카테고리 메타 명사 분리 ("스타벅스 영수증" -> content=["스타벅스"], hasMetaToken=true)
        let contentPairs = tokenPairs.filter { pair in
            !ocrCategoryMetaTokens.contains(pair.raw) && !ocrCategoryMetaTokens.contains(pair.stem)
        }
        let hasMetaToken = contentPairs.count < tokenPairs.count

        // 복합어 띄어쓰기 불일치 해결용 공백 제거 쿼리 ("3d 프린터" -> "3d프린터", "노란 꽃" -> "노란꽃")
        let compactQuery = rawTokens.count >= 2 ? rawTokens.joined() : ""

        // 코퍼스 전체 OCR 기반 자동 희귀도(DF 비율) 계산 — 캐싱된 ocrWordSet 재사용 (N>=20부터만 적용)
        var ocrDocsCount = 0
        var docFreq: [String: Int] = [:]
        if !tokenPairs.isEmpty {
            for item in candidates {
                guard let record = recordsById[item.id], !record.normalizedOcrText.isEmpty else { continue }
                ocrDocsCount += 1
                let wordSet = record.ocrWordSet
                for pair in tokenPairs where ocrMatchesToken(raw: pair.raw, stem: pair.stem, wordSet: wordSet) {
                    docFreq[pair.raw, default: 0] += 1
                }
            }
        }

        // P0 Blind Spot #3: iOS UI/타임스탬프 불용어는 절대 희귀 토큰이 될 수 없음
        let isTokenRare: (String) -> Bool = { rawTok in
            let stem = stripKoreanParticleStrict(rawTok)
            if iosUIStopwords.contains(rawTok) || iosUIStopwords.contains(stem) {
                return false
            }
            guard ocrDocsCount >= 20 else { return true }
            let df = docFreq[rawTok, default: 0]
            return Float(df) / Float(ocrDocsCount) <= 0.20
        }
        let isTokenVeryRare: (String) -> Bool = { rawTok in
            let stem = stripKoreanParticleStrict(rawTok)
            guard rawTok.count >= 3 else { return false }
            if iosUIStopwords.contains(rawTok) || iosUIStopwords.contains(stem) {
                return false
            }
            guard ocrDocsCount >= 20 else { return true }
            let df = docFreq[rawTok, default: 0]
            return Float(df) / Float(ocrDocsCount) <= 0.03
        }

        let hasAtLeastOneRareToken = tokenPairs.contains(where: { isTokenRare($0.raw) })
        let hasRareContentToken = contentPairs.contains(where: { isTokenRare($0.raw) })

        let queryDim = queryEmbedding?.count ?? 0
        let calibration = SearchCalibration.forEmbeddingDim(queryDim > 0 ? queryDim : 1152)

        // CRITICAL STAT BUG GUARD:
        // 배경 분포(Q50, Q16)는 반드시 '전체 보관함' 기준으로 계산하고,
        // 하드 메타데이터(날짜/스크린샷/즐겨찾기)는 eligible 후보 필터에만 적용!
        var globalAdjustedVisualScores: [Float] = []
        globalAdjustedVisualScores.reserveCapacity(candidates.count)

        var eligibleScored: [SearchHit] = []
        eligibleScored.reserveCapacity(candidates.count)
        // P0-5 해결: OOD zMax 게이트 및 컷오프 기준은 반드시 unboosted adjustedVisualScore로 계산 (softMetaBoost OOD 팽창 차단!)
        var eligibleBaseVisualScores: [Float] = []
        eligibleBaseVisualScores.reserveCapacity(candidates.count)
        var maxEligibleBaseVisualScore: Float = -1.0

        for item in candidates {
            let record = recordsById[item.id]
            let isEligible = matchesHardMetadata(item, parsed: parsed)

            // 1) SigLIP 2 시각-텍스트 코사인 유사도 (전체 보관함에 대해 계산 -> 편향 없는 Q50/Q16 확보)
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

            // 시각 문서 프로토타입 판정 (OCR 메타명사 매칭과 3-Tier 게이트에서 공용 사용)
            var isVisualDocument = false
            if hasVisual,
               let docProto = documentPrototypeEmbedding,
               let pVec = record?.vector,
               docProto.count == queryDim,
               pVec.count == queryDim {
                var docSim: Float = 0
                vDSP_dotpr(docProto, 1, pVec, 1, &docSim, vDSP_Length(queryDim))
                if docSim >= calibration.docSimFloor && docSim > visualScore + 0.015 {
                    isVisualDocument = true
                }
            }

            // 2) Vision OCR 정밀 텍스트 매칭 (4대 P0 사각지대 보완)
            let ocrNorm = record?.normalizedOcrText ?? ""
            let ocrWords = record?.ocrWordSet ?? []
            var ocrScore: Float = 0
            var ocrMatched = false
            var ocrSoftBoost: Float = 0

            if isEligible, !ocrNorm.isEmpty {
                if isDescriptiveSentence {
                    if normalizedQuery.count >= 4, ocrNorm.contains(normalizedQuery) {
                        ocrScore = 0.22
                        ocrMatched = true
                    } else {
                        // Blind Spot #4: 묘사 문장 속 고유명사/희귀 텍스트 소프트 가산점 (바이패스 없음)
                        let rareHit = contentPairs.contains { pair in
                            isTokenVeryRare(pair.raw) && ocrMatchesToken(raw: pair.raw, stem: pair.stem, wordSet: ocrWords)
                        }
                        if rareHit {
                            ocrSoftBoost = 0.015
                        }
                    }
                } else if droppedShortToken {
                    // P0-2 해결: 1글자 단독 쿼리("차/집/개/비/표/책/꽃")는 raw substring OCR 바이패스 완전 금지!
                    // 2어절 이상("노란 꽃" -> normalizedQuery 4자+)에서만 전체 구절/복합어 일치 허용 + 비불용어 가드
                    if rawTokens.count >= 2 && normalizedQuery.count >= 3 && (tokenPairs.isEmpty || hasAtLeastOneRareToken) {
                        if ocrNorm.contains(normalizedQuery) {
                            ocrScore = 0.18
                            ocrMatched = true
                        } else if compactQuery.count >= 3,
                                  ocrWords.contains(where: { $0 == compactQuery || $0.hasPrefix(compactQuery) || (compactQuery.count >= 4 && $0.hasSuffix(compactQuery)) }) {
                            ocrScore = 0.18
                            ocrMatched = true
                        }
                    }
                } else if !tokenPairs.isEmpty {
                    let allWordsMatched = hasAtLeastOneRareToken && tokenPairs.allSatisfy { pair in
                        ocrMatchesToken(raw: pair.raw, stem: pair.stem, wordSet: ocrWords)
                    }
                    if allWordsMatched {
                        ocrScore = 0.18
                        ocrMatched = true
                    } else if compactQuery.count >= 4,
                              hasAtLeastOneRareToken,
                              ocrWords.contains(where: { $0 == compactQuery || $0.hasPrefix(compactQuery) || $0.hasSuffix(compactQuery) }) {
                        ocrScore = 0.18
                        ocrMatched = true
                    } else if hasMetaToken,
                              !contentPairs.isEmpty,
                              hasRareContentToken,
                              (item.isScreenshot || isVisualDocument || ocrNorm.count >= 20),
                              contentPairs.allSatisfy({ pair in ocrMatchesToken(raw: pair.raw, stem: pair.stem, wordSet: ocrWords) }) {
                        // Blind Spot #2: "스타벅스 영수증" -> 문서/스크린샷에서 "스타벅스" 일치 시 구제
                        ocrScore = 0.16
                        ocrMatched = true
                    } else if tokenPairs.count >= 2 {
                        // 다어절 중 초희귀 토큰(df<=3%, 3자+, 비UI) 부분 일치 시 소프트 부스트 (바이패스 없음)
                        let veryRarePartial = contentPairs.contains { pair in
                            isTokenVeryRare(pair.raw) && ocrMatchesToken(raw: pair.raw, stem: pair.stem, wordSet: ocrWords)
                        }
                        if veryRarePartial {
                            ocrSoftBoost = 0.016
                        }
                    }
                }
            }

            // 3) 사용자 수동 태그 매칭 (1글자 태그 #꽃/#집/#책 포함 전체 rawTokens 비교!)
            var tagScore: Float = 0
            var tagMatched = false
            if isEligible, !item.labels.isEmpty {
                let lowerLabels = Set(item.labels.map { normalizeForMatching($0) })
                if lowerLabels.contains(normalizedQuery) || (!compactQuery.isEmpty && lowerLabels.contains(compactQuery)) {
                    tagScore = 0.28
                    tagMatched = true
                } else if !isDescriptiveSentence, !rawTokens.isEmpty {
                    let allRawTagsMatched = rawTokens.allSatisfy { tok in
                        let stem = tok.count >= 2 ? stripKoreanParticleStrict(tok) : tok
                        return lowerLabels.contains(tok) || lowerLabels.contains(stem)
                    }
                    if allRawTagsMatched {
                        tagScore = 0.20
                        tagMatched = true
                    }
                }
            }

            // 2.5) 3-Tier 네이티브 isScreenshot 문서 게이트 (이중 감점 차단 + 간판/메뉴판 보호: OCR 임계 45 -> 80자)
            var adjustedVisualScore = visualScore
            if hasVisual, !ocrMatched, !isDocumentQuery {
                if isVisualDocument {
                    adjustedVisualScore -= 0.032
                } else if item.isScreenshot {
                    adjustedVisualScore -= 0.026
                } else if ocrNorm.count >= 80 {
                    adjustedVisualScore -= 0.018
                }
            }

            // 전체 보관함 배경 분포 집계 (소프트 부스트 적용 전 순수 visual 기반)
            if hasVisual {
                globalAdjustedVisualScores.append(adjustedVisualScore)
            }

            guard isEligible else { continue }

            // 소프트 메타데이터 부스트는 순위 정렬(totalScore)에만 반영하고, 컷오프 판정(visualScore)은 순수 adjustedVisualScore 유지!
            var softMetaBoost: Float = ocrSoftBoost
            if hasVisual {
                if parsed.preferScreenshot && item.isScreenshot {
                    softMetaBoost += 0.010
                }
                if !parsed.softSeasonMonths.isEmpty, let cDate = item.creationDate {
                    let month = calendar.component(.month, from: cDate)
                    if parsed.softSeasonMonths.contains(month) {
                        softMetaBoost += 0.012
                    }
                }
                eligibleBaseVisualScores.append(adjustedVisualScore)
                if adjustedVisualScore > maxEligibleBaseVisualScore {
                    maxEligibleBaseVisualScore = adjustedVisualScore
                }
            }

            if hasVisual || ocrMatched || tagMatched {
                eligibleScored.append(
                    SearchHit(
                        photoId: item.id,
                        totalScore: adjustedVisualScore + softMetaBoost + ocrScore + tagScore,
                        visualScore: adjustedVisualScore,
                        ocrMatched: ocrMatched,
                        tagMatched: tagMatched
                    )
                )
            }
        }

        // 4) 전체 보관함 Q50/Q16 기반 비편향 배경 통계 + OOD zMax 게이트 + Adaptive Top-Drop + 2-Tier 분리
        let absFloor = calibration.absFloor
        var bgMean: Float = 0
        var bgStd: Float = 0.015
        var z: Float = 2.6
        var zFloor: Float = absFloor
        var zMax: Float = 0

        let nGlobal = globalAdjustedVisualScores.count
        if nGlobal >= 12 {
            let sortedGlobal = globalAdjustedVisualScores.sorted()
            let idx50 = min(nGlobal - 1, max(0, Int(Double(nGlobal - 1) * 0.50)))
            let idx16 = min(nGlobal - 1, max(0, Int(Double(nGlobal - 1) * 0.16)))
            bgMean = sortedGlobal[idx50]
            bgStd = max(0.008, sortedGlobal[idx50] - sortedGlobal[idx16])
            z = Float(min(3.2, 2.2 + 0.28 * log10(Double(nGlobal))))
            zFloor = bgMean + z * bgStd
            zMax = (maxEligibleBaseVisualScore - bgMean) / bgStd

            // OOD 1등 클램프 함정 수정: 순수 visualScore가 강매치 AND 통계적 이상치(zMax >= 2.65)일 때만 클램프 적용!
            if maxEligibleBaseVisualScore >= absFloor + 0.035 && zMax >= 2.65 {
                zFloor = min(zFloor, maxEligibleBaseVisualScore - 0.006)
            }
        } else if maxEligibleBaseVisualScore >= absFloor {
            zMax = 3.0
        }

        // 광범위 쿼리 vs 희소 쿼리 자동 판별 (strongCount)
        let strongThreshold = max(absFloor + 0.015, zFloor)
        let strongCount = eligibleBaseVisualScores.reduce(0) { acc, s in
            acc + (s >= strongThreshold ? 1 : 0)
        }

        // top3VisualScore 계산 (1등 클로즈업 아웃라이어가 광범위 쿼리의 나머지 정답을 학살하는 현상 차단)
        let sortedEligibleDesc = eligibleBaseVisualScores.sorted(by: >)
        let top3VisualScore: Float = sortedEligibleDesc.count >= 3
            ? sortedEligibleDesc[2]
            : (sortedEligibleDesc.first ?? maxEligibleBaseVisualScore)

        let exactTopDrop: Float
        if strongCount <= 8 {
            // 희소/단일/부재 쿼리: 현행과 동일한 타이트 마진 유지 -> 오탐 폭증 0%
            let anchor = min(maxEligibleBaseVisualScore, 0.205)
            exactTopDrop = anchor - calibration.topDropMargin
        } else {
            // 광범위 쿼리(strongCount >= 9): top3 앵커 + 로그 비례 마진 완화로 재현율 3배+ 회복!
            let broadT = min(1.0, Float(strongCount - 8) / 8.0)
            let narrowAnchor = min(maxEligibleBaseVisualScore, 0.205)
            let broadAnchor = min(top3VisualScore, 0.194)
            let anchor = (1.0 - broadT) * narrowAnchor + broadT * broadAnchor
            let extraMargin = broadT * min(0.018, 0.0055 * Float(log2(Double(max(2, strongCount)) / 4.0)))
            exactTopDrop = anchor - (calibration.topDropMargin + extraMargin)
        }

        let exactFloor: Float = max(absFloor, exactTopDrop, zFloor)

        var exactHits: [SearchHit] = []
        var remainderHits: [SearchHit] = []
        var hasVisualExactHit = false
        exactHits.reserveCapacity(min(maxExactResults, eligibleScored.count))

        for hit in eligibleScored {
            if hit.ocrMatched || hit.tagMatched {
                exactHits.append(hit)
            } else if queryEmbedding != nil && hit.visualScore >= exactFloor {
                exactHits.append(hit)
                hasVisualExactHit = true
            } else if queryEmbedding != nil {
                remainderHits.append(hit)
            }
        }

        exactHits.sort { $0.totalScore > $1.totalScore }
        if exactHits.count > maxExactResults {
            exactHits = Array(exactHits.prefix(maxExactResults))
        }

        // P0-5 해결: Tier 2 (관련 사진 더보기)는 시각적 존재 게이트 통과 시에만 제공 (OCR/Tag 단독 히트로 OOD 노이즈 해금 금지!)
        var relatedHits: [SearchHit] = []
        let allowRelatedTier = maxRelatedResults > 0
            && queryEmbedding != nil
            && (hasVisualExactHit || (maxEligibleBaseVisualScore >= absFloor - 0.010 && zMax >= 2.65))

        if allowRelatedTier {
            let relatedZFloor = nGlobal >= 12
                ? (bgMean + max(2.2, z - 0.55) * bgStd)
                : (absFloor - 0.012)
            let relatedFloor = max(absFloor - 0.014, exactFloor - 0.022, relatedZFloor)
            relatedHits = remainderHits
                .filter { $0.visualScore >= relatedFloor }
                .sorted { $0.totalScore > $1.totalScore }
                .prefix(maxRelatedResults)
                .map { $0 }
        }

        return SearchResult(
            exactMatches: exactHits,
            relatedMatches: relatedHits,
            parsedQuery: parsed,
            isMetadataOnly: false
        )
    }

    nonisolated static func matchesHardMetadata(
        _ item: SearchCandidate,
        parsed: ParsedSearchQuery
    ) -> Bool {
        if parsed.requireScreenshot && !item.isScreenshot {
            return false
        }
        if parsed.requireFavorite && !item.isFavorite {
            return false
        }
        if let dateFilter = parsed.dateFilter, !dateFilter.matches(item.creationDate) {
            return false
        }
        return true
    }
}
