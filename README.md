<img src="packaging/HeyType.png" width="112" alt="HeyType">

# HeyType

**English** · [简体中文](README.zh-CN.md)

HeyType is a menu bar app for Apple silicon Macs. Put the cursor in a text field, tap **Fn**, speak, then tap **Fn** again. HeyType turns your recording into text and tries to insert it at the original cursor. You can also translate speech, rewrite a selection, or ask a question without leaving the app you’re working in.

HeyType works out of the box without an account by connecting directly to Google Gemini, OpenAI, or Qwen using your own API key. Optionally, invited users can sign in with an email verification code to use **HeyType Cloud** models and sync their personal dictionary and text history across Mac and iOS devices. Speech processing requires an internet connection.

[Build and launch](#build-and-launch) · [First dictation](#first-dictation) · [Shortcuts](#shortcuts) · [Models](#models) · [Privacy and storage](#privacy-and-storage) · [Development](#development)

## Build and launch

You’ll need macOS 14 or later, an Apple silicon Mac, and Xcode or the Xcode Command Line Tools. The project uses Swift Package Manager and macOS frameworks. The build targets arm64.

```sh
git clone https://github.com/Jerry-Xin/macos-dictation-client.git
cd macos-dictation-client
```

For regular use, choose a code signing identity already available on your Mac. Run the first command to list identities, then replace the placeholder with the full fingerprint of your chosen certificate. You only need to set this once per checkout.

```sh
security find-identity -p codesigning
git config --local voicedraft.signingIdentity 'YOUR_CERTIFICATE_FINGERPRINT'
./scripts/build-app.sh
open ".build/HeyType.app"
```

For a temporary local build without a signing certificate, use the following commands from the repository root.

```sh
VOICE_DRAFT_SIGNING_IDENTITY=- ./scripts/build-app.sh
open ".build/HeyType.app"
```

The build script runs the offline test suite before replacing the app. It requires an explicit signing choice. A consistent identity helps macOS recognize HeyType across updates. Ad hoc builds may require you to grant permissions again. To override the Git setting for one build, set `VOICE_DRAFT_SIGNING_IDENTITY` to a certificate fingerprint. This script builds a local app and does not notarize it for distribution.

### Developer ID disk image

Use a Developer ID Application identity for distribution outside the Mac App Store. The local development identity is configured separately. Set up a [notarytool Keychain profile](https://developer.apple.com/documentation/security/customizing-the-notarization-workflow) interactively and keep the password out of shell history.

```sh
# One-time setup for the Finder layout on the build Mac
python3 -m venv .build/dmg-tools
.build/dmg-tools/bin/python -m pip install -r packaging/dmg-requirements.txt
security find-identity -v -p codesigning
git config --local heytype.developerID 'FULL_DEVELOPER_ID_APPLICATION_SHA1'
xcrun notarytool store-credentials HeyType-Notary --apple-id 'YOUR_APPLE_ACCOUNT' --team-id 'YOUR_TEAM_ID'
./scripts/release.sh
```

To install from the DMG, drag HeyType on the left onto Applications on the right. Eject the image and open HeyType from Applications.

The script runs the offline suite, makes a timestamped arm64 release build, signs the app and disk image, submits the DMG to Apple, staples and validates the ticket, and checks Gatekeeper. Find the DMG and SHA-256 checksum under `.build/distribution/<version>-<build>/`. Review the notary log there before sharing. Nothing is published to GitHub.

Use `--prepare-only` to stop before submission. Use `--notarize` to submit that same signed image from `pending/`. Set `HEYTYPE_DEVELOPER_ID` or `HEYTYPE_NOTARY_PROFILE` for per-run overrides.

## First dictation

1. Click the waveform icon in the menu bar and choose **Settings…**. If the interface opens in Chinese, choose **设置 → 语言 → 界面语言 → English**.
2. In **Providers**, select **Google**, **OpenAI**, or **Qwen**. Paste that provider’s API key with **⌘V** and press **Return** or click **Save**. **Encrypted** means the key is stored on this Mac. HeyType checks the key with the provider when you make a request.
3. In **Audio**, grant microphone access. In **General**, grant Accessibility access for global shortcuts and text insertion. If macOS still needs your approval, click **Open System Settings** and enable HeyType.
4. Open a blank TextEdit document, click where the text should go, and tap **Fn**. Say a sentence and tap **Fn** again. Keep the cursor in the same field while HeyType processes the recording.

A panel at the bottom of the screen shows the input level and processing status. Press **Esc** to cancel. Recording stops automatically at five minutes, with a countdown during the last 30 seconds. If the local speech detector finds no speech, HeyType closes the panel and skips the API request.

## Shortcuts

| Mode | Default shortcut | What happens |
|---|---|---|
| Dictate | **Fn** | Cleans up fillers and false starts, then inserts the result. |
| Verbatim | **Fn + V** | Transcribes speech without an extra writing pass. |
| Translate | **Fn + Left Shift** | Translates speech into the target language you chose. |
| Rewrite Selection | **Fn + R** | Applies spoken instructions to selected text. Review the replacement before confirming. |
| Ask by Voice | **Fn + Space** | Shows the answer in a panel. You can allow the current selection as context in **General**. |

Change bindings in **Settings → Shortcuts** or start a recording from **Home**. Choose input languages, writing variants, and translation targets in **Languages**. To preview dictation and translation without inserting text automatically, turn off **Insert dictation and translation at the original cursor** in **General**.

## Models

Switch providers in **Settings → Providers**. The model list and key status follow your selection. Google lets you choose models independently for dictation, translation, rewriting, and questions.

| Task | Google default | Other Google options | OpenAI | Qwen |
|---|---|---|---|---|
| Smart dictation | Gemini 4 Hydrogen | Gemini 3.8 Flash, Gemini 3.6 Flash, Transcribe 1 SMART | GPT Audio 1.5 | Qwen3.8 Omni Flash |
| Ask by Voice | Gemini 4 Hydrogen | Gemini 3.8 Flash, Gemini 3.6 Flash | GPT Audio 1.5 | Qwen3.8 Omni Flash |
| Rewrite Selection | Gemini 4 Hydrogen | Gemini 3.8 Flash, Gemini 3.6 Flash | GPT Audio 1.5 | Qwen3.8 Omni Flash |
| Translation | Gemini 4 Hydrogen | Gemini 3.8 Flash, Gemini 3.6 Flash, Gemini 3.5 Flash-Lite | GPT Audio 1.5 | Qwen3.8 Omni Flash |
| Style polishing for Transcribe SMART | Gemini 4 Hydrogen | Gemini 3.8 Flash, Gemini 3.6 Flash, Gemini 3.5 Flash-Lite | — | — |
| Verbatim | Gemini Transcribe 1 VERBATIM | — | GPT Transcribe | Audio 3.1 ASR Flash (Qwen3 ASR Flash in the US) |
| Cloud dictionary learning | Gemini 4 Hydrogen | Gemini 3.8 Flash, Gemini 3.6 Flash, Gemini 3.5 Flash-Lite | GPT-6 Luna | Qwen3.8 Flash |

**Qwen setup** — In **Settings → Providers → Qwen**, enter the API URL and a Bailian API key from the same region, then save. Replace `{workspaceId}` including the braces in `https://{workspaceId}.cn-beijing.maas.aliyuncs.com` with your [workspace ID](https://help.aliyun.com/zh/model-studio/obtain-the-app-id-and-workspace-id). For Singapore, change `cn-beijing` to `ap-southeast-1`. For Virginia, use `us-east-1`. HeyType builds the Omni and ASR paths. New requests and history retries use the saved URL without automatic region changes.

Omni reasoning is off. For long recordings that exceed an endpoint’s Base64 limit, HeyType resamples the upload copy in memory and keeps the original in history.

Google handles translation, rewriting, and voice questions in one audio request each. Translation includes the target language and optional writing style. Rewriting includes the selected text. **Style polishing** appears only when you choose **Transcribe 1 SMART**. If you set a writing style or variant, HeyType sends the transcript to the polishing model in a second, text-only request.

For GPT Audio smart dictation, HeyType adds a short silence at both ends of the copy sent to the provider. Playback and export use the original recording.

See the [Flash model comparison](docs/HeyType-0.6.2-QA.md) for the tests behind the available choices. The report is in Chinese.

## Personal dictionary

Add names, product terms, and preferred spellings in **Dictionary**. Manual entries, learned corrections, and CSV imports share a limit of 5,000 terms. Each term can contain 1–96 characters. If an import exceeds the remaining space, HeyType asks before importing a subset.

The number of terms included in a request depends on the model. **History → … → View details** shows the count used for that request.

| Request | Vocabulary included |
|---|---|
| Google Transcribe, both SMART and VERBATIM | Up to the 1,000 most recently added terms |
| OpenAI verbatim | Up to 998 terms with automatic language detection or 997 with a language hint |
| Qwen verbatim | Up to 2,000 recent eligible hotwords in Beijing and Singapore, a short vocabulary context in Virginia |
| Other speech models | Up to 5,000 eligible terms, subject to the request size limit |

Larger dictionaries can increase latency and cost. Selection follows insertion order. Renaming a term or changing its capitalization updates its modification time without moving it to the end. Click a term to see both dates. Missing dates on older entries appear as **Unknown**. CSV exports contain only words, so newly imported entries get the import date. Older dictionaries over the limit remain exportable in full.

### Learn from submitted edits

In **Settings → Personalization**, use **Learn corrections after submitting** to turn learning on or off. New installations use **Local only**. Choose **Follow dictation provider** to use the selected provider’s key and dictionary model.

For example, if you change “Cloud Code” to “Claude Code” and submit the message, HeyType can learn “Claude”. You can undo the addition from the notification.

- In supported fields, HeyType watches the inserted text for up to 60 seconds. You can shorten the window to 45 seconds under **Advanced**. Submitting triggers an immediate check.
- HeyType can combine adjacent dictations in the same field when it can verify their boundaries. It looks for evidence such as the field clearing after submission or a search navigating to the matching query. If it cannot confirm the submission, it skips learning.
- Local learning uses Apple’s Natural Language framework and rules. Case-only changes stay local. Cloud learning sends a before-and-after excerpt only for an eligible, confirmed edit. Each side is limited to 512 characters, with up to 60 characters of context on either side of the change.
- The correction request contains text only. If the key is missing, the edit is too long, a credential pattern is detected, or the request fails, HeyType falls back to local analysis. An explicit “no correction” response ends the check. Each submission can add at most one term.

- In **Personalization → Advanced**, set the per-request correction timeout to 10, 15 (default), 20, 30, 45, or 60 seconds. A temporary network or service failure can trigger one extra request and may incur additional charges. The dictation timeout is separate.
- After a brief focus interruption, HeyType waits up to 1.2 seconds for a matching draft in the same editor and window. A rebuilt control needs matching identity, location and content. An unverified field cannot supply a draft.
- To retry a missed correction, open **History → More → View details → Retry dictionary learning**. This compares the saved original and confirmed final text using your current learning settings. It never resends audio or inserts text. This action requires saved, differing drafts and enabled learning.

## Privacy and storage

### What leaves your Mac

- **Without an account (own API key)**: Signing in is completely optional. When speech is detected, HeyType sends the recording, applicable dictionary terms, and any selection authorized for the task directly to your chosen provider (Google, OpenAI, or Qwen). Your own API keys stay encrypted on this Mac and are never uploaded to HeyType.
- **With HeyType Cloud**: When you sign in and select **HeyType Cloud** in **Settings → Providers** (after accepting the server-provided privacy and cloud audio notices), recordings with detected speech, authorized selections, and task options are sent to the HeyType application server (`heytype-api`) and its configured model provider for processing. Recordings are processed transiently and never stored on the server.
- **Optional sync scope**:
  - **Dictionary sync** merges terms, spellings, and source device metadata across devices signed in to your account.
  - **History sync** is a separate per-device switch (off by default) requiring explicit consent. When enabled on a Mac, it syncs transcript text, timestamps, app name, source device, and model metadata—**never audio recordings**. Other devices' synced records appear read-only on your Mac; recordings remain exclusively on the device that captured them, and dataset exports include only local recordings. Turning history sync off deletes that Mac's uploaded history from the cloud.
- **Local-only learning**: Choosing **Local only** in **Personalization** keeps correction analysis on your Mac regardless of whether dictation uses your own key or HeyType Cloud.

### API keys

**Settings → Providers** groups the connection and API key under **Provider**, followed by **Models** and **Data security**. **Change key** opens an empty secure field. Your current key stays in use until the new one is saved. Canceling, switching providers, or leaving the page discards the draft. **Remove…** deletes only the selected provider’s local key after confirmation. To revoke the key, use the provider’s dashboard.

HeyType stores each provider’s key separately in `~/Library/Application Support/com.jerryxin.voicedraft/Credentials/`. It uses a Secure Enclave P-256 key for ECDH, derives a key with HKDF, and encrypts the credential with AES-256-GCM. If the hardware is unavailable, the operation fails without writing plaintext.

You’ll need to enter your keys again on a different Mac. Treat the credentials directory as sensitive. Other programs running under your user account on the same Mac may be able to decrypt the files if they can read the complete records.

### History, retries, and exports

History keeps the original result, available recordings, errors, and retries on your Mac. Open **History → … → View details** to compare the original, submitted text, models, and retry results.

- **Retention** defaults to 30 days. Choose one day, seven days, 30 days, forever, or **Do Not Save** in **History** or **Settings → Privacy & Data**. **Do Not Save clears existing local history.** Your dictionary is independent.
- **Save submitted text** is on by default. It saves only the portion HeyType can attribute to your dictation after detecting a submission. Submission detection cannot prove message delivery. You can disable this independently of dictionary learning.
- **Retry** sends the saved audio to the provider you select and may incur another charge. It preserves the original and never pastes the retry automatically. Translation retries keep the original target language and use the current translation model. Tasks that depended on a selection can only be retried as verbatim transcription.
- **Export dataset…** in **Privacy & Data** lets you review and export WAV and JSONL files. **Exports are unencrypted** and remain outside the retention policy. HeyType does not upload them. A shared submission is exported once, and its final text is omitted if a group member is missing.

History opens with the newest 200 records. Scroll to the bottom for the next 200. Search scans all matching categories in batches, including records you haven’t scrolled to. Home totals use an encrypted index built once for older archives. Audio loads only when needed.

The archive lives in `~/Library/Application Support/Voice Draft/history.archive/`. SQLite holds encrypted records, and audio is stored separately as encrypted FLAC files. Older text-only entries have no recording.

## Troubleshooting text insertion

If the cursor moves or the original target cannot be verified, HeyType keeps the result available to copy. If the field changes after a paste but HeyType cannot verify every character, the panel may close. Use **Show Last Result** in the menu bar to recover the draft. HeyType never automatically repeats a paste.

To test insertion without recording audio, choose **Settings → General → Advanced → Test Writeback**, then focus a test field. The [local test page](Tests/Fixtures/writeback.html) includes ordinary, auto-formatting, and paste-rejecting fields. Open the file from your checkout in a browser and check that each test generates a single paste event.

```sh
open Tests/Fixtures/writeback.html
```

To see recent diagnostics for permissions, recording, provider requests, insertion, and correction learning, run the following command.

```sh
/usr/bin/log show --last 30m --info --predicate 'subsystem == "com.jerryxin.voicedraft"'
```

The logs omit keys, tokens, verification codes, full email addresses, audio, transcript text, and dictionary contents. Match `submit attempt`, `post-submit read`, and `submit result` using the `anchor` and `attempt` identifiers. `correction added` marks a learned term. `receipt=changed result=pasteRequested` means the field changed but full insertion could not be verified.

## Development

```sh
./scripts/test.sh
./scripts/build-qa-host.sh
```

The test suite uses simulated audio, target fields, and HTTP responses. The script uses XCTest when available and a compatible assertion runner with the Command Line Tools otherwise. The QA host uses fictional data in a separate directory, with no global shortcuts, live providers, or access to your actual credentials and history. Check microphone access, Accessibility, hardware shortcuts, and cross-app insertion in the signed app on a Mac.

The build script tries SwiftPM first and falls back to the Swift compiler if needed. To select the compiler directly, run `VOICE_DRAFT_BUILD_SYSTEM=native ./scripts/build-app.sh`. After changes to signing, packaging, or credential storage, run `./scripts/test-signing-upgrade.sh` with a stable signing identity on a Mac with a Secure Enclave. It uses temporary files and fictional credentials.

HeyType API address: the source only contains a placeholder. To bake a default address into your own build, put `HEYTYPE_SERVER_URL=https://your-server.example` in the untracked `.env.local` file (or export it) before running `./scripts/build-app.sh`; the script writes it into the app's Info.plist as `HeyTypeServerURL`. Never commit real addresses. At run time, press and hold the version block in **Settings → About** for 3 seconds to view or change the address; switching signs you out and restarts the app.

| Module | Responsibility |
|---|---|
| `DictationContracts` | Shared types, model routing, prompts, and provider interfaces |
| `AudioCapture` | Microphone recording and audio preparation |
| `MacIntegration` | Global shortcuts, focus tracking, and text insertion |
| `GoogleProvider`, `OpenAIProvider`, and `QwenProvider` | Direct requests to each provider |
| `SessionCore` | Recording lifecycle, cancellation, result delivery, and learning |
| `HeyTypeCloud` | Optional account sign-in, HeyType Cloud model gateway client, and dictionary/history sync |
| `LocalData` | Settings, encrypted credentials and session tokens, device identity, and history |
| `AppUI` and `DictationApp` | Windows, settings, menu bar, and app startup |

Read the [development guidelines](AGENTS.md) before making changes. The [design and acceptance plan](docs/HeyType-0.6.0-plan.md) and [UI test cases](docs/HeyType-0.5.0-test-cases.md) are in Chinese. [Issue #2](https://github.com/Jerry-Xin/macos-dictation-client/issues/2) tracks large-dictionary improvements.

## Upgrading from Voice Draft

Quit the old app before opening HeyType. The name changed in 0.4.3. The bundle identifier, signing configuration, log subsystem, and some data paths still use `com.jerryxin.voicedraft` or `Voice Draft` for compatibility.

Upgrades from 0.4.1 or earlier require you to enter API keys again. HeyType leaves old Keychain entries untouched. The 0.5.0 history migration verifies the converted archive before removing the previous JSON file. Starting with 0.6.2, unsupported custom dictionary model IDs revert to the provider default. Existing local-only and disabled learning preferences are preserved.

## License

HeyType is licensed under the [Apache License, Version 2.0](LICENSE).
