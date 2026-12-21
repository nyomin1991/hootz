# Third-party notices

Hootz itself is licensed under Apache-2.0 (see `LICENSE`). The app links the
following Swift packages, pinned in `prototype/project.yml` and
`prototype/Package.resolved`. Each remains under its own license; the pinned
revisions below are what released builds link.

| Package | Repository | Pin | License |
| --- | --- | --- | --- |
| mlx-audio-swift (MLXAudioSTT, MLXAudioCore) | https://github.com/Blaizzy/mlx-audio-swift | `ea001a1` | MIT |
| FluidAudio (Diarizer trait only) | https://github.com/FluidInference/FluidAudio | `a4a2679` (v0.18.7) | Apache-2.0 |
| mlx-swift-lm (MLXLLM, MLXLMCommon, MLXFoundationModels) | https://github.com/ml-explore/mlx-swift-lm | `ca661dc` (3.33.0) | MIT |
| mlx-swift | https://github.com/ml-explore/mlx-swift | 0.33.1 (`4838dd6`) | MIT |
| swift-huggingface | https://github.com/huggingface/swift-huggingface | `4937896` | Apache-2.0 |
| swift-transformers (Tokenizers) | https://github.com/huggingface/swift-transformers | `402a8a1` | Apache-2.0 |
| swift-jinja | https://github.com/huggingface/swift-jinja | 3.4.0 | Apache-2.0 |
| EventSource | https://github.com/mattt/EventSource | 1.6.1 | MIT |
| swift-asn1 | https://github.com/apple/swift-asn1 | 1.7.6 | Apache-2.0 |
| swift-collections | https://github.com/apple/swift-collections | 1.7.7 | Apache-2.0 |
| swift-crypto | https://github.com/apple/swift-crypto | 4.5.2 | Apache-2.0 |
| swift-numerics | https://github.com/apple/swift-numerics | 1.1.1 | Apache-2.0 |
| swift-syntax | https://github.com/swiftlang/swift-syntax | 603.0.2 | Apache-2.0 |
| yyjson | https://github.com/ibireme/yyjson | 0.13.0 | MIT |
| zstd | https://github.com/facebook/zstd | 1.6.0 | BSD-3-Clause OR GPL-2.0 (dual) |

## FluidAudio trait selection

FluidAudio is built with the explicit SwiftPM trait list `[Diarizer]`. At the
pinned revision this drops the unused `LuxTtsG2pResources` bundle
(GPL-3.0-or-later / CC-BY-SA-4.0-derived lexicon) and the unused
`NemoTextProcessing` xcframework from the build graph. The build script
verifies that neither the resources nor the engine symbols ship in the app.

## Model weights (not distributed here)

No model weights are embedded in the repository or the IPA. At runtime the
app downloads models from Hugging Face (Polyglot ASR, speaker diarization, and
the selectable on-device answer models) and verifies them by exact file size
and SHA-256. Those weights are subject to their own licenses and model terms
on their Hugging Face repository pages, not to Hootz's Apache-2.0 license.

The selectable answer-model snapshots pinned in
`prototype/QwenAskModel.swift` are:

| Display name | Hugging Face snapshot | Upstream model license |
| --- | --- | --- |
| Qwen3 1.7B | `mlx-community/Qwen3-1.7B-4bit` | Apache-2.0 |
| Qwen3 4B | `mlx-community/Qwen3-4B-4bit` | Apache-2.0 |
| Qwen3.5 2B | `mlx-community/Qwen3.5-2B-4bit` | Apache-2.0 |
| Gemma 4 E2B | `mlx-community/gemma-4-e2b-it-4bit` | Gemma Terms of Use (`license: gemma`) |

The two newer snapshots are MLX conversions of multimodal checkpoints
(`mlx-vlm`); Hootz runs only their text backbones and does not load their
vision or audio tower weights. Gemma 4 weights are governed by the Gemma Terms
of Use (including its prohibited-use policy), which is separate from and
additional to the terms of the other packages listed above.

## Apple frameworks

The app is built with Xcode against Apple's iOS SDK and links Apple
frameworks (SwiftUI, WidgetKit, ActivityKit, AppIntents, Speech, AVFoundation,
Security, SQLite3, etc.) under the Apple Xcode and SDK license terms.