# Graphos 온디바이스 Core ML 모델 교체 가이드

이 앱은 **모델 파일 3개만 폴더에 복사하면 Swift 코드를 한 줄도 고치지 않고** 바로 커스텀 SigLIP 2 온디바이스 검색이 활성화되도록 설계되어 있습니다.

## 1. 넣어야 할 파일 3개
`convert_to_coreml_mac.py` 변환 결과물인 아래 3개를 `Graphos_Service/CoreML/` 폴더에 복사하세요:

1. `GraphosImageEncoder.mlpackage`
2. `GraphosTextEncoder.mlpackage`
3. `graphos_tokenizer.json`

> `Graphos.xcodeproj`는 폴더 자동 동기화(`PBXFileSystemSynchronizedRootGroup`)를 사용하므로 `.xcodeproj`를 열지 않아도 빌드 시 자동으로 앱 번들에 포함됩니다.

## 2. 자동 감지 및 동작 방식
- **모델 스펙 자동 인식**: `Base-256 (256×256, 768d)` / `SO400M-384 (384×384, 1152d)` 어떤 모델을 넣어도 런타임에 입력 해상도와 임베딩 차원을 자동 감지합니다.
- **버전 변경 시 자동 재인덱싱**: 다른 모델로 교체하면 `modelSignature`가 바뀌어 기존 임베딩을 자동으로 새 모델에 맞게 갱신합니다.
- **100% 오프라인 하이브리드 검색**: SigLIP 2 코사인 유사도(`Accelerate vDSP`) + Vision 한국어/영어 OCR(`VNRecognizeTextRequest`) + 수동 편집 태그를 결합하며, Apple Intelligence 없이 모든 iPhone에서 동작합니다.
- **모델 미탑재 시 폴백**: 위 3개 파일이 아직 없어도 빌드 에러 없이 컴파일되며, OCR + 수동 태그 + 기존 검색으로 정상 동작합니다.

## 3. GitHub Actions로 `.ipa` 빌드 시 참고
- 모델 파일(`.mlpackage`) 용량이 100MB 이상이면 Git LFS(`git lfs track "*.mlpackage/**"`)로 올리거나, MacBook에서 로컬 변환 후 빌드하는 방식을 권장합니다.
