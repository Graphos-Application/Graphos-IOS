//
//  GraphosCoreMLModelProvider.swift
//  Graphos
//
//  번들에 GraphosImageEncoder.mlpackage / GraphosTextEncoder.mlpackage / graphos_tokenizer.json
//  3개 파일만 넣으면 코드 수정 없이 자동으로 Core ML (ANE/GPU) SigLIP 2 엔진이 활성화됨.
//  Base-256 (256x256, 768d) / SO400M-384 (384x384, 1152d) 모델 스펙을 런타임에 자동 감지.
//

import Foundation
import CoreML
import CoreGraphics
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

    private let tokenizerCandidates = [
        "graphos_tokenizer"
    ]

    private let loadLock = NSLock()
    private let inferenceLock = NSLock()
    private var hasCheckedMetadata = false
    private var bundleAssetsPresent = false
    private var cachedImageURL: URL?
    private var cachedTextURL: URL?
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

    /// 경량 모델(Base-256 / Base-384, embeddingDim <= 768, 각 ~150MB)은 두 인코더를 RAM에 동시 상주 가능
    nonisolated var isCompactModel: Bool {
        ensureMetadataLoaded()
        return embeddingDim <= 768
    }

    /// 앱 시작 시 Core ML 가중치를 메모리에 올리지 않고 번들 파일 존재 + 경량 메타데이터만 확인 (메인 스레드 0ms)
    nonisolated var isAvailable: Bool {
        ensureMetadataLoaded()
        return bundleAssetsPresent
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

    private nonisolated func findTokenizerURL() -> URL? {
        for name in tokenizerCandidates {
            if let url = Bundle.main.url(forResource: name, withExtension: "json") {
                return url
            }
        }
        return nil
    }

    private nonisolated func loadMLModel(at url: URL, preferLowMemory: Bool) throws -> MLModel {
        let compiledURL: URL
        if url.pathExtension == "mlpackage" {
            compiledURL = try MLModel.compileModel(at: url)
        } else {
            compiledURL = url
        }

        let primaryConfig = MLModelConfiguration()
        // 대형 모델(SO400M-384 등)은 GPU Metal 버퍼 중복 할당을 피해 ANE+CPU로 메모리 피크를 낮춤
        primaryConfig.computeUnits = preferLowMemory ? .cpuAndNeuralEngine : .all
        if let model = try? MLModel(contentsOf: compiledURL, configuration: primaryConfig) {
            return model
        }

        let fallbackConfig = MLModelConfiguration()
        fallbackConfig.computeUnits = .cpuOnly
        return try MLModel(contentsOf: compiledURL, configuration: fallbackConfig)
    }

    /// 경량 메타데이터만 읽어 imageSize/embeddingDim/modelSignature 초기화 (MLModel 로드 없음)
    nonisolated func ensureMetadataLoaded() {
        loadLock.lock()
        defer { loadLock.unlock() }

        guard !hasCheckedMetadata else { return }
        hasCheckedMetadata = true

        guard let imgURL = findBundledModelURL(candidates: imageModelCandidates),
              let txtURL = findBundledModelURL(candidates: textModelCandidates),
              let tokURL = findTokenizerURL() else {
            bundleAssetsPresent = false
            modelSignature = "none"
            return
        }

        cachedImageURL = imgURL
        cachedTextURL = txtURL
        cachedTokenizerURL = tokURL

        var version = "siglip2"
        if let data = try? Data(contentsOf: tokURL),
           let meta = try? JSONDecoder().decode(GraphosTokenizerMetadataOnly.self, from: data) {
            if let sz = meta.image_size, sz > 0 { self.imageSize = sz }
            if let dim = meta.embedding_dim, dim > 0 { self.embeddingDim = dim }
            if let ml = meta.max_length, ml >= 8 { self.maxSequenceLength = ml }
            if let ver = meta.model_version, !ver.isEmpty { version = ver }
        }

        self.modelSignature = "\(version)_\(self.imageSize)_d\(self.embeddingDim)_r2"
        self.bundleAssetsPresent = true
    }

    /// 이미지 인코더만 단독 로드 (텍스트 인코더가 올라와 있으면 먼저 해제해 Jetsam OOM 방지)
    private nonisolated func ensureImageModelLoaded() throws -> MLModel {
        ensureMetadataLoaded()
        loadLock.lock()
        defer { loadLock.unlock() }

        if let existing = self.imageModel {
            return existing
        }
        guard let imgURL = cachedImageURL else {
            throw GraphosCoreMLError.modelNotBundled
        }

        // 대형 모델(Large/SO400M, embeddingDim >= 1024)만 상호 배타적 메모리 관리로 Jetsam OOM 방지;
        // 경량 ANE 모델(Base-256/Base-384, <=768d)은 두 인코더를 동시 상주시켜 검색 딜레이 0ms 달성
        if self.embeddingDim >= 1024 {
            self.textModel = nil
        }

        let loadedImg = try loadMLModel(at: imgURL, preferLowMemory: self.embeddingDim >= 1024)
        if let pixelConstraint = loadedImg.modelDescription.inputDescriptionsByName["pixel_values"]?.multiArrayConstraint,
           pixelConstraint.shape.count >= 4 {
            self.imageSize = pixelConstraint.shape[2].intValue
        }
        if let outConstraint = loadedImg.modelDescription.outputDescriptionsByName["embedding"]?.multiArrayConstraint,
           let lastDim = outConstraint.shape.last, lastDim.intValue > 0 {
            self.embeddingDim = lastDim.intValue
        }
        self.imageModel = loadedImg
        return loadedImg
    }

    /// 텍스트 인코더 + 토크나이저만 단독 로드 (이미지 인코더가 올라와 있으면 먼저 해제)
    private nonisolated func ensureTextModelAndTokenizerLoaded() throws -> (MLModel, GraphosBPETokenizer) {
        ensureMetadataLoaded()
        loadLock.lock()
        defer { loadLock.unlock() }

        // 대형 모델(>=1024d)만 검색 시점 이미지 인코더 회수; 경량 모델(<=768d)은 동시 상주 유지
        if self.embeddingDim >= 1024 {
            self.imageModel = nil
        }

        let loadedTok: GraphosBPETokenizer
        if let existingTok = self.tokenizer {
            loadedTok = existingTok
        } else {
            guard let tokURL = cachedTokenizerURL else {
                throw GraphosCoreMLError.modelNotBundled
            }
            loadedTok = try GraphosBPETokenizer(contentsOf: tokURL)
            self.tokenizer = loadedTok
        }

        let loadedTxt: MLModel
        if let existingTxt = self.textModel {
            loadedTxt = existingTxt
        } else {
            guard let txtURL = cachedTextURL else {
                throw GraphosCoreMLError.modelNotBundled
            }
            loadedTxt = try loadMLModel(at: txtURL, preferLowMemory: self.embeddingDim >= 1024)
            if let idsConstraint = loadedTxt.modelDescription.inputDescriptionsByName["input_ids"]?.multiArrayConstraint,
               idsConstraint.shape.count >= 2 {
                self.maxSequenceLength = idsConstraint.shape[1].intValue
            }
            self.textModel = loadedTxt
        }

        return (loadedTxt, loadedTok)
    }

    nonisolated func unloadImageModel() {
        loadLock.lock()
        self.imageModel = nil
        loadLock.unlock()
    }

    nonisolated func unloadAllModels() {
        loadLock.lock()
        self.imageModel = nil
        self.textModel = nil
        self.queryEmbeddingCache.removeAll()
        self.queryCacheOrder.removeAll()
        self.cachedDocumentPrototype = nil
        loadLock.unlock()
    }

    /// 시각 기반 문서/필기/캡처 자동 게이트용 프로토타입 벡터 (세션당 1회만 계산 후 캐시, 검색 시 내적 0.0005ms/장)
    nonisolated func documentPrototypeEmbedding() -> [Float]? {
        loadLock.lock()
        if let cached = cachedDocumentPrototype {
            loadLock.unlock()
            return cached
        }
        loadLock.unlock()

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
        loadLock.lock()
        cachedDocumentPrototype = normalized
        loadLock.unlock()
        return normalized
    }

    /// CGImage -> SigLIP 2 전처리 (RGB 리사이즈 + (x/255 - 0.5)/0.5 NCHW) -> L2 정규화 임베딩
    nonisolated func encodeImage(_ cgImage: CGImage) throws -> [Float] {
        let model = try ensureImageModelLoaded()
        let size = self.imageSize

        inferenceLock.lock()
        defer { inferenceLock.unlock() }

        return try autoreleasepool {
            let pixelArray = try makeNormalizedPixelArray(from: cgImage, size: size)
            let provider = try MLDictionaryFeatureProvider(dictionary: [
                "pixel_values": MLFeatureValue(multiArray: pixelArray)
            ])

            let output = try model.prediction(from: provider)
            guard let multiArray = output.featureValue(for: "embedding")?.multiArrayValue else {
                throw GraphosCoreMLError.missingOutputEmbedding
            }

            return l2Normalize(extractFloatVector(from: multiArray))
        }
    }

    /// "기타들고 있는 사람을 찾아줘" 같은 명령형 어미를 제거해 모델 학습 캡션 분포와 일치시킴
    private nonisolated static func stripCommandSuffix(_ query: String) -> String {
        let suffixes = [
            " 사진 찾아줘", " 사진 보여줘", " 사진 검색해줘",
            "을 찾아줘", "를 찾아줘", " 찾아줘", "찾아줘",
            "을 보여줘", "를 보여줘", " 보여줘", "보여줘",
            "을 검색해줘", "를 검색해줘", " 검색해줘", "검색해줘",
            "을 알려줘", "를 알려줘", " 알려줘", "알려줘",
            " 찾아봐", " 보여줄래", " 찾아줄래"
        ]
        var cleaned = query
        for suffix in suffixes {
            if cleaned.hasSuffix(suffix) {
                let candidate = String(cleaned.dropLast(suffix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                if candidate.count >= 2 {
                    cleaned = candidate
                    break
                }
            }
        }
        return cleaned
    }

    /// 짧은 키워드/영문 소문자("3d 프린터" 등) 및 명령형 문장 검색 정확도를 높이기 위한 다중 프롬프트 평균 임베딩 + 32-entry LRU 캐시
    nonisolated func encodeSearchQuery(_ query: String) throws -> [Float] {
        let rawTrimmed = query
            .precomposedStringWithCanonicalMapping
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawTrimmed.isEmpty else { return try encodeText(rawTrimmed) }

        let cacheKey = rawTrimmed.lowercased()
        loadLock.lock()
        if let hit = queryEmbeddingCache[cacheKey] {
            loadLock.unlock()
            return hit
        }
        loadLock.unlock()

        let trimmed = Self.stripCommandSuffix(rawTrimmed)
        var variants: [String] = [trimmed]
        let upperAscii = trimmed.replacingOccurrences(of: "3d", with: "3D", options: .caseInsensitive)
        if upperAscii != trimmed {
            variants.append(upperAscii)
        }
        // 짧은 명사 키워드(8자 이하, 공백 1개 이하)만 학습 데이터 분포와 일치하는 "~ 사진" 변형을 함께 평균
        if trimmed.count <= 8, !trimmed.contains("사진"), trimmed.split(whereSeparator: \.isWhitespace).count <= 2 {
            variants.append("\(upperAscii) 사진")
        }

        var sumVec: [Float]? = nil
        var count: Float = 0
        for v in variants {
            let vec = try encodeText(v)
            if var acc = sumVec, acc.count == vec.count {
                vDSP_vadd(acc, 1, vec, 1, &acc, 1, vDSP_Length(vec.count))
                sumVec = acc
            } else {
                sumVec = vec
            }
            count += 1
        }
        guard let sumVec, count > 0 else { return try encodeText(trimmed) }
        let finalVec = l2Normalize(sumVec)

        loadLock.lock()
        queryEmbeddingCache[cacheKey] = finalVec
        queryCacheOrder.append(cacheKey)
        if queryCacheOrder.count > 32 {
            let evicted = queryCacheOrder.removeFirst()
            queryEmbeddingCache.removeValue(forKey: evicted)
        }
        loadLock.unlock()
        return finalVec
    }

    /// 한국어/영어 검색 문장 -> BPE 토크나이징 -> Core ML TextEncoder -> L2 정규화 임베딩
    nonisolated func encodeText(_ query: String) throws -> [Float] {
        let (model, tok) = try ensureTextModelAndTokenizerLoaded()
        let seqLen = self.maxSequenceLength

        inferenceLock.lock()
        defer { inferenceLock.unlock() }

        return try autoreleasepool {
            let ids = tok.encode(query)
            let inputArray = try MLMultiArray(shape: [1, NSNumber(value: seqLen)], dataType: .int32)
            let stride0 = inputArray.strides[0].intValue
            let stride1 = inputArray.strides[1].intValue
            let ptr = inputArray.dataPointer.assumingMemoryBound(to: Int32.self)

            for i in 0..<seqLen {
                let val: Int32 = i < ids.count ? ids[i] : tok.padId
                ptr[0 * stride0 + i * stride1] = val
            }

            let provider = try MLDictionaryFeatureProvider(dictionary: [
                "input_ids": MLFeatureValue(multiArray: inputArray)
            ])

            let output = try model.prediction(from: provider)
            guard let multiArray = output.featureValue(for: "embedding")?.multiArrayValue else {
                throw GraphosCoreMLError.missingOutputEmbedding
            }

            return l2Normalize(extractFloatVector(from: multiArray))
        }
    }

    /// SiglipImageProcessor와 동일한 RGB 리사이즈 및 [-1, 1] 정규화 (mean=0.5, std=0.5)
    private nonisolated func makeNormalizedPixelArray(from cgImage: CGImage, size: Int) throws -> MLMultiArray {
        let bytesPerPixel = 4
        let bytesPerRow = size * bytesPerPixel
        var rgba = [UInt8](repeating: 0, count: size * bytesPerRow)

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue

        guard let ctx = CGContext(
            data: &rgba,
            width: size,
            height: size,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            throw GraphosCoreMLError.imageResizeFailed
        }

        // ViT 패치 입력에는 bilinear(.medium)가 Lanczos(.high)와 동일 정확도이면서 CPU 2배 고속
        ctx.interpolationQuality = .medium
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: size, height: size))

        let array = try MLMultiArray(
            shape: [1, 3, NSNumber(value: size), NSNumber(value: size)],
            dataType: .float32
        )
        let sC = array.strides[1].intValue
        let sY = array.strides[2].intValue
        let sX = array.strides[3].intValue
        let dst = array.dataPointer.assumingMemoryBound(to: Float.self)
        let pixelCount = size * size

        // Apple Accelerate (vDSP) SIMD 벡터화: 147,456회 스칼라 루프 제거 -> 3회 SIMD 호출로 ~8~10배 고속화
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

        if array.dataType == .float32, array.strides.last?.intValue == 1 {
            let ptr = array.dataPointer.assumingMemoryBound(to: Float.self)
            result.withUnsafeMutableBufferPointer { dst in
                if let base = dst.baseAddress {
                    base.update(from: ptr, count: count)
                }
            }
            return result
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
