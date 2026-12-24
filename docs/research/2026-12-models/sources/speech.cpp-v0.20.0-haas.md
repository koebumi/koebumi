# Haas

This page describes speech.cpp's port of Third Intelligence's Haas, an NVIDIA NeMo
[FastConformer](https://arxiv.org/abs/2305.05084) recognizer that writes the text of Japanese speech with punctuation
and takes a custom vocabulary, and of DeNA's fine-tune of it for the replies of a voice dialogue.

| Name | Upstream | Languages | File |
|---|---|---|---|
| `haas-ja-v1.0` | [third-intelligence/Haas-ja-v1.0](https://huggingface.co/third-intelligence/Haas-ja-v1.0) | ja, with punctuation | `Haas-616M-ja-v1.0-Q8_0.gguf`, 0.66 GB |
| `haas-ja-v1.0-dialogue` | [dena-ai/Haas-ja-v1.0-dialogue](https://huggingface.co/dena-ai/Haas-ja-v1.0-dialogue) | ja, with punctuation | `Haas-616M-ja-dialogue-v1.0-Q8_0.gguf`, 0.66 GB |
| `haas-ja-v1.5` | [third-intelligence/Haas-ja-v1.5](https://huggingface.co/third-intelligence/Haas-ja-v1.5) | ja, with punctuation | `Haas-629M-ja-v1.5-Q8_0.gguf`, 0.68 GB |

```sh
speech asr haas-ja-v1.0 utterance.wav                              # the text on stdout
speech asr haas-ja-v1.0 --timestamps utterance.wav                 # Japanese with punctuation, with times
speech asr haas-ja-v1.0 --keywords $'Haas=ハース\nAIモデル' talk.wav    # with a custom vocabulary of two keywords
speech asr haas-ja-v1.5 --chunk-size-ms 160 talk.wav                # the text a live stream of 160 ms chunks ends with
speech asr haas-ja-v1.0-dialogue --vad silero-vad reply.wav        # a reply in a voice dialogue
speech worker haas-ja-v1.0                                         # a recognition worker
speech serve haas-ja-v1.0                                          # POST /v1/audio/transcriptions
```

## What it does

- Each model writes the text NeMo's `transcribe()` writes by default, with greedy decoding. Haas writes a rare
  character that its vocabulary lacks from its UTF-8 bytes, as its tokenizer does.
- A request is recognized whole, however long, unless it streams ([Streaming](#streaming)). The models attend over the
  whole request, so their time and memory grow with the square of its length.
- A long stretch that holds several sentences loses whole sentences, as in NeMo itself. Recognize a long recording by
  the regions where someone speaks, with `--vad silero-vad` or the server's `chunking_strategy`.
- `haas-ja-v1.0-dialogue` is DeNA's fine-tune for the replies of a voice dialogue. It writes backchannels, short replies
  and numbers more accurately, and writes nothing for audio that holds only noise. DeNA measured it behind Silero VAD,
  which `--vad silero-vad` and the server's `server_vad` run.
- On a GPU, the encoder runs on the GPU and the decoding where `decode_on_cpu` says. The first request that decodes on
  the CPU copies the weights the decoding reads into the CPU's memory and keeps them. The CPU then computes with
  `--threads`. Its arithmetic differs from the GPU's, so a long recording can come out a word different where two words
  score almost the same.

Not supported: `transcribe_longform()` of Haas's Python package; recognize a long recording by its regions instead.

## Transcript modes

Haas-ja-v1.5 writes in one of two styles, which `transcript_mode` chooses, as Haas-ASR's `mode` does:

- `verbatim`, the default, writes what was said, fillers (えーと, あの) and restarts included.
- `intended` writes what the speaker meant, without them. It rewrites what was said, so keep `verbatim` where every
  word counts.

```sh
speech asr haas-ja-v1.5 --transcript-mode intended meeting.wav
```

Haas-ja-v1.0 and its dialogue fine-tune have no modes and refuse the option.

## Focus mode

Haas-ja-v1.5 can follow one speaker in noise and under other talkers. Make a voice of that speaker from a recording of
them alone, 0.5 to 60 s, and name it with `voice`:

```sh
speech voice haas-ja-v1.5 alice.wav alice.gguf                                # alice's voiceprint, made once
speech asr haas-ja-v1.5 --add-voice alice=alice.gguf --voice alice meeting.wav   # the text alice speaks
speech serve haas-ja-v1.5 --add-voice alice=alice.gguf                          # then the form field voice=alice
```

- The voice file holds the voiceprint the model's speaker network makes of the recording: 192 numbers, which work with
  every weight type of Haas-ja-v1.5. Several recordings of the speaker (`speech voice haas-ja-v1.5 a.wav b.wav
  alice.gguf`) make one voiceprint of them all. The recordings are taken as recorded, without a loudness.
- `--add-voice` also takes the WAVE file itself, which the model turns into a voiceprint as it loads.
- A request without `voice` follows no speaker.
- Focus keeps the text to the speaker's speech more often; it does not guarantee that other voices are left out.
- The worker's `transcribe` takes `voice` and `add_voice` adds one ([worker.md](../worker.md)); over HTTP the
  transcription form takes the field `voice` ([server.md](../server.md)).

Haas-ja-v1.0 and its dialogue fine-tune have no focus mode and refuse voices.

## Streaming

Haas-ja-v1.5 was trained to stream as well as to recognize whole audio. A request that sets `chunk_size_ms` streams its
audio as Haas-ASR's `transcribe_streaming()` does, and gives the text a live stream of the same audio ends with:

- The audio goes in chunks of `chunk_size_ms`, 80 or 160 ms. Each chunk is decoded once `right_context_ms` of audio
  after it has arrived, 640 ms by default, so a word is written `chunk_size_ms` plus `right_context_ms` after it is
  spoken, and the time the step takes.
- Each step hears the chunk, its right context and up to 5.6 s of audio before it, so a stream computes the same audio
  many times and takes longer than recognizing it whole.
- Each token is final once written: the text of a stream only grows.
- A shorter right context writes sooner and less accurately. `right_context_ms` takes multiples of 80 ms from 0 to
  1040 ms.
- `transcript_mode`, `voice` and `timestamps` apply as to whole audio, and so do `keywords`
  ([A custom vocabulary](#a-custom-vocabulary)).
- A program can give the audio a piece at a time through the C API ([c-api.md](../c-api.md#transcriptions)), as
  Haas-ASR's `StreamSession` takes it, in chunks of 160 ms unless it sets `chunk_size_ms`. Each chunk's words are
  written once its right context has arrived; once the audio ends, the text is the one a request of the whole audio
  with the same chunk gives.
- Live transcription (`speech asr --live`, `speech asr -` and `/v1/realtime`) with `--chunk-size-ms` streams each
  utterance so, shows its words as they are written, and gives the stream's text as the final text
  ([cli.md](../cli.md#transcribing-as-someone-speaks), [server.md](../server.md#realtime-transcription)). Without
  `--chunk-size-ms`, live transcription recognizes each utterance again as it grows, as it does with Haas-ja-v1.0, and
  its text comes sooner on an Apple M5 than a stream's in chunks of 160 ms.

```sh
speech asr haas-ja-v1.5 --chunk-size-ms 80 --right-context-ms 240 talk.wav   # words 320 ms after they are spoken
```

Haas-ja-v1.0 and its dialogue fine-tune were not trained to stream and refuse both options.

## A custom vocabulary

Both Haas models take the custom vocabulary of Haas's Python package, Haas-ASR. You list names and terms the model
rarely heard in training in `keywords`, and it then recognizes them more often and writes them as given:

- The decoding boosts each keyword's readings and written form. The text then writes each keyword it holds in its
  written form, full-width or not, and in any case or spacing. A reading in hiragana is found in hiragana or katakana,
  and one in katakana in katakana alone, so that `ニモ` is not found in `にも`. A keyword in Latin letters or katakana is
  not found inside a longer word of its script: `ラフ` is not found in `グラフ`. The result is Haas-ASR's text for the
  same words.
- Boosting can also change text where no listed word was said. As in Haas-ASR, audio without speech is not boosted, and
  `keywords_guard` keeps a change only where it holds a whole keyword and replaces about as much speech as the keyword
  says. The more keywords a request lists, the less each is boosted by default. List only the keywords you need: each
  adds a small chance that a word is written where it was not said.
- A recognition with keywords gives its text alone, without times.
- A stream with keywords, a request with `chunk_size_ms` or audio given a piece at a time, writes the text Haas-ASR's
  stream writes. The end of its text waits while the decodings with and without the keywords disagree, or while a
  keyword may be starting, so it can lag behind the stream without keywords by a word or more, and catches up once the
  two agree again or the audio ends.
- Over HTTP, OpenAI's `keywords` array carries one keyword with its readings in each string
  ([server.md](../server.md)).

Files of Haas from before speech.cpp 0.9.4 hold no vocabulary; fetch the file again (`speech pull haas-ja-v1.0`) to
use one.

## Options

| Option | Default | Notes |
|---|---|---|
| `language` | `auto` | `ja` or `auto`. The model is not told it; it is only checked |
| `timestamps` | false | add the tokens and segments with their times in seconds. A segment ends at a full stop, a question mark or an exclamation mark. Refused with `keywords` |
| `decode_on_cpu` | true for Q8_0 and K-quant files, false for F16 and F32 | for a model on a GPU, decode on the CPU (true) or on the GPU (false). A model on the CPU decodes there either way |
| `transcript_mode` | `verbatim` | Haas-ja-v1.5 only: `verbatim` or `intended` ([Transcript modes](#transcript-modes)) |
| `voice` | none | Haas-ja-v1.5 only: a voice added with `--add-voice`, whose speaker the model follows ([Focus mode](#focus-mode)) |
| `chunk_size_ms` | none | Haas-ja-v1.5 only: stream the audio in chunks of 80 or 160 ms rather than recognize it whole ([Streaming](#streaming)) |
| `right_context_ms` | 640 | Haas-ja-v1.5 only, with `chunk_size_ms`: the audio after each chunk that the stream waits for, a multiple of 80 ms from 0 to 1040 |
| `keywords` | `""` | the custom vocabulary, one keyword a line: its written form, then `=` and the readings Haas would write for it, usually in kana, separated by commas (`Haas=ハース,ハウス`). `＝`, `、` and `，` work as `=` and `,`. A keyword Haas already writes as listed needs no readings (`AIモデル`) |
| `keywords_alpha` | 2 for up to 20 keywords, falling to 1.25 at 500 | how strongly the keywords are boosted. Larger fixes more missed words and writes more words where they were not said |
| `keywords_guard` | true | also decode without the keywords, and keep a change the keywords made only where it holds a whole keyword |

## Accuracy

Every stage is checked against NeMo's tensors on utterances of FLEURS' test split, on an Apple M5:

| Check | Result |
|---|---|
| `haas-ja-v1.0`, 5 ja_jp utterances, 6 to 26 s, two of them with characters it writes from their bytes, on the CPU in F32 and F16 and on Metal | NeMo's text on all five |
| `haas-ja-v1.0-dialogue`, 11 ja_jp utterances, 6 to 26 s, on the CPU in F32 and on Metal | NeMo's text on all eleven |
| `haas-ja-v1.5`, 11 ja_jp utterances, 6 to 26 s, and 2 synthesized utterances with fillers, on the CPU in F32 and on Metal | NeMo's text on all thirteen in `verbatim`, and on two of FLEURS and the two with fillers in `intended` |
| `haas-ja-v1.5`'s speaker network, 6 enrollments of 0.5 to 60 s cut from ja_jp utterances, on the CPU in F32 and on Metal | Haas-ASR's voiceprint, at a cosine of 0.9999996 or more |
| `haas-ja-v1.5` in focus mode, a ja_jp utterance and its mixture with another speaker's at 0 dB, following either speaker, on the CPU in F32 and on Metal | Haas-ASR's text in all three |
| `haas-ja-v1.5` streamed, the same 13 with chunks of 160 ms and a right context of 640 ms, four of them at 80 and 0 ms, two at 160 and 240 ms, two in `intended` and the mixture following one speaker, on the CPU in F32 and on Metal | the text of Haas-ASR's stream on all 22, its tokens on the same frames |
| `haas-ja-v1.0` with keywords, 11 ja_jp utterances, 6 to 26 s, each with 5 vocabularies of names and terms, on the CPU in F32 and on Metal | Haas-ASR's text on all 55 |
| `haas-ja-v1.5` streamed with keywords, the same 13 at 160 and 640 ms and four of them at 80 and 0 ms, each with 6 vocabularies of names, terms and the fillers' words, on the CPU in F32 and on Metal | Haas-ASR's text, and its text after every step, on all 102 on the CPU; on Metal on 101, and on one with a strong `keywords_alpha` one character more, where two durations score almost the same |

The times of tokens and segments are NeMo's exactly with F32 weights, and with F16 weights decoding on Metal. Decoding
on the CPU with F16 weights, a token can fall one frame (80 ms) from NeMo's where two frames score almost the same.

Japanese recognition is measured on [asr-ja-bench](https://huggingface.co/datasets/third-intelligence/asr-ja-bench)
v1.1: the 18,318 utterances (23.4 hours) of five public test sets (JSUT, JVNV, TEDxJP-10K, FLEURS and SpeechBSD), each
heard whole and scored with jacer 1.2.0 as Haas-ja-v1.0's card scores it, each set's CER weighted by its hours. Measured
on the M5 as well, the files of Haas-ja-v1.0 and its fine-tune give the same CER within 0.01 points. Each set's CER of
`haas-ja-v1.5` is within 0.05 points of the one Haas-ja-v1.5's card gives.

The CER on asr-ja-bench of the file each name fetches, with the CER that accepts other spellings of the same words in
parentheses:

| Model | CER on asr-ja-bench |
|---|---|
| `haas-ja-v1.0` | 6.13% (3.85%) |
| `haas-ja-v1.0-dialogue` | 6.71% (4.54%) |
| `haas-ja-v1.5` | 5.19% (3.10%) |
| `haas-ja-v1.5`, `intended` | 5.59% (3.50%) |
| `haas-ja-v1.5`, streamed in 160 ms chunks with 640 ms of right context | 5.58% (3.47%) |

`intended` leaves out the fillers that asr-ja-bench's references write, so its CER counts them as missed.

DeNA's model card measures what the dialogue fine-tune was made for: backchannels, conversational sentences and noise.

## Weight types

Each model comes in five types; `NAME:TYPE` fetches one (`speech asr haas-ja-v1.0:q4_k`). In the Q6_K, Q5_K and Q4_K
files the prediction network and the joint stay Q8_0.

The CER is on asr-ja-bench as in [Accuracy](#accuracy), with the CER that accepts other spellings after the slash; the
memory is the process's peak on the M5, whose GPU shares it, the VRAM the video memory in use on the RTX 2080, and the
RTFx the seconds of audio over the seconds they took, so that larger is faster:

| Model | Type | File | CER | Memory, M5 | VRAM, RTX 2080 | RTFx, M5 / RTX 2080 |
|---|---|---|---|---|---|---|
| `haas-ja-v1.0` | F16 | 1.23 GB | 6.12% / 3.85% | 1.29 GiB | 1.32 GiB | 169 / 98 |
| `haas-ja-v1.0` | Q8_0 | 0.66 GB | 6.13% / 3.85% | 0.74 GiB | 0.78 GiB | 205 / 98 |
| `haas-ja-v1.0` | Q6_K | 0.51 GB | 6.12% / 3.85% | 0.61 GiB | 0.65 GiB | 192 / 99 |
| `haas-ja-v1.0` | Q5_K | 0.43 GB | 6.12% / 3.86% | 0.53 GiB | 0.58 GiB | 190 / 96 |
| `haas-ja-v1.0` | Q4_K | 0.35 GB | 6.16% / 3.90% | 0.46 GiB | 0.50 GiB | 205 / 90 |
| `haas-ja-v1.0-dialogue` | F16 | 1.23 GB | 6.70% / 4.53% | 1.29 GiB | - | - |
| `haas-ja-v1.0-dialogue` | Q8_0 | 0.66 GB | 6.71% / 4.54% | 0.74 GiB | - | - |
| `haas-ja-v1.0-dialogue` | Q6_K | 0.51 GB | 6.71% / 4.53% | 0.61 GiB | - | - |
| `haas-ja-v1.0-dialogue` | Q5_K | 0.43 GB | 6.71% / 4.55% | 0.54 GiB | - | - |
| `haas-ja-v1.0-dialogue` | Q4_K | 0.35 GB | 6.69% / 4.50% | 0.47 GiB | - | - |
| `haas-ja-v1.5` | F16 | 1.26 GB | 5.19% / 3.10% | 1.32 GiB | 1.35 GiB | 164 / 85 |
| `haas-ja-v1.5` | Q8_0 | 0.68 GB | 5.19% / 3.10% | 0.79 GiB | 0.81 GiB | 199 / 98 |
| `haas-ja-v1.5` | Q6_K | 0.54 GB | 5.18% / 3.09% | 0.64 GiB | 0.68 GiB | 185 / 104 |
| `haas-ja-v1.5` | Q5_K | 0.46 GB | 5.18% / 3.10% | 0.57 GiB | 0.60 GiB | 172 / 103 |
| `haas-ja-v1.5` | Q4_K | 0.38 GB | 5.22% / 3.14% | 0.50 GiB | 0.52 GiB | 196 / 103 |

The dialogue model runs at the speed of the model it was fine-tuned from.

## Speed

speech-bench, on the 650 utterances of FLEURS' Japanese test split, one at a time, with the file the name fetches:

| Model | Device | p50 latency | p90 latency | RTFx |
|---|---|---|---|---|
| `haas-ja-v1.0` | Apple M5 | 0.042 s | 0.063 s | 205 |
| `haas-ja-v1.0` | RTX 2080 | 0.097 s | 0.130 s | 98 |
| `haas-ja-v1.5` | Apple M5 | 0.040 s | 0.075 s | 199 |
| `haas-ja-v1.5` | RTX 2080 | 0.097 s | 0.126 s | 98 |
| `haas-ja-v1.5`, streamed in 160 ms chunks with 640 ms of right context | Apple M5 | 1.09 s | 1.93 s | 8.0 |
