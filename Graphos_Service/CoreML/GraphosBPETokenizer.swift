//
//  GraphosBPETokenizer.swift
//  Graphos
//
//  SigLIP 2 (Gemma SentencePiece BPE + byte fallback) 순수 Swift 토크나이저
//  외부 SPM 패키지 없이 graphos_tokenizer.json 파일만으로 100% 오프라인 동작
//

import Foundation

struct GraphosTokenizerPayload: Decodable, Sendable {
    let vocab: [String: Int32]
    let merges: [[String]]
    let pad_id: Int32
    let eos_id: Int32
    let unk_id: Int32
    let max_length: Int
    let byte_fallback: Bool?
    let model_version: String?
    let image_size: Int?
    let embedding_dim: Int?
}

final class GraphosBPETokenizer: @unchecked Sendable {
    private struct Pair: Hashable {
        let first: String
        let second: String
    }

    let padId: Int32
    let eosId: Int32
    let unkId: Int32
    let maxLength: Int
    let byteFallback: Bool
    let modelVersion: String
    let declaredImageSize: Int?
    let declaredEmbeddingDim: Int?

    private let vocab: [String: Int32]
    private let mergeRanks: [Pair: Int]

    nonisolated init(contentsOf url: URL) throws {
        let data = try Data(contentsOf: url)
        let payload = try JSONDecoder().decode(GraphosTokenizerPayload.self, from: data)

        self.vocab = payload.vocab
        self.padId = payload.pad_id
        self.eosId = payload.eos_id
        self.unkId = payload.unk_id
        self.maxLength = max(payload.max_length, 8)
        self.byteFallback = payload.byte_fallback ?? true
        self.modelVersion = payload.model_version ?? "siglip2"
        self.declaredImageSize = payload.image_size
        self.declaredEmbeddingDim = payload.embedding_dim

        var ranks: [Pair: Int] = [:]
        ranks.reserveCapacity(payload.merges.count)
        for (idx, pair) in payload.merges.enumerated() where pair.count == 2 {
            ranks[Pair(first: pair[0], second: pair[1])] = idx
        }
        self.mergeRanks = ranks
    }

    /// SigLIP 2 GemmaTokenizer와 동일한 규칙으로 텍스트를 고정 길이(maxLength) Int32 토큰 ID 배열로 변환
    /// 1) 공백 " " -> "▁" 치환 (선행 공백 없음, 대소문자 유지)
    /// 2) 문자 단위 분해 + 미등록 문자 byte fallback (<0xXX>)
    /// 3) BPE merge rank 순으로 반복 병합
    /// 4) maxLength - 1 자르기 -> <eos> 부착 -> <pad> 우측 패딩
    nonisolated func encode(_ text: String) -> [Int32] {
        let trimmed = text
            .precomposedStringWithCanonicalMapping
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            var empty = [Int32](repeating: padId, count: maxLength)
            empty[0] = eosId
            return empty
        }

        // 탭/개행/NBSP(\u{00A0}) 등 모든 유니코드 공백을 단일 공백으로 통합한 뒤 SentencePiece ▁로 변환
        let compactWhitespace = trimmed
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        let normalized = compactWhitespace.replacingOccurrences(of: " ", with: "\u{2581}")
        var symbols: [String] = []
        symbols.reserveCapacity(normalized.unicodeScalars.count * 2)

        for scalar in normalized.unicodeScalars {
            let piece = String(scalar)
            if vocab[piece] != nil {
                symbols.append(piece)
            } else if byteFallback {
                for byte in piece.utf8 {
                    let hexToken = String(format: "<0x%02X>", byte)
                    symbols.append(hexToken)
                }
            } else {
                symbols.append(piece)
            }
        }

        // BPE 병합 루프
        while symbols.count > 1 {
            var bestRank = Int.max
            var bestPair: Pair?

            for i in 0..<(symbols.count - 1) {
                let candidate = Pair(first: symbols[i], second: symbols[i + 1])
                if let rank = mergeRanks[candidate], rank < bestRank {
                    bestRank = rank
                    bestPair = candidate
                }
            }

            guard let pairToMerge = bestPair else { break }

            var merged: [String] = []
            merged.reserveCapacity(symbols.count)
            var i = 0
            while i < symbols.count {
                if i < symbols.count - 1,
                   symbols[i] == pairToMerge.first,
                   symbols[i + 1] == pairToMerge.second {
                    merged.append(symbols[i] + symbols[i + 1])
                    i += 2
                } else {
                    merged.append(symbols[i])
                    i += 1
                }
            }
            symbols = merged
        }

        // vocab -> Int32 ID 매핑 (미등록 시 UTF-8 바이트 폴백)
        var tokenIds: [Int32] = []
        tokenIds.reserveCapacity(maxLength)

        for sym in symbols {
            if let id = vocab[sym] {
                tokenIds.append(id)
            } else if byteFallback {
                for byte in sym.utf8 {
                    let hexToken = String(format: "<0x%02X>", byte)
                    tokenIds.append(vocab[hexToken] ?? unkId)
                }
            } else {
                tokenIds.append(unkId)
            }
        }

        // 최대 길이 (maxLength - 1) 자르기 + <eos> + <pad>
        if tokenIds.count >= maxLength {
            tokenIds = Array(tokenIds.prefix(maxLength - 1))
        }
        tokenIds.append(eosId)

        if tokenIds.count < maxLength {
            tokenIds.append(contentsOf: repeatElement(padId, count: maxLength - tokenIds.count))
        }

        return tokenIds
    }
}
