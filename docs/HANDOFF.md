<!-- 2026-11-19 -->
# Wave Browser — project handoff

## Goal
Build a fast, stable desktop replacement for Freefly's **Wave Player** (Flutter desktop: macOS, Windows, Linux).
The owner has a Freefly Wave high-speed camera and uses it for his slow-motion channel. He grades and edits in other software, so this app does **not** need colour tools. The priorities are:
1. Browse clips fast and never crash. No auto-play when a clip is opened or a drive is plugged in.
2. Thumbnails, plus scrubbing through every frame.
3. **Trimmed offload**: copy only a frame range (in/out points) to disk in the camera-native format. Copying whole clips is usually pointless (they run to hundreds of GB).
4. Done: half- and full-resolution decode, H.264 export. Later: image sequences / ProRes / H.265 via ffmpeg, dark-frame correction.

House rule for code files: the first line is a date-stamp comment `// YYYY-MM-DD` (or appended at the end of line 1 if that line must be code). Update the stamp to today's date on every edit.

## Where the format comes from (important)
Wave started as Shane Colton's personal camera project; Freefly later commercialised it with his company Keiryou.
His original firmware and FPGA source is public under the **MIT licence**: https://github.com/coltonshane/WAVE-Vivado (last updated Nov 2021, unmaintained).
- `base_cmd.vitis/WAVE/src/frame.h`: clip and frame header structs. They match real 2026 files byte for byte.
- `base_cmd.vitis/WAVE/src/hdmi.c`, `hdmi_dark_frame.c`: how the preview decoder picks codestreams, bit-discard counts and LL2 pixel order.
- `base_cmd.srcs/sources_1/ip/HDMI_1.0/src/`: hardware **decoder** (`decoder_4x16.v`, `dequantizer_4x16.v`, `decompressor.v`, `idwt26_h2.v`, `idwt26_v2.v`, `clarke_inv.v`, `dark_frame.v`).
- `base_cmd.srcs/sources_1/ip/Encoder_1.0`, `Wavelet_S1_1.0`, `Wavelet_S2_1.0`: the encoder side, needed to work out the stage-1 (full-res) decode.
- Blog with the theory: http://scolton.blogspot.com/2019/10/real-time-wavelet-compression-for-high.html (2/6 wavelet = PyWavelets "rbio1.3", integer lifting).
MIT licence: commercial use and distribution are allowed. Keep Shane's copyright and licence notice in the app. Do not use Freefly/Wave branding; "works with Freefly Wave footage" is fine. A patent search has not been done yet.

## On-disk layout (camera SSD mounts read-only over USB)
```
/c0040/c0040.kwi          131,584 B   clip index / header + calibration tables
/c0040/f000000.kwv        ~1 GB       frame chunks, f000000..f0000NN
```
Sample footage on the owner's Mac: `/Users/adaminion/Movies/wave1113` (clips c0040–c0061).

### .kwi (clip file)
Starts with the 512 B `ClipHeader_s` (see frame.h): `"WAVE HELLO!\n"`, version, u16 w, u16 h, f32 fps, f32 shutterAngle, f32 colorTemp, gain, 5600K/3200K colour matrices, HDR kneepoints, CMV12000 sensor settings.
Seen: 2048×1024 @ 1548 fps, 2048×512 @ 2955, 2048×640 @ 2408; shutter 360/270; 5600 K.
After that: two big tables of int16 values (0x200–0xE205 and 0x10200–0x1E205), most likely dark-frame / fixed-pattern-noise calibration (dark rows/cols). Not decoded yet.

### .kwv (frame chunks)
A chunk is a run of frames. Each frame = 512 B `FrameHeader_s` + 16 codestream slices written back to back (cs0..cs15, each `csSize[i]` bytes). Next frame offset = off + 512 + sum(csSize). Frames are not split across chunks (to verify).
FrameHeader_s (little-endian), offsets:
- 0x00 char[12] "WAVE HELLO!\n"
- 0x0C u32 nFrame (frame number, increments by 1)
- 0x10 u32 nFrameBacklog
- 0x14 u64 tFrameRead_us (sensor read timestamp, µs; delta ≈ 1e6/fps)
- 0x1C u64 tFrameWrite_us
- 0x24 u32 csFIFOFlags (bits 16+i = extra 64-bit discard for codestream i)
- 0x28 u16 w, 0x2A u16 h
- 0x30 u32 q_mult_HH1_HL1_LH1 (hi16 = HH1, lo16 = LH1/HL1), 0x34 u32 q_mult_HH2_HL2_LH2
- 0x40 u32 csAddr[16] (camera RAM addresses; continuous: addr[k+1] = addr[k] + size[k])
- 0x80 u32 csSize[16]
- 0xC0 u16 csFIFOState[16]
- 0xE0 s8 tempPS, tempPL, tempCMV, tempSSD

