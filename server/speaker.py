"""Turns speech into a vector that is alike for the same voice: CAM++ from 3D-Speaker (Apache 2.0) in numpy."""
import re

import numpy as np

import mixed_sound
from voice_models import VoiceModel

SR = 16000
FRAME, STEP, BANDS = 400, 160, 80  # samples in a frame and between frames, mel bands


class SpeakerModel(VoiceModel):
    @property
    def url(self):
        return f"https://huggingface.co/{self.repo}/resolve/{self.revision}/{self.file}"


MODEL = SpeakerModel("campplus", "CAM++", "speaker embedding, Chinese and English", "csukuangfj/speaker-embedding-models",
                     "7829dca2f727a909e19d85983779c16db91a8f98", "3dspeaker_speech_campplus_sv_zh_en_16k-common_advanced.onnx",
                     28281165, "53cab20ba8f2eb2f6e2d89ecc18e88ef3222169b61b4419cbc13666744a4574b")


def _mel_filters():
    def mel(f):
        return 1127 * np.log(1 + np.asarray(f) / 700)
    edges = np.linspace(mel(20), mel(SR / 2), BANDS + 2)
    at = mel(np.arange(256) * SR / 512)
    up = (at - edges[:-2, None]) / (edges[1:-1] - edges[:-2])[:, None]
    down = (edges[2:, None] - at) / (edges[2:] - edges[1:-1])[:, None]
    return np.maximum(0, np.minimum(up, down)).astype(np.float32).T


MEL, WINDOW = _mel_filters(), np.hamming(FRAME).astype(np.float32)


def features(pcm):
    """Log mel energies as Kaldi computes them, less their mean: (frames, BANDS)."""
    x = np.asarray(pcm, np.float32) * 32768
    f = np.lib.stride_tricks.sliding_window_view(x, FRAME)[::STEP]
    f = f - f.mean(1, keepdims=True)
    f = np.concatenate([f[:, :1] * 0.03, f[:, 1:] - 0.97 * f[:, :-1]], 1) * WINDOW
    power = np.abs(np.fft.rfft(f, 512))[:, :256].astype(np.float32) ** 2
    out = np.log(np.maximum(power @ MEL, 1.1920929e-07))
    return out - out.mean(0)


def _fields(buf):
    """(number, value) of each field of a protobuf message."""
    i = 0

    def varint(i):
        value = shift = 0
        while True:
            byte = buf[i]
            value |= (byte & 127) << shift
            i, shift = i + 1, shift + 7
            if byte < 128:
                return value, i
    while i < len(buf):
        key, i = varint(i)
        if key & 7 == 0:
            value, i = varint(i)
        else:
            size, i = varint(i) if key & 7 == 2 else ({1: 8, 5: 4}[key & 7], i)
            value, i = buf[i:i + size], i + size
        yield key >> 3, value


def read_weights(path):
    """The float tensors of an ONNX file by name."""
    out = {}
    with open(path, "rb") as f:
        model = memoryview(f.read())
    for tensor in (t for n, graph in _fields(model) if n == 7 for m, t in _fields(graph) if m == 5):
        dims, got = [], {}
        for n, value in _fields(tensor):
            if n == 1:
                dims.append(value)
            else:
                got[n] = value
        if got.get(2) == 1:  # FLOAT
            out[bytes(got[8]).decode()] = np.frombuffer(got[9], "<f4").reshape(dims).astype(np.float32)
    return out


def _relu(x):
    return np.maximum(x, 0, out=x)


