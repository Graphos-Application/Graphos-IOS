//
//  SearchQueryParser.swift
//  Graphos
//
//  한국어/영어 자연어 검색어에서 PhotoKit 네이티브 메타데이터 필터(날짜·시간·계절·스크린샷·즐겨찾기)를
//  안전하게 분리하고, SigLIP 2 임베딩에 전달할 순수 시맨틱 쿼리를 정제하는 통합 파서.
//  - 복합명사 보호("오늘의집", "겨울왕국", "봄날" 등 오절단 및 계절 오부스트 차단)
//  - 일(D일) 단위("2025년 8월 15일", "12월 25일") + 월/계절/연도 + 정확한 N일 상대 기간 지원
//  - 단독 계절("겨울 눈", "여름 바다")은 하드 필터 대신 단어 경계 기반 소프트 부스트(softSeasonMonths)로 처리
//  - "YYYY년 겨울"은 연초(1~2월) + 연말(12월~익년 2월) 합집합 구간으로 정확 처리
//  - Swift 6 / SWIFT_DEFAULT_ACTOR_ISOLATION=MainActor 완벽 호환 (명시적 nonisolated init / Equatable)
//

import Foundation

struct DateIntervalRange: Sendable, Equatable {
    let start: Date
    let end: Date

    nonisolated init(start: Date, end: Date) {
        self.start = start
        self.end = end
    }

    nonisolated static func == (lhs: DateIntervalRange, rhs: DateIntervalRange) -> Bool {
        lhs.start == rhs.start && lhs.end == rhs.end
    }

    nonisolated func contains(_ date: Date) -> Bool {
        date >= start && date < end
    }
}

struct DateFilter: Sendable, Equatable {
    let intervals: [DateIntervalRange]
    let label: String

    nonisolated init(intervals: [DateIntervalRange], label: String) {
        self.intervals = intervals
        self.label = label
    }

    nonisolated static func == (lhs: DateFilter, rhs: DateFilter) -> Bool {
        lhs.intervals == rhs.intervals && lhs.label == rhs.label
    }

    nonisolated func matches(_ date: Date?) -> Bool {
        guard let date else { return false }
        return intervals.contains { $0.contains(date) }
    }
}

struct ParsedSearchQuery: Sendable, Equatable {
    let rawQuery: String
    let cleanedCommand: String
    let semanticQuery: String
    let dateFilter: DateFilter?
    let softSeasonMonths: Set<Int>
    let requireScreenshot: Bool
    let preferScreenshot: Bool
    let requireFavorite: Bool
    let filterBadges: [String]

    nonisolated init(
        rawQuery: String,
        cleanedCommand: String,
        semanticQuery: String,
        dateFilter: DateFilter?,
        softSeasonMonths: Set<Int>,
        requireScreenshot: Bool,
        preferScreenshot: Bool,
        requireFavorite: Bool,
        filterBadges: [String]
    ) {
        self.rawQuery = rawQuery
        self.cleanedCommand = cleanedCommand
        self.semanticQuery = semanticQuery
        self.dateFilter = dateFilter
        self.softSeasonMonths = softSeasonMonths
        self.requireScreenshot = requireScreenshot
        self.preferScreenshot = preferScreenshot
        self.requireFavorite = requireFavorite
        self.filterBadges = filterBadges
    }

    nonisolated static func == (lhs: ParsedSearchQuery, rhs: ParsedSearchQuery) -> Bool {
        lhs.rawQuery == rhs.rawQuery
            && lhs.cleanedCommand == rhs.cleanedCommand
            && lhs.semanticQuery == rhs.semanticQuery
            && lhs.dateFilter == rhs.dateFilter
            && lhs.softSeasonMonths == rhs.softSeasonMonths
            && lhs.requireScreenshot == rhs.requireScreenshot
            && lhs.preferScreenshot == rhs.preferScreenshot
            && lhs.requireFavorite == rhs.requireFavorite
            && lhs.filterBadges == rhs.filterBadges
    }

    nonisolated var hasMetadataFilter: Bool {
        dateFilter != nil || requireScreenshot || requireFavorite
    }