**Codestreams are continuous across frames**: concatenating codestream i's slices from consecutive frames gives one continuous bitstream. A frame's data for stream i starts at (its slice start)*8 + bitDiscard_i bits, where bitDiscard_i = csFIFOState[i] + ((csFIFOFlags >> (16+i)) & 1) * 64. Some data for frame N therefore lives in frame N+1's slice, so decoding frame N needs frame N+1 (or the next chunk's first frame at chunk ends).

Codestream map (from hdmi.c): cs0 = LL2, cs1 = LH2, cs2 = HL2, cs3 = HH2. cs4..cs15 = stage 1: LH1 (G1, R, B, G2), HL1 (same order), HH1 (same order).

## Decoding status
- **LL2 (1/8 scale preview): working.** See `ll2.py` / `kwv.py` (Python + numpy prototype).
  - LL2 is raw packed 10-bit, LSB-first, not entropy-coded. Per row: 10 bits × 4 colours × wLL2 pixels; wLL2 = w>>3, hLL2 = h>>3.
  - Start bit = stream start of frame + bitDiscard_0 + 10 × pxDiscard, where pxDiscard = 3328 in 2K mode and 6336 in 4K mode.
  - Pixel order in a row (2K): xs = (x + wLL2 - 1) % wLL2; offset = xs[1:0] | xs[7:6]<<2 | colour<<4 | xs[5:2]<<6. For 4K, xs[8:7] and xs[6:2] (see bitOffsetInLL2 in hdmi_dark_frame.c).
  - The 4 colour fields are the Bayer channels (R, G1, G2, B per firmware naming; the TODO in the source says the order may not match the Bayer grid).
  - Verified on c0042: a correct image. The bottom row may be slightly off.
- **Half-res (LL1): working** (`lib/wave/ll1.dart`, verified on real 2K and 4K clips). LL1 is w/4 x h/4 per colour field (512x256 for 2048x1024, 1024x768 for 4096x3072).
  - cs1 = LH2, cs2 = HL2, cs3 = HH2: groups of 4 values with the VLC from `decoder_4x16.v` (prefix = trailing ones of the low byte: 0 ones -> all zero, 1 -> 2 bits, 2 -> 3, 3 -> 4, 4 -> 5, 5 -> 6, 6 -> 8, 7 -> 10, 8 -> 14; values two's complement, LSB-first after the prefix). Dequantise: out = (q * (65536 / q_mult) + (q < 0 ? 255 : 0)) >> 8, q_mult from frame header 0x34 (low 16 bits HL2/LH2, high 16 bits HH2).
  - Same row layout and start margin as LL2 (3328 values in 2K, 6336 in 4K; decode through them, do not skip). A margin 8 values off visibly breaks the picture, so the margin is exact for all four streams.
  - Reconstruction: vertical inverse on columns (LL2 + LH2 and HL2 + HH2), then horizontal inverse (L + H). Lifting: D' = D - ((S[n-1] - S[n+1] + 2) >> 2); Xeven = S - (D' >> 1); Xodd = Xeven + D'. Frame edges are clamped. Colour fields: R, G1, G2, B; neutral preview = R, (G1+G2)/2, B with gamma 2.2.
  - `lib/wave/video_export.dart` pipes LL1 frames into ffmpeg (H.264 mp4, one video per marked range).
- **Full-res (stage 1): working** (`lib/wave/full.dart`, checked on every clip size seen: 2048x256..1536 and 4096x1920..3072).
  - cs4..cs15 are LH1 (cs4-7), HL1 (cs8-11) and HH1 (cs12-15), colour order within each group G1, R, B, G2 (from `Encoder_v1_0.v`). Same VLC and dequantiser as stage 2; quantiser multipliers from frame header 0x30 (low 16 bits HL1/LH1, high 16 bits HH1).
  - Each stream is one colour, w/4 x h/4 values per frame (131072 in 2K, 786432 in 4K, exactly one frame per slice window). Row of w/4 values; position i in the row -> column: bits 1:0 stay, bits 4:2 become the top three column bits (8:6 in 2K, 9:7 in 4K), bits 8:5 (9:5 in 4K) the remaining middle bits. No 1-column wrap shift (unlike LL2).
  - Start margin: 1184 values in 2K, 2144 in 4K (the tail of the previous frame; decode through them). Found by maximising sharpness of the reconstruction; row offsets one row away give visible stripes. Same for all heights.
  - Reconstruction: the same inverse 2/6 stage as stage 2, applied to LL1 (from stage 2) + LH1/HL1/HH1, giving each colour field at w/2 x h/2. The four fields interleave into the raw Bayer mosaic; cell layout B G2 / G1 R (chosen by minimising colour fringes; weak evidence, a vertical or horizontal flip would only shift fringes by one pixel). Bilinear demosaic to w x h, then the same colour pipeline as LL1.
  - Speed in Dart (8 cores): about 40 frames/s for 2K clips, 7 frames/s for 4K clips (export).
