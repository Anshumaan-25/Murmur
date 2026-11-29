# Keydown

A personal macOS dictation utility with local recognition and local text editing.

[Download Keydown for Mac](https://anshumaan-25.github.io/Murmur/) · [Beta releases](https://github.com/Anshumaan-25/Murmur/releases)

The packaged English beta is for Apple silicon, macOS 26 or later. It includes both offline models. The local signature is unnotarized. The website explains the first launch and permissions.

Requires macOS 26 or later and Swift command line tools. Build with `make app`, launch with `make run`, install in Applications with `make install`, and verify with `make test`. No package dependencies are needed for the basic native application.

Before granting permissions on a fresh checkout, run `bash scripts/create_signing_identity.sh` and then `make install`. The script creates a project keychain in `.local/code-signing` and stores its generated password in your macOS login Keychain. Builds use the pinned certificate and lock the project keychain again after signing. Run the setup script again to verify the identity. If the login Keychain is locked, unlock it through Keychain Access before building.

If an older project keychain is locked and you still have its certificate and private key exports, run `bash scripts/create_signing_identity.sh --recover-legacy`. Recovery checks the certificate against the old keychain, verifies that the key can sign, and keeps the original files in place. The installer checks that an update meets the installed app's signing requirement and archives the prior bundle in `.local/previous-install.*`. Keep the app at the same path to retain its macOS permissions. Use `KEYDOWN_ADHOC=1 make app` for an ad hoc workspace build.

See [signing recovery](docs/SIGNING_RECOVERY.md) for restoring a missing credential or moving the identity to another Mac.

Enable microphone access when prompted. Enable Keydown in Accessibility to insert text into another application. Input Monitoring enables hold-to-talk and helps Keydown verify that focus stays in the original field. Automatic insertion uses targeted Unicode input or Accessibility text replacement and leaves the system clipboard untouched. Select Copy Text on the result notification to copy manually. Click its × or swipe right over the notification to dismiss it. If insertion is unconfirmed, check the field before inserting the same text again. Onboarding opens the relevant System Settings pane.

Keydown runs in the menu bar when its window is closed. Enable **Open at Login** in Keydown’s Settings to start it with your macOS session. Settings shows whether the login item is enabled or awaiting approval and links to macOS Login Items. Sleep, display sleep, and user switching pause dictation and restore the shortcuts when the session becomes active again. Start a fresh recording after an interruption.

Audio is transient by default. Recognition and editing providers are local. Model downloads require an explicit confirmation and checksum validation. No accounts or telemetry are included.

## Models and reproducible setup

The app built on this machine already bundles its verified English speech decoder and selected-text editing model. Models and engine build trees are intentionally ignored by Git. Their pinned checksums and source revisions are in `docs/MODELS.json` and `docs/ENGINES.json`.

From another checkout, run `python3 scripts/download_models.py --confirm`. Set `MURMUR_SPEECH_SOURCE` to the upstream whisper.cpp repository URL or an existing source checkout, and run `bash scripts/setup_engines.sh`. To build editing as well, set `MURMUR_TEXT_SOURCE` to the upstream llama.cpp source and `MURMUR_BUILD_EDITING=1`. Use a trusted CMake installation or set `KEYDOWN_CMAKE` to its absolute path. Packaging rebuilds helpers from clean pinned source trees and verifies the staged model bytes before signing.

A checkout without downloaded resources still compiles and uses the system speech adapter. That adapter requires language assets which macOS reports as ready; it never initiates an asset download. On this machine, locale listings did not match asset readiness, so the bundled decoder is the tested choice.

## Package a local beta for download

On Apple silicon, prepare both pinned engines, the editing model and the Q5 speech model, then run `make dmg` with the project signing identity. Use `scripts/quantize_speech.py` to derive the compact model after preparing the speech quantizer. The target produces a read-only drag-to-Applications disk image and a SHA-256 checksum under `artifacts/releases/`. It builds both helpers for Apple silicon without host-specific CPU tuning and verifies the mounted app signature. This local beta targets macOS 26 or later and has not been notarized by Apple.

## Daily use

Keydown requests a pause of the current macOS media session when hold or toggle dictation is accepted and leaves playback paused afterward. Settings can disable this. Multiple players and apps that ignore media controls may still need manual pausing; see [media pause behavior](docs/MEDIA_PAUSE.md).

- Control Option Space starts or finishes dictation. The Settings page can change the toggle to Control Option D.
- With Input Monitoring enabled, hold Fn/globe, Right Option, Right Control, Right Shift, or F6 by itself. Keydown starts a bounded microphone pre-roll on solo key-down, discards accidental taps and chords, and flushes a verified hold through release or the duration cap. Set the system globe action to Do Nothing to avoid the emoji picker.
- Escape cancels a live session. Control Option V inserts the most recent result into a verified text field.
- Select text and press Control Option R to dictate an editing request. Common casing, tone, and shortening edits are deterministic. Other requests can produce a local suggestion. Use **Review Suggested Edit** to inspect it before copying and pasting it yourself.
- Hands-free mode uses local speech classification to end toggle dictation after speech followed by clear silence. Ordinary dictation inserts lower-confidence speech directly when supported by the recorded audio, including longer takes with quiet pauses. Noise-only results and failed speech analysis stay available through **Review Previous Text** or **Copy Previous Text**. Review opens when you choose it. The duration cap applies in every mode.
- Keydown verifies the original field and selection before sending Paste. It requests the editor's accessibility tree during startup when needed. If the field changed or cannot be verified, choose **Copy Text**. Protected fields block delivery. After an unconfirmed paste, check the field before pasting again.
- The indicator appears near the top right by default and closes as soon as recording stops. Listening confirms that microphone samples have arrived. The quiet input warning appears after two seconds of sustained quiet. The menu bar also shows recording state. Settings offers **Preview indicator** and **Reset indicator position** without using the microphone. After sleep, start a fresh session; recording never resumes automatically.
- **Review Previous Text** and history's review action compare recognition with the editable result. Changed passages are highlighted; they are not a factual-verification guarantee. Copy is explicit. During recognition, finish or cancel the active job before starting another.
- Choose **Dictate prose**, **Exact text**, or **Follow app preference** in Settings. Exact text skips automatic formatting. In Exact text, an entire utterance such as “spell A B hyphen zero zero seven” produces `AB-007`; unrecognized spelling phrases stay literal.
- **Practice dictation** opens a scratch window. Keep it focused while using the shortcut, or use its Start / stop button. Practice results remain in that window, bypass history and cross-app paste, and clear when it closes. Copy and saving a vocabulary hint remain deliberate actions.

The hub contains history, vocabulary, spoken expansions, app styles, and settings. History keeps recognized text, cleaned text, and the delivery outcome. A queued paste does not count as confirmed insertion. The audio-retention switch is off by default. Optional automatic cleanup uses the installed on-device system model after passing the bundled quality and timing suite. In Settings, choose Validate local cleanup, then enable the qualified option. Qualification expires after an OS/rule/fixture change or seven days. An 800 ms deadline and a word-preservation check fall back to rules. Qualified model output may adjust sentence boundaries, commas, question marks, sentence-initial capitals and recognized contraction apostrophes. Technical destinations support spoken filenames and paths. Short commands omit the final dictation period. Ambiguous correction phrases remain literal. Say “actually make that” to request a correction.

Run `bash scripts/checkpoint.sh` for the complete build gate. `bash scripts/demo.sh` builds and verifies without activating the microphone. The remaining permission-gated acceptance steps are in `docs/MANUAL_TESTS.md`. Benchmark values and their limits are in `docs/BENCHMARK.json`.


## Input behavior and diagnostics

Destination categories are inferred locally in Follow app preference mode. Code editors and terminals preserve syntax by default; Dictate prose explicitly overrides that inference. Existing preferences migrate field by field. The optional system-dictation provider requires its separate Speech Recognition grant; Automatic uses the bundled local decoder whenever available. To use a custom executable, reselect it and approve its bytes in Settings. The executable receives raw microphone audio and runs with your user's permissions. System providers accept vocabulary hints. Bundled Whisper receives audio through a versioned private input stream with an empty prompt to prevent dictionary terms leaking into silence and sentence openings. The dictionary still preserves recognized spellings during cleanup. Custom decoders do not receive hints. Local hints near the caret are enabled by default. Settings preserves an explicit opt-out. In prose, cursor neighbors guide spacing, initial case and the final period. Regional English selections use the same English model and do not imply a separate accent model.

The setup script derives a compact speech model locally from the checksum-verified original, using the pinned engine revision. `docs/SPEECH_VARIANT.json` records both digests; no additional model download is involved. The compact variant is selected after the comparison in `docs/SPEECH_COMPARISON.json`.

`python3 scripts/compare_engines.py` repeats the bounded local engine comparison. `bash scripts/native_checks.sh` verifies native controls, undo/redo, Unicode, clipboard restoration and the nonactivating panel without microphone access. Add `--audio tests/audio/ten-seconds.wav` for synthetic-input pipeline timing, and `--with-cleanup` for the qualified optional model. Generate those synthetic clips with `make bench` first. These checks use an app-owned text view; external applications remain covered by the permission-gated integration script and manual checks.

Settings shows the build version and source identifier, and offers a metadata-only diagnostic export. Indicator draw dispatch is distinct from actual on-screen visibility. Diagnostics contain bounded in-memory session events and timings, not audio, transcripts or clipboard contents.

For a text-sensitive evaluation of your own explicitly chosen corpus, use `scripts/evaluate_corpus.py --help`. It reports recognition and formatting separately, including exact protected facts. Text is omitted unless `--include-text` is chosen. Synthetic clips are useful regressions but cannot establish your accent accuracy or real microphone performance. See `docs/PRODUCT_POLISH.md` for the implementation and qualification boundaries.


:)
:)
:)
:)
