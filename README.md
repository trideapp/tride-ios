# TrideKit for iOS — Tride 0.26.0

Plays Tride scenes (`.trd`) in an iOS or macOS app: the Tride runtime, the Filament renderer and a SwiftUI view on
top of them. A scene is built in Tride Editor ([tride-editor](https://github.com/trideapp/tride-editor))
and exported as `.trd`; the app only writes values into it (bindings) and fires triggers — the scene
decides what to show.

This repository is generated from the Tride source repository: one commit per release, changes are not
accepted here; questions and bugs: support@tride.ws. Licence — `LICENSE` (Tride Players Licence 1.3); third-party
components and their licences — `THIRD_PARTY_NOTICES.md`; which build this release is — `SNAPSHOT.md`;
what changed — `CHANGELOG.md`.

## What's inside

| | |
|---|---|
| `Package.swift` | The Swift package: products `TrideKit` and `TrideCore`. The Tride runtime, Filament and the bridge to it are prebuilt xcframeworks, attached to the release |
| `Sources/` | TrideKit (Swift) and the Swift wrapper of the runtime |
| `Examples/TridePlayer` | An example player: opens any `.trd`, a control for each of its bindings |
| `Docs/` | [API](Docs/API.md) |

## In your app

1. File → Add Package Dependencies… → `https://github.com/trideapp/tride-ios` → Dependency Rule
   "Up to Next Major Version" from 0.26.0.
2. Add the **TrideKit** product to your app target (it also exposes the runtime's types — `TrideValue`
   and others; a separate **TrideCore** is only for a target that needs no rendering).
3. In the target's Build Settings: Excluded Architectures → "+" for Any iOS Simulator SDK → `x86_64`
   (`EXCLUDED_ARCHS[sdk=iphonesimulator*] = x86_64`). The simulator libraries are arm64 only: without
   this, a build that is not limited to the active architecture (Any iOS Simulator, Release, CI) fails
   with `ld: … required architecture 'x86_64'`.
4. In the target's Build Phases → Run Build Tool Plug-ins → "+" → **TrideMaterials** (trust it when Xcode
   asks). At each build it turns the materials of the target's `.trd` files into Metal libraries for the
   iPhone; without it, the first run after an install compiles them on the phone (seconds of black screen
   and stutter). The first build takes about 20 s per scene, later builds skip what is already built. A
   `.trd` the app downloads at run time is compiled on the phone, as before.
   Scenes in your own Swift package instead of the app target: add the plug-in to that package target
   (`plugins: [.plugin(name: "TrideMaterials", package: "tride-ios")]`, the `.trd` files in its
   `resources`) and load them with `TrideKitScene.load(data, bundle: .module)` — the libraries land in
   the package's bundle, and only a scene given that bundle finds them.
5. Add a `.trd` to the app and show it:

```swift
import SwiftUI
import TrideKit

struct SceneView: View {
    @State private var scene: TrideKitScene?
    @State private var loadError: String?

    var body: some View {
        ZStack {
            if let scene {
                TrideSceneView(
                    scene: scene,
                    renderPolicy: .onDemand,
                    onError: { loadError = $0.localizedDescription }
                )
                .ignoresSafeArea()
            }
            if let loadError { Text(loadError) }
        }
        .task {
            guard let url = Bundle.main.url(forResource: "scene", withExtension: "trd") else {
                loadError = "scene.trd is not in the app bundle"
                return
            }
            do {
                let scene = try await TrideKitScene.load(Data(contentsOf: url))  // reads it off the main thread
                // Subscribe and write the first values here, before play(): the first step takes them.
                scene.play()
                self.scene = scene
            } catch {
                loadError = error.localizedDescription  // a broken file or a scene from a newer editor
            }
        }
    }
}
```

`TrideSceneView` connects the scene to its renderer itself; `onLoaded` / `onError` arrive outside the
SwiftUI update, so they may change `@State`. `play()` may be called as soon as the scene exists.
`onLoaded` says the first frame is ready to draw. The first time an app shows a scene its picture can come
seconds later. Keep a poster until `scene.frameStats()?.gpuFramesTimed` is above 0, no longer than 10 s; that first
time a heavy scene may still be dark or in part for a while. The lines are in [Docs/API.md](Docs/API.md), "The
picture on the screen".

Next: `scene.subscribeEvents { print($0.name) }`, `try scene.setBinding("work_elapsed", .number(value: 42))`,
`try scene.trigger("begin")` — in that order before `play()`, so the first step brings the initial events
and takes the first values (see "Order of calls and the first frame" in [Docs/API.md](Docs/API.md)).
`scene.subscribeDiagnostics { print($0) }` hears the problems a scene meets, each with a code where it has one
("Problem codes" there). Which Tride an app carries —
`TrideKitScene.buildInfo` (release, commit, `.trd` format); attach it to a bug report.

## Frame statistics: when to lower quality

`scene.frameStats()` (main thread) tells you whether the view showing the scene keeps up. It is `nil` while no
view shows the scene; a new view counts from zero. The counters only grow: read twice and take the difference over
the window you want.

```swift
var last = scene.frameStats()
// once a second, on the main thread
guard let now = scene.frameStats() else { return }
let before = last ?? now
last = now
let gpuBehind = now.framesDroppedByGpu - before.framesDroppedByGpu
let mainBehind = now.vsyncsMissed - before.vsyncsMissed
if gpuBehind > 3 { pixelScale = 2 }           // fewer pixels, or preferredFPS = 30, or render knobs off
if mainBehind > 3 { /* your own work on the main thread is too long */ }
```

| Field | Means |
|---|---|
| `framesDrawn` | Frames handed to Filament |
| `framesDroppedByGpu` | Frames Filament skipped because the GPU had not finished the ones before: **the GPU is behind** |
| `vsyncsMissed` | Display periods by which frames that were due came late: **the main thread is behind**. A `preferredFPS` that does not divide the screen's rate or a low one (30 on 120 Hz) is on time; an `.onDemand` view with nothing to draw counts nothing |
| `stepsLate` | Wakes that found the scene's background step unfinished (its own thread is behind) |
| `gpuMillis` | GPU time of the last frame Filament timed (median of its recent ones), ms; `nil` before three frames were timed |
| `gpuFramesTimed`, `gpuMillisTotal` | Frames Filament timed on the GPU, each once, and their GPU time added up, ms (`nil` until one was timed). A window's mean GPU time of a frame: the difference of `gpuMillisTotal` over that of `gpuFramesTimed` |
| `ticks`, `tickMillis` | The scene's ticks that reached the view and the time the core spent in them, ms, on whichever thread ticks (`tickOnce`, `advance`, `reset` not counted) |
| `targetFrameMillis` | The frame time the view aims at: `1000 × interval / refreshRate` for its `preferredFPS` on its display (an iPhone app without `CADisableMinimumFrameDurationOnPhone` is held at 60 Hz) |
| `resolutionScaleX`, `resolutionScaleY` | The scale dynamic resolution drew the last frame at; 1 when it is off |
| `adaptationLevel`, `adaptationReason`, `bottleneck` | Where the adaptive-load policy stands (below): its level (0 = nothing lowered), why (`.heat`, `.cpu`, `.gpu`, `.losses`, `.manual`), the side the losses of the last 2 s show. 0, `.none`, `.unseen` while it is off |

**Lower quality on `framesDroppedByGpu` and `vsyncsMissed`, not on `gpuMillis`.** `gpuMillis` is the GPU time at
the clock the GPU ran at, not spare capacity: the GPU's clock follows the load, so the same scene measured 7.2 ms
at 60 fps and 12.0 ms at 30 on an iPhone 13 Pro Max. With several views on one screen the view drawn second
carries its neighbour's GPU work inside its `gpuMillis` (+55–60 % on that iPhone): do not add the views' numbers.

**Measuring a scene.** For a frame-time table read `gpuFramesTimed` / `gpuMillisTotal` and `ticks` / `tickMillis`
twice and take the differences: every frame Filament timed counts once, so the mean is the frames' own, not a
sample of `gpuMillis`. A frame's GPU time arrives a few frames late: the last frames of a window count in the
next one. The same caveats hold: the GPU's clock, and the neighbour's work on a shared screen.

Device heat is not in these numbers: read `ProcessInfo.processInfo.thermalState` yourself (and its
`thermalStateDidChangeNotification`), or let the scene do it (below).

### Dynamic resolution

Instead of lowering quality yourself, let Filament draw the scene at fewer pixels while the GPU is behind:

```swift
scene.setRenderOverrides(TrideRenderOverrides(
    dynamicResolution: TrideDynamicResolutionOverride(enabled: true, minScale: 0.5, maxScale: 1)
))
// or TrideSceneView(scene: scene, renderOverrides: …)
```

- It goes both ways: on over a scene that has it off, off over one that has it on (the scene's scales stay for
  when you clear the knob). Scales are clamped as Filament clamps them: `minScale` within 1/1024…2, `maxScale`
  within `minScale`…2, each clamp said once (`subscribeDiagnostics`). The scene's quality setting stays.
- `temporalEffects: false` switches it off whatever `dynamicResolution` says.
- It aims at `targetFrameMillis` and reads the same GPU time as `gpuMillis`: use it on a screen with **one playing
  scene**. In a carousel play the item on screen and pause the others, or the second view shrinks for its
  neighbour's work.
- Where the GPU times no frame Filament keeps the full resolution; the scene says so once.
- Measured on an iPhone 13 Pro Max with the GPU overloaded 1.5–2 times (a busy scene at 6× its pixels, 60 fps):
  frames dropped 2–5 times fewer, yet the rate not held all the time and the scale moving within seconds. It
  does not replace a lower `preferredFPS` or `pixelScale` on a hot phone.

## The scene lowers its load when the phone heats up

A ready policy instead of your own quality table — one line, off by default:

```swift
scene.adaptation = .balanced   // .sharp, .smooth; .off (the default) is today's behaviour
scene.subscribeAdaptationChanges { change in analytics.log(change.level, change.reason) }   // optional
```

TrideKit reads the phone's heat (`ProcessInfo.thermalState`, at once on its change) and the view's frame losses
(the counters above) about once a second, the runtime's policy picks a level, and the scene applies it:

| Level | `.balanced` | `.sharp` (text, fine detail) | `.smooth` (scenes under a finger) |
|---|---|---|---|
| 1 | 30 frames a second | 30 frames a second | sharpness: the view's pixel scale to the floor |
| 2 | sharpness | costliest cloners recomputed every 4th step | costliest cloners |
| 3 | costliest cloners | simpler effects | simpler effects |
| 4 | simpler effects | sharpness | 30 frames a second |

- **Heat**: Nominal 0, Fair 1, Serious 2 and one more step every 2 minutes in Serious, Critical the whole ladder.
  **Losses**: 2 s of them step down one rung. Down at once, up one rung after 60 s steady and only once cooler.
  A rung the losses show would not help is skipped (late steps or missed vsyncs: the CPU, no sharpness rung;
  dropped GPU frames: no cloner rung). The scene's logic stays at 60 steps a second; the clone count never changes.
- **Ceilings and floors**: never above the view's `preferredFPS` (60 when unset) or `pixelScale` (the screen's
  when unset); the rates are divisors of 60. `scene.minFPS` and `scene.minPixelScale` are the floors (default: no
  rate floor, half the screen's scale and never below 1 — 1.5 on a 3x iPhone, 1 on a 2x screen).
- **Your own level**: `scene.adaptationLevel = 2` (debugging, or an app that decides itself); `nil` gives it back
  to the policy. Your render knobs (`setRenderOverrides`) stay on top.
- **Simpler effects**: noise and Curl fields drop their finest octaves where those change the result by at most
  5 % of its range, so the motion turns a little smoother; a Curl cloud rebuilds its paths once when the step comes
  and once when it goes. The cheaper bloom of this step is not built yet: the bloom stays as designed, and the log
  says so once.
- An app with its own quality table either drops it or keeps setting `preferredFPS` / `pixelScale`: they
  become the policy's ceilings.

## Sound the scene hears

A scene can move to the music your app plays: its Sound effectors and Sound fields, and any property it
binds to `audio.<input>.<probe>` (bloom strength, a scale, a colour), follow the sound. No microphone, no
permission. `attachAudioTrack(url:input:loop:)` plays a file the scene hears; `attachAudioPlayer(_:input:)` lets
it hear your `AVPlayer`, internet radio included; `attachAudioEngine(_:node:input:)` lets it hear a node of your
own `AVAudioEngine`, your effects included; `detachAudio(input:)` stops. See [Docs/API.md](Docs/API.md).

```swift
let track = try scene.attachAudioTrack(url: musicURL)   // input "music": TrideKit plays the file
try track.play()
try scene.attachAudioPlayer(radio, input: "radio")      // your AVPlayer; the app keeps driving it
```

## Pictures from the app

A scene can show your app's picture — the user's photo from the library, one the app downloaded — in the
places its author marked. In Tride Editor the author adds an **image input** (a binding of kind `image`,
e.g. `photo`) and binds it to the picture of an Image Texture; the picture already standing there is the
**placeholder**. The scene shows the placeholder until the app hands a picture over, and again when the
picture fails. The picture is the app's: it is never written into a `.trd`.

```swift
import PhotosUI
import SwiftUI
import TrideKit

/// The user's photo from the library in the scene's image input "photo".
struct ScenePhotoPicker: View {
    let scene: TrideKitScene
    @State private var item: PhotosPickerItem?

    var body: some View {
        PhotosPicker("Choose a photo", selection: $item, matching: .images)
            .onChange(of: item) { _, item in
                guard let item else { return }
                Task { @MainActor in
                    do {
                        try scene.imageLoading("photo")   // the scene sees 'loading'; the picture shown stays
                        let data = try? await item.loadTransferable(type: Data.self)
                        switch try await scene.setImage("photo", data: data ?? Data()) {
                        case .loaded: break                       // shown from the scene's next step
                        case .failed(let reason): print(reason)   // the placeholder is back
                        case .superseded: break                   // a later call for "photo" came first
                        }
                    } catch {
                        print(error)   // "photo" is no image input of this scene: the app's mistake, nothing changed
                    }
                }
            }
    }
}
```

- `setImage(_:data:)` takes JPEG, PNG, WebP or HEIC bytes; `setImage(_:cgImage:)` a picture you already
  have (upright: a `CGImage` has no orientation). Both end in `.loaded`, `.failed(reason:)` or
  `.superseded` — a later `setImage` / `imageLoading` / `clearImage` of the same input came first, so the
  scene never saw this picture.
- `imageLoading(_:)` says a picture is on its way before you have its bytes; `clearImage(_:)` takes the
  picture away (the placeholder shows); `imageInput(_:)` reads what the input shows now.
- A name that is no image input of the scene is the app's mistake: `setImage`, `imageLoading` and
  `clearImage` throw `TrideError.InvalidImage` (call them with `try`) and change nothing. A picture that
  cannot be read is not a throw: `setImage` ends `.failed(reason:)`.
- The scene's state machine reads the input's status — `empty`, `loading`, `loaded`, `failed` — and every
  change comes to `subscribeEvents` as the event `image.<input>` (`status`, `revision`, `width`, `height`,
  `reason`).
- Fill or fit is the author's: the Image Texture stretches the picture, fills the placeholder's
  proportions (cropped around the centre) or fits it whole with margins. The app passes any size.
- TrideKit decodes off the main thread, turns the photo by its EXIF orientation and scales it down to
  2048 px on the long side. While a new picture loads the previous one stays: no flash of the placeholder.

More in [Docs/API.md](Docs/API.md).

## The scene follows a scroll view

A scene can answer the scroll view it sits in — it declares a plain number input (say `boost`) and the app
binds what it measures to it: `.scrollSpeed` (how fast the scroll view moves, up or down alike, in screen
heights per second) or `.scrollPosition` (the scene's pass through the view, 0 as its top comes in at the
bottom, 1 as its bottom leaves past the top). Nothing watches your scroll view for you: report it with
`scroll(offset:extent:sceneTop:sceneHeight:)` once after loading and whenever it moves.

```swift
try scene.bindInput("boost", to: .scrollSpeed)   // after the scene is loaded; unbindInput("boost") lets go

// In your UIScrollViewDelegate, whose scroll view holds the scene's view in its content:
func scrollViewDidScroll(_ scrollView: UIScrollView) {
    let box = sceneView.convert(sceneView.bounds, to: scrollView)
    scene.scroll(offset: scrollView.contentOffset.y, extent: scrollView.bounds.height,
                 sceneTop: box.minY, sceneHeight: box.height)
}
```

`bindInput(_:to:mapping:)` takes a `TrideInputMapping` to pick the range, `boundInputs()` lists the
bindings, `dragAxes()` says whether the scene's drags also claim vertical swipes. A bound input belongs to
its source: `setBinding` on it throws until `unbindInput`. See [Docs/API.md](Docs/API.md).

## Transparent background

A scene whose environments show nothing somewhere (the editor's Environment group is empty, every
environment is hidden, or the shown ones are see-through) has a transparent background. `TrideSceneView`
sees it when the scene loads and makes its view non-opaque by itself (`isOpaque` false, a clear
background, a transparent swap chain); an opaque scene keeps an opaque view, as before. The app only
puts what should show behind the scene under `TrideSceneView`, in a `ZStack`, and gives the view no
`.background` of its own:

```swift
ZStack {
    LinearGradient(colors: [.white, .blue], startPoint: .top, endPoint: .bottom)
    TrideSceneView(scene: scene)
}
```

What a transparent background changes:

- depth of field is off (one warning);
- bloom glows only inside the objects' outlines; vignette and fog fall on the objects only;
- glass shows the scene's environments as it would over an opaque background (the bottom shown
  environment at full opacity), not the views under it;
