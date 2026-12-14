"""Convert Graphos pruned SigLIP 2 model to Core ML (.mlpackage) on macOS Apple Silicon.

Outputs 3 drop-in files for Graphos-IOS/Graphos_Service/CoreML/:
  1) GraphosImageEncoder.mlpackage
  2) GraphosTextEncoder.mlpackage
  3) graphos_tokenizer.json
"""

import argparse
import gc
import json
import shutil
from pathlib import Path

import numpy as np
import torch
import torch.nn as nn
import torch.nn.functional as F
from transformers import AutoModel


class ImageEncoderWrapper(nn.Module):
    def __init__(self, vision_model):
        super().__init__()
        self.vision_model = vision_model

    def forward(self, pixel_values: torch.Tensor) -> torch.Tensor:
        out = self.vision_model(pixel_values=pixel_values)
        feats = out.pooler_output
        return F.normalize(feats, dim=-1)


class TextEncoderWrapper(nn.Module):
    def __init__(self, text_model):
        super().__init__()
        self.text_model = text_model

    def forward(self, input_ids: torch.Tensor) -> torch.Tensor:
        out = self.text_model(input_ids=input_ids)
        feats = out.pooler_output
        return F.normalize(feats, dim=-1)


def load_siglip_cpu(model_dir: Path):
    kwargs = {"attn_implementation": "eager", "low_cpu_mem_usage": True}
    try:
        return AutoModel.from_pretrained(model_dir, dtype=torch.float32, **kwargs).eval()
    except TypeError:
        return AutoModel.from_pretrained(model_dir, torch_dtype=torch.float32, **kwargs).eval()


def build_swift_tokenizer_json(
    model_dir: Path,
    out_path: Path,
    max_length: int,
    image_size: int,
    embedding_dim: int,
    model_version: str,
):
    pre_built = model_dir / "graphos_tokenizer.json"
    if pre_built.exists():
        data = json.loads(pre_built.read_text(encoding="utf-8"))
        data["model_version"] = model_version
        data["image_size"] = image_size
        data["embedding_dim"] = embedding_dim
        data["max_length"] = max_length
        out_path.write_text(json.dumps(data, ensure_ascii=False), encoding="utf-8")
        print(f"[3/3] Copied verified Swift tokenizer -> {out_path} ({out_path.stat().st_size / (1024*1024):.2f} MB)")
        return

    tok_json_path = model_dir / "tokenizer.json"
    remap_path = model_dir / "vocab_remap.json"
    tok_data = json.loads(tok_json_path.read_text(encoding="utf-8"))
    raw_vocab = tok_data["model"]["vocab"]
    raw_merges = tok_data["model"].get("merges", [])

    if remap_path.exists():
        remap = json.loads(remap_path.read_text(encoding="utf-8"))
        old_to_new = {int(k): int(v) for k, v in remap["old_to_new"].items()}
        pruned_vocab = {tok: old_to_new[oid] for tok, oid in raw_vocab.items() if oid in old_to_new}
    else:
        pruned_vocab = {tok: int(oid) for tok, oid in raw_vocab.items()}

    pruned_merges = []
    for pair in raw_merges:
        if isinstance(pair, str):
            parts = pair.split(" ", 1)
            if len(parts) != 2:
                continue
            a, b = parts
        elif isinstance(pair, list) and len(pair) == 2:
            a, b = pair
        else:
            continue
        if a in pruned_vocab and b in pruned_vocab and (a + b) in pruned_vocab:
            pruned_merges.append([a, b])

    payload = {
        "model_version": model_version,
        "image_size": image_size,
        "embedding_dim": embedding_dim,
        "max_length": max_length,
        "byte_fallback": bool(tok_data["model"].get("byte_fallback", True)),
        "pad_id": int(pruned_vocab.get("<pad>", 0)),
        "eos_id": int(pruned_vocab.get("<eos>", 1)),
        "unk_id": int(pruned_vocab.get("<unk>", 3)),
        "vocab": pruned_vocab,
        "merges": pruned_merges,
    }
    out_path.write_text(json.dumps(payload, ensure_ascii=False), encoding="utf-8")
    print(f"[3/3] Built Swift tokenizer -> {out_path} ({out_path.stat().st_size / (1024*1024):.2f} MB)")


