# Kanaria

This page describes speech.cpp's port of Parakeet Inc.'s Kanaria, a small recognizer of Japanese speech whose encoder
is derived from [Zipformer](https://arxiv.org/abs/2310.11230) with a ModernBERT branch, and whose transducer decodes
greedily or by beam search.

| Name | Upstream | Languages | File |
|---|---|---|---|
| `kanaria-v1.0` | [Parakeet-Inc/kanaria](https://huggingface.co/Parakeet-Inc/kanaria) | ja, with punctuation | `Kanaria-262M-v1.0-Q8_0.gguf`, 0.28 GB |

```sh
speech asr kanaria-v1.0 utterance.wav                         # the text on stdout
speech asr kanaria-v1.0 --decoding beam utterance.wav         # by beam search
speech asr kanaria-v1.0 --timestamps meeting.wav              # with times, a long recording in chunks
speech worker kanaria-v1.0                                    # a recognition worker
speech serve kanaria-v1.0                                     # POST /v1/audio/transcriptions
```

## What it does

- The model hears the audio as Parakeet's app Parapper gives it to the model, with 320 ms of silence on either side and
  its first and last 10 ms faded in and out. The model card's Python example leaves this out.
- It writes the text of the model card's example on that audio, which decodes greedily, one token at most on each frame
  of 40 ms. With `decoding` set to `beam`, it writes the text of the beam search of width 4 that Parapper runs in its
  Accurate mode, which takes longer.
- On a GPU, the encoder runs on the GPU and the decoding where `decode_on_cpu` says. The first request that decodes on
  the CPU copies the weights the decoding reads into the CPU's memory and keeps them. The CPU then computes with
  `--threads`.

Not supported: Parapper's hotwords, and the card's INT8 encoder, in place of which speech.cpp has its own weight types.

## Long audio

Audio of up to 30 s is recognized whole. Longer audio is cut into chunks of at most 30 s, each ending at the quietest
0.1 s of its last 5 s, each heard with the silence around it, and the texts of the chunks are joined. A word said across a cut can be written twice or not at
all. `--vad silero-vad` or the server's `chunking_strategy` recognizes a recording by the regions where someone speaks
instead.

## Options

| Option | Default | Notes |
|---|---|---|
| `language` | `auto` | `ja` or `auto`. The model is not told it; it is only checked |
| `timestamps` | false | add the tokens and segments with their times in seconds. A token spans the frame it was emitted on, within the audio; a segment ends at a full stop, a question mark or an exclamation mark |
| `decoding` | `greedy` | `greedy` or `beam` |
| `decode_on_cpu` | true for Q8_0 and K-quant files, false for F16 and F32 | for a model on a GPU, decode on the CPU (true) or on the GPU (false). A model on the CPU decodes there either way |

## Accuracy

Every stage is checked against the model card's example run by ONNX Runtime on the FP32 ONNX models, on the audio with
Parapper's silence around it, and the beam search against Parapper's own over the same decoder and joiner, on four
Japanese recordings of FLEURS' test split, of 6 to 45 s:

| Check | Result |
|---|---|
| the silence and fades | Parapper's samples on all four |
| greedy decoding, on the CPU and on Metal in F32 and F16 on an Apple M5 | the example's tokens, frames and text on all four |
| `decoding` `beam`, the same | Parapper's tokens and text on all four, and its frames in F32; in F16 one token falls one frame (40 ms) from Parapper's in two |

Japanese recognition is measured on [asr-ja-bench](https://huggingface.co/datasets/third-intelligence/asr-ja-bench)
v1.1: the 18,318 utterances (23.4 hours) of five public test sets (JSUT, JVNV, TEDxJP-10K, FLEURS and SpeechBSD), each
heard whole and scored with jacer 1.2.0 as Haas-ja-v1.0's card scores it, each set's CER weighted by its hours.

The CER on asr-ja-bench of the file the name fetches and of the model card's example on ONNX Runtime 1.24.4 on the
CPU, measured the same way, with the CER that accepts other spellings of the same words in parentheses. The example's
INT8 encoder with Parapper's silence is the setup Parakeet runs:

| Model | CER on asr-ja-bench |
|---|---|
| `kanaria-v1.0`, beam search | 6.21% (3.89%) |
| `kanaria-v1.0`, greedy | 6.28% (4.03%) |
| the example, the INT8 encoder, with the silence | 6.21% (3.94%) |
| the example, FP32 models, with the silence | 6.19% (3.93%) |
| the example, the INT8 encoder, without the silence | 6.40% (4.11%) |
| the example, FP32 models, without the silence | 6.37% (4.10%) |

## Weight types

The model comes in five types; `NAME:TYPE` fetches one (`speech asr kanaria-v1.0:q4_k`). In the Q6_K, Q5_K and Q4_K
files the decoder and the joiner stay Q8_0.

The CER is on asr-ja-bench as in [Accuracy](#accuracy), with greedy decoding and with beam search, each with the CER
that accepts other spellings after the slash; the memory is the process's peak on the M5, whose GPU shares it, the VRAM
the video memory in use on the RTX 2080, and the RTFx the seconds of audio over the seconds they took with greedy
decoding, so that larger is faster:

| Model | Type | File | CER, greedy | CER, beam search | Memory, M5 | VRAM, RTX 2080 | RTFx, M5 / RTX 2080 |
|---|---|---|---|---|---|---|---|
| `kanaria-v1.0` | F16 | 0.53 GB | 6.19% / 3.93% | 6.19% / 3.87% | 0.64 GiB | 0.60 GiB | 125 / 77 |
| `kanaria-v1.0` | Q8_0 | 0.28 GB | 6.28% / 4.03% | 6.21% / 3.89% | 0.41 GiB | 0.37 GiB | 156 / 81 |
| `kanaria-v1.0` | Q6_K | 0.23 GB | 6.24% / 4.00% | 6.20% / 3.88% | 0.35 GiB | 0.32 GiB | 150 / 83 |
| `kanaria-v1.0` | Q5_K | 0.20 GB | 6.32% / 4.07% | 6.22% / 3.92% | 0.33 GiB | 0.29 GiB | 150 / 82 |
| `kanaria-v1.0` | Q4_K | 0.17 GB | 6.55% / 4.29% | 6.35% / 4.08% | 0.30 GiB | 0.26 GiB | 139 / 92 |

## Speed

speech-bench, on the 650 utterances of FLEURS' Japanese test split, one at a time, with the file the name fetches, and
the model card's example on ONNX Runtime 1.24.4 on the M5's CPU, on the audio with Parapper's silence:

| Model | Device | p50 latency | p90 latency | RTFx |
|---|---|---|---|---|
| `kanaria-v1.0`, greedy | Apple M5 | 0.058 s | 0.083 s | 156 |
| `kanaria-v1.0`, greedy | RTX 2080 | 0.098 s | 0.148 s | 81 |
| `kanaria-v1.0`, beam search | Apple M5 | 0.093 s | 0.128 s | 97 |
| `kanaria-v1.0`, beam search | RTX 2080 | 0.153 s | 0.224 s | 56 |
| the example, FP32 models | Apple M5 | 0.174 s | 0.266 s | 50 |
| the example, the INT8 encoder | Apple M5 | 0.152 s | 0.229 s | 58 |
