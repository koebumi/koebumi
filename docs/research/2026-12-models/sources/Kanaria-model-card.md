---
language:
  - ja
pipeline_tag: automatic-speech-recognition
base_model: reazon-research/reazonspeech-k2-v2
base_model_relation: finetune
license: apache-2.0
tags:
  - onnx
  - rnnt
---

[日本語](./README.ja.md)

# Kanaria v1.0

Kanaria v1.0 is a Japanese speech recognition model with approximately **262 million parameters**.  
It provides lightweight, accurate transcription of Japanese speech.

The release provides RNN-T ONNX models for transcribing individual utterances and a Python inference example.

**2026/12/16: Updated the Python example.** The example now runs faster and transcribes more accurately with the same model weights.

## Product information and demo

- An audio app for real-time transcription, translation, and text-to-speech from microphone or system audio. It can use Kanaria for Japanese speech recognition. [Parapper](https://github.com/Parakeet-Inc/Parapper-ASR)
- Try the Parapper demo in your browser on a PC or smartphone. [Parapper Browser on Hugging Face](https://huggingface.co/spaces/Parakeet-Inc/parapper-browser)
- Learn why we built Kanaria v1.0, how we designed it for fast CPU inference, and how it performed in our transcription accuracy and speed evaluations. [Technical article on Zenn (in Japanese)](https://zenn.dev/parakeet_tech/articles/7f823ba46b11a0)

## Training data

The final epoch used approximately **44,300 hours** of Japanese speech.

| Dataset | Training audio (h) | Dataset information |
| --- | ---: | --- |
| ReazonSpeech v2.0 | 34,806 | [ReazonSpeech](https://huggingface.co/datasets/reazon-research/reazonspeech) |
| YODAS v3 (Japanese) | 6,788 | [ESPnet YODAS v3](https://huggingface.co/blog/espnet/yodasv3) |
| YODAS v2 (Japanese) | 2,678 | [ESPnet YODAS v2 series](https://huggingface.co/datasets/espnet/yodas2) |
| Common Voice 26.0 (Japanese, train split) | 24 | [Common Voice 26.0 release](https://discourse.mozilla.org/t/release-live-mcv-scripted-speech-v26-0-and-spontaneous-speech-v4-0/148687) |

## Evaluation

### Recognition accuracy

The table reports character error rates (CER, %) scored with jacer on the five asr-ja-bench test sets. The 5-set weighted mean uses each test set's total audio duration as its weight. Strict CER checks the written form, flex CER allows spelling variants of the same word, and kana CER compares readings. [asr-ja-bench](https://huggingface.co/datasets/third-intelligence/asr-ja-bench) · [jacer metrics](https://github.com/third-intelligence/jacer#3%E3%81%A4%E3%81%AE%E6%8C%87%E6%A8%99)

| Model | Decoding | 5-set weighted mean (strict / flex / kana) | FLEURS (strict) | JSUT (strict) | JVNV (strict) | TEDxJP-10K (strict) | SpeechBSD (strict) |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Kanaria v1.0 | Greedy | 6.19 / 3.89 / 2.65 | 5.19 | 5.99 | 5.21 | **7.48** | **4.83** |
| Kanaria v1.0 | Beam search (width 4) | 6.14 / **3.85** / **2.58** | 5.02 | 6.02 | 4.72 | 7.52 | 4.94 |
| Haas-ja-v1.0 | Greedy | **6.12** / **3.85** / 2.87 | **3.67** | **5.32** | **4.53** | 8.35 | 5.47 |
| Parakeet TDT-CTC 0.6B ja | Greedy | 7.23 / 3.91 / 2.95 | 5.50 | 6.35 | 9.24 | 8.40 | 4.92 |
| ReazonSpeech k2-v2 (int8) | Greedy | 7.99 / 4.93 / 3.80 | 7.10 | 6.63 | 8.73 | 9.70 | 6.07 |

The CER values for Haas-ja-v1.0 and Parakeet come from Third Intelligence's release benchmarks. [Haas-ja-v1.0 release post](https://third-intelligence.com/ja/posts/haas-ja-v1-release)

### CPU inference speed

We measured CPU inference with the [sherpa-onnx 2.0.3](https://github.com/k2-fsa/sherpa-onnx) Python API on four P-cores of an Intel Core i9-12900K. We ran 100 utterances from each of the five asr-ja-bench sets three times (500 utterances, about 57 minutes in total per run) and report the median RTF. We used greedy decoding and four encoder threads, with one thread each for the decoder and joiner. For Haas-ja-v1.0, we measured an export with INT8 matrix multiplications and FP32 convolutions. RTF is processing time divided by audio duration.

| Model | CPU RTF |
| --- | ---: |
| Kanaria v1.0 (greedy) | 0.016 |
| Kanaria v1.0 (beam search, width 4) | 0.018※ |
| ReazonSpeech k2-v2 | 0.014 |
| Parakeet TDT-CTC 0.6B ja | 0.028 (TDT) |
| Haas-ja-v1.0 | 0.027 |

※ Beam search was measured using the Rust implementation in [Parapper](https://github.com/Parakeet-Inc/Parapper-ASR).

## Release files

The FP32 and INT8 files both provide the RNN-T encoder.

| File | Description |
| --- | --- |
| `onnx/v1_0/encoder.onnx` | FP32 encoder |
| `onnx/v1_0/encoder.q8.onnx` | Dynamic INT8 encoder with fused ConvNeXt pointwise projections |
| `onnx/v1_0/decoder.onnx` | RNN-T predictor (FP32) |
| `onnx/v1_0/joiner.onnx` | RNN-T joiner (FP32) |
| `onnx/v1_0/tokens.txt` | RNN-T token-to-ID mapping |
| `onnx/v1_0/model.json` | Preprocessing, input and output specifications, and file metadata |

The FP32 and q8 encoders share the same decoder, joiner, and vocabulary. The Python example converts the input audio to 16 kHz mono, computes Kaldi filterbank features, and decodes the transcription with RNN-T.

## Run in Python

Transcribe a single utterance (about 0.09 to 60 seconds) on the CPU. The example uses the q8 encoder and greedy decoding by default.

```sh
python -m pip install huggingface_hub
hf download Parakeet-Inc/kanaria onnx/v1_0/encoder.q8.onnx onnx/v1_0/decoder.onnx onnx/v1_0/joiner.onnx onnx/v1_0/tokens.txt onnx/v1_0/model.json --revision v1.0 --local-dir kanaria-v1.0
hf download Parakeet-Inc/kanaria --revision main --local-dir kanaria-v1.0 --include "examples/v1_0/python/*"
cd kanaria-v1.0
python -m pip install -r examples/v1_0/python/requirements.txt
python examples/v1_0/python/recognize.py input.wav
```

To use beam search from Python, run this code from the `kanaria-v1.0` directory.

```python
from examples.v1_0.python.kanaria import Kanaria

asr = Kanaria("onnx/v1_0", search="beam")
print(asr("input.wav"))
```

To use the FP32 encoder, download it with `hf download Parakeet-Inc/kanaria onnx/v1_0/encoder.onnx --revision v1.0 --local-dir .` and pass `--encoder fp32` to the example.

## License

The Kanaria v1.0 model weights, including the ONNX exports, are distributed
under the [Apache License 2.0](./LICENSE). See [NOTICE](./NOTICE) for upstream
attribution and modifications.

Parts of the model were initialized using weights from [ReazonSpeech k2 v2](https://huggingface.co/reazon-research/reazonspeech-k2-v2) and [ModernBERT-Ja-70M](https://huggingface.co/sbintuitions/modernbert-ja-70m).

ReazonSpeech k2 v2 is licensed under Apache-2.0, and ModernBERT-Ja-70M is licensed under [MIT](./LICENSE-MIT-ModernBERT-Ja-70M.txt).
