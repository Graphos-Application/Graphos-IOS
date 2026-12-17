//
//  GraphosCoreMLModelProvider.swift
//  Graphos
//
//  번들에 GraphosImageEncoder / GraphosTextEncoder / graphos_tokenizer.json(+ graphos_metadata.json)
//  파일만 넣으면 자동으로 Core ML (ANE) SigLIP 2 엔진이 활성화됨.
//  - 제3자 감사 반영 최적화:
//    1) 경량 메타데이터(graphos_metadata.json) 우선 로드 (메인 스레드 <0.1ms)
//    2) 대형 모델(>=1024d) 언로드/로드+추론 단일 락 직렬화 (Jetsam OOM 레이스 원천 차단)
//    3) 경량 모델(<=768d, Base-256/Base-384) 이미지/텍스트 동시 RAM 상주 + 락 분리 + 전처리 락 외부화
//    4) Apple Accelerate(vDSP) SIMD 픽셀 정규화 + Zero-Copy EXIF 회전 + Float16 출력 fast-path
//    5) 문서 프로토타입 임베딩 UserDefaults 영구 캐시(첫 검색 0ms) + 대소문자 보존 진짜 LRU 쿼리 캐시
//

import Foundation
import CoreML
import CoreGraphics
import ImageIO
import Accelerate

enum GraphosCoreMLError: Error {
    case modelNotBundled
    case invalidInputTensor
    case imageResizeFailed
    case missingOutputEmbedding
}

private struct GraphosTokenizerMetadataOnly: Decodable {
    let max_length: Int?
    let model_version: String?
    let image_size: Int?
    let embedding_dim: Int?
}

final class GraphosCoreMLModelProvider: @unchecked Sendable {
    static let shared = GraphosCoreMLModelProvider()

    private let imageModelCandidates = [
        "GraphosImageEncoder",
        "GraphosImageEncoder_int8",
        "GraphosImageEncoder_fp16",
        "GraphosImageEncoder_palettize6"
    ]

    private let textModelCandidates = [
        "GraphosTextEncoder",
        "GraphosTextEncoder_int8",
        "GraphosTextEncoder_fp16",
        "GraphosTextEncoder_palettize6"
    ]

    private let metadataCandidates = ["graphos_metadata"]
    private let tokenizerCandidates = ["graphos_tokenizer"]

    private static let sharedSRGBColorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

    // 공통 락(메타데이터/캐시/대형 모델 스왑), 경량 모델 전용 분리 추론 락
    private let stateLock = NSLock()
    private let heavyModelLock = NSLock()
    private let imageInferenceLock = NSLock()
    private let textInferenceLock = NSLock()

    private var hasCheckedMetadata = false
    private var bundleAssetsPresent = false
    private var cachedImageURL: URL?
    private var cachedTextURL: URL?
    private var cachedCompiledImageURL: URL?
    private var cachedCompiledTextURL: URL?
    private var cachedTokenizerURL: URL?

    private var imageModel: MLModel?
    private var textModel: MLModel?
    private var tokenizer: GraphosBPETokenizer?
    private var queryEmbeddingCache: [String: [Float]] = [:]
    private var queryCacheOrder: [String] = []
    private var cachedDocumentPrototype: [Float]? = nil

    private(set) var imageSize: Int = 256
    private(set) var embeddingDim: Int = 768
    private(set) var maxSequenceLength: Int = 64
    private(set) var modelSignature: String = "none"

    private nonisolated func readMetadataSnapshot() -> (
        isAvailable: Bool,
        imageSize: Int,
        embeddingDim: Int,
        maxSeq: Int,
        imgURL: URL?,
        txtURL: URL?,
        tokURL: URL?
    ) {
        ensureMetadataLoaded()
        stateLock.lock()
        defer { stateLock.unlock() }
        return (
            bundleAssetsPresent,
            imageSize,
            embeddingDim,
            maxSequenceLength,
            cachedImageURL,
            cachedTextURL,
            cachedTokenizerURL
        )
    }

    /// 앱 시작 시 번들 파일 존재 + 초경량 메타데이터(<200B)만 확인
    nonisolated var isAvailable: Bool {
        readMetadataSnapshot().isAvailable
    }

    /// 경량 ANE 모델(Base-256 / Base-384, <=768d, 각 ~150MB)은 두 인코더를 RAM에 동시 상주 가능
    nonisolated var isCompactModel: Bool {
        readMetadataSnapshot().embeddingDim <= 768
    }

