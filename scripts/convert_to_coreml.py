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
from transformers import AutoConfig, SiglipTextModel, SiglipVisionModel


class CoreMLFriendlyMHA(nn.Module):
    """Drop-in replacement for nn.MultiheadAttention in SiglipMultiheadAttentionPoolingHead.
    Avoids PyTorch F.multi_head_attention_forward dynamic int casts that trip coremltools MIL."""

    def __init__(self, mha: nn.MultiheadAttention):
        super().__init__()
        self.embed_dim = mha.embed_dim
        self.num_heads = mha.num_heads
        self.head_dim = self.embed_dim // self.num_heads
        self.scale = self.head_dim ** -0.5

        w = mha.in_proj_weight.detach().clone()
        b = mha.in_proj_bias.detach().clone() if mha.in_proj_bias is not None else None
        wq, wk, wv = w.chunk(3, dim=0)
        bq, bk, bv = b.chunk(3, dim=0) if b is not None else (None, None, None)

        self.q_proj = nn.Linear(self.embed_dim, self.embed_dim, bias=(bq is not None))
        self.k_proj = nn.Linear(self.embed_dim, self.embed_dim, bias=(bk is not None))
        self.v_proj = nn.Linear(self.embed_dim, self.embed_dim, bias=(bv is not None))
        self.out_proj = nn.Linear(self.embed_dim, self.embed_dim, bias=(mha.out_proj.bias is not None))

        with torch.no_grad():
            self.q_proj.weight.copy_(wq)
            self.k_proj.weight.copy_(wk)
            self.v_proj.weight.copy_(wv)
            if bq is not None:
                self.q_proj.bias.copy_(bq)
                self.k_proj.bias.copy_(bk)
                self.v_proj.bias.copy_(bv)
            self.out_proj.weight.copy_(mha.out_proj.weight.detach())
            if mha.out_proj.bias is not None:
                self.out_proj.bias.copy_(mha.out_proj.bias.detach())

    def forward(self, query, key, value, need_weights: bool = False, **kwargs):
        # SiglipMultiheadAttentionPoolingHead passes batch_first=True tensors: [B, L, D]
        bsz, q_len, _ = query.shape
        k_len = key.shape[1]
        q = self.q_proj(query).view(bsz, q_len, self.num_heads, self.head_dim).transpose(1, 2)
        k = self.k_proj(key).view(bsz, k_len, self.num_heads, self.head_dim).transpose(1, 2)
        v = self.v_proj(value).view(bsz, k_len, self.num_heads, self.head_dim).transpose(1, 2)
        attn = torch.softmax(torch.matmul(q * self.scale, k.transpose(-2, -1)), dim=-1)
        out = torch.matmul(attn, v).transpose(1, 2).contiguous().view(bsz, q_len, self.embed_dim)
        out = self.out_proj(out)
        return out, None


class SafeFP16LayerNorm(nn.Module):
    """Scale-invariant LayerNorm wrapper for 27-layer SO400M-384 on Apple Neural Engine (FP16).
    Divides input by 16 before LayerNorm so 2150^2=4.6M register-token outliers become
    (2150/16)^2=18,063 << 65,504 (FP16 max), enabling FULL ANE FP16 speed with zero overflow."""

    def __init__(self, ln: nn.LayerNorm, scale: float = 16.0):
        super().__init__()
        self.inv_scale = 1.0 / scale
        self.normalized_shape = ln.normalized_shape
        self.eps = ln.eps
        self.weight = nn.Parameter(ln.weight.detach().clone()) if ln.weight is not None else None
        self.bias = nn.Parameter(ln.bias.detach().clone()) if ln.bias is not None else None

    def forward(self, x: torch.Tensor) -> torch.Tensor:
        return F.layer_norm(x * self.inv_scale, self.normalized_shape, self.weight, self.bias, self.eps)


