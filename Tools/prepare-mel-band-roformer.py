"""Export the 2-second Kimberley Jensen vocal separator for Core ML."""

import argparse
import copy
from pathlib import Path
import sys
import tempfile
import time
from urllib.request import urlretrieve

import coremltools as ct
from huggingface_hub import hf_hub_download
import numpy as np
import torch
from torch import nn
from torch.nn import functional as F

FFT = 2048
HOP = 441
SAMPLES = 88_200
BINS = FFT // 2 + 1
FRAMES = SAMPLES // HOP + 1
SHAPE = (1, 4, BINS, FRAMES)
KIM_REF = "25f44ffb55ee3c301281bba21b2d6d311cb69ae2"
ZOO_REF = "e70996c531ad7d58b5cd7218b703d5b369cb34d0"


class FixedRotary(nn.Module):
    def __init__(self, rotary, length):
        super().__init__()
        angles = rotary(torch.arange(length)).detach().float()
        self.register_buffer("cosine", angles.cos(), persistent=False)
        self.register_buffer("sine", angles.sin(), persistent=False)

    def rotate_queries_or_keys(self, tensor):
        pairs = tensor.reshape(*tensor.shape[:-1], -1, 2)
        perpendicular = torch.stack((-pairs[..., 1], pairs[..., 0]), dim=-1)
        return tensor * self.cosine + perpendicular.reshape_as(tensor) * self.sine


class StereoSpectrogram(nn.Module):
    def __init__(self, separator):
        super().__init__()
        self.separator = separator

    def forward(self, spectrum):
        # Host planes are L.real, L.imag, R.real and R.imag.
        paired = spectrum.reshape(1, 2, 2, BINS, FRAMES)
        interleaved = paired.permute(0, 3, 1, 4, 2).reshape(1, 2 * BINS, FRAMES, 2)
        vocals = self.separator(interleaved)
        return vocals.reshape(1, BINS, 2, FRAMES, 2).permute(0, 2, 4, 1, 3).reshape(SHAPE)


def reference_model(work):
    package = work / "models" / "mel_band_roformer"
    package.mkdir(parents=True)
    (package.parent / "__init__.py").touch()
    root = f"https://raw.githubusercontent.com/KimberleyJensen/Mel-Band-Roformer-Vocal-Model/{KIM_REF}"
    for name in ("__init__.py", "attend.py", "mel_band_roformer.py"):
        urlretrieve(f"{root}/models/mel_band_roformer/{name}", package / name)
    zoo = f"https://raw.githubusercontent.com/john-rocky/coreai-model-zoo/{ZOO_REF}"
    urlretrieve(f"{zoo}/conversion/melband_roformer/export_core.py", work / "export_core.py")

    sys.path.insert(0, str(work))
    from export_core import SepCore
    from models.mel_band_roformer import attend
    from models.mel_band_roformer.mel_band_roformer import MelBandRoformer

    attend.Attend.flash_attn = lambda self, query, key, value: F.scaled_dot_product_attention(query, key, value)
    reference = MelBandRoformer(
        dim=384, depth=6, stereo=True, num_stems=1, time_transformer_depth=1,
        freq_transformer_depth=1, num_bands=60, dim_head=64, heads=8, attn_dropout=0,
        ff_dropout=0, flash_attn=True, dim_freqs_in=BINS, sample_rate=44_100,
        stft_n_fft=FFT, stft_hop_length=HOP, stft_win_length=FFT,
        stft_normalized=False, mask_estimator_depth=2,
    ).eval()
    checkpoint = hf_hub_download(
        "KimberleyJSN/melbandroformer", "MelBandRoformer.ckpt",
        revision="ac9b0614ab3cd7f77219e18ba494dfd93956c348",
    )
    reference.load_state_dict(torch.load(checkpoint, map_location="cpu", weights_only=True))
    return reference, SepCore


def to_audio(planes):
    packed = planes.float().reshape(2, 2, BINS, FRAMES).permute(0, 2, 3, 1).contiguous()
    return torch.istft(torch.view_as_complex(packed), FFT, HOP, window=torch.hann_window(FFT), length=SAMPLES)


def verify(output, expected, minimum, label):
    if not torch.isfinite(output).all():
        raise ValueError(f"{label} produced non-finite samples")
    score = F.cosine_similarity(output.flatten().double(), expected.flatten().double(), dim=0).item()
    if not np.isfinite(score) or score < minimum:
        raise ValueError(f"{label} cosine {score:.6f}, expected at least {minimum}")
    print(f"{label} cosine {score:.6f}", flush=True)


def export(destination):
    with tempfile.TemporaryDirectory() as directory, torch.no_grad():
        reference, make_core = reference_model(Path(directory))
        sample = hf_hub_download(
            "TrevorJS/MelBandRoformer-Vocal-CoreML", "golden_raw.f32",
            revision="498dbf1b3c800a72be07ab0b15ed37f9d2b2bb05",
        )
        audio = torch.from_numpy(np.fromfile(sample, dtype=np.float32).reshape(2, 352_800)[:, :SAMPLES].copy())
        expected = reference(audio.unsqueeze(0))[0]
        stft = torch.stft(audio, FFT, HOP, window=torch.hann_window(FFT), return_complex=True)
        planes = torch.view_as_real(stft).permute(0, 3, 1, 2).reshape(SHAPE).contiguous()

        separator = make_core(copy.deepcopy(reference))
        for time_transformer, frequency_transformer in separator.layers:
            for transformer, length in ((time_transformer, FRAMES), (frequency_transformer, 60)):
                for attention, _ in transformer.layers:
                    attention.rotary_embed = FixedRotary(attention.rotary_embed, length)
        wrapped = StereoSpectrogram(separator).eval()
        verify(to_audio(wrapped(planes)), expected, 0.9999, "Export graph")
        traced = torch.jit.trace(wrapped, planes, check_trace=False)

        model = ct.convert(
            traced,
            inputs=[ct.TensorType(name="input", shape=SHAPE, dtype=np.float16)],
            outputs=[ct.TensorType(name="output", dtype=np.float16)],
            minimum_deployment_target=ct.target.iOS18,
            # Keep attention, normalization and residual paths in float32.
            # The dense weight matrices still use float16 to limit package size.
            compute_precision=ct.transform.FP16ComputePrecision(
                op_selector=lambda op: op.op_type in {"linear", "matmul", "einsum"},
            ),
            convert_to="mlprogram",
            skip_model_load=True,
        )
        model.short_description = "Kimberley Jensen Mel-Band RoFormer vocals, 2 s at 44.1 kHz"
        model.license = "MIT"
        model.save(str(destination))

        for units in (ct.ComputeUnit.CPU_ONLY, ct.ComputeUnit.CPU_AND_GPU):
            runtime = ct.models.MLModel(str(destination), compute_units=units)
            start = time.monotonic()
            result = runtime.predict({"input": planes.numpy().astype(np.float16)})["output"]
            elapsed = time.monotonic() - start
            verify(to_audio(torch.from_numpy(result)), expected, 0.999, units.name)
            print(f"{units.name} first prediction in {elapsed:.2f} s", flush=True)
            del runtime


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output", type=Path)
    export(parser.parse_args().output)