class Net:
    def __init__(self, path):
        w = read_weights(path)
        # The export merged most convolutions with the normalization after them and numbered them in order.
        merged = sorted((k for k in w if re.fullmatch(r"onnx::Conv_\d+", k)), key=lambda k: int(k.split("_")[1]))
        merged = iter([(w[a], w[b][:, None]) for a, b in zip(merged[::2], merged[1::2])])

        def norm(name):
            scale = w.get(f"{name}.weight", 1) / np.sqrt(w[f"{name}.running_var"] + 1e-5)
            return scale[:, None], (w.get(f"{name}.bias", 0) - w[f"{name}.running_mean"] * scale)[:, None]
        self.head = [next(merged) for _ in range(12)]
        self.first = next(merged)
        self.blocks = []
        for b, (layers, dilation) in enumerate(((12, 1), (24, 2), (16, 2)), 1):
            block = []
            for i in range(1, layers + 1):
                name = f"xvector.block{b}.tdnnd{i}"
                cam = {k: w[f"{name}.cam_layer.{k}"] for k in
                       ("linear_local.weight", "linear1.weight", "linear1.bias", "linear2.weight", "linear2.bias")}
                into, bias = next(merged)
                block.append((norm(f"{name}.nonlinear1.batchnorm"), into[..., 0], bias,
                              np.concatenate(list(np.moveaxis(cam["linear_local.weight"], 2, 0)), 1),
                              cam["linear1.weight"][..., 0], cam["linear1.bias"][:, None],
                              cam["linear2.weight"][..., 0], cam["linear2.bias"][:, None]))
            out, bias = next(merged) if b == 3 else (w[f"xvector.transit{b}.linear.weight"], 0)
            self.blocks.append((dilation, block, norm(f"xvector.transit{b}.nonlinear.batchnorm"), out[..., 0], bias))
        self.dense, self.last = w["xvector.dense.linear.weight"][..., 0], norm("xvector.dense.nonlinear.batchnorm")

    def _conv(self, x, i, stride=1):
        """Convolution i of the head over (channels, bands, frames); `stride` skips bands."""
        weight, bias = self.head[i]
        channels, bands, frames = x.shape
        if weight.shape[2] == 1:
            cols = x[:, ::stride].reshape(channels, -1)
        else:
            p = np.pad(x, ((0, 0), (1, 1), (1, 1)))
            cols = np.concatenate([p[:, a:a + bands:stride, b:b + frames] for a in range(3) for b in range(3)])
            cols = cols.reshape(channels * 9, -1)
        return (weight.transpose(0, 2, 3, 1).reshape(32, -1) @ cols + bias).reshape(32, -1, frames)

    def _residual(self, x, i, stride=1):
        y = self._conv(_relu(self._conv(x, i, stride)), i + 1)
        return _relu(y + (self._conv(x, i + 2, stride) if stride > 1 else x))

    def __call__(self, pcm):
        """The voice in 16 kHz mono float samples, at least 0.1 s of them, as a unit vector, and how much they sound like
        several voices at once or a voice over music: above 0 they do."""
        x = _relu(self._conv(features(pcm).T[None], 0))
        for i, stride in ((1, 2), (4, 1), (6, 2), (9, 1)):
            x = self._residual(x, i, stride)
        x = _relu(self._conv(x, 11, 2)).reshape(320, -1)
        weight, bias = self.first
        p, frames = np.pad(x, ((0, 0), (2, 2))), x.shape[1]
        x = np.concatenate([p[:, k:k + frames:2] for k in range(5)])
        x = _relu(weight.transpose(0, 2, 1).reshape(128, -1) @ x + bias)
        frames = x.shape[1]
        starts = np.arange(0, frames, 100)  # the context of a frame is the mean of its 100 frames and of all
        lengths = np.diff(np.append(starts, frames))
        for dilation, block, (scale, shift), out, out_bias in self.blocks:
            n = len(x)
            grown = np.empty((n + 32 * len(block), frames), np.float32)
            grown[:n] = x
            for (s, b), into, into_bias, local, w1, b1, w2, b2 in block:
                y = _relu(into @ _relu(grown[:n] * s + b) + into_bias)
                p = np.pad(y, ((0, 0), (dilation, dilation)))
                z = local @ np.concatenate([p[:, k * dilation:k * dilation + frames] for k in range(3)])
                context = np.add.reduceat(y, starts, 1) / lengths + y.mean(1, keepdims=True)
                mask = 1 / (1 + np.exp(-(w2 @ _relu(w1 @ context + b1) + b2)))
                grown[n:n + 32] = z * np.repeat(mask, lengths, 1)
                n += 32
            x = out @ _relu(grown * scale + shift) + out_bias
        x = _relu(x)
        x = np.concatenate([x.mean(1), x.std(1, ddof=1)])
        mixed = float(x @ mixed_sound.WEIGHTS[:-1] + mixed_sound.WEIGHTS[-1])
        x = self.dense @ x
        x = x * self.last[0][:, 0] + self.last[1][:, 0]
        return x / np.linalg.norm(x), mixed


def microphones(pcm):
    """The same speech as other microphones would hear it: a headset, a laptop, quietly, and from across the room."""
    n = len(pcm)
    f = np.maximum(np.fft.rfftfreq(2 * n, 1 / SR), 1)
    spectrum, noise = np.fft.rfft(pcm, 2 * n), np.random.default_rng(1).standard_normal((2, n))

    def through(curve):
        return np.fft.irfft(spectrum * curve)[:n]

    def band(low, high):
        return 1 / np.sqrt((1 + (low / f) ** 8) * (1 + (f / high) ** 8))

    def peak(at, width):
        return 1 / (1 + ((f / at - at / f) * width) ** 2)

    def noisy(x, db):
        return x + noise[0] * np.sqrt((x ** 2).mean()) * 10 ** (-db / 20)
    t = np.arange(min(n, int(0.45 * SR))) / SR
    echo = noise[1][:len(t)] * np.exp(-6.9 * t / 0.45)
    echo *= 1.2 / np.sqrt((echo ** 2).sum())
    echo[0] += 1
    return [x.astype(np.float32) for x in (
        through(band(250, 3400)), through(band(180, 7000) * (1 + 0.8 * peak(1100, 2) + 0.9 * peak(3200, 3))),
        noisy(through(1 / np.sqrt(1 + (f / 1200) ** 2)), 12), noisy(through(np.fft.rfft(echo, 2 * n)), 20))]