def patch_safe_fp16_layernorm(module: nn.Module, scale: float = 16.0) -> int:
    replaced = 0
    for name, child in list(module.named_children()):
        if isinstance(child, nn.LayerNorm):
            setattr(module, name, SafeFP16LayerNorm(child, scale=scale))
            replaced += 1
        else:
            replaced += patch_safe_fp16_layernorm(child, scale=scale)
    return replaced


class SafeFP16GELUTanh(nn.Module):
    """Exact FP16/ANE-safe GELU(approximate='tanh'): clamps tanh input to [-6, 6] so xc^3 <= 216 << 65,504.
    In SO400M-384 Vision (layers 9, 20-26), 46k+ fc1 activations exceed |x|>40 (up to 319.2 -> 319^3=32.5M),
    overflowing Core ML FP16 gelu(TANH_APPROXIMATION). For |x|>=6, tanh(...) = +/-1.0 to 9 digits, so clamping
    only the tanh argument is mathematically bit-exact everywhere while remaining 100% Apple Neural Engine FP16."""

    def forward(self, x: torch.Tensor) -> torch.Tensor:
        xc = torch.clamp(x, -6.0, 6.0)
        inner = 0.7978845608 * (xc + 0.044715 * (xc * xc * xc))
        return 0.5 * x * (1.0 + torch.tanh(inner))


def patch_safe_fp16_gelu(module: nn.Module) -> int:
    replaced = 0
    for name, child in list(module.named_children()):
        if "GELU" in type(child).__name__ or name == "activation_fn":
            setattr(module, name, SafeFP16GELUTanh())
            replaced += 1
        else:
            replaced += patch_safe_fp16_gelu(child)
    return replaced


class ResidualScaleExitWrapper(nn.Module):
    """Multiplies a Pre-Norm Transformer layer's output residual stream by inv_scale once.
    Paired with dividing downstream layers' out_proj & fc2 weights/biases by scale, this is
    mathematically exact (cos=1.00000000 in FP32) and shrinks SO400M-384's 2,059 register-token
    residual outlier in layers 9..26 down to <=128.7 (16x finer FP16 ULP + zero LN overflow!)."""

    def __init__(self, layer: nn.Module, inv_scale: float):
        super().__init__()
        self.layer = layer
        self.inv_scale = inv_scale

    def forward(self, *args, **kwargs):
        out = self.layer(*args, **kwargs)
        if isinstance(out, tuple):
            return (out[0] * self.inv_scale,) + out[1:]
        return out * self.inv_scale


def rescale_vision_residual_stream(vision_model: nn.Module, start_layer: int = 9, scale: float = 16.0) -> int:
    inner = getattr(vision_model, "vision_model", vision_model)
    layers = getattr(getattr(inner, "encoder", None), "layers", None)
    if layers is None or len(layers) <= start_layer or start_layer < 1:
        return 0
    layers[start_layer - 1] = ResidualScaleExitWrapper(layers[start_layer - 1], 1.0 / scale)
    with torch.no_grad():
        for i in range(start_layer, len(layers)):
            layers[i].self_attn.out_proj.weight.div_(scale)
            if layers[i].self_attn.out_proj.bias is not None:
                layers[i].self_attn.out_proj.bias.div_(scale)
            layers[i].mlp.fc2.weight.div_(scale)
            if layers[i].mlp.fc2.bias is not None:
                layers[i].mlp.fc2.bias.div_(scale)
    return len(layers) - start_layer


