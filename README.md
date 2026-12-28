# OneVideo

OneVideo is a lightweight macOS editor that turns photos and video clips into a single movie. Mix iPhone HDR footage, gain-map photos and SDR media on one timeline, add a soundtrack and export locally.

![OneVideo previewing a sunset over a mountain lake with eight photos on the timeline and 4K output at 120 fps](docs/OneVideo.png)

## Hardware-Accelerated Architecture

OneVideo uses the GPU for image processing and dedicated video hardware for encoding. The Apple silicon build of v1.4 is about **2.7 MB** and has **no third-party dependencies**.

### Metal GPU Rendering

- A Metal-backed `CIContext` processes HDR in linear Rec. 2020 with 16-bit floating-point precision per channel.
- The preview reuses an `MTLCommandQueue` and submits an `MTLCommandBuffer` for each redraw. Core Image renders directly into the drawable texture of an `MTKView`.
- The view uses an `rgba16Float` pixel format and enables Extended Dynamic Range (EDR) on its `CAMetalLayer` for supported displays.

### High-Performance Media Pipeline

- AVFoundation uses VideoToolbox hardware encoders for HEVC Main 10 for HDR and HEVC or H.264 for SDR.
- A `CVPixelBufferPool` recycles IOSurface-backed buffers. The exporter renders each photo once and reuses it across frames.
- Separate audio and video queues let both streams progress concurrently.

### Advanced Motion Processing

- Smooth slides use raised-cosine ramps to ease into and out of motion. Motion blur varies with slide speed.
- A custom Core Image kernel samples up to 16 positions per frame from the same pair of images, avoiding repeated video decoding and photo scaling.
- `CADisplayLink` synchronizes preview with the display. Export computes slide positions at the selected frame rate, up to 240 fps.

## Build and run

Use macOS 15 or later with a recent macOS SDK, the Swift compiler, Metal and hardware video encoding. The interface is in Traditional Chinese.

```sh
git clone https://github.com/Silvamind/OneVideo.git
cd OneVideo
./build.sh
open OneVideo.app
```

The build script compiles for the current Mac's architecture and creates an ad hoc signed app in the project directory.

## Export options

| Setting | Options |
| --- | --- |
| Resolution | 720p, 1080p or 4K, adjusted to the selected aspect ratio |
| Frame rate | 24, 25, 30, 50, 60, 120 or 240 fps |
| HDR | 10-bit HEVC in HLG or Dolby Vision Profile 8.4 on supported hardware |
| SDR | HEVC or H.264 |
| Transitions | Smooth slide, original slide, dissolve or cut |
| Audio | AAC stereo at 48 kHz, optional looping music and per-clip mute |

**HDR.** Auto mode selects HLG when the timeline contains HDR material. OneVideo reads HEIC and JPEG gain maps, including Rec. 709 and Display P3 base images. If a gain map cannot be restored, the app reports the SDR fallback.

**Motion.** A full smooth slide lasts 0.5 seconds, giving 60 transition frames at 120 fps and 120 at 240 fps. Short clips use shorter transitions. The renderer samples the slide at the export rate and keeps source video at its original speed. Preview smoothness depends on the display refresh rate.

**Sound.** The soundtrack target ranges from −40 to −10 LUFS and defaults to −20 LUFS. OneVideo measures the music used on the timeline before mixing in the original video audio. The final readout includes both. The preview slider only affects local playback.