def quantize_mlmodel(ml_model, mode: str):
    import coremltools.optimize.coreml as cto

    if mode == "int8":
        op_cfg = cto.OpLinearQuantizerConfig(mode="linear_symmetric", dtype="int8", granularity="per_channel")
        return cto.linear_quantize_weights(ml_model, cto.OptimizationConfig(global_config=op_cfg))
    if mode == "palettize6":
        op_cfg = cto.OpPalettizerConfig(mode="kmeans", nbits=6, granularity="per_grouped_channel", group_size=16)
        return cto.palettize_weights(ml_model, cto.OptimizationConfig(global_config=op_cfg))
    return ml_model


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--model-dir", required=True)
    ap.add_argument("--out-dir", required=True)
    ap.add_argument("--quantize", choices=["fp16", "int8", "palettize6"], default="int8")
    ap.add_argument("--min-ios", choices=["17", "18"], default="17")
    ap.add_argument("--trace-only", action="store_true", help="Only verify PyTorch JIT tracing (no coremltools)")
    args = ap.parse_args()

    model_dir = Path(args.model_dir)
    out_dir = Path(args.out_dir)
    out_dir.mkdir(parents=True, exist_ok=True)

    print(f"Loading model from {model_dir} ...")
    model = load_siglip_cpu(model_dir)
    img_sz = int(model.config.vision_config.image_size)
    emb_dim = int(model.config.text_config.hidden_size)
    max_len = 64

    # 1) Image Encoder (free text_model weights not needed yet after trace, or separate scopes)
    print(f"\n[1/3] Tracing GraphosImageEncoder ({img_sz}x{img_sz}, dim={emb_dim}) ...")
    img_wrapper = ImageEncoderWrapper(model.vision_model).eval()
    dummy_img = torch.randn(1, 3, img_sz, img_sz, dtype=torch.float32)
    with torch.no_grad():
        pt_img_out = img_wrapper(dummy_img).numpy()
        traced_img = torch.jit.trace(img_wrapper, dummy_img)
    print(f"   Image trace OK | output shape={pt_img_out.shape}")

    if not args.trace_only:
        import coremltools as ct

        ios_target = ct.target.iOS17 if args.min_ios == "17" else ct.target.iOS18
        ml_img = ct.convert(
            traced_img,
            inputs=[ct.TensorType(name="pixel_values", shape=(1, 3, img_sz, img_sz), dtype=np.float32)],
            outputs=[ct.TensorType(name="embedding")],
            compute_precision=ct.precision.FLOAT16,
            minimum_deployment_target=ios_target,
            convert_to="mlprogram",
        )
        ml_img = quantize_mlmodel(ml_img, args.quantize)
        img_out_path = out_dir / "GraphosImageEncoder.mlpackage"
        if img_out_path.exists():
            shutil.rmtree(img_out_path)
        ml_img.save(str(img_out_path))
        cm_img_out = ml_img.predict({"pixel_values": dummy_img.numpy()})["embedding"]
        img_cos = float(np.sum(pt_img_out * cm_img_out) / (np.linalg.norm(pt_img_out) * np.linalg.norm(cm_img_out)))
        print(f"   Saved -> {img_out_path} | PyTorch vs CoreML cosine sim = {img_cos:.6f}")
        del ml_img
    del traced_img, img_wrapper
    # Release vision weights before tracing text encoder to minimize peak RAM
    model.vision_model = None
    gc.collect()

    # 2) Text Encoder
    print(f"\n[2/3] Tracing GraphosTextEncoder (seq_len={max_len}, dim={emb_dim}) ...")
    txt_wrapper = TextEncoderWrapper(model.text_model).eval()
    dummy_ids = torch.ones((1, max_len), dtype=torch.int32)
    with torch.no_grad():
        pt_txt_out = txt_wrapper(dummy_ids).numpy()
        traced_txt = torch.jit.trace(txt_wrapper, dummy_ids)
    print(f"   Text trace OK | output shape={pt_txt_out.shape}")

    if not args.trace_only:
        import coremltools as ct

        ios_target = ct.target.iOS17 if args.min_ios == "17" else ct.target.iOS18
        ml_txt = ct.convert(
            traced_txt,
            inputs=[ct.TensorType(name="input_ids", shape=(1, max_len), dtype=np.int32)],
            outputs=[ct.TensorType(name="embedding")],
            compute_precision=ct.precision.FLOAT16,
            minimum_deployment_target=ios_target,
            convert_to="mlprogram",
        )
        ml_txt = quantize_mlmodel(ml_txt, args.quantize)
        txt_out_path = out_dir / "GraphosTextEncoder.mlpackage"
        if txt_out_path.exists():
            shutil.rmtree(txt_out_path)
        ml_txt.save(str(txt_out_path))
        cm_txt_out = ml_txt.predict({"input_ids": dummy_ids.numpy()})["embedding"]
        txt_cos = float(np.sum(pt_txt_out * cm_txt_out) / (np.linalg.norm(pt_txt_out) * np.linalg.norm(cm_txt_out)))
        print(f"   Saved -> {txt_out_path} | PyTorch vs CoreML cosine sim = {txt_cos:.6f}")
        del ml_txt
    del traced_txt, txt_wrapper, model
    gc.collect()

    # 3) Swift Tokenizer JSON
    build_swift_tokenizer_json(
        model_dir=model_dir,
        out_path=out_dir / "graphos_tokenizer.json",
        max_length=max_len,
        image_size=img_sz,
        embedding_dim=emb_dim,
        model_version=f"{model_dir.name}_{args.quantize}",
    )

    print("\n=== COREML CONVERSION COMPLETE ===")


if __name__ == "__main__":
    main()