def detect_outlier_start_layer(vision_model: nn.Module, probe_img: torch.Tensor, threshold: float = 180.0) -> int | None:
    """Finds the FIRST Transformer layer whose INPUT (previous layer's output) exceeds threshold.
    Because rescale_vision_residual_stream(start_layer) places ResidualScaleExitWrapper at the exit
    of layers[start_layer - 1] and divides layers[start_layer .. N-1] projections by scale,
    when layers[idx] outputs |x| >= threshold, the first LayerNorm exposed to overflow is
    layers[idx + 1].layer_norm1 -> MUST return idx + 1 (not idx, which previously shrank the
    pre-outlier layer and caused 256x variance underflow inside SO400M's L9 gate!)."""
    inner = getattr(vision_model, "vision_model", vision_model)
    layers = getattr(getattr(inner, "encoder", None), "layers", None)
    if layers is None or len(layers) < 20:
        return None
    peaks: list[tuple[int, float]] = []
    handles = []
    for idx, layer in enumerate(layers):
        def _mk(i):
            def _h(_m, _inp, out):
                t = out[0] if isinstance(out, tuple) else out
                if torch.is_tensor(t):
                    peaks.append((i, float(t.abs().max().item())))
            return _h
        handles.append(layer.register_forward_hook(_mk(idx)))
    with torch.no_grad():
        _ = vision_model(pixel_values=probe_img)
    for h in handles:
        h.remove()
    for idx, pk in sorted(peaks):
        if pk >= threshold and (idx + 1) < len(layers):
            print(f"   Outlier detected at L{idx} output (max|x|={pk:.1f} >= {threshold:.0f}) -> rescaling from L{idx + 1}")
            return idx + 1
    return None


class ImageEncoderWrapper(nn.Module):
    def __init__(
        self,
        vision_model,
        enable_residual_rescale: bool = False,
        use_safe_fp16_ln_all: bool = False,
        probe_img: torch.Tensor | None = None,
    ):
        super().__init__()
        self.vision_model = vision_model
        inner = getattr(vision_model, "vision_model", vision_model)
        if hasattr(inner, "head") and hasattr(inner.head, "attention"):
            if isinstance(inner.head.attention, nn.MultiheadAttention):
                inner.head.attention = CoreMLFriendlyMHA(inner.head.attention)
        # SafeFP16GELUTanh is bit-exact and zero-overhead -> apply unconditionally to ALL backbones (Base/Large/SO400M)
        n_gelu = patch_safe_fp16_gelu(self.vision_model)
        n_res = 0
        start_layer = None
        if enable_residual_rescale and (not use_safe_fp16_ln_all) and probe_img is not None:
            start_layer = detect_outlier_start_layer(self.vision_model, probe_img, threshold=180.0)
            if start_layer is not None:
                n_res = rescale_vision_residual_stream(self.vision_model, start_layer=start_layer, scale=16.0)
        n_post_ln = 0
        if use_safe_fp16_ln_all:
            # For int8_block quantization on Large-256/384: avoid shrinking fc2/out_proj weights by 1/16
            # (which pushes per-block int8 scale factors into FP16 subnormals and drops cos 0.992 -> 0.931!).
            # Scale-invariant SafeFP16LayerNorm(8x) preserves full weight dynamic range + prevents LN variance overflow!
            n_post_ln = patch_safe_fp16_layernorm(self.vision_model, scale=8.0)
        elif n_res == 0 and hasattr(inner, "post_layernorm") and isinstance(inner.post_layernorm, nn.LayerNorm):
            # Round-7 P0-1 fix: Apply SafeFP16LayerNorm(scale=16.0) to post_layernorm ONLY when n_res == 0
            inner.post_layernorm = SafeFP16LayerNorm(inner.post_layernorm, scale=16.0)
            n_post_ln = 1
        print(
            f"   Vision ANE FP16 prep: {n_gelu} SafeFP16GELUTanh + {n_post_ln} SafeFP16LN"
            + (f" + Residual Rescale(1/16 from L{start_layer}, {n_res} layers)" if n_res > 0 else " (full weight range preserved)")
        )

    def forward(self, pixel_values: torch.Tensor) -> torch.Tensor:
        out = self.vision_model(pixel_values=pixel_values)
        feats = out.pooler_output
        return F.normalize(feats, dim=-1)


