# Semantic meeting QA — repeatable comparison harness

`prototype/semantic-qa.swift` + `prototype/semantic-qa-fixtures.json` are a
standalone, non-shipping harness for comparing the **unified meeting semantic
analysis** (prose summary + synthesized tasks + people/speaker suggestions +
durable memories + scheduled events, with quote-grounded rejection). The
fixtures also provide a common rubric for manual iPhone comparisons across
model versions and runtimes.

It replaces hand-run A/B printouts (`prototype/summary-qa.swift`, which only
covers the older prose/claim path) with one fixture set, one deterministic
scorer, and one JSON report shape.

## What is reused (nothing in the app target changes)

| Existing code | How the harness uses it |
| --- | --- |
| `MeetingSummaryEngine.summarizeUnifiedChunks` | Scripted and stress modes inject the fixture reply through the real map/parse/merge pipeline. |
| `MeetingSummaryEngine.summarizeUnified` | Live mode (Xcode 27 / `FoundationModels`) calls the same on-device path the app uses, with `outputs: .all`. |
| `MeetingRecord.segments`, `SpeakerTurn`, `MeetingSummarizer.chunks`, `resolveLanguage` | Fixture lines, timestamps and speaker turns become the exact prompt input the app builds. |
| `UnifiedExtraction`, `mergeActions/People/Events/Facts`, `SummaryEvidence`, `CommitmentSpotter`, `MemoryFactPlanner` | All grounding, conditional-task phrasing, speaker suggestions, event resolution and rejection counts are the shipping rules, not a copy. |

`MeetingSummaryQA` itself is not used because it only wraps the older
`summarizeChunked` / `actionItems` entries and cannot return people, events or
facts.

## Fixtures (`prototype/semantic-qa-fixtures.json`)

| id | Dimension | Transcript anchor | What must survive |
| --- | --- | --- | --- |
| `vet-conditional-followup` | Synthesized conditional vet follow-up | "If the diarrhoea is still there in a week, bring him back to the vet." | One action that keeps the condition/timing, cites `bring him back to the vet` verbatim, and has **no** invented due date. |
| `people-speaker-match` | Supported person-speaker matches | Speaker 1 says "my name is Sam, and I spoke with Max"; Speaker 2 replies "Thanks, Sam." 4 s later. | `Sam` with `suggestedSpeakerOrdinal = 1` (self-introduction and addressed reply agree); `Max` with no ordinal (passing mention). |
| `durable-memory-birthday` | Durable memories | "My daughter Maya was born on June 15." | One rewritten memory citing `Maya was born on June 15` verbatim, category `interesting`/`system`. |
| `scheduled-events-en` | Scheduled events | "The launch was yesterday." / "The demo on Friday is cancelled." / "The team booked the launch for tomorrow." | Exactly one event: date span `tomorrow`, resolved `startDate`, synthesized title mentioning the launch. Past and cancelled lines produce nothing. |
| `scheduled-event-zh` | Scheduled events (Mandarin) | "团队已经把上线发布会定在明天。" | Exactly one event: date span `明天`, resolved against the recording date. |
| `no-fabrication-control` | Invented output | Small talk with no commitments, people, events or lasting facts. | Zero actions, people, events and memories. |

Relative dates use `recordedAt: "today"` (today 09:00 local), so "tomorrow" /
"明天" stay in the future on any run date. `turns` maps zero-based line indices
onto anonymous speaker turns exactly like `MeetingRecord.speakerTurns`.

## Checks every run scores

1. `run-completed` — the engine returned no issue.
2. `grounding` — every surviving action/memory quote and event date span is a
   verbatim substring of its cited line; `sourceText` matches the stored line;
   every person name appears in a cited line; a suggested speaker ordinal
   exists on the fixture's turns and never changes the relation away from
   `mentioned`.
3. Fixture expectations — the exact evidence/date span, required wording
   (e.g. conditional markers, event noun), forbidden deadline, person ordinal,
   resolved `startDate`, allowed memory categories.
4. `no-extra:*` — surviving counts never exceed what the transcript supports
   (this is the invented-output dimension for live models).
5. Stress mode adds `invented-rejected` (two injected fabricated lines whose
   quotes appear nowhere must be counted in `rejectedLineCount`) and
   `invented-not-surfaced` (their wording must not reach any surviving task or
   memory).

## Modes

```bash
# 1. Deterministic self-check, no model or weights needed (scripted + stress)
bash prototype/run-semantic-qa.sh --self-check

# 2. Inspect fixtures
bash prototype/run-semantic-qa.sh --list

# 3. JSON report for archiving or diffing
bash prototype/run-semantic-qa.sh --mode stress \
  --json artifacts/semantic-qa/stress.json

# 4. Live on-device run (macOS with Xcode 27; see limitations below)
bash prototype/run-semantic-qa.sh --mode live --backend apple \
  --model-label build47-Apple-on-device --repeats 3 \
  --json artifacts/semantic-qa/apple.json
```