    nonisolated var isMetadataOnly: Bool {
        semanticQuery.isEmpty && hasMetadataFilter
    }
}

enum SearchQueryParser {
    // 시간·계절 단어가 포함된 고유/복합명사는 날짜/계절 파싱에서 보호 ("오늘의"/"어제의"는 날짜 표현이므로 제외!)
    private static let protectedCompounds: [String] = [
        "오늘의집", "겨울왕국", "봄날", "가을동화", "봄베이", "봄버자켓", "봄버",
        "여름방학", "여름휴가", "겨울바다", "여름바다", "봄꽃", "봄바람",
        "여름밤", "가을하늘", "겨울눈", "가을단풍", "여름옷", "겨울옷"
    ]

    // 복합명사 중 실제 계절 소프트 부스트는 부여하되 시맨틱 토큰은 유지할 계절 복합어
    private static let seasonalCompoundMonths: [(keyword: String, months: [Int])] = [
        ("봄꽃", [3, 4, 5]), ("봄바람", [3, 4, 5]),
        ("여름바다", [6, 7, 8]), ("여름밤", [6, 7, 8]), ("여름방학", [6, 7, 8]), ("여름휴가", [6, 7, 8]), ("여름옷", [6, 7, 8]),
        ("가을하늘", [9, 10, 11]), ("가을단풍", [9, 10, 11]),
        ("겨울바다", [12, 1, 2]), ("겨울눈", [12, 1, 2]), ("겨울옷", [12, 1, 2])
    ]

    // 명시적 스크린샷 하드 필터 표현 (시맨틱 쿼리에서 제거하고 isScreenshot == true로 필터)
    private static let hardScreenshotPatterns: [String] = [
        "화면\\s*캡처본?", "캡처\\s*화면", "스크린샷", "스샷", "캡처본", "screenshots?"
    ]

    // 스크린샷 소프트 힌트 (하드 필터하지 않고 문서 게이트 해제 + 소폭 부스트)
    private static let softScreenshotKeywords: [String] = [
        "캡처", "카톡", "카카오톡", "문자", "채팅", "굿노트", "설정 화면", "배터리 화면", "화면"
    ]

    // 즐겨찾기 하드 필터 표현
    private static let favoritePatterns: [String] = [
        "즐겨찾기(?:한|된)?", "좋아요(?:한|된)?", "하트\\s*누른", "favorites?"
    ]

    private static let particleTail = "(?:에서|으로|중에|중에서|[은는이가을를에의로도만])?"

