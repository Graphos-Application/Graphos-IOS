//
//  Graphos_UITests.swift
//  Graphos_UITests
//
//  Round-7 Unit Tests: SearchQueryParser + HybridPhotoSearchEngine (Metadata, 2-Tier, OCR Blind Spots, Global Q50/Q16)
//

import Foundation
import Testing
@testable import Graphos

struct Graphos_UITests {

    private var kstCalendar: Calendar {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "Asia/Seoul") ?? .current
        return cal
    }

    private func makeDate(_ y: Int, _ m: Int, _ d: Int) -> Date {
        kstCalendar.date(from: DateComponents(year: y, month: m, day: d, hour: 12))!
    }

    @Test func parserExtractsDateAndStripsTemporalTokens() {
        let now = makeDate(2026, 12, 19)
        let parsed = SearchQueryParser.parse("작년 여름 바다", now: now, calendar: kstCalendar)

        #expect(parsed.semanticQuery == "바다")
        #expect(parsed.dateFilter != nil)
        #expect(parsed.dateFilter?.label == "2025년 여름")
        #expect(parsed.dateFilter?.matches(makeDate(2025, 7, 15)) == true)
        #expect(parsed.dateFilter?.matches(makeDate(2025, 10, 1)) == false)
        #expect(parsed.isMetadataOnly == false)
    }

    @Test func parserMetadataOnlyFastPath() {
        let now = makeDate(2026, 12, 19)
        let p1 = SearchQueryParser.parse("작년 여름에 찍은 사진 찾아줘", now: now, calendar: kstCalendar)
        #expect(p1.isMetadataOnly == true)
        #expect(p1.semanticQuery.isEmpty)
        #expect(p1.dateFilter?.label == "2025년 여름")

        let p2 = SearchQueryParser.parse("어제 스크린샷", now: now, calendar: kstCalendar)
        #expect(p2.isMetadataOnly == true)
        #expect(p2.requireScreenshot == true)
        #expect(p2.dateFilter?.matches(makeDate(2026, 12, 18)) == true)
        #expect(p2.dateFilter?.matches(makeDate(2026, 12, 19)) == false)
    }

    @Test func parserProtectsCompoundNounsAndStandaloneSeasons() {
        let now = makeDate(2026, 12, 19)
        let p1 = SearchQueryParser.parse("오늘의집 인테리어", now: now, calendar: kstCalendar)
        #expect(p1.dateFilter == nil)
        #expect(p1.semanticQuery == "오늘의집 인테리어")

        let p2 = SearchQueryParser.parse("겨울 눈", now: now, calendar: kstCalendar)
        #expect(p2.dateFilter == nil) // standalone season NEVER hard-filters
        #expect(p2.semanticQuery == "겨울 눈")
        #expect(p2.softSeasonMonths == Set([12, 1, 2]))

        let p3 = SearchQueryParser.parse("2025년 겨울", now: now, calendar: kstCalendar)
        #expect(p3.dateFilter?.matches(makeDate(2025, 1, 20)) == true)
        #expect(p3.dateFilter?.matches(makeDate(2025, 12, 25)) == true)
        #expect(p3.dateFilter?.matches(makeDate(2026, 2, 10)) == true)
        #expect(p3.dateFilter?.matches(makeDate(2025, 7, 10)) == false)
    }

    @Test func ocrBlindSpot1SingleCharNounBlockedFromFalseBypass() {
        let docCandidate = HybridPhotoSearchEngine.SearchCandidate(id: "doc1", labels: [], isScreenshot: true)
        let records: [String: IndexedPhotoRecord] = [
            "doc1": IndexedPhotoRecord(id: "doc1", modelSignature: "test", vector: [], ocrText: "노란우산공제 가입 안내서")
        ]

        // "노란 꽃" -> 1글자 "꽃" 탈락으로 "노란"만으로 OCR 바이패스 금지!
        let res = HybridPhotoSearchEngine.rankTwoTier(
            query: "노란 꽃",
            queryEmbedding: nil,
            candidates: [docCandidate],
            recordsById: records
        )
        #expect(res.exactMatches.isEmpty)
    }

    @Test func ocrBlindSpot2ReceiptMetaNounRescue() {
        let receipt = HybridPhotoSearchEngine.SearchCandidate(id: "r1", labels: [], isScreenshot: true)
        let records: [String: IndexedPhotoRecord] = [
            "r1": IndexedPhotoRecord(id: "r1", modelSignature: "test", vector: [], ocrText: "스타벅스 강남점 매출전표 아메리카노 4500원")
        ]

        // 본문에 "영수증" 글자가 없어도 카테고리 메타명사 분리로 "스타벅스" 매칭 구제!
        let res = HybridPhotoSearchEngine.rankTwoTier(
            query: "스타벅스 영수증",
            queryEmbedding: nil,
            candidates: [receipt],
            recordsById: records
        )
        #expect(res.exactMatches.count == 1)
        #expect(res.exactMatches.first?.photoId == "r1")
        #expect(res.exactMatches.first?.ocrMatched == true)
    }

    @Test func ocrBlindSpot3IosUIStopwordsDoNotHijackNaturalQuery() {
        let ss = HybridPhotoSearchEngine.SearchCandidate(id: "ss1", labels: [], isScreenshot: true)
        let records: [String: IndexedPhotoRecord] = [
            "ss1": IndexedPhotoRecord(id: "ss1", modelSignature: "test", vector: [], ocrText: "오후 9:52 LTE 5G 완료 취소 검색")
        ]

        let res = HybridPhotoSearchEngine.rankTwoTier(
            query: "오후",
            queryEmbedding: nil,
            candidates: [ss],
            recordsById: records
        )
        #expect(res.exactMatches.isEmpty)
    }

    @Test func singleCharManualTagMatchesCleanly() {
        let c = HybridPhotoSearchEngine.SearchCandidate(id: "p1", labels: ["꽃"])
        let res = HybridPhotoSearchEngine.rankTwoTier(
            query: "꽃",
            queryEmbedding: nil,
            candidates: [c],
            recordsById: [:]
        )
        #expect(res.exactMatches.count == 1)
        #expect(res.exactMatches.first?.tagMatched == true)
    }

    @Test func globalLibraryStatsPreventDateFilteredSelfDestruct() {
        let now = makeDate(2026, 12, 19)
        // 30장 배경 사진(2024년, 유사도 ~0.04) + 15장 작년 여름 바다(2025년 7월, 유사도 0.17)
        // 만약 필터된 2025년 여름(15장 모두 바다)만으로 Q50을 잡으면 zFloor가 자폭해 0장이 되지만,
        // 전체 보관함 Q50/Q16을 쓰므로 15장 모두 정확히 살아남아야 함!
        let qVec: [Float] = [1, 0, 0, 0]
        var candidates: [HybridPhotoSearchEngine.SearchCandidate] = []
        var records: [String: IndexedPhotoRecord] = [:]

        for i in 0..<30 {
            let id = "bg_\(i)"
            candidates.append(.init(id: id, labels: [], creationDate: makeDate(2024, 3, (i % 25) + 1)))
            let sim: Float = 0.03 + Float(i % 5) * 0.005
            records[id] = IndexedPhotoRecord(id: id, modelSignature: "t", vector: [sim, sqrt(1 - sim * sim), 0, 0], ocrText: "")
        }
        for i in 0..<15 {
            let id = "beach_\(i)"
            candidates.append(.init(id: id, labels: [], creationDate: makeDate(2025, 7, (i % 25) + 1)))
            let sim: Float = 0.168 + Float(i % 3) * 0.004
            records[id] = IndexedPhotoRecord(id: id, modelSignature: "t", vector: [sim, sqrt(1 - sim * sim), 0, 0], ocrText: "")
        }

        let res = HybridPhotoSearchEngine.rankTwoTier(
            query: "작년 여름 바다",
            queryEmbedding: qVec,
            candidates: candidates,
            recordsById: records,
            now: now,
            calendar: kstCalendar
        )
        #expect(res.exactMatches.count == 15)
    }

    @Test func regressionStandaloneOneCharNeverTriggersRawOcrBypass() {
        let receipt = HybridPhotoSearchEngine.SearchCandidate(id: "r1", labels: [], isScreenshot: true)
        let records: [String: IndexedPhotoRecord] = [
            "r1": IndexedPhotoRecord(id: "r1", modelSignature: "t", vector: [], ocrText: "주차장 매출전표 배송비 3000원 개인정보")
        ]
        for q in ["차", "표", "비", "개", "집"] {
            let res = HybridPhotoSearchEngine.rankTwoTier(
                query: q,
                queryEmbedding: nil,
                candidates: [receipt],
                recordsById: records
            )
            #expect(res.exactMatches.isEmpty)
        }
    }

    @Test func regressionParserDayLevelAndSoftSeasonBoundaries() {
        let now = makeDate(2026, 12, 19)
        let pDay = SearchQueryParser.parse("2025년 8월 15일 바다", now: now, calendar: kstCalendar)
        #expect(pDay.semanticQuery == "바다")
        #expect(pDay.dateFilter?.label == "2025년 8월 15일")
        #expect(pDay.dateFilter?.matches(makeDate(2025, 8, 15)) == true)
        #expect(pDay.dateFilter?.matches(makeDate(2025, 8, 16)) == false)

        let pToday = SearchQueryParser.parse("오늘의 커피", now: now, calendar: kstCalendar)
        #expect(pToday.dateFilter?.label == "오늘")
        #expect(pToday.semanticQuery == "커피")

        let pNoSpring = SearchQueryParser.parse("봄버자켓 돌봄 겨울왕국", now: now, calendar: kstCalendar)
        #expect(pNoSpring.softSeasonMonths.isEmpty)

        let pRecent7 = SearchQueryParser.parse("최근 7일", now: now, calendar: kstCalendar)
        #expect(pRecent7.dateFilter?.matches(makeDate(2026, 12, 13)) == true)
        #expect(pRecent7.dateFilter?.matches(makeDate(2026, 12, 12)) == false)

        let p2Char = SearchQueryParser.parse("스크린샷에서 스타벅스", now: now, calendar: kstCalendar)
        #expect(p2Char.requireScreenshot == true)
        #expect(p2Char.semanticQuery == "스타벅스")
    }
}
