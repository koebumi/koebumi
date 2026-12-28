# Koebumi

[日本語](README.md) | English | [简体中文](README.zh-CN.md)

See it in action on the [website](https://koebumi.github.io) (in Japanese).

https://github.com/user-attachments/assets/0e4b7786-0596-448b-9914-9a02559e7bd7

Koebumi is a voice input app for macOS. Press the Fn key in any app and speak, and Koebumi types clean text at your cursor, with fillers and self-corrections removed. It focuses on two things: polished written Japanese, and controlling Claude Code and Codex by voice. It is free and open source.

For Japanese, punctuation and spelling follow fixed rules (〜して下さい → 〜してください, 三時 → 3時). Casual speech can be turned into business keigo, and people's names follow the spelling shown on your screen.

You can also enter slash commands and skills by voice in Claude Code, Codex and other terminal agents, including Gemini CLI, OpenCode, Cursor CLI and GitHub Copilot CLI. Say "slash compact" to type /compact. File names you say are corrected to the actual names in the working folder.

https://github.com/user-attachments/assets/a5920796-f5ec-4649-aba0-fd8be5227bf1

No API key is required. Without one, Koebumi uses Apple's on-device models and speech models that run on your Mac, so processing happens on your Mac. History, audio and your dictionary are stored only on your Mac.

You can also use the AI you already have: API keys for Claude or OpenAI-compatible services, or your Claude or ChatGPT subscription through Claude Code or Codex.

## Install

Requires an Apple silicon Mac with macOS 26 or later.

1. Download `Koebumi-<version>.zip` from [Releases](https://github.com/koebumi/koebumi/releases/latest) and open it
2. Move Koebumi.app to the Applications folder and open it
3. If macOS says the app was not opened, click Done. Then open System Settings > Privacy & Security, scroll down, and click "Open Anyway" for Koebumi
4. Follow the setup screen: allow microphone and Accessibility access, and change what the Fn (globe) key does. You can also download a speech model that fits the languages you speak

Step 3 is needed only the first time, because the app is not notarized by Apple yet. Koebumi tells you when a new version is available. To polish text with Apple's on-device model, turn on Apple Intelligence.

## Usage

| Action | Default shortcut | What it does |
|---|---|---|
| Dictation | `Fn` | Tap to start hands-free and tap again to finish. Or hold while you speak and release to finish (push-to-talk) |
| Translate | `Fn + Left ⇧` | Types what you said in the target language. Switch the target on the voice bar |
| Ask anything | `Fn + Space` | Select text and say something like "make it more polite" to rewrite it. Questions are answered in a card, and requests like "cat videos on YouTube" open the page. Use the same shortcut while the card is open to ask a follow-up |
| Paste last result | `Left ⌥ + Left ⌘ + V` | Types the previous result at the cursor again, when you release all keys |
| Revert AI cleanup | `Left ⌥ + Left ⌘ + Z` | Replaces the text you just dictated with the version before AI cleanup. Press again to restore the AI version |
| Draw on screen | `Fn + P` | While dictating, takes out or puts away a pen. What you circle is pasted as an image after your words |
| Cancel | `Esc` | Stops recording or processing, and closes the answer card. While the pen is out, erases the lines or puts the pen away |

While holding Fn, add Shift or Space to switch to Translate or Ask without stopping the recording. You can change shortcuts in Settings and assign several shortcuts to one action.

If you speak in Finder (the desktop) with no text field focused, the result is copied to the clipboard instead of being pasted.

## Features

| Feature | What it does |
|---|---|
| Cleanup | Removes fillers, repetitions and self-corrections. Lists become bullet points, and saying "new line" starts a new line |
| Japanese style | Choose the punctuation style and whether to put spaces around English words. Helper verbs are written in hiragana (〜して下さい → 〜してください) |
| Tone per app | Sorts apps into six kinds and lets you pick a tone for each kind, such as business keigo. Apps in the Chat kind get no punctuation by default |
| Email | Matches the Japanese opening greeting and the recipient's honorific (さん → 様) to the email you are replying to. Emails you ask for with Ask follow the Japanese email format: addressee, greeting and closing |
| Snippets | Say a trigger such as "signature" on its own, and the saved text is typed as is. The addressee and greeting can follow the email you are replying to |
| Claude Code and Codex | Types slash commands and fixes file names. In T3 Code, it also calls skills and fixes file names in threads of other agents, such as Cursor |
| Dictionary | Add words and how speech recognition tends to hear them. Words you fix within a minute after dictating are added automatically. You can also ask Claude Code to add a repository's terms in one go |
| Style learning | Every six dictations, learns your formality and phrasing habits. What you said is never stored |
| Translate and Ask | Types a translation of what you said. Also rewrites selected text and answers questions |
| File transcription | Transcribes audio and video files, and saves the result as text or subtitles (SRT) |
| Meeting notes | Records and transcribes a meeting as it happens. When it ends, the AI you chose writes up the key points, decisions and action items. Online meetings keep your words and the other side's apart. Koebumi also notices when a meeting starts and ends |
| Answers during meetings | When the other side asks a question in an online meeting, looks for the answer in your documents and the conversation, and shows it on screen. Needs an OpenAI API key and is off by default |
| History and stats | Search and reprocess your history, and play or download recordings. Also tracks words spoken and time saved |
| Voice bar | Shows what you are saying and the elapsed time while you record. Point at it to get cancel and confirm buttons |
| ⌘K search | Finds screens, settings, actions, history and dictionary words in one window |

The detailed documentation is in [docs/features.md](docs/features.md) (Japanese).

## AI engines

Choose them in Settings > AI engines. Without an API key, Koebumi works with Apple's on-device models.

| Used for | Options |
|---|---|
| Speech recognition | Apple (default), models that run on your Mac (nine, including the Japanese-only Haas and Kanaria, and the multilingual Qwen3-ASR and Whisper), OpenAI, ElevenLabs, Groq, OpenAI-compatible servers |
| Cleanup, translation, Ask | Apple (default), Claude, Claude subscription (through Claude Code), ChatGPT subscription (through Codex), OpenAI-compatible services (OpenAI, Groq, OpenRouter, Gemini, Ollama and more) |

## Privacy

- History, recordings, your dictionary and learned style are stored only on your Mac. API keys are stored in the Keychain
- If you choose a cloud engine or a subscription engine, the recording or the transcript is sent to the service you chose. A follow-up question in Ask also sends the earlier questions and answers, but only to the service that gave those answers. If reprocessing would send them to another service, Koebumi asks first
- Meeting recordings are deleted once they are transcribed (you can keep them in Settings > Meeting settings). To write the minutes, Koebumi sends the transcript (including what others said), your notes and your dictionary words to the AI you chose for minutes. Nothing is sent until you choose one
- If you turn on answers during meetings, what the other side says, the recent conversation and the text of your documents are sent to OpenAI. Audio is not sent
- Screen context (the text around your cursor and names or terms shown on screen) is used only when cleanup runs on your Mac by default. Koebumi does not store what it reads
- The screen is captured only when you draw a line with the pen. Images are only pasted into the app you are typing in. Koebumi never sends them to an AI or saves them to History or a file. If an image can't be pasted, it is left in the clipboard
- Koebumi checks GitHub for a new version once a day. You can turn this off in Settings > General

## Limitations

- Apple's on-device model is small, so complex self-corrections, translation and rewriting with Ask are weaker than with Claude and similar models. Cleaning up a long dictation (over 1,000 characters) takes about 10 to 20 seconds
- Subscription engines share the usage limits of Claude Code and Codex. Koebumi never touches your login tokens; it only launches the Claude Code or Codex installed on this Mac. It does not use the mechanisms the companies provide for third-party apps (such as OpenAI's Sign in with ChatGPT), so changes to Anthropic's or OpenAI's terms or policies may stop it from working or lead to extra charges
- File transcripts are not added to History and are lost when you quit Koebumi unless you save them. Subtitle times are estimates and can be off by a few seconds where music is playing
- Tell everyone and get their consent before you record a meeting. Transcripts do not show participants' names, and in-person meetings do not separate speakers. If you listen through speakers, the other side's voice can get mixed into yours. Others may see the meeting window when you share your screen
- The interface is available in Japanese and English only
- Screen context works only in apps that expose their text through the Accessibility API

More limitations are listed in [docs/features.md](docs/features.md#制限事項) (Japanese).

## Development

Build instructions and developer commands are in [docs/development.md](docs/development.md) (Japanese). Please report bugs and requests in [Issues](https://github.com/koebumi/koebumi/issues).

## License

MIT ([LICENSE](LICENSE)). The licenses of the packages Koebumi uses are included in the app at `Contents/Resources/ThirdPartyLicenses.txt`.