- Colour (working, `rgbaFromDoubled` in `lib/wave/ll2.dart`): black level per colour from the first frame (0.1% level, no dark frame yet), then the clip's own 3x3 matrix from the .kwi header (m5600K at 0x24, m3200K at 0x48, 9 floats each: RtoR, GtoR, BtoR, RtoG, ... blended by colorTemp as in `hdmi_lut1d.c`), exposure x0.85, then the camera's G18M3 display curve (gamma 1.8 with linear toe). Checked against a Wave Player export of the same frames (mean abs error about 10/255, matching mean colours). The dark frame is still not applied, so deep shadows can drift slightly red.

## Suggested app architecture
- Flutter UI. Native decoding (Rust or C via FFI, or Dart isolates for the LL2 preview since it's just bit unpacking). GPU shader later for full-res playback.
- Index chunks by scanning frame headers: read 512 B, jump by sum(csSize). Never read whole files.
- Trimmed offload = new folder with a rewritten .kwi + only the needed frames (+1 extra frame on each side for the continuous-stream/discard dependency). Check against Wave Player's own camera-native export (v1.3.0+) so the result opens in Wave Player.

## Paused-frame full-res view (0.0.11+15)
Scrubbing and playback show the LL2 preview. Once the playhead has rested 250 ms
(and nothing is playing), `clip_page.dart` decodes that frame at full resolution
(`decodeFrameFull`, own isolate, own black level from the first full decode) and
swaps it in; moving the playhead drops it again. The status line says which is shown.

## Export dialog, folder panel, clip cards, playback start (0.1.1+18)
- A "dead" clip (shows a picture, will not scrub or play) reported on 2026-11-23 was a
  one-frame export: I and O pressed on the same frame of the source clip. The export
  writes the range plus one spill frame, so such a folder holds 2 frames. The confirm
  dialog (`ExportConfirmDialog` in `export_flow.dart`) now lists ranges shorter than
  `kShortRangeFrames` (24) in a warning box and its button reads "Export anyway".
- The confirm dialog is `scrollable`, so it no longer overflows a small window. Do not
  put a `SegmentedButton` inside a `Wrap` in a dialog: its dry layout reads the real
  constraints and layout throws. Rows in a `FittedBox` are used instead.
- Export destination: `pickDestinationFolder` (`folder_picker.dart`) calls the app's own
  `NSOpenPanel` on macOS through the `wavewiz/folders` channel registered in
  `macos/Runner/MainFlutterWindow.swift`, with `canCreateDirectories` (New Folder
  button). The file_picker plugin's folder panel has none; it remains the fallback and
  is still used for "Open folder". Native change: needs a full rebuild, not a hot restart.
- Clip cards (`ClipCard`): total size as a badge on the thumbnail (bottom left), details
  below in a `Wrap` so nothing is cut off on narrow cards.
- Playback: `advancePlayhead` stops only at the end being played towards. A ticker's
  first tick has dt = 0, so the old either-end rule made Space/L from the first frame
  (and J from the last) do nothing.
- Thumbnails use a frame that has a successor where the chunk has one (the tail of a
  frame's data is in the next frame's slice).
- `test/ui_test.dart` covers all of the above except the native panel itself.

## Names when exporting from an exported clip (0.1.2+19)
An exported folder is named prefix-date-time-fps-clip-number. Exporting from it again
used to repeat all of that (`wavewiz-261121-0757-2032fps-wavewiz-261120-1816-2032fps-c0011-01-01`).
`shortClipName` (`offload.dart`) now drops everything up to and including the fps part of
the source name, giving `wavewiz-261121-0757-2032fps-c0011-01-01`. `exportClipNames`
keeps the full source names for clips of one export that would otherwise share a short
name (the same camera clip number from two shoots in one folder).

## Elapsed time and estimate in progress dialogs (0.1.3+20)
The video export and offload dialogs show "Elapsed … · about … left" (`fmtElapsedEta`,
`export_dialog.dart`), refreshed every second; the clock stops when the job finishes. The
estimate is linear from progress so far and appears after 3 s. Video export may speed up or
slow down between clips (different resolutions), so treat it as rough.

## Stale thumbnails after a new shoot (0.1.4+21)
`ThumbnailService` cached by the first chunk's path only. The camera reuses folder names
(`c0000`, …), so reopening the card after a new shoot showed the old pictures. The key now
includes the clip id (name, size, chunk count, header hash). The clip list itself was
always rescanned on open.