- a scene whose shown opacity is keyed or driven by an input is transparent all the time, even while
  that opacity is 100 %.

## Example

`Examples/TridePlayer/TridePlayer.xcodeproj` → Run. It takes the package from this clone and the binaries
from the same release links. For an iPhone, pick your Team in Signing & Capabilities. "Open .trd…"
at the top opens a scene exported from Tride Editor (a file from Files); "Bindings" lists every value and
trigger of the open scene.

## Requirements and versions

- Xcode 26 (tested on 26.3; older versions not tested), a Mac with Apple silicon; iOS 17+, arm64 only:
  iPhone and the simulator on Apple silicon.
- macOS 14+: the same `TrideSceneView` draws in a Mac app (AppKit underneath; the mouse is the
  scene's pointer: press, drag, release, hover while the scene plays; no wheel or pinch yet). Universal:
  arm64 and x86_64 both link; Intel and AMD graphics are not tested. Apply `TrideMaterialsMacOS` (not
  `TrideMaterials`) to a Mac app target that bundles scenes.
- Other Linker Flags: no `-all_load`, and no `-force_load` of another static Rust library. The Tride
  runtime is a static Rust library with its own copy of the Rust standard library; forcing it into an
  app together with another such library fails on duplicate symbols. Plain linking and `-ObjC` are fine.
- From 0.26 a picture in a scene file larger than 4096 px on a side is not drawn (`setImage` scales its own).
  The editor of 0.26 makes such a picture smaller when the scene is opened: open it there and export it again.
- A scene saved by Tride 0.17 or later does not open in TrideKit 0.16.x (`TrideError.NewerFormat`:
  update Tride): the scene's environments are stored as a list since 0.17. Scenes of 0.16 and earlier
  open in 0.17 with the look they had.
- A scene opens in TrideKit of the same release or newer. In an older TrideKit, a scene from a newer
  editor that uses something TrideKit does not know does not open ("newer format": update Tride); any
  other scene from a newer editor opens with a warning that part of it may not show. Take the editor of
  the same release number from `tride-editor`.
