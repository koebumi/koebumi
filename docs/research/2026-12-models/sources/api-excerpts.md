# API の公式文書からの抜き書き（原文のまま）

取得日: 2026-12-23。必要な箇所だけを抜き書きした。全文は各 URL を見る。

## OpenAI: 停止する（した）モデル

<https://developers.openai.com/api/docs/deprecations>

| Shutdown date | Model | （状態） | Recommended replacement | |
|---|---|---|---|---|
| **Feb 26, 2027** | <a id="2026-08-26-transcription-models"></a>`whisper-1` | Deprecated | `gpt-live-transcribe` or `gpt-transcribe` | Aug 26, 2026 |
| **Feb 26, 2027** | `gpt-4o-transcribe` | Deprecated | `gpt-live-transcribe` or `gpt-transcribe` | Aug 26, 2026 |
| **Feb 26, 2027** | `gpt-4o-mini-transcribe`, `gpt-4o-mini-transcribe-2025-12-15` | Deprecated | `gpt-live-transcribe` or `gpt-transcribe` | Aug 26, 2026 |
| **Dec 11, 2026** | `gpt-5-mini`, `gpt-5-mini-2025-08-07` | `gpt-6.1-terra` | Jun 11, 2026 |
| **Dec 11, 2026** | `gpt-5-nano`, `gpt-5-nano-2025-08-07` | `gpt-6-luna` | Jun 11, 2026 |

## OpenAI: 今のモデル

<https://developers.openai.com/api/docs/models>

If you're not sure where to start, use [GPT-6.3 Astra](/api/docs/models/gpt-6.3-astra), our flagship model for complex reasoning and coding. Choose [GPT-6.2 Sol](/api/docs/models/gpt-6.2-sol) to balance intelligence and cost, or [GPT-6 Luna](/api/docs/models/gpt-6-luna) for cost-sensitive, high-volume workloads.
- [GPT-6 Luna](/api/docs/models/gpt-6-luna.md): Our most efficient model for focused, high-volume tasks.
- [GPT-6 Luna](/api/docs/models/gpt-6-luna.md): Our most efficient model for focused, high-volume tasks.

## OpenAI: gpt-transcribe の prompt / keywords / languages

<https://developers.openai.com/api/docs/guides/speech-to-text>


```bash
curl https://api.openai.com/v1/audio/transcriptions \
  -H "Authorization: Bearer $OPENAI_API_KEY" \
  -H "Content-Type: multipart/form-data" \
  -F model="gpt-transcribe" \
  -F file="@/path/to/file/meeting.wav" \
  -F 'prompt=A customer support call about a premium plan and account AC-42.' \
  -F 'keywords[]=premium plan' \
  -F 'keywords[]=AC-42' \
  -F 'keywords[]=billing' \
  -F 'languages[]=en' \
  -F 'languages[]=fr'
```


- Use `prompt` for unstructured context about the recording.
- Use `keywords` for literal terms you expect to hear.
- Use `languages` for the expected input languages.

Keywords are hints, not required output. Include only relevant terms, and evaluate whether they improve accuracy without causing unspoken terms to appear.

For `gpt-transcribe`, `languages` replaces the singular `language` field. Don't send both fields. Keep each keyword on one line and don't include `<`, `>`, a carriage return, or a line feed. The API rejects the entire request when it encounters one of these characters or when `prompt` exceeds the model's length limit.

### Supported languages

Use `languages` with `gpt-transcribe` when you know which input languages to expect. Supported language-code formats include:

- ISO 639-1 codes, such as `en`, `es`, and `fr`.
- Selected ISO 639-3 codes, such as `eng`, `spa`, `yue`, and `cmn`.
- Regional `zh` locale codes, such as `zh-cn`, `zh-tw`, and `zh-hk`.

The API rejects unsupported or incorrectly formatted language codes. The response also identifies any languages that the model can reliably detect.

For `whisper-1`, consult the [Whisper language list](https://github.com/openai/whisper#available-models-and-languages). Whisper supports 98 languages, but accuracy varies by language. Existing models that accept one language hint use `language` instead of `languages`.

## Speaker diarization

## ElevenLabs: speech-to-text の引数

<https://elevenlabs.io/docs/api-reference/speech-to-text/convert>

- `model_id` (string, required) — The ID of the model to use for transcription.
- `file` (file, optional) — The file to transcribe (100ms minimum audio length). All major audio and video formats are supported. Exactly one of the file or cloud_storage_url parameters must be provided. The file size must be less than 5.0GB.
- `language_code` (string, optional) — An ISO-639-1 or ISO-639-3 language_code corresponding to the language of the audio file. Can sometimes improve transcription performance if known beforehand. Defaults to null, in this case the language is predicted automatically.
- `secondary_language_codes` (list of string, optional) — Additional ISO-639-1 or ISO-639-3 language codes that may be present in the audio, alongside language_code. Improves transcription accuracy for multilingual audio. Supported by scribe_v3.
- `numbers_format` (enum, optional) — How numbers are formatted in the transcript: 'digits' (e.g. '42') or 'words' (e.g. 'forty-two'). Supported by scribe_v3.
- `tag_audio_events` (boolean, optional) — Whether to tag audio events like (laughter), (footsteps), etc. in the transcription.
- `timestamps_granularity` (enum, optional) — The granularity of the timestamps in the transcription. 'word' provides word-level timestamps and 'character' provides character-level timestamps per word.
- `diarize` (boolean, optional) — Whether to annotate which speaker is currently talking in the uploaded file.
- `no_verbatim` (boolean, optional) — If true, the transcription will not have any filler words, false starts and non-speech sounds. Supported by scribe_v2, scribe_v2_medical and scribe_v3.
- `keyterms` (list of string, optional) — A list of keyterms to bias the transcription towards. The keyterms are words or phrases you want the model to recognise more accurately. The number of keyterms cannot exceed 1000. The length of each keyterm must be at most 50 characters. Keyterms can contain at most 5 words (after normalisation). For example \["hello", "world", "technical term"]. The following characters are not supported: `<`, `>`, `{`, `}`, `[`, `]`, `\`. Usage of this parameter will incur an additional 20% surcharge on the base transcription cost. When more than 100 keyterms are provided, a minimum billable duration of 20 seconds applies per request.
- `language_code` (string, required) — The detected language code (e.g. 'eng' for English).

## Gemini: OpenAI 互換の口

<https://ai.google.dev/gemini-api/docs/openai>（例は `model="gemini-helium"`）

> Setting `reasoning_effort` to `"minimal"` is supported on `gemini-helium` (for near-off thinking) and returns a `400 INVALID_ARGUMENT` error on other Gemini 4 models (`gemini-4-carbon`, `gemini-4-neon`, and `gemini-4-hydrogen`). If no `reasoning_effort` is specified, Gemini uses the model's default level or budget.

<https://ai.google.dev/gemini-api/docs/models>

> `gemini-2.5-flash` is deprecated and no longer available to select in Google AI Studio. API requests to `gemini-2.5-flash` automatically route to its replacement, `gemini-3.5-flash-lite`. Update your model string to `gemini-3.5-flash-lite` and review the Gemini 3.5 Flash-Lite migration guide.
