---
license: apache-2.0
language:
  - ja
library_name: nemo
pipeline_tag: automatic-speech-recognition
tags:
  - speech
  - audio
  - automatic-speech-recognition
  - japanese
  - streaming
  - speaker-conditioning
  - TDT
  - FastConformer
  - Conformer
  - KDA
  - NeMo
---

# Haas-ja-v1.5

[![Code: GitHub](https://img.shields.io/badge/Code-GitHub-black?logo=github)](https://github.com/third-intelligence/Haas-ASR)
[![Demo: Hugging Face Space](https://img.shields.io/badge/Demo-Hugging%20Face%20Space-yellow?logo=huggingface)](https://third-intelligence-haas-ja-v1-5.hf.space/longform)
[![Release note](https://img.shields.io/badge/Release%20note-Third%20Intelligence-green)](https://third-intelligence.com/ja/posts/haas-ja-v1-5-release)
[![Benchmark: asr-ja-bench](https://img.shields.io/badge/Benchmark-asr--ja--bench-orange)](https://huggingface.co/datasets/third-intelligence/asr-ja-bench)
[![Benchmark: asr-ja-noise-bench](https://img.shields.io/badge/Benchmark-asr--ja--noise--bench-orange)](https://huggingface.co/datasets/third-intelligence/asr-ja-noise-bench)
[![Metrics: jacer](https://img.shields.io/badge/Metrics-jacer-purple)](https://github.com/third-intelligence/jacer)
[![License: Apache 2.0](https://img.shields.io/badge/License-Apache%202.0-blue)](https://www.apache.org/licenses/LICENSE-2.0)

Haas-ja-v1.5 is a Japanese speech recognition model, the successor of
[Haas-ja-v1.0](https://huggingface.co/third-intelligence/Haas-ja-v1.0). Like v1.0, it is
a FastConformer encoder with a Token-and-Duration Transducer (TDT) decoder whose
prediction network uses Kimi Delta Attention (KDA), built to be both fast and accurate.
The name is an acronym of *Hear Anything At Speed*.

- **Accuracy.** On [asr-ja-bench](https://huggingface.co/datasets/third-intelligence/asr-ja-bench)
  v2.0 (eight public Japanese test sets), the weighted CER strict is **5.11%**, 15% lower
  than v1.0 (6.00%). It is the most accurate of the open models we evaluated, and fourth
  of the 36 models in the comparison, commercial APIs included.
- **Output style.** One model writes `verbatim` (what was said, fillers and restarts
  included; the default) or `intended` (what the speaker meant, without them), chosen
  per call. Punctuation F1 rose from 44.8 to 81.2.
- **Streaming.** The same weights transcribe offline and as a live stream, at an
  algorithmic latency you set (0.56–1.12 s recommended). At the default 0.8 s, CER
  strict is 5.55%, better than v1.0 offline (6.00%).
- **Noise and focus mode.** On [asr-ja-noise-bench](https://huggingface.co/datasets/third-intelligence/asr-ja-noise-bench),
  the mean CER strict over SNR 0–30 dB falls from 6.07% to 5.07%, and at SNR 0 dB from
  8.61% to 6.35%. Given a short recording of one speaker, focus mode follows that
  speaker when other voices overlap.
- **Fast and on-device.** With the fast inference engine in
  [Haas-ASR](https://github.com/third-intelligence/Haas-ASR), it transcribes at an RTFx of
  23,217 on one NVIDIA H200 (an hour of audio in about 0.16 s). Core ML, GGUF and ONNX
  Runtime builds run on the device, without PyTorch.

![Weighted CER strict of each model on asr-ja-bench v2.0](assets/cer_bars.png)

The [release note](https://third-intelligence.com/ja/posts/haas-ja-v1-5-release) (in Japanese) covers the
results in more detail, with demos.

## Model details

Haas-ja-v1.5 keeps v1.0's encoder, prediction network and tokenizer. Two additions give
it its new functions:

- **Speaker condition (focus mode).** A speaker network inside the model,
  [ReDimNet2](https://github.com/PalabraAI/redimnet2)-B6, turns an enrollment recording
  into a 192-dimensional speaker embedding. Feature-wise linear modulation (FiLM) of
  the input of the first encoder block conditions the transcript on it. Without an
  enrollment, nothing is added and the model runs unconditioned.
- **Mode tag.** A learned vector for the `intended` mode is added to the prediction
  network's input at every decoding step (the `verbatim` vector is zero), so the same
  encoder output can be decoded in either style.

The encoder was also trained for buffered streaming, so the same weights decode a live
stream: each chunk of encoder frames is output once a few frames of audio after it (the
right context) have arrived, with 5.6 s of past audio as left context.

![Haas-ja-v1.5 architecture](assets/architecture.png)

| Property | Value |
|---|---|
| Parameters | 629.0M (encoder 608.9M, speaker network 12.7M, prediction network 3.9M, joint network 3.0M, speaker modulation 0.4M) |
| Input | 16 kHz mono audio; 128-bin log-mel spectrogram (25 ms window, 10 ms hop) |
| Encoder | FastConformer, 24 layers, hidden size 1,024, 8 attention heads, 8× subsampling (80 ms per frame); full context, or buffered streaming with 5.6 s (70 frames) of left context |
| Prediction network | Kimi Delta Attention, 2 layers, hidden size 640, 5 heads × 64; a learned input vector per transcription mode |
| Joint network | Hidden size 640; token and duration outputs; durations 0–4 frames |
| Speaker condition | ReDimNet2-B6 speaker embedding (192-d, unit length); FiLM on the input of the first encoder block |
| Tokenizer | SentencePiece BPE trained on Japanese data, 3,072 tokens, byte fallback |
| Decoding | Greedy, batched |

The full architecture configuration is in [`config.yaml`](config.yaml).

## How to use

The [Haas-ASR repository](https://github.com/third-intelligence/Haas-ASR) is the full
reference for the API; this section shows the main calls. It needs Python 3.11+ and
NeMo 2.7, and runs on NVIDIA GPUs (CUDA), Apple Silicon (MPS) and CPUs.

```bash
pip install "haas-asr @ git+https://github.com/third-intelligence/Haas-ASR.git"
```

To use the exact tested dependency versions, clone the repository and run `uv sync`
instead.

**Transcribe**

```python
import haas_asr
import haas_asr.fast

model = haas_asr.load_model("third-intelligence/Haas-ja-v1.5", device="auto")  # or "cuda" / "mps" / "cpu"
fast = haas_asr.fast.accelerate(model)  # the fast inference engine

audio = haas_asr.load_audio("example.wav")  # WAV, FLAC, MP3 or OGG -> 16 kHz mono
texts = fast([audio])  # clips up to 30 s

# Longer recordings: cut at quiet points and transcribed in batches
long_text = haas_asr.transcribe_longform(model, haas_asr.load_audio("recording.flac"))
```

`load_model` returns a regular NeMo `ASRModel`. The fast inference engine runs on CUDA,
Apple Silicon (MPS) and CPU: dynamic MXFP8 on Blackwell, FP8 with AOTInductor on Hopper,
BF16 on Ampere and newer, a folded BF16 encoder on Apple Silicon, and BF16 or FP32 on
CPU. Once installed, `transcribe_longform` and streaming use it too, and
`haas_asr.transcribe(model, audios)` runs NeMo's standard path instead. The first calls
compile the encoder, so warm it up before timing anything.

**Output style**

```python
model.modes  # ['verbatim', 'intended']
texts = fast([audio], mode="intended")
model.set_mode("intended")  # default for later calls
```

**Live transcription**

```python
live = haas_asr.LiveSession(model)  # streaming, default chunk=2, right=8: 0.8 s latency
for samples in microphone():  # 16 kHz mono float32, any block size
    live.push(samples)
    while live.step():
        pass
    print(live.text + live.draft)  # final text so far, then the draft ("draft" only)
text = live.flush()
```

`LiveSession` splits the audio into phrases at silences. With the default
`method="stream"`, text is final as soon as it appears. With `method="draft"`, a draft is
shown and rewritten until the phrase ends, then committed: the final text comes later, but
it is more accurate, so it suits uses that can wait for it.

For audio that already comes in utterances, `StreamSession` streams each one without
splitting, and `haas_asr.transcribe_streaming(model, audios, chunk=2, right=8)` streams a batch of
clips, for example to evaluate a latency setting.

**Focus mode**

Record 0.5–60 s of the target speaker alone and pass the resulting voiceprint:

```python
voiceprint = haas_asr.embed_speaker(model, haas_asr.load_audio("speaker.wav"))
texts = fast([audio], speaker=voiceprint)
live = haas_asr.LiveSession(model, speaker=voiceprint)

# Different speakers, or none, per clip of a batch:
texts = fast([a, b, c], speaker=[vp_a, None, vp_c])
```

**Custom vocabulary**

Register names and terms with their readings (usually kana). Decoding boosts the
readings and writes the registered form:

```python
vocabulary = haas_asr.Vocabulary({"Haas": ["ハース"], "Third Intelligence": ["サードインテリジェンス"]})
texts = fast([audio], vocabulary=vocabulary)
```

Modes, focus mode and the custom vocabulary also work with long-form transcription,
live transcription and the fast engine. Speaker labels are possible by combining Haas with
NVIDIA's [Nemotron-3-Diarization](https://huggingface.co/nvidia/Nemotron-3-Diarization);
the repository has a runnable example.

**Choosing a setup**

| Use | Features | Where to run |
|---|---|---|
| Transcribing meetings, talks and videos | Offline (long-form). `intended` for readable minutes, `verbatim` to keep what was said. A diarization model for speaker labels | GPU server (fast engine) |
| Bulk transcription | Offline, batched | GPU server (fast engine) |
| Live captions | Streaming (0.8 s by default, 0.56–1.12 s) | GPU server (fast engine) |
| Dictation | Offline or streaming + focus mode (enroll your own voice) + `intended` | On device |
| One speaker in a noisy room or among other talkers | Focus mode | Anywhere |
| Names and technical terms | Custom vocabulary | Anywhere |
| Audio that cannot leave the device | On-device builds | On device |

Focus mode costs almost no accuracy when no other voice is present (see
[Focus mode](#focus-mode)), so when the speaker is known, as in dictation, it can stay on.

**On device**

The model is also published for three on-device runtimes, which need no PyTorch
and support offline, long-form and streaming transcription, both output styles, focus
mode and the custom vocabulary (results under [On-device](#on-device)):

- [Core ML](https://github.com/third-intelligence/Haas-ASR/tree/main/ondevice/coreml): macOS 15+ and iOS 18+, a Swift package with a dictation app ([models](https://huggingface.co/third-intelligence/Haas-ja-v1.5-CoreML))
- [GGUF](https://github.com/third-intelligence/Haas-ASR/tree/main/ondevice/gguf): macOS, Linux, Windows and Android, a C++17 binary on ggml ([models](https://huggingface.co/third-intelligence/Haas-ja-v1.5-GGUF))
- [ONNX Runtime](https://github.com/third-intelligence/Haas-ASR/tree/main/ondevice/onnx): Windows, Linux, macOS and Android ([models](https://huggingface.co/third-intelligence/Haas-ja-v1.5-ONNX))

## Evaluation

The [release note](https://third-intelligence.com/ja/posts/haas-ja-v1-5-release) (in
Japanese) has the full results and measurement conditions.

**Benchmarks.** [asr-ja-bench](https://huggingface.co/datasets/third-intelligence/asr-ja-bench)
v2.0 has eight subsets from six public Japanese corpora (19,817 utterances, 25.58 hours):

| Dataset | Content | Utterances | Hours |
|---|---|---:|---:|
| JSUT basic5000 | Read sentences covering the readings of the jōyō kanji | 5,000 | 6.78 |
| JVNV | Emotional speech, with nonverbal vocalizations | 1,375 | 3.33 |
| TEDxJP-10K | Segments of TEDx talks in Japanese | 9,200 | 8.21 |
| FLEURS | Wikipedia sentences read aloud | 650 | 2.36 |
| SpeechBSD | Business-scene dialogue | 2,093 | 2.70 |
| JVS (normal / whisper / falsetto) | 100 speakers in three speaking styles | 1,499 | 2.20 |

[asr-ja-noise-bench](https://huggingface.co/datasets/third-intelligence/asr-ja-noise-bench)
mixes 2,500 of these utterances with five noise types at SNR 30 to 0 dB. Focus mode was
measured on an internal set of two-speaker overlapping speech built from JVS and SpeechBSD.

**Metrics.** References and hypotheses are normalized with
[`jacer`](https://github.com/third-intelligence/jacer) before the character error rate is
computed. **CER strict** (the primary metric) also counts a kanji/kana mismatch; CER flex
ignores it; CER kana compares readings. Overall scores weight each dataset by its audio
duration. Haas-ja-v1.5 is measured with the fast inference engine in `verbatim` mode.
`examples/evaluate_asr_ja_bench.py` in the repository reproduces the results.

### Accuracy

In each cell, the top value is CER strict and the bottom values are CER flex / kana (%,
lower is better).

![CER of each model on asr-ja-bench v2.0, and RTFx](assets/cer_table.png)

Haas-ja-v1.5 reaches a weighted CER strict of 5.11%, fourth of the 36 open and
commercial models in the comparison, and 15% lower than v1.0 (6.00%), with the largest gains on
TEDxJP-10K (8.34% → 6.35%) and SpeechBSD (5.42% → 4.50%).

### Speed and cost

![RTFx of open models on one NVIDIA H200 at batch 512](assets/rtfx_bars.png)

With the fast inference engine, Haas-ja-v1.5 runs at an RTFx of 23,217 on one H200 at
batch 512, about 7.3 times the inference code released with v1.0. Throughput depends on
the batch size: Cohere's own figures pass 8,192 clips per call, where Haas-ja-v1.5
reaches 27,539.

![Accuracy against hours of audio transcribed per US$1](assets/accuracy_vs_cost.png)

On on-demand H200 prices, that is 1,752–2,348 hours of audio per US$1, about 175 times
the hours per dollar of MAI-Transcribe 2 and 2.5.

### Punctuation

F1 (0–100, higher is better) of 。、？！ on the six subsets whose references are
punctuated:

![Punctuation F1 by mark on the six punctuated subsets](assets/punctuation.png)

### Streaming

![Streaming CER strict and RTFx against algorithmic latency](assets/streaming.png)

The algorithmic latency is (chunk + right context) × 80 ms, before compute and network
time. At the default 0.8 s, CER strict is 5.55% (offline: 5.11%), and every recommended
setting from 0.56 to 1.12 s is more accurate than v1.0 offline (6.00%).

### Noise

![CER strict of Haas-ja-v1.0 and v1.5 by SNR](assets/noise_v10_vs_v15.png)

v1.5 is more accurate than v1.0 at every SNR, and the gap grows with the noise: 26% lower
CER strict at SNR 0 dB (8.61% → 6.35%). At 0 dB it is the most accurate open model of the
21 models evaluated.

### Focus mode

![CER strict on overlapping speech by SIR](assets/focus_overlap.png)

With two speakers overlapping at SIR 5 dB, focus mode lowers CER strict from 21.54% to
5.84%. Without overlap it costs almost nothing (4.14% → 4.25%).

### On-device

CER strict and RTFx on Apple M5 Max over asr-ja-bench v2.0, one utterance at a time:

| Runtime | Backend | Precision (size) | CER strict | RTFx |
|---|---|---|---:|---:|
| Core ML | GPU + CPU | FP16 (1.2 GB) | 5.12% | 332 |
| Core ML | Neural Engine + CPU | INT8 (600 MB) | 5.12% | 319 |
| GGUF | Metal | Q8_0 (634 MB) | 5.12% | 219 |
| GGUF | Metal | Q4_K (344 MB) | 5.14% | 217 |
| ONNX Runtime | CPU | INT8 (733 MB) | 5.13% | 76 |

## Limitations

- **Accuracy.** There is still room to improve accuracy, and the benchmark does not cover
  every domain or speaking style.
- **Punctuation.** Question marks are placed less reliably than periods and commas.
- **Focus mode.** Following one speaker is difficult when the speakers have similar
  voices.
- **Noise.** asr-ja-noise-bench mixes noise into studio recordings of read and acted
  speech, so conversational speech and noise recorded in real rooms are not measured.
- **Streaming.** Latencies below 0.56 s cost accuracy sharply.
- **Non-verbal information.** The model transcribes what is said, not how: emotion and
  other non-verbal information are not recognized, and speaker labels need a diarization
  model.

## Acknowledgements

Haas-ja-v1.5 stands on the work of many people, and we are grateful to all of them. It
builds on [NVIDIA NeMo](https://github.com/NVIDIA/NeMo) and the
[Parakeet-TDT](https://huggingface.co/nvidia/parakeet-tdt-0.6b-v2) architecture: a
[FastConformer](https://arxiv.org/abs/2305.05084) encoder with a
[Token-and-Duration Transducer](https://arxiv.org/abs/2304.06795) decoder. Its
prediction network uses Kimi Delta Attention from
[Kimi Linear](https://arxiv.org/abs/2510.26692), run on the kernels of
[flash-linear-attention](https://github.com/fla-org/flash-linear-attention), and it was
trained with [Lhotse](https://github.com/lhotse-speech/lhotse). The speaker network is
[ReDimNet2](https://github.com/PalabraAI/redimnet2) (Yakovlev and Okhotnikov,
[arXiv 2603.11841](https://arxiv.org/abs/2603.11841)), and the speaker condition uses
[FiLM](https://arxiv.org/abs/1709.07871). The on-device runtimes build on
[ggml](https://github.com/ggml-org/ggml), [Core ML Tools](https://github.com/apple/coremltools)
and [ONNX Runtime](https://github.com/microsoft/onnxruntime). The speaker-label example
uses NVIDIA's [Nemotron-3-Diarization](https://huggingface.co/nvidia/Nemotron-3-Diarization)
(OpenMDW-1.1). We thank the authors of these projects for making them openly available.

We also thank the authors of JSUT, JVNV, JVS, TEDxJP-10K, FLEURS and SpeechBSD, whose
test sets make up asr-ja-bench, and of [WHAM!](https://arxiv.org/abs/1907.01160),
[ESC-50](https://github.com/karolpiczak/ESC-50),
[UrbanSound8K](https://urbansounddataset.weebly.com/urbansound8k.html) and
[FMA](https://github.com/mdeff/fma), whose recordings are the noise of asr-ja-noise-bench.

## License

The model weights and the inference code are released under the
[Apache 2.0 License](https://www.apache.org/licenses/LICENSE-2.0). Third-party
components retain their respective licenses.
