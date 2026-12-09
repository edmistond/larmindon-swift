# Soniox profanity filtering implementation plan

Status: **Implemented** 2026-12-09 (#13). `ProfanityFilter` (`Sources/Core/ProfanityFilter.swift`) runs inside `SonioxSentenceAccumulator`, so previews, finals and every flush path go through it. The existing setting now covers both providers; its stored key is unchanged. The mask is a fixed `****`. Step 1's split-word suspicion was confirmed and fixed separately in #28 (1783e49).

Open device check: a live Soniox session with the filter on, watching previews for false positives.

## Agreed behavior

- Focus on English for Soniox. Preserve Apple's existing on-device filtering.
- Favor preserving innocent text over catching every possible profanity.
- Incomplete fragments may appear. Once the current hypothesis contains a supported complete match, mask it before publishing the next caption update.
- Apply filtering to both transient and finalized captions before they reach the screen.
- Preserve ambiguous cases rather than guessing intent.
- Do not use fuzzy matching, arbitrary substring matching, general whitespace removal, or a contextual language model.

## Implementation steps

### 1. Recheck the pipeline after current work lands

Trace Soniox tokens through sentence accumulation, previews, finalization, and exports. Confirm where whitespace is preserved or introduced, particularly at the final/transient boundary. Capture representative token sequences as test fixtures.

During the initial discussion, `SonioxSentenceAccumulator.joined` in `Sources/SpeechPipeline/SonioxTranscriptionSource.swift` could insert a space between finalized and transient fragments. This is a possible contributor to apparent split words, not a confirmed diagnosis; recheck the implementation and actual token sequences before changing it.

Soniox tokens are not necessarily whole words. Its streaming examples include `"do"` plus `"ing"`, and responses can contain both final and non-final tokens. See [Soniox real-time transcription documentation](https://soniox.com/docs/stt/rt/real-time-transcription).

### 2. Preserve original word boundaries

Reconstruct text using Soniox's supplied whitespace rather than treating token boundaries as word boundaries. Cover `"sh"` plus `"it"` and `"wash"` plus `" it"` explicitly. Preserve speaker and sentence boundaries.

### 3. Add a small, deterministic English filter

Use a reviewed vocabulary with explicit inflections and compounds. Match complete words case-insensitively while preserving surrounding punctuation.

Maintain a separate, narrow list of supported split forms such as `sh it`. Require word boundaries around the entire match. Never begin a match inside `wash`, and never match across speakers or sentence boundaries. Skip ambiguous forms such as `a hole`.

Proposed replacement: `****` for each matched word or supported split phrase. Confirm this presentation choice during implementation, considering consistency with Apple's output.

| Input | Expected behavior |
| --- | --- |
| `"sh"` + `"it"`, with no original space | Reconstruct `shit`, then mask |
| `sh it` | Mask via an explicitly supported split rule |
| `wash it` | Preserve: no word boundary before `sh` |
| `wash it thoroughly` | Preserve |
| `sh item` | Preserve: no word boundary after `it` |
| `assistance` | Preserve |
| `Scunthorpe` | Preserve |
| `bullshit` | Mask if explicitly included as a compound |
| `a hole` | Preserve as ambiguous |

### 4. Filter before caption publication

Keep original recognition text internally so revisions can be reconsidered. Evaluate pending finalized text and the current transient hypothesis together, then publish filtered caption segments. Filtering each token or each final/transient portion independently would miss words spanning that seam.

Apply the same filtering to finalized output and all flush paths, including stop and reconnect. Ensure no unfiltered intermediate update reaches the caption store. Stored captions and exports should reflect the filtered text.

Recompute previews from the original hypothesis so an earlier mask disappears when Soniox revises the text to an innocent word. Allow fragments such as `sh` to appear; withholding every potential profanity prefix would unnecessarily delay ordinary captions.

### 5. Extend the existing setting to Soniox

Keep Apple's native filtering for on-device recognition and use the new local filter for Soniox. Rename the setting and explanatory text to cover both providers, explicitly noting English support for Soniox. Preserve the existing preference value and next-session activation behavior.

### 6. Verify with sequence-based tests

Assert every published preview and finalized result, not just the final transcript, for:

- Whole words, punctuation, capitalization, and explicitly supported compounds.
- Words divided across tokens, responses, and the final/transient boundary.
- Genuine spaced forms such as `sh it`.
- Innocent phrases and words from the table above.
- Revisions from matched hypotheses to innocent ones, ensuring masks disappear.
- Speaker changes and sentence boundaries.
- Stop/reconnect flushes and filtering disabled.
- Exported captions matching the filtered stored text.

### 7. Validate and checkpoint

Run `./scripts/check.sh`, then perform a focused live Soniox check with actual speech to inspect transient behavior and false positives. Report automated coverage separately from live-service validation.

Stage only files changed for this feature and create the required Git checkpoint. Keep unrelated work untouched. Use the Blinken skill if implementation requires materially consequential choices that this plan, tests, and code do not settle.

## Acceptance criteria

- Supported complete matches never reach published captions unmasked when filtering is enabled.
- Incomplete fragments may appear.
- Ambiguous cases remain readable.
- Innocent-word fixtures remain unchanged.
- Revisions are evaluated from original text, without permanent accidental masks.
- Both transient and finalized output, including flush paths, follow the same policy.
- No new dependency is expected to be necessary.