    nonisolated static func parse(
        _ rawQuery: String,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> ParsedSearchQuery {
        let trimmed = rawQuery
            .precomposedStringWithCompatibilityMapping
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return ParsedSearchQuery(
                rawQuery: rawQuery,
                cleanedCommand: "",
                semanticQuery: "",
                dateFilter: nil,
                softSeasonMonths: [],
                requireScreenshot: false,
                preferScreenshot: false,
                requireFavorite: false,
                filterBadges: []
            )
        }

        let cleanedCommand = GraphosCoreMLModelProvider.cleanSearchCommand(trimmed)
        var working = cleanedCommand
        var badges: [String] = []

        // 0) 복합명사 임시 플레이스홀더 치환으로 오절단 완벽 차단
        var placeholders: [(token: String, original: String)] = []
        for (idx, compound) in protectedCompounds.enumerated() {
            if working.localizedCaseInsensitiveContains(compound) {
                let ph = "__GRAPHOS_COMP_\(idx)__"
                working = working.replacingOccurrences(of: compound, with: ph, options: .caseInsensitive)
                placeholders.append((ph, compound))
            }
        }

        // 1) 날짜/시간 표현 파싱 (구체적 패턴 -> 일반적 패턴 순)
        let (dateFilter, afterDate) = extractDateFilter(from: working, now: now, calendar: calendar)
        working = afterDate
        if let dateFilter {
            badges.append(dateFilter.label)
        }

        // 2) 명시적 스크린샷 필터 (2글자 조사 "에서/으로/중에/중에서" 포함)
        var requireScreenshot = false
        for pat in hardScreenshotPatterns {
            let regexPat = "(?:^|\\s)\(pat)\(particleTail)(?=$|\\s)"
            if let removed = removeFirstRegexMatch(regexPat, in: working) {
                requireScreenshot = true
                working = removed
                break
            }
        }
        if requireScreenshot {
            badges.append("스크린샷")
        }

        // 3) 명시적 즐겨찾기 필터 (2글자 조사 "중에서/중에/에서" 포함)
        var requireFavorite = false
        for pat in favoritePatterns {
            let regexPat = "(?:^|\\s)\(pat)(?:\\s*중에서|\\s*중에|\(particleTail))(?=$|\\s)"
            if let removed = removeFirstRegexMatch(regexPat, in: working) {
                requireFavorite = true
                working = removed
                break
            }
        }
        if requireFavorite {
            badges.append("즐겨찾기")
        }

        // 4) 단독 계절 소프트 부스트 추출 (반드시 protectedCompounds 원복 전에 단어 경계 매칭 -> "돌봄/봄버자켓/겨울왕국/봄날" 오발동 차단!)
        var softSeasonMonths = Set<Int>()
        if dateFilter == nil {
            if firstRegexMatch(#"(?:^|\s)봄(?:철|날씨|여행|소풍|나들이|[은는이가을를에의과도])?(?=$|\s)"#, in: working) != nil {
                softSeasonMonths.formUnion([3, 4, 5])
            }
            if firstRegexMatch(#"(?:^|\s)여름(?:철|날씨|여행|[은는이가을를에의과도])?(?=$|\s)"#, in: working) != nil {
                softSeasonMonths.formUnion([6, 7, 8])
            }
            if firstRegexMatch(#"(?:^|\s)가을(?:철|날씨|여행|[은는이가을를에의과도])?(?=$|\s)"#, in: working) != nil {
                softSeasonMonths.formUnion([9, 10, 11])
            }
            if firstRegexMatch(#"(?:^|\s)겨울(?:철|날씨|여행|[은는이가을를에의과도])?(?=$|\s)"#, in: working) != nil {
                softSeasonMonths.formUnion([12, 1, 2])
            }
        }

        // 5) 복합명사 원복 (+ 계절 복합어 "겨울바다/봄꽃/가을단풍"에 대해서만 의도된 계절 부스트 부여)
        for entry in placeholders {
            working = working.replacingOccurrences(of: entry.token, with: entry.original)
            if dateFilter == nil {
                let lowOrig = entry.original.lowercased()
                for item in seasonalCompoundMonths where lowOrig == item.keyword {
                    softSeasonMonths.formUnion(item.months)
                }
            }
        }

        // 6) 메타데이터 제거 후 남은 잔여 불용어/조사("에", "때", "사진", "찍은") 정리
        let semanticQuery = cleanupResidualSemanticQuery(
            working,
            strippedMetadata: dateFilter != nil || requireScreenshot || requireFavorite
        )

        // 7) 소프트 스크린샷 힌트 (하드 필터 없이 문서 감점 해제 + 소폭 가산점)
        let lowerSemantic = semanticQuery.lowercased()
        let preferScreenshot = !requireScreenshot && softScreenshotKeywords.contains { lowerSemantic.contains($0) }

        return ParsedSearchQuery(
            rawQuery: rawQuery,
            cleanedCommand: cleanedCommand,
            semanticQuery: semanticQuery,
            dateFilter: dateFilter,
            softSeasonMonths: softSeasonMonths,
            requireScreenshot: requireScreenshot,
            preferScreenshot: preferScreenshot,
            requireFavorite: requireFavorite,
            filterBadges: badges
        )
    }

    // MARK: - Date Filter Extraction