    private nonisolated init() {
        NotificationCenter.default.addObserver(
            forName: NSNotification.Name("UIApplicationDidReceiveMemoryWarningNotification"),
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.unloadAllModels()
        }
    }

    private nonisolated func findBundledModelURL(candidates: [String]) -> URL? {
        for name in candidates {
            if let compiled = Bundle.main.url(forResource: name, withExtension: "mlmodelc") {
                return compiled
            }
            if let pkg = Bundle.main.url(forResource: name, withExtension: "mlpackage") {
                return pkg
            }
        }
        return nil
    }

    private nonisolated func findJSONURL(candidates: [String]) -> URL? {
        for name in candidates {
            if let url = Bundle.main.url(forResource: name, withExtension: "json") {
                return url
            }
        }
        return nil
    }

    private nonisolated func resolveCompiledURL(for rawURL: URL, isImage: Bool) throws -> URL {
        if rawURL.pathExtension != "mlpackage" {
            return rawURL
        }
        stateLock.lock()
        let cached = isImage ? cachedCompiledImageURL : cachedCompiledTextURL
        stateLock.unlock()
        if let cached, FileManager.default.fileExists(atPath: cached.path) {
            return cached
        }
        let compiled = try MLModel.compileModel(at: rawURL)
        stateLock.lock()
        if isImage {
            cachedCompiledImageURL = compiled
        } else {
            cachedCompiledTextURL = compiled
        }
        stateLock.unlock()
        return compiled
    }

    private nonisolated func loadMLModel(at url: URL, isImage: Bool) throws -> MLModel {
        let compiledURL = try resolveCompiledURL(for: url, isImage: isImage)

        // 이미지 인코더는 항상 ANE+CPU(.cpuAndNeuralEngine) 우선 -> UI 120Hz GPU 렌더링과 경합 없음 + Metal RAM 절감
        let primaryConfig = MLModelConfiguration()
        primaryConfig.computeUnits = .cpuAndNeuralEngine
        if let model = try? MLModel(contentsOf: compiledURL, configuration: primaryConfig) {
            return model
        }

        let fallbackConfig = MLModelConfiguration()
        fallbackConfig.computeUnits = .cpuOnly
        return try MLModel(contentsOf: compiledURL, configuration: fallbackConfig)
    }

    /// 초경량 메타데이터만 읽어 imageSize/embeddingDim/modelSignature 초기화
    nonisolated func ensureMetadataLoaded() {
        stateLock.lock()
        defer { stateLock.unlock() }

        guard !hasCheckedMetadata else { return }
        hasCheckedMetadata = true

        guard let imgURL = findBundledModelURL(candidates: imageModelCandidates),
              let txtURL = findBundledModelURL(candidates: textModelCandidates),
              let tokURL = findJSONURL(candidates: tokenizerCandidates) else {
            bundleAssetsPresent = false
            modelSignature = "none"
            return
        }

        cachedImageURL = imgURL
        cachedTextURL = txtURL
        cachedTokenizerURL = tokURL

        // graphos_metadata.json(<200B)이 있으면 즉시 읽고, 없을 때만 tokenizer.json 폴백
        let metaURL = findJSONURL(candidates: metadataCandidates) ?? tokURL
        var version = "siglip2"
        if let data = try? Data(contentsOf: metaURL),
           let meta = try? JSONDecoder().decode(GraphosTokenizerMetadataOnly.self, from: data) {
            if let sz = meta.image_size, sz > 0 { self.imageSize = sz }
            if let dim = meta.embedding_dim, dim > 0 { self.embeddingDim = dim }
            if let ml = meta.max_length, ml >= 8 { self.maxSequenceLength = ml }
            if let ver = meta.model_version, !ver.isEmpty { version = ver }
        }

        self.modelSignature = "\(version)_\(self.imageSize)_d\(self.embeddingDim)_r3"
        self.bundleAssetsPresent = true
    }

