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
    private var hasAttemptedLoad = false
    private var imageModel: MLModel?
    private var textModel: MLModel?
    private var tokenizer: GraphosBPETokenizer?

    private(set) var imageSize: Int = 256
    private(set) var embeddingDim: Int = 768
    private(set) var maxSequenceLength: Int = 64
    private(set) var modelSignature: String = "none"

    nonisolated var isAvailable: Bool {
        ensureLoadedIfNeeded()
        return imageModel != nil && textModel != nil && tokenizer != nil
    }

    private nonisolated init() {}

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

    private nonisolated func loadMLModel(at url: URL, config: MLModelConfiguration) throws -> MLModel {
        if url.pathExtension == "mlpackage" {
            let compiledURL = try MLModel.compileModel(at: url)
            return try MLModel(contentsOf: compiledURL, configuration: config)
        }
        return try MLModel(contentsOf: url, configuration: config)
    }

    nonisolated func ensureLoadedIfNeeded() {
        loadLock.lock()
        defer { loadLock.unlock() }

        guard !hasAttemptedLoad else { return }
        hasAttemptedLoad = true

        guard let imgURL = findBundledModelURL(candidates: imageModelCandidates),
              let txtURL = findBundledModelURL(candidates: textModelCandidates),
              let tokURL = findTokenizerURL() else {
            return
        }

        let config = MLModelConfiguration()
        config.computeUnits = .all

        do {
            let loadedTok = try GraphosBPETokenizer(contentsOf: tokURL)
            let loadedImg = try loadMLModel(at: imgURL, config: config)
            let loadedTxt = try loadMLModel(at: txtURL, config: config)

            // 모델 메타데이터에서 입력 해상도(256 / 384)와 임베딩 차원(768 / 1152) 자동 판별
            if let pixelConstraint = loadedImg.modelDescription.inputDescriptionsByName["pixel_values"]?.multiArrayConstraint,
               pixelConstraint.shape.count >= 4 {
                self.imageSize = pixelConstraint.shape[2].intValue
            } else if let declared = loadedTok.declaredImageSize {
                self.imageSize = declared
            }

            if let idsConstraint = loadedTxt.modelDescription.inputDescriptionsByName["input_ids"]?.multiArrayConstraint,
               idsConstraint.shape.count >= 2 {
                self.maxSequenceLength = idsConstraint.shape[1].intValue
            } else {
                self.maxSequenceLength = loadedTok.maxLength
            }

            if let outConstraint = loadedImg.modelDescription.outputDescriptionsByName["embedding"]?.multiArrayConstraint,
               let lastDim = outConstraint.shape.last, lastDim.intValue > 0 {
                self.embeddingDim = lastDim.intValue
            } else if let declaredDim = loadedTok.declaredEmbeddingDim {
                self.embeddingDim = declaredDim
            }

            self.tokenizer = loadedTok
            self.imageModel = loadedImg
            self.textModel = loadedTxt
            self.modelSignature = "\(loadedTok.modelVersion)_\(self.imageSize)_d\(self.embeddingDim)_r2"
        } catch {
            self.tokenizer = nil
            self.imageModel = nil
            self.textModel = nil
            self.modelSignature = "none"
        }
    }

    /// CGImage -> SigLIP 2 전처리 (RGB 리사이즈 + (x/255 - 0.5)/0.5 NCHW) -> L2 정규화 임베딩
    nonisolated func encodeImage(_ cgImage: CGImage) throws -> [Float] {
        ensureLoadedIfNeeded()
        guard let imageModel else { throw GraphosCoreMLError.modelNotBundled }

        let size = self.imageSize
        let pixelArray = try makeNormalizedPixelArray(from: cgImage, size: size)
        let provider = try MLDictionaryFeatureProvider(dictionary: [
            "pixel_values": MLFeatureValue(multiArray: pixelArray)
        ])

        let output = try imageModel.prediction(from: provider)
        guard let multiArray = output.featureValue(for: "embedding")?.multiArrayValue else {
            throw GraphosCoreMLError.missingOutputEmbedding
        }

        return l2Normalize(extractFloatVector(from: multiArray))
    }

    /// 짧은 키워드/영문 소문자("3d 프린터" 등) 검색 정확도를 높이기 위한 다중 프롬프트 평균 임베딩
    nonisolated func encodeSearchQuery(_ query: String) throws -> [Float] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return try encodeText(trimmed) }

        var variants: [String] = [trimmed]
        let upperAscii = trimmed.replacingOccurrences(of: "3d", with: "3D", options: .caseInsensitive)
        if upperAscii != trimmed {
            variants.append(upperAscii)
        }
        // 짧은 단어(10자 이하)는 학습 데이터 분포와 일치하는 "~ 사진" 변형을 함께 평균
        if trimmed.count <= 12, !trimmed.contains("사진") {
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
        return l2Normalize(sumVec)
    }

    /// 한국어/영어 검색 문장 -> BPE 토크나이징 -> Core ML TextEncoder -> L2 정규화 임베딩
    nonisolated func encodeText(_ query: String) throws -> [Float] {
        ensureLoadedIfNeeded()
        guard let textModel, let tokenizer else { throw GraphosCoreMLError.modelNotBundled }

        let ids = tokenizer.encode(query)
        let seqLen = self.maxSequenceLength
        let inputArray = try MLMultiArray(shape: [1, NSNumber(value: seqLen)], dataType: .int32)
        let stride0 = inputArray.strides[0].intValue
        let stride1 = inputArray.strides[1].intValue
        let ptr = inputArray.dataPointer.assumingMemoryBound(to: Int32.self)

        for i in 0..<seqLen {
            let val: Int32 = i < ids.count ? ids[i] : tokenizer.padId
            ptr[0 * stride0 + i * stride1] = val
        }

        let provider = try MLDictionaryFeatureProvider(dictionary: [
            "input_ids": MLFeatureValue(multiArray: inputArray)
        ])

        let output = try textModel.prediction(from: provider)
        guard let multiArray = output.featureValue(for: "embedding")?.multiArrayValue else {
            throw GraphosCoreMLError.missingOutputEmbedding
        }

        return l2Normalize(extractFloatVector(from: multiArray))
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

        ctx.interpolationQuality = .high
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: size, height: size))

        let array = try MLMultiArray(
            shape: [1, 3, NSNumber(value: size), NSNumber(value: size)],
            dataType: .float32
        )
        let sC = array.strides[1].intValue
        let sY = array.strides[2].intValue
        let sX = array.strides[3].intValue
        let dst = array.dataPointer.assumingMemoryBound(to: Float.self)

        let scale: Float = 2.0 / 255.0
        for y in 0..<size {
            let rowBase = y * bytesPerRow
            let yOffset = y * sY
            for x in 0..<size {
                let p = rowBase + x * 4
                let r = Float(rgba[p]) * scale - 1.0
                let g = Float(rgba[p + 1]) * scale - 1.0
                let b = Float(rgba[p + 2]) * scale - 1.0
                let base = yOffset + x * sX
                dst[base] = r
                dst[sC + base] = g
                dst[2 * sC + base] = b
            }
        }

        return array
    }

    private nonisolated func extractFloatVector(from array: MLMultiArray) -> [Float] {
        let count = array.count
        var result = [Float](repeating: 0, count: count)

        if array.dataType == .float32 {
            let ptr = array.dataPointer.assumingMemoryBound(to: Float.self)
            // 연속 메모리인 경우 빠르게 복사, 아니면 안전하게 인덱싱
            let isContiguous = array.strides.last?.intValue == 1
            if isContiguous {
                for i in 0..<count {
                    result[i] = ptr[i]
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