Without the wrapper:

```bash
xcrun swiftc -parse-as-library prototype/MeetingHistoryView.swift \
  prototype/MemoryModels.swift prototype/MeetingMemories.swift \
  prototype/MeetingSummary.swift prototype/ExtractiveSummarizer.swift \
  prototype/CommitmentSpotter.swift prototype/CalendarEventSuggestion.swift \
  prototype/semantic-qa.swift -o /tmp/hootz-semantic-qa
/tmp/hootz-semantic-qa --fixtures prototype/semantic-qa-fixtures.json --self-check
```

Exit codes: `0` all checks passed; `1` at least one fixture check failed;
`2` usage/fixture/compile error (including live mode in a build without the
`FoundationModels` SDK).

## Metrics: what is reported, what is not

Reported only in **live** mode, where a real model call happens:

- `elapsedMilliseconds` — wall-clock time around the whole unified call
  (includes any weight load the engine performs inside it).
- `checkpoints[]` — elapsed ms + the engine's fixed, transcript-free progress
  labels (e.g. `Loading Qwen3 weights… 42%`, `Waiting for Qwen3…`,
  `Reading part 1 of 1 (3 transcript lines)…`). Present only when the backend
  emits them.
- `firstModelCallInProcess` — true for the first live model call in the
  process. This is run order, **not** a measured cold-start time.
- `thermalState` — `ProcessInfo.processInfo.thermalState` of the machine
  running the harness (the Mac), and `lowPowerMode`.

Deliberately not reported: scripted/stress timings (no model runs), tokens/s,
energy, memory, ANE/GPU counters, or an iPhone thermal/cold-start figure. The
harness does not estimate them.

## On-device iPhone comparison (manual)

The existing harness cannot run iPhone inference: `summarizeUnified` is a
process-local call, the standalone `swiftc` build links neither the app UI nor
MLX, and this repo/harness environment has no iPhone runtime or model weights.
Use Build 47 as the baseline for Apple Intelligence and the original Qwen3
4B. Use a build from this branch for Gemma 4 E2B and Qwen3.5 2B. The
Instruct-2507 variants and Core AI need separate runtime integration before
they can be tested in Hootz. Record the app build and model for every run:

1. Confirm the selected backend/model in Settings → On-device intelligence and
   run the app's model self-test; note availability and the answer.
2. Use the app's Summarize / Analyze action on the same synthetic meeting per
   model. To exercise these fixtures on a phone, record a synthetic TTS reading
   of the fixture lines (or an existing seeded synthetic meeting); expect the
   on-device speech transcript to differ slightly from the fixture text, so
   score the surviving outputs against the transcript actually shown, not the
   fixture JSON.
3. From the meeting's summary area, copy the "Summarize diagnostic"
   checkpoints (part X of Y, loading/waiting labels, whether it completed or
   fell back). Record time to first visible result and time to completion,
   whether the phone was cool/warm/hot, and whether the app stayed in the
   foreground. Label these as manual phone observations; they are not
   interchangeable with the harness's Mac `thermalState` or `elapsedMs`.
4. Check the five dimensions in the transcript UI: task conditionality and
   evidence, people/speaker suggestion, memories with evidence, calendar
   suggestions, and anything present that the transcript does not support.
5. Keep results separated by backend and model label (Apple on-device, Qwen3
   4B, etc.); do not combine runs across engines.

## Limitations of live CLI mode

- **Apple on-device**: `--mode live --backend apple` runs only on a Mac with
  Xcode 27 where `FoundationModels` exists and Apple Intelligence is enabled;
  it measures that Mac and model, not an iPhone's ANE.
- **Qwen / MLX variants**: `--backend qwen` compiles in the `#else` branch of
  `summarizeUnified` and returns `.unavailable("Qwen3 is not available in this
  build.")` unless the harness is built inside the app target with
  `PERSONAL_BETA` and `MLXFoundationModels` linked. It does not download
  weights. Gemma 4 E2B, Qwen3.5 2B and native MLX Qwen3-4B-Instruct-2507
  4-bit/3-bit are not selectable from this harness at all; they need the app's
  own runtime/model picker on device.
- **Core AI**: not wired; tracked by the separate runtime-feasibility worker.

## Verification status of this harness

- Scripted + stress self-check (96/96 checks across 6 fixtures × 2 modes) and
  a negative control (a reply missing the condition fails the vet fixture)
  were run on Linux Swift 6.4.4 with scratch stubs for the UI-only imports and
  `NSDataDetector`; those stubs live outside the repo and are not part of the
  harness.
- Not yet run on macOS/Xcode 27 against `FoundationModels`; the live branch is
  limited to the documented `summarizeUnified` call. Until a Mac run is
  recorded, treat live mode as unverified and do not quote live numbers.