    /// heavyModelLock(대형) 또는 imageInferenceLock(경량) 하에서 호출.
    /// 제3자 사후 검증(P0) 수정: 디스크/ANE 로드 및 resolveCompiledURL을 stateLock 밖에서 수행해 재진입 데드락 원천 제거!
    private nonisolated func obtainImageModel(isHeavy: Bool) throws -> MLModel {
        stateLock.lock()
        if let existing = self.imageModel {
            stateLock.unlock()
            return existing
        }
        guard let imgURL = cachedImageURL else {
            stateLock.unlock()
            throw GraphosCoreMLError.modelNotBundled
        }
        if isHeavy {
            self.textModel = nil
        }
        stateLock.unlock()

        // stateLock을 잡지 않고 컴파일/로드 수행 -> 데드락 및 캐시/반대편 인코더 블로킹 완전 제거
        let loadedImg = try loadMLModel(at: imgURL, isImage: true)

        stateLock.lock()
        if let pixelConstraint = loadedImg.modelDescription.inputDescriptionsByName["pixel_values"]?.multiArrayConstraint,
           pixelConstraint.shape.count >= 4 {
            self.imageSize = pixelConstraint.shape[2].intValue
        }
        if let outConstraint = loadedImg.modelDescription.outputDescriptionsByName["embedding"]?.multiArrayConstraint,
           let lastDim = outConstraint.shape.last, lastDim.intValue > 0 {
            self.embeddingDim = lastDim.intValue
        }
        self.imageModel = loadedImg
        stateLock.unlock()
        return loadedImg
    }

    /// heavyModelLock(대형) 또는 textInferenceLock(경량) 하에서 호출 (stateLock 비점유 로드)
    private nonisolated func obtainTextModelAndTokenizer(isHeavy: Bool) throws -> (MLModel, GraphosBPETokenizer) {
        stateLock.lock()
        if isHeavy {
            self.imageModel = nil
        }
        let existingTok = self.tokenizer
        let existingTxt = self.textModel
        let tokURL = self.cachedTokenizerURL
        let txtURL = self.cachedTextURL
        stateLock.unlock()

        let loadedTok: GraphosBPETokenizer
        if let existingTok {
            loadedTok = existingTok
        } else {
            guard let tokURL else {
                throw GraphosCoreMLError.modelNotBundled
            }
            let parsedTok = try GraphosBPETokenizer(contentsOf: tokURL)
            stateLock.lock()
            self.tokenizer = parsedTok
            stateLock.unlock()
            loadedTok = parsedTok
        }

        let loadedTxt: MLModel
        if let existingTxt {
            loadedTxt = existingTxt
        } else {
            guard let txtURL else {
                throw GraphosCoreMLError.modelNotBundled
            }
            let compiledTxt = try loadMLModel(at: txtURL, isImage: false)
            stateLock.lock()
            if let idsConstraint = compiledTxt.modelDescription.inputDescriptionsByName["input_ids"]?.multiArrayConstraint,
               idsConstraint.shape.count >= 2 {
                self.maxSequenceLength = idsConstraint.shape[1].intValue
            }
            self.textModel = compiledTxt
            stateLock.unlock()
            loadedTxt = compiledTxt
        }
        return (loadedTxt, loadedTok)
    }

    nonisolated func unloadImageModel() {
        let snap = readMetadataSnapshot()
        if snap.embeddingDim >= 1024 {
            heavyModelLock.lock()
            stateLock.lock()
            self.imageModel = nil
            stateLock.unlock()
            heavyModelLock.unlock()
        } else {
            imageInferenceLock.lock()
            stateLock.lock()
            self.imageModel = nil
            stateLock.unlock()
            imageInferenceLock.unlock()
        }
    }

    nonisolated func unloadAllModels() {
        heavyModelLock.lock()
        imageInferenceLock.lock()
        textInferenceLock.lock()
        stateLock.lock()
        self.imageModel = nil
        self.textModel = nil
        self.tokenizer = nil
        self.queryEmbeddingCache.removeAll()
        self.queryCacheOrder.removeAll()
        self.cachedDocumentPrototype = nil
        stateLock.unlock()
        textInferenceLock.unlock()
        imageInferenceLock.unlock()
        heavyModelLock.unlock()
    }