class TextEncoderWrapper(nn.Module):
    def __init__(self, text_model, use_safe_fp16_ln: bool = False):
        super().__init__()
        self.text_model = text_model
        n_gelu = patch_safe_fp16_gelu(self.text_model)
        n_ln = 0
        if use_safe_fp16_ln:
            n_ln = patch_safe_fp16_layernorm(self.text_model, scale=8.0)
        print(f"   Text ANE FP16 prep: {n_gelu} SafeFP16GELUTanh + {n_ln} SafeFP16LayerNorm(scale=8.0)")

    def forward(self, input_ids: torch.Tensor) -> torch.Tensor:
        out = self.text_model(input_ids=input_ids)
        feats = out.pooler_output
        return F.normalize(feats, dim=-1)


def load_submodel_cpu(cls, model_dir: Path):
    kwargs = {"attn_implementation": "eager", "low_cpu_mem_usage": True}
    try:
        return cls.from_pretrained(model_dir, dtype=torch.float32, **kwargs).eval()
    except TypeError:
        return cls.from_pretrained(model_dir, torch_dtype=torch.float32, **kwargs).eval()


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
        meta_path = out_path.parent / "graphos_metadata.json"
        meta_path.write_text(
            json.dumps(
                {
                    "model_version": model_version,
                    "image_size": image_size,
                    "embedding_dim": embedding_dim,
                    "max_length": max_length,
                },
                ensure_ascii=False,
            ),
            encoding="utf-8",
        )
        print(f"[3/3] Copied verified Swift tokenizer -> {out_path} ({out_path.stat().st_size / (1024*1024):.2f} MB) + metadata JSON")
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
    meta_path = out_path.parent / "graphos_metadata.json"
    meta_path.write_text(
        json.dumps(
            {
                "model_version": model_version,
                "image_size": image_size,
                "embedding_dim": embedding_dim,
                "max_length": max_length,
            },
            ensure_ascii=False,
        ),
        encoding="utf-8",
    )
    print(f"[3/3] Built Swift tokenizer -> {out_path} ({out_path.stat().st_size / (1024*1024):.2f} MB) + metadata JSON")


def quantize_mlmodel(ml_model, mode: str):
    import coremltools.optimize.coreml as cto

    if mode == "int8_block":
        op_cfg = cto.OpLinearQuantizerConfig(
            mode="linear_symmetric",
            dtype="int8",
            granularity="per_block",
            block_size=32,
        )
        return cto.linear_quantize_weights(ml_model, cto.OptimizationConfig(global_config=op_cfg))
    if mode == "int8":
        op_cfg = cto.OpLinearQuantizerConfig(mode="linear_symmetric", dtype="int8", granularity="per_channel")
        return cto.linear_quantize_weights(ml_model, cto.OptimizationConfig(global_config=op_cfg))
    if mode == "palettize6":
        op_cfg = cto.OpPalettizerConfig(mode="kmeans", nbits=6, granularity="per_grouped_channel", group_size=16)
        return cto.palettize_weights(ml_model, cto.OptimizationConfig(global_config=op_cfg))
    return ml_model