    private nonisolated static func extractDateFilter(
        from text: String,
        now: Date,
        calendar: Calendar
    ) -> (DateFilter?, String) {
        let currentYear = calendar.component(.year, from: now)
        let currentMonth = calendar.component(.month, from: now)
        let currentDay = calendar.component(.day, from: now)

        // 1) "YYYY년 M월 D일" (예: "2025년 8월 15일 바다")
        if let m = firstRegexMatch(#"(?:^|\s)((?:19|20)\d{2})년\s*(1[0-2]|0?[1-9])월\s*(3[01]|[12]\d|0?[1-9])일(?:에|의|날|때)?(?=$|\s)"#, in: text),
           let year = Int(m.groups[1]),
           let month = Int(m.groups[2]),
           let day = Int(m.groups[3]),
           let range = dayRange(year: year, month: month, day: day, calendar: calendar) {
            return (
                DateFilter(intervals: [range], label: "\(year)년 \(month)월 \(day)일"),
                stripMatch(m.fullRange, from: text)
            )
        }

        // 2) "(올해|작년|재작년) M월 D일"
        if let m = firstRegexMatch(#"(?:^|\s)(올해|작년|재작년)\s*(1[0-2]|0?[1-9])월\s*(3[01]|[12]\d|0?[1-9])일(?:에|의|날|때)?(?=$|\s)"#, in: text),
           let month = Int(m.groups[2]),
           let day = Int(m.groups[3]) {
            let year = resolveRelativeYear(m.groups[1], currentYear: currentYear)
            if let range = dayRange(year: year, month: month, day: day, calendar: calendar) {
                return (
                    DateFilter(intervals: [range], label: "\(year)년 \(month)월 \(day)일"),
                    stripMatch(m.fullRange, from: text)
                )
            }
        }

        // 3) "M월 D일" (가장 최근 도래한 해당 날짜)
        if let m = firstRegexMatch(#"(?:^|\s)(1[0-2]|0?[1-9])월\s*(3[01]|[12]\d|0?[1-9])일(?:에|의|날|때)?(?=$|\s)"#, in: text),
           let month = Int(m.groups[1]),
           let day = Int(m.groups[2]) {
            let isFutureThisYear = (month > currentMonth) || (month == currentMonth && day > currentDay)
            let year = isFutureThisYear ? (currentYear - 1) : currentYear
            if let range = dayRange(year: year, month: month, day: day, calendar: calendar) {
                return (
                    DateFilter(intervals: [range], label: "\(year)년 \(month)월 \(day)일"),
                    stripMatch(m.fullRange, from: text)
                )
            }
        }

        // 4) "YYYY년 M월" (예: "2025년 8월 바다")
        if let m = firstRegexMatch(#"(?:^|\s)((?:19|20)\d{2})년\s*(1[0-2]|0?[1-9])월(?:에|의|달|때)?(?=$|\s)"#, in: text),
           let year = Int(m.groups[1]),
           let month = Int(m.groups[2]),
           let range = monthRange(year: year, month: month, calendar: calendar) {
            return (
                DateFilter(intervals: [range], label: "\(year)년 \(month)월"),
                stripMatch(m.fullRange, from: text)
            )
        }

        // 5) "YYYY년 봄/여름/가을/겨울"
        if let m = firstRegexMatch(#"(?:^|\s)((?:19|20)\d{2})년\s*(봄|여름|가을|겨울)(?:에|의|때)?(?=$|\s)"#, in: text),
           let year = Int(m.groups[1]) {
            let season = m.groups[2]
            let intervals = seasonIntervals(year: year, season: season, calendar: calendar)
            if !intervals.isEmpty {
                return (
                    DateFilter(intervals: intervals, label: "\(year)년 \(season)"),
                    stripMatch(m.fullRange, from: text)
                )
            }
        }

        // 6) "(올해|작년|재작년) M월"
        if let m = firstRegexMatch(#"(?:^|\s)(올해|작년|재작년)\s*(1[0-2]|0?[1-9])월(?:에|의|달|때)?(?=$|\s)"#, in: text),
           let month = Int(m.groups[2]) {
            let year = resolveRelativeYear(m.groups[1], currentYear: currentYear)
            if let range = monthRange(year: year, month: month, calendar: calendar) {
                return (
                    DateFilter(intervals: [range], label: "\(year)년 \(month)월"),
                    stripMatch(m.fullRange, from: text)
                )
            }
        }

        // 7) "(올해|작년|재작년) (봄|여름|가을|겨울)"
        if let m = firstRegexMatch(#"(?:^|\s)(올해|작년|재작년)\s*(봄|여름|가을|겨울)(?:에|의|때)?(?=$|\s)"#, in: text) {
            let year = resolveRelativeYear(m.groups[1], currentYear: currentYear)
            let season = m.groups[2]
            let intervals = seasonIntervals(year: year, season: season, calendar: calendar)
            if !intervals.isEmpty {
                return (
                    DateFilter(intervals: intervals, label: "\(year)년 \(season)"),
                    stripMatch(m.fullRange, from: text)
                )
            }
        }

        // 8) "최근 N일" (정확히 오늘 포함 N일간: -(days - 1) ..< tomorrow)
        if let m = firstRegexMatch(#"(?:^|\s)최근\s*(\d{1,3})일(?:간|동안)?(?=$|\s)"#, in: text),
           let rawDays = Int(m.groups[1]), rawDays >= 1 {
            let days = min(rawDays, 365)
            let today = calendar.startOfDay(for: now)
            let start = calendar.date(byAdding: .day, value: -(days - 1), to: today) ?? today
            let end = calendar.date(byAdding: .day, value: 1, to: today) ?? now
            return (
                DateFilter(intervals: [DateIntervalRange(start: start, end: end)], label: "최근 \(days)일"),
                stripMatch(m.fullRange, from: text)
            )
        }

        // 9) 상대 기간: 오늘/어제/그제/이번주/지난주/이번달/지난달/최근 한달/최근 일주일
        let relativeChecks: [(pattern: String, make: () -> DateFilter?)] = [
            (#"(?:^|\s)오늘(?:에|의|찍은)?(?=$|\s)"#, {
                let s = calendar.startOfDay(for: now)
                guard let e = calendar.date(byAdding: .day, value: 1, to: s) else { return nil }
                return DateFilter(intervals: [DateIntervalRange(start: s, end: e)], label: "오늘")
            }),
            (#"(?:^|\s)어제(?:에|의|찍은)?(?=$|\s)"#, {
                let today = calendar.startOfDay(for: now)
                guard let s = calendar.date(byAdding: .day, value: -1, to: today) else { return nil }
                return DateFilter(intervals: [DateIntervalRange(start: s, end: today)], label: "어제")
            }),
            (#"(?:^|\s)(?:그제|그저께)(?:에|의)?(?=$|\s)"#, {
                let today = calendar.startOfDay(for: now)
                guard let s = calendar.date(byAdding: .day, value: -2, to: today),
                      let e = calendar.date(byAdding: .day, value: -1, to: today) else { return nil }
                return DateFilter(intervals: [DateIntervalRange(start: s, end: e)], label: "그제")
            }),
            (#"(?:^|\s)(?:이번\s*주|금주)(?:에|의)?(?=$|\s)"#, {
                guard let interval = calendar.dateInterval(of: .weekOfYear, for: now) else { return nil }
                return DateFilter(intervals: [DateIntervalRange(start: interval.start, end: interval.end)], label: "이번 주")
            }),
            (#"(?:^|\s)(?:지난\s*주|저번\s*주)(?:에|의)?(?=$|\s)"#, {
                guard let prevWeek = calendar.date(byAdding: .weekOfYear, value: -1, to: now),
                      let interval = calendar.dateInterval(of: .weekOfYear, for: prevWeek) else { return nil }
                return DateFilter(intervals: [DateIntervalRange(start: interval.start, end: interval.end)], label: "지난 주")
            }),
            (#"(?:^|\s)(?:최근\s*일주일|일주일\s*이내)(?=$|\s)"#, {
                let today = calendar.startOfDay(for: now)
                guard let s = calendar.date(byAdding: .day, value: -6, to: today),
                      let e = calendar.date(byAdding: .day, value: 1, to: today) else { return nil }
                return DateFilter(intervals: [DateIntervalRange(start: s, end: e)], label: "최근 7일")
            }),
            (#"(?:^|\s)(?:이번\s*달|이달)(?:에|의)?(?=$|\s)"#, {
                guard let interval = calendar.dateInterval(of: .month, for: now) else { return nil }
                return DateFilter(intervals: [DateIntervalRange(start: interval.start, end: interval.end)], label: "이번 달")
            }),
            (#"(?:^|\s)(?:지난\s*달|저번\s*달)(?:에|의)?(?=$|\s)"#, {
                guard let prevMonth = calendar.date(byAdding: .month, value: -1, to: now),
                      let interval = calendar.dateInterval(of: .month, for: prevMonth) else { return nil }
                return DateFilter(intervals: [DateIntervalRange(start: interval.start, end: interval.end)], label: "지난 달")
            }),
            (#"(?:^|\s)(?:최근\s*한\s*달|한\s*달\s*이내)(?=$|\s)"#, {
                let today = calendar.startOfDay(for: now)
                guard let s = calendar.date(byAdding: .day, value: -29, to: today),
                      let e = calendar.date(byAdding: .day, value: 1, to: today) else { return nil }
                return DateFilter(intervals: [DateIntervalRange(start: s, end: e)], label: "최근 30일")
            })
        ]

        for item in relativeChecks {
            if let m = firstRegexMatch(item.pattern, in: text), let filter = item.make() {
                return (filter, stripMatch(m.fullRange, from: text))
            }
        }

        // 10) "YYYY년" 단독
        if let m = firstRegexMatch(#"(?:^|\s)((?:19|20)\d{2})년(?:에|의|도)?(?=$|\s)"#, in: text),
           let year = Int(m.groups[1]),
           let range = yearRange(year: year, calendar: calendar) {
            return (
                DateFilter(intervals: [range], label: "\(year)년"),
                stripMatch(m.fullRange, from: text)
            )
        }

        // 11) "(올해|작년|재작년)" 단독
        if let m = firstRegexMatch(#"(?:^|\s)(올해|작년|재작년)(?:에|의)?(?=$|\s)"#, in: text) {
            let year = resolveRelativeYear(m.groups[1], currentYear: currentYear)
            if let range = yearRange(year: year, calendar: calendar) {
                return (
                    DateFilter(intervals: [range], label: "\(year)년"),
                    stripMatch(m.fullRange, from: text)
                )
            }
        }

        // 12) "M월" 단독 (가장 최근 도래한 해당 월: m <= currentMonth면 올해, 아니면 작년)
        if let m = firstRegexMatch(#"(?:^|\s)(1[0-2]|0?[1-9])월(?:에|의|달)?(?=$|\s)"#, in: text),
           let month = Int(m.groups[1]) {
            let resolvedYear = month <= currentMonth ? currentYear : (currentYear - 1)
            if let range = monthRange(year: resolvedYear, month: month, calendar: calendar) {
                return (
                    DateFilter(intervals: [range], label: "\(resolvedYear)년 \(month)월"),
                    stripMatch(m.fullRange, from: text)
                )
            }
        }

        return (nil, text)
    }

    private nonisolated static func resolveRelativeYear(_ keyword: String, currentYear: Int) -> Int {
        switch keyword {
        case "작년": return currentYear - 1
        case "재작년": return currentYear - 2
        default: return currentYear
        }
    }

    private nonisolated static func yearRange(year: Int, calendar: Calendar) -> DateIntervalRange? {
        guard let start = calendar.date(from: DateComponents(year: year, month: 1, day: 1)),
              let end = calendar.date(from: DateComponents(year: year + 1, month: 1, day: 1)) else {
            return nil
        }
        return DateIntervalRange(start: start, end: end)
    }

    private nonisolated static func monthRange(year: Int, month: Int, calendar: Calendar) -> DateIntervalRange? {
        guard let start = calendar.date(from: DateComponents(year: year, month: month, day: 1)),
              let end = calendar.date(byAdding: .month, value: 1, to: start) else {
            return nil
        }
        return DateIntervalRange(start: start, end: end)
    }

    private nonisolated static func dayRange(year: Int, month: Int, day: Int, calendar: Calendar) -> DateIntervalRange? {
        let comps = DateComponents(year: year, month: month, day: day)
        guard let start = calendar.date(from: comps),
              calendar.component(.year, from: start) == year,
              calendar.component(.month, from: start) == month,
              calendar.component(.day, from: start) == day,
              let end = calendar.date(byAdding: .day, value: 1, to: start) else {
            return nil
        }
        return DateIntervalRange(start: start, end: end)
    }

    private nonisolated static func seasonIntervals(year: Int, season: String, calendar: Calendar) -> [DateIntervalRange] {
        switch season {
        case "봄":
            if let s = calendar.date(from: DateComponents(year: year, month: 3, day: 1)),
               let e = calendar.date(from: DateComponents(year: year, month: 6, day: 1)) {
                return [DateIntervalRange(start: s, end: e)]
            }
        case "여름":
            if let s = calendar.date(from: DateComponents(year: year, month: 6, day: 1)),
               let e = calendar.date(from: DateComponents(year: year, month: 9, day: 1)) {
                return [DateIntervalRange(start: s, end: e)]
            }
        case "가을":
            if let s = calendar.date(from: DateComponents(year: year, month: 9, day: 1)),
               let e = calendar.date(from: DateComponents(year: year, month: 12, day: 1)) {
                return [DateIntervalRange(start: s, end: e)]
            }
        case "겨울":
            // 한국어 "2025년 겨울"은 2025년 1~2월 + 2025년 12월~2026년 2월 합집합으로 해석
            var out: [DateIntervalRange] = []
            if let s1 = calendar.date(from: DateComponents(year: year, month: 1, day: 1)),
               let e1 = calendar.date(from: DateComponents(year: year, month: 3, day: 1)) {
                out.append(DateIntervalRange(start: s1, end: e1))
            }
            if let s2 = calendar.date(from: DateComponents(year: year, month: 12, day: 1)),
               let e2 = calendar.date(from: DateComponents(year: year + 1, month: 3, day: 1)) {
                out.append(DateIntervalRange(start: s2, end: e2))
            }
            return out
        default:
            break
        }
        return []
    }

    // MARK: - Regex & Residual Cleanup Helpers

    private struct RegexMatchResult: Sendable {
        let fullRange: Range<String.Index>
        let groups: [String]

        nonisolated init(fullRange: Range<String.Index>, groups: [String]) {
            self.fullRange = fullRange
            self.groups = groups
        }
    }

    private nonisolated static func firstRegexMatch(_ pattern: String, in text: String) -> RegexMatchResult? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return nil
        }
        let nsRange = NSRange(text.startIndex..<text.endIndex, in: text)
        guard let match = regex.firstMatch(in: text, options: [], range: nsRange),
              let fullRange = Range(match.range, in: text) else {
            return nil
        }
        var groups: [String] = []
        groups.reserveCapacity(match.numberOfRanges)
        for i in 0..<match.numberOfRanges {
            if let r = Range(match.range(at: i), in: text) {
                groups.append(String(text[r]))
            } else {
                groups.append("")
            }
        }
        return RegexMatchResult(fullRange: fullRange, groups: groups)
    }

    private nonisolated static func stripMatch(_ range: Range<String.Index>, from text: String) -> String {
        var copy = text
        copy.replaceSubrange(range, with: " ")
        return copy.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private nonisolated static func removeFirstRegexMatch(_ pattern: String, in text: String) -> String? {
        guard let m = firstRegexMatch(pattern, in: text) else { return nil }
        return stripMatch(m.fullRange, from: text)
    }

    private nonisolated static func cleanupResidualSemanticQuery(_ text: String, strippedMetadata: Bool) -> String {
        var s = text.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard strippedMetadata else { return s }

        // 메타데이터만 제거하고 남는 무의미 잔여 토큰("사진", "찍은", "저장한", "에", "의") 제거
        let residualJunk: Set<String> = [
            "사진", "사진들", "이미지", "찍은", "찍었던", "저장한", "저장된",
            "보관된", "에", "의", "때", "것", "거", "전부", "모두", "다"
        ]
        var tokens = s.split(whereSeparator: \.isWhitespace).map(String.init)
        while let first = tokens.first, residualJunk.contains(first.lowercased()) {
            tokens.removeFirst()
        }
        while let last = tokens.last, residualJunk.contains(last.lowercased()) {
            tokens.removeLast()
        }
        s = tokens.joined(separator: " ")
        return s
    }
}