    /// CGImage (+ zero-copy EXIF orientation) -> vDSP SIMD 전처리(락 밖 실행) -> ANE 추론 -> L2 정규화 임베딩
    nonisolated func encodeImage(_ cgImage: CGImage, orientation: CGImagePropertyOrientation = .up) throws -> [Float] {
        let snap = readMetadataSnapshot()
        guard snap.isAvailable else { throw GraphosCoreMLError.modelNotBundled }
        let isHeavy = snap.embeddingDim >= 1024

        // CPU 전처리(리사이즈+EXIF 회전+vDSP 정규화)를 락 밖에서 수행해 다음 배치 디코드/추론과 완전 오버랩
        let pixelArray = try autoreleasepool {
            try makeNormalizedPixelArray(from: cgImage, size: snap.imageSize, orientation: orientation)
        }

        let runWithModel: (MLModel) throws -> [Float] = { model in
            let provider = try MLDictionaryFeatureProvider(dictionary: [
                "pixel_values": MLFeatureValue(multiArray: pixelArray)
            ])
            let output = try model.prediction(from: provider)
            guard let multiArray = output.featureValue(for: "embedding")?.multiArrayValue else {
                throw GraphosCoreMLError.missingOutputEmbedding
            }
            return self.l2Normalize(self.extractFloatVector(from: multiArray))
        }

        if isHeavy {
            // 대형 모델: 언로드/로드/추론을 단일 락 안에서 직렬화해 SO400M OOM 레이스 원천 차단
            heavyModelLock.lock()
            defer { heavyModelLock.unlock() }
            return try autoreleasepool {
                let model = try obtainImageModel(isHeavy: true)
                return try runWithModel(model)
            }
        } else {
            // 경량 모델: 이미지 전용 락만 사용 -> 검색(TextEncoder)과 완전 독립 병렬 실행
            imageInferenceLock.lock()
            defer { imageInferenceLock.unlock() }
            return try autoreleasepool {
                let model = try obtainImageModel(isHeavy: false)
                return try runWithModel(model)
            }
        }
    }

    /// 검색/인코딩 공용 한국어 명령형 어미·구어체·문장부호 정규화기 (encodeSearchQuery와 HybridPhotoSearchEngine이 공유)
    nonisolated static func cleanSearchCommand(_ query: String) -> String {
        var cleaned = query
            .precomposedStringWithCanonicalMapping
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return cleaned }

