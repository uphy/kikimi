# Vendored `HaasCoreML`

Copied from [`third-intelligence/Haas-ASR`](https://github.com/third-intelligence/Haas-ASR)
(`ondevice/coreml/swift/Sources/HaasCoreML/` and root `LICENSE`) at commit:

- `b4c7a4febb51c91ca8ec9d11e1851ae61022866c` (2026-12-18)

License: Apache License 2.0 (see [`LICENSE`](LICENSE)).

Reason for vendoring: `Haas-ASR` currently places `Package.swift` under
`ondevice/coreml/swift/` rather than the repository root and has no GitHub
release tags yet, so Xcode/SwiftPM cannot reference the upstream repo directly
by URL. See `docs/design/52-haas-batch-decode.md` H6.

`Package.swift` is trimmed to the `HaasCoreML` library target only (CLI,
example app, and upstream test targets omitted).

Local patches to `Sources/HaasCoreML/`:
- `TextEncoder.swift` (`NormalizerTrie.init`): split the little-endian `UInt32`
  assembly expression into four bindings (`b0`..`b3`) so Swift 6.3 type-checks it
  without hitting the expression-complexity timeout.
