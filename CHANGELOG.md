# Changelog

## v0.21.0 — 2026-11-29

- TrideKit draws on macOS 14+: the same `TrideSceneView` in a Mac app (AppKit underneath), universal (arm64 and x86_64; Intel and AMD graphics are not tested yet). The mouse is the scene's pointer: press, drag and release, hover while the scene plays; no wheel or pinch yet. A Mac app target that bundles scenes applies the new `TrideMaterialsMacOS` plugin (macOS Metal libraries of their materials); `TrideMaterials` stays the iOS one. On an Intel Mac (the x86_64 slice) TrideKit compiles the Metal source its material packages carry instead of loading their precompiled Metal libraries, so the first frames of a scene take longer there; Apple-silicon Macs and iPhones load the libraries as before.
- The players now come under the Tride Players Licence 1.3: your product's public source repository may hold the player files changed or not, and public mirrors and your organisation's repository proxy may keep and serve unchanged copies of what Tride publishes. Everything else is as in 1.2; see `LICENSE`.