        // 끝 문장부호 반복 제거 ("강아지 찾아줘?!" -> "강아지 찾아줘")
        while let last = cleaned.last, "?!.,~…".contains(last) {
            cleaned.removeLast()
            cleaned = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        let suffixes = [
            " 사진 찾아주세요", " 사진 보여주세요", " 사진 검색해주세요",
            " 사진 찾아줘", " 사진 보여줘", " 사진 검색해줘", " 사진 찾아 줘", " 사진 보여 줘",
            " 찍은 사진", " 찍은 거", " 찍은거",
            "을 찾아주세요", "를 찾아주세요", " 찾아주세요", "찾아주세요",
            "을 보여주세요", "를 보여주세요", " 보여주세요", "보여주세요",
            "을 알려주세요", "를 알려주세요", " 알려주세요", "알려주세요",
            "을 찾아줘", "를 찾아줘", " 찾아줘", "찾아줘", " 찾아 줘",
            "을 보여줘", "를 보여줘", " 보여줘", "보여줘", " 보여 줘",
            "을 검색해줘", "를 검색해줘", " 검색해줘", "검색해줘",
            "을 알려줘", "를 알려줘", " 알려줘", "알려줘",
            " 어디있어", " 어디 있어", " 어딨어", " 어디야",
            " 있나요", " 있어", " 찾아봐", " 보여줄래", " 찾아줄래"
        ]

        // 최대 2회 반복 제거 (예: "강아지 찍은 사진 찾아줘" -> "강아지")
        for _ in 0..<2 {
            var matched = false
            for suffix in suffixes {
                if cleaned.hasSuffix(suffix) {
                    let candidate = String(cleaned.dropLast(suffix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                    if candidate.count >= 2 {
                        cleaned = candidate
                        matched = true
                        break
                    }
                }
            }
            if !matched { break }
        }
        return cleaned
    }

    private static let knownUppercaseAcronyms: Set<String> = [
        "3d", "2d", "4k", "pc", "cpu", "gpu", "ai", "ml", "led", "rgb", "pdf",
        "qr", "usb", "ppt", "ktx", "tv", "atm", "pcb", "lcd", "ssd", "ram", "ios", "mac"
    ]

    private static let nonPhotoDigitalKeywords: [String] = [
        "영수증", "필기", "메모", "문서", "캡처", "노트", "악보", "타브", "스크린샷", "스샷",
        "카톡", "카카오톡", "시간표", "슬라이드", "ppt", "pdf", "코드", "차트", "그래프", "다이어그램",
        "회로도", "qr", "바코드", "기프티콘", "쿠폰"
    ]

    private nonisolated static func normalizeKnownAcronyms(_ text: String) -> String {
        let tokens = text.split(separator: " ", omittingEmptySubsequences: false)
        let mapped = tokens.map { raw -> String in
            let s = String(raw)
            let low = s.lowercased()
            if knownUppercaseAcronyms.contains(low) {
                return low.uppercased()
            }
            // "3d프린터" 같은 접두 영문 약어 대응
            for ac in ["3d", "2d", "4k", "qr", "pc", "ai", "led", "rgb", "pdf", "ppt", "usb", "pcb"] {
                if low.hasPrefix(ac) && low.count > ac.count {
                    let rest = String(s.dropFirst(ac.count))
                    return ac.uppercased() + rest
                }
            }
            return s
        }
        return mapped.joined(separator: " ")
    }

    /// 시각 기반 문서/필기/캡처 자동 게이트용 프로토타입 벡터 (modelSignature별 UserDefaults 영구 캐시 -> 재실행 후 첫 검색 0ms)
    nonisolated func documentPrototypeEmbedding() -> [Float]? {
        ensureMetadataLoaded()
        stateLock.lock()
        if let cached = cachedDocumentPrototype {
            stateLock.unlock()
            return cached
        }
        stateLock.unlock()

        let udKey = "graphos.docProto.\(modelSignature)"
        if let saved = UserDefaults.standard.data(forKey: udKey) {
            let decoded = PhotoEmbedding.decodeVector(saved)
            if decoded.count == embeddingDim {
                stateLock.lock()
                cachedDocumentPrototype = decoded
                stateLock.unlock()
                return decoded
            }
        }

        let docPrompts = [
            "텍스트가 적힌 문서 필기 노트 화면",
            "표와 차트 다이어그램 문서 캡처",
            "수학 공식 메모지 필기 캡처"
        ]
        var sumVec: [Float]? = nil
        for p in docPrompts {
            guard let vec = try? encodeText(p) else { continue }
            if var acc = sumVec, acc.count == vec.count {
                vDSP_vadd(acc, 1, vec, 1, &acc, 1, vDSP_Length(vec.count))
                sumVec = acc
            } else {
                sumVec = vec
            }
        }
        guard let sumVec else { return nil }
        let normalized = l2Normalize(sumVec)
        UserDefaults.standard.set(PhotoEmbedding.encodeVector(normalized), forKey: udKey)
        stateLock.lock()
        cachedDocumentPrototype = normalized
        stateLock.unlock()
        return normalized
    }

    /// 짧은 키워드/영문 약어 및 명령형 문장 검색 정확도를 높이기 위한 가중 프롬프트 평균 임베딩 + 대소문자 보존 진짜 LRU 캐시
    nonisolated func encodeSearchQuery(_ query: String) throws -> [Float] {
        let rawTrimmed = query
            .precomposedStringWithCanonicalMapping
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawTrimmed.isEmpty else { return try encodeText(rawTrimmed) }

        // BPE는 대소문자를 구분하므로 캐시 키에 원문 대소문자 보존 + 진짜 LRU 갱신
        stateLock.lock()
        if let hit = queryEmbeddingCache[rawTrimmed] {
            if let idx = queryCacheOrder.firstIndex(of: rawTrimmed) {
                queryCacheOrder.remove(at: idx)
                queryCacheOrder.append(rawTrimmed)
            }
            stateLock.unlock()
            return hit
        }
        stateLock.unlock()

        let cleaned = Self.cleanSearchCommand(rawTrimmed)
        let acronymNormalized = Self.normalizeKnownAcronyms(cleaned)
        let cleanedLow = cleaned.lowercased()
        let isDigitalOrDoc = Self.nonPhotoDigitalKeywords.contains(where: { cleanedLow.contains($0) })

        var weightedVariants: [(String, Float)] = []
        if acronymNormalized != cleaned {
            weightedVariants.append((cleaned, 0.35))
            weightedVariants.append((acronymNormalized, 0.40))
        } else {
            weightedVariants.append((cleaned, 0.65))
        }

        // 자연물/사물 짧은 키워드(<=8자, <=2어절)만 "~ 사진" 보조 프롬프트를 가중 결합 (디지털/문서 캡처에는 생략)
        let wordCount = cleaned.split(whereSeparator: \.isWhitespace).count
        if !isDigitalOrDoc, cleaned.count <= 8, !cleaned.contains("사진"), wordCount <= 2 {
            weightedVariants.append(("\(acronymNormalized) 사진", 0.35))
        }

        var sumVec: [Float]? = nil
        for (text, weight) in weightedVariants {
            let vec = try encodeText(text)
            var w = weight
            var scaled = [Float](repeating: 0, count: vec.count)
            vDSP_vsmul(vec, 1, &w, &scaled, 1, vDSP_Length(vec.count))
            if var acc = sumVec, acc.count == scaled.count {
                vDSP_vadd(acc, 1, scaled, 1, &acc, 1, vDSP_Length(scaled.count))
                sumVec = acc
            } else {
                sumVec = scaled
            }
        }
        guard let sumVec else { return try encodeText(cleaned) }
        let finalVec = l2Normalize(sumVec)

        stateLock.lock()
        queryEmbeddingCache[rawTrimmed] = finalVec
        if let idx = queryCacheOrder.firstIndex(of: rawTrimmed) {
            queryCacheOrder.remove(at: idx)
        }
        queryCacheOrder.append(rawTrimmed)
        if queryCacheOrder.count > 32 {
            let evicted = queryCacheOrder.removeFirst()
            queryEmbeddingCache.removeValue(forKey: evicted)
        }
        stateLock.unlock()
        return finalVec
    }

    /// 한국어/영어 검색 문장 -> BPE 토크나이징 -> Core ML TextEncoder -> L2 정규화 임베딩
    nonisolated func encodeText(_ query: String) throws -> [Float] {
        ensureMetadataLoaded()
        let seqLen = self.maxSequenceLength

        let runInference: (MLModel, GraphosBPETokenizer) throws -> [Float] = { model, tok in
            try autoreleasepool {
                let ids = tok.encode(query)
                let inputArray = try MLMultiArray(shape: [1, NSNumber(value: seqLen)], dataType: .int32)
                let stride1 = inputArray.strides[1].intValue
                let ptr = inputArray.dataPointer.assumingMemoryBound(to: Int32.self)
                for i in 0..<seqLen {
                    ptr[i * stride1] = i < ids.count ? ids[i] : tok.padId
                }
                let provider = try MLDictionaryFeatureProvider(dictionary: [
                    "input_ids": MLFeatureValue(multiArray: inputArray)
                ])
                let output = try model.prediction(from: provider)
                guard let multiArray = output.featureValue(for: "embedding")?.multiArrayValue else {
                    throw GraphosCoreMLError.missingOutputEmbedding
                }
                return self.l2Normalize(self.extractFloatVector(from: multiArray))
            }
        }

        let snap = readMetadataSnapshot()
        guard snap.isAvailable else { throw GraphosCoreMLError.modelNotBundled }
        let isHeavy = snap.embeddingDim >= 1024

        if isHeavy {
            heavyModelLock.lock()
            defer { heavyModelLock.unlock() }
            let (model, tok) = try obtainTextModelAndTokenizer(isHeavy: true)
            return try runInference(model, tok)
        } else {
            textInferenceLock.lock()
            defer { textInferenceLock.unlock() }
            let (model, tok) = try obtainTextModelAndTokenizer(isHeavy: false)
            return try runInference(model, tok)
        }
    }

    /// SiglipImageProcessor와 동일한 RGB 리사이즈 + Zero-Copy EXIF 회전 + vDSP SIMD [-1, 1] 정규화
    private nonisolated func makeNormalizedPixelArray(
        from cgImage: CGImage,
        size: Int,
        orientation: CGImagePropertyOrientation
    ) throws -> MLMultiArray {
        let bytesPerPixel = 4
        let bytesPerRow = size * bytesPerPixel
        var rgba = [UInt8](repeating: 0, count: size * bytesPerRow)

        let bitmapInfo = CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue

        guard let ctx = CGContext(
            data: &rgba,
            width: size,
            height: size,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: Self.sharedSRGBColorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            throw GraphosCoreMLError.imageResizeFailed
        }

        ctx.interpolationQuality = .medium
        let s = CGFloat(size)
        // EXIF 회전을 추가 비트맵 복사 없이 리사이즈 드로우 1패스에 통합 (20~97MB RAM 스파이크 제거)
        switch orientation {
        case .up:
            break
        case .upMirrored:
            ctx.translateBy(x: s, y: 0); ctx.scaleBy(x: -1, y: 1)
        case .down:
            ctx.translateBy(x: s, y: s); ctx.rotate(by: .pi)
        case .downMirrored:
            ctx.translateBy(x: 0, y: s); ctx.scaleBy(x: 1, y: -1)
        case .right:
            ctx.translateBy(x: 0, y: s); ctx.rotate(by: -.pi / 2)
        case .rightMirrored:
            // EXIF 7: (x,y) -> (y,x) : raw TL(0,s) -> BR(s,0), raw TR(s,s) -> TR(s,s)
            ctx.rotate(by: .pi / 2); ctx.scaleBy(x: 1, y: -1)
        case .left:
            ctx.translateBy(x: s, y: 0); ctx.rotate(by: .pi / 2)
        case .leftMirrored:
            // EXIF 5: (x,y) -> (s-y, s-x) : raw TL(0,s) -> TL(0,s), raw TR(s,s) -> BL(0,0)
            ctx.translateBy(x: s, y: s); ctx.rotate(by: -.pi / 2); ctx.scaleBy(x: 1, y: -1)
        @unknown default:
            break
        }
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: s, height: s))

        let array = try MLMultiArray(
            shape: [1, 3, NSNumber(value: size), NSNumber(value: size)],
            dataType: .float32
        )
        let sC = array.strides[1].intValue
        let sY = array.strides[2].intValue
        let sX = array.strides[3].intValue
        let dst = array.dataPointer.assumingMemoryBound(to: Float.self)
        let pixelCount = size * size

        if sX == 1 && sY == size {
            var scale: Float = 2.0 / 255.0
            var bias: Float = -1.0
            let n = vDSP_Length(pixelCount)
            rgba.withUnsafeBufferPointer { srcBuf in
                guard let base = srcBuf.baseAddress else { return }
                let rDst = dst
                let gDst = dst.advanced(by: sC)
                let bDst = dst.advanced(by: 2 * sC)
                vDSP_vfltu8(base, 4, rDst, 1, n)
                vDSP_vsmsa(rDst, 1, &scale, &bias, rDst, 1, n)
                vDSP_vfltu8(base.advanced(by: 1), 4, gDst, 1, n)
                vDSP_vsmsa(gDst, 1, &scale, &bias, gDst, 1, n)
                vDSP_vfltu8(base.advanced(by: 2), 4, bDst, 1, n)
                vDSP_vsmsa(bDst, 1, &scale, &bias, bDst, 1, n)
            }
        } else {
            let scale: Float = 2.0 / 255.0
            for y in 0..<size {
                let rowBase = y * bytesPerRow
                let yOffset = y * sY
                for x in 0..<size {
                    let p = rowBase + x * 4
                    let base = yOffset + x * sX
                    dst[base] = Float(rgba[p]) * scale - 1.0
                    dst[sC + base] = Float(rgba[p + 1]) * scale - 1.0
                    dst[2 * sC + base] = Float(rgba[p + 2]) * scale - 1.0
                }
            }
        }

        return array
    }