def make_realistic_probe_image(img_sz: int) -> torch.Tensor:
    """Smooth multi-scale RGB image in [-1, 1] matching natural photograph spatial frequencies."""
    y = torch.linspace(-1.0, 1.0, img_sz).view(img_sz, 1).expand(img_sz, img_sz)
    x = torch.linspace(-1.0, 1.0, img_sz).view(1, img_sz).expand(img_sz, img_sz)
    r = 0.6 * torch.sin(3.0 * x + 1.5 * y) + 0.3 * torch.cos(7.0 * (x * x + y * y))
    g = 0.5 * torch.cos(2.5 * y - 2.0 * x) + 0.3 * torch.sin(5.0 * x) * torch.cos(5.0 * y)
    b = 0.5 * x * y + 0.4 * torch.sin(4.0 * y) - 0.15
    img = torch.stack([r, g, b], dim=0).clamp(-1.0, 1.0).unsqueeze(0).to(torch.float32)
    return img


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--model-dir", required=True)
    ap.add_argument("--out-dir", required=True)
    ap.add_argument("--quantize", choices=["fp16", "int8", "int8_block", "mixed", "palettize6"], default="int8")
    ap.add_argument("--min-ios", choices=["17", "18"], default="18")
    ap.add_argument("--part", choices=["all", "vision", "text"], default="all")
    ap.add_argument("--trace-only", action="store_true", help="Only verify PyTorch JIT tracing (no coremltools)")
    args = ap.parse_args()

    model_dir = Path(args.model_dir)
    out_dir = Path(args.out_dir)
    out_dir.mkdir(parents=True, exist_ok=True)

    cfg = AutoConfig.from_pretrained(model_dir)
    img_sz = int(cfg.vision_config.image_size)
    emb_dim = int(cfg.text_config.hidden_size)
    max_len = 64

    # 1) Image Encoder (loaded standalone for low peak RAM)
    if args.part in ("all", "vision"):
        print(f"\n[1/3] Loading & tracing GraphosImageEncoder ({img_sz}x{img_sz}, dim={emb_dim}) ...")
        vision_model = load_submodel_cpu(SiglipVisionModel, model_dir)
        dummy_img = make_realistic_probe_image(img_sz)
        # Measure true unmodified PyTorch FP32 reference output BEFORE in-place ANE rescaling!
        with torch.no_grad():
            pt_img_out = F.normalize(vision_model(pixel_values=dummy_img).pooler_output, dim=-1).numpy()
        # For int8_block on Large (1024d): use SafeFP16LayerNorm(8x) instead of 1/16 weight shrinkage
        # so block-32 quantization scale factors stay well above FP16 subnormal floor!
        use_ln_all_for_int8 = (args.quantize in ("int8_block", "int8") and emb_dim == 1024)
        img_wrapper = ImageEncoderWrapper(
            vision_model,
            enable_residual_rescale=(emb_dim >= 1024),
            use_safe_fp16_ln_all=use_ln_all_for_int8,
            probe_img=dummy_img,
        ).eval()
        with torch.no_grad():
            wrapped_out = img_wrapper(dummy_img).numpy()
            fp32_wrap_cos = float(np.sum(pt_img_out * wrapped_out) / (np.linalg.norm(pt_img_out) * np.linalg.norm(wrapped_out)))
            traced_img = torch.jit.trace(img_wrapper, dummy_img)
        del img_wrapper, vision_model
        gc.collect()
        print(f"   Image trace OK | output shape={pt_img_out.shape} | FP32 wrap parity={fp32_wrap_cos:.6f}")

        if not args.trace_only:
            import coremltools as ct

            ios_target = ct.target.iOS18 if (args.min_ios == "18" or args.quantize == "int8_block") else ct.target.iOS17
            # SafeFP16LayerNorm prevents 2150^2 overflow so we stay 100% on fast Apple Neural Engine FP16!
            ml_img = ct.convert(
                traced_img,
                inputs=[ct.TensorType(name="pixel_values", shape=(1, 3, img_sz, img_sz), dtype=np.float32)],
                outputs=[ct.TensorType(name="embedding")],
                compute_precision=ct.precision.FLOAT16,
                minimum_deployment_target=ios_target,
                convert_to="mlprogram",
            )
            del traced_img
            gc.collect()

            img_q_mode = "fp16" if args.quantize == "mixed" else args.quantize
            if img_q_mode != "fp16":
                ml_img = quantize_mlmodel(ml_img, img_q_mode)

            img_out_path = out_dir / "GraphosImageEncoder.mlpackage"
            if img_out_path.exists():
                shutil.rmtree(img_out_path)
            ml_img.save(str(img_out_path))
            cm_img_out = ml_img.predict({"pixel_values": dummy_img.numpy()})["embedding"]
            img_cos = float(np.sum(pt_img_out * cm_img_out) / (np.linalg.norm(pt_img_out) * np.linalg.norm(cm_img_out)))
            print(f"   Saved -> {img_out_path} ({img_q_mode}) | PyTorch vs CoreML cosine sim = {img_cos:.6f}", flush=True)
            del ml_img
        else:
            del traced_img
        gc.collect()

    # 2) Text Encoder (loaded standalone for low peak RAM)
    if args.part in ("all", "text"):
        print(f"\n[2/3] Loading & tracing GraphosTextEncoder (seq_len={max_len}, dim={emb_dim}) ...")
        text_model = load_submodel_cpu(SiglipTextModel, model_dir)
        # Use realistic non-EOS token IDs (within pruned vocab) instead of all-1 <eos> so FP16 verification is authentic
        vocab_sz = int(getattr(cfg.text_config, "vocab_size", 32000))
        probe_toks = [min(123, vocab_sz - 1), min(456, vocab_sz - 1), min(789, vocab_sz - 1), min(2048, vocab_sz - 1), 1]
        dummy_ids = torch.tensor([probe_toks + [0] * (max_len - len(probe_toks))], dtype=torch.int32)
        # Round-7 P1-5 fix: Measure true unmodified PyTorch FP32 reference BEFORE wrapping SafeFP16LayerNorm!
        with torch.no_grad():
            pt_txt_out = F.normalize(text_model(input_ids=dummy_ids).pooler_output, dim=-1).numpy()
        # Round-7 real-image audit: Base-384 Text LN reaches |x|=402.6, Large-256 reaches |x|=560.3 (>255.9 FP16 limit) -> apply SafeFP16LayerNorm to ALL backbones!
        txt_wrapper = TextEncoderWrapper(text_model, use_safe_fp16_ln=True).eval()
        with torch.no_grad():
            wrapped_txt = txt_wrapper(dummy_ids).numpy()
            fp32_txt_wrap_cos = float(np.sum(pt_txt_out * wrapped_txt) / (np.linalg.norm(pt_txt_out) * np.linalg.norm(wrapped_txt)))
            traced_txt = torch.jit.trace(txt_wrapper, dummy_ids)
        del txt_wrapper, text_model
        gc.collect()
        print(f"   Text trace OK | output shape={pt_txt_out.shape} | FP32 wrap parity={fp32_txt_wrap_cos:.6f}")

        if not args.trace_only:
            import coremltools as ct

            ios_target = ct.target.iOS18 if (args.min_ios == "18" or args.quantize == "int8_block") else ct.target.iOS17
            ml_txt = ct.convert(
                traced_txt,
                inputs=[ct.TensorType(name="input_ids", shape=(1, max_len), dtype=np.int32)],
                outputs=[ct.TensorType(name="embedding")],
                compute_precision=ct.precision.FLOAT16,
                minimum_deployment_target=ios_target,
                convert_to="mlprogram",
            )
            del traced_txt
            gc.collect()
            txt_q_mode = "int8_block" if args.quantize == "mixed" else args.quantize
            if txt_q_mode != "fp16":
                ml_txt = quantize_mlmodel(ml_txt, txt_q_mode)
            txt_out_path = out_dir / "GraphosTextEncoder.mlpackage"
            if txt_out_path.exists():
                shutil.rmtree(txt_out_path)
            ml_txt.save(str(txt_out_path))
            cm_txt_out = ml_txt.predict({"input_ids": dummy_ids.numpy()})["embedding"]
            txt_cos = float(np.sum(pt_txt_out * cm_txt_out) / (np.linalg.norm(pt_txt_out) * np.linalg.norm(cm_txt_out)))
            print(f"   Saved -> {txt_out_path} ({txt_q_mode}) | PyTorch vs CoreML cosine sim = {txt_cos:.6f}")
            del ml_txt
        else:
            del traced_txt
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

    print(f"\n=== COREML CONVERSION ({args.part}) COMPLETE ===")


if __name__ == "__main__":
    main()
