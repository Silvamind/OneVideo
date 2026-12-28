# OneVideo

OneVideo is a lightweight macOS editor that turns photos and video clips into a single movie. Mix iPhone HDR footage, gain-map photos and SDR media on one timeline, add a soundtrack and export locally.

## Build and run

Use macOS 15 or later with a recent macOS SDK, the Swift compiler, Metal and hardware video encoding. The app uses Apple frameworks and has no third-party dependencies. The interface is in Traditional Chinese.

```sh
git clone https://github.com/Silvamind/OneVideo.git
cd OneVideo
./build.sh
open OneVideo.app
```

The build script compiles for the current Mac's architecture and creates an ad hoc signed app in the project directory.

## Create a video

1. Drag files into the window, press **Command-O**, or select items from Photos. The timeline follows import order.
2. Drag thumbnails to reorder clips. Set the duration for all photos or one at a time. Videos play at their original speed and full length unless trimmed.
3. Choose an aspect ratio, adjust framing and select a transition. Press **Space** to preview.
4. Optionally add a local soundtrack with **Command-Shift-M**. Adjust the preview volume independently of export loudness.
5. Select the resolution, frame rate and dynamic range. Press **Command-E** to export.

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

## Tests

```sh
./build.sh test
```

The test suite generates temporary fixtures, exports movies and reads them back to check frame timing, slide motion, HDR highlights, audio sync and loudness. It requires access to Metal, hardware encoders and audio playback. Hardware support varies by Mac.

Run `./build.sh test --stress` for longer timelines, or pass a local media path to `./build.sh test` to include an additional input.