    private nonisolated func extractFloatVector(from array: MLMultiArray) -> [Float] {
        let count = array.count
        var result = [Float](repeating: 0, count: count)

        if array.strides.last?.intValue == 1 {
            if array.dataType == .float32 {
                let ptr = array.dataPointer.assumingMemoryBound(to: Float.self)
                result.withUnsafeMutableBufferPointer { dst in
                    if let base = dst.baseAddress {
                        base.update(from: ptr, count: count)
                    }
                }
                return result
            }
            if array.dataType == .float16 {
                let ptr = array.dataPointer.assumingMemoryBound(to: Float16.self)
                for i in 0..<count {
                    result[i] = Float(ptr[i])
                }
                return result
            }
        }

        for i in 0..<count {
            result[i] = array[i].floatValue
        }
        return result
    }

    private nonisolated func l2Normalize(_ vector: [Float]) -> [Float] {
        guard !vector.isEmpty else { return vector }
        var sumSq: Float = 0
        vDSP_svesq(vector, 1, &sumSq, vDSP_Length(vector.count))
        let norm = sqrt(sumSq)
        guard norm > 1e-8 else { return vector }
        var inv = 1.0 / norm
        var out = [Float](repeating: 0, count: vector.count)
        vDSP_vsmul(vector, 1, &inv, &out, 1, vDSP_Length(vector.count))
        return out
    }
}
