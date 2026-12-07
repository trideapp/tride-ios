# Changelog

## v0.23.1 — 2026-12-07

- `TrideSceneView` on iOS draws at its new size again after it is resized. In 0.23.0 a view whose size changed while it was shown (for example a full-screen scene that becomes a card) kept drawing into a Metal drawable of its old size, so the scene showed small in the lower-left corner until something else redrew the view; a view that had given its memory back on a memory warning while off screen could come back drawn at one pixel. The view's size now reaches its Metal layer and Filament before every frame it draws. The resize problem came with 0.23.0; macOS is not affected.
