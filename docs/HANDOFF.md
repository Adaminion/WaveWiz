<!-- 2026-11-28 -->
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
After that: two 64 KiB `DarkFrame_s` tables (`hdmi_dark_frame.h`) at 0x200 and 0x10200, a cold and a warm dark frame: `row[3072]` then `col[4096]`, each entry four int16 (G1, R1, B1, G2), then u16 offsetBot, u16 offsetTop, s8 temp (°C). Decoded in `lib/wave/dark_frame.dart`, see "Black level and look" below.

### .kwv (frame chunks)
A chunk is a run of records. Each record = 512 B `FrameHeader_s` + 16 codestream slices written back to back (cs0..cs15, each `csSize[i]` bytes). Next record offset = off + 512 + sum(csSize). Records are not split across chunks (to verify).
**A record is not always one frame.** At full height it holds one sensor frame; at reduced heights it holds several, back to back in every codestream (see "Several sensor frames per record" below). The firmware source and this document say "frame" for the record in many places; where it matters the text says which is meant.
FrameHeader_s (little-endian), offsets:
- 0x00 char[12] "WAVE HELLO!\n"
- 0x0C u32 nFrame (number of the record, increments by 1 per record)
- 0x10 u32 nFrameBacklog
- 0x14 u64 tFrameRead_us (sensor read timestamp, µs; delta ≈ frames per record × 1e6/fps)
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
  - Each stream is one colour, w/4 x h/4 values per frame (131072 at 2048x1024, 786432 at 4096x3072). Row of w/4 values; position i in the row -> column: bits 1:0 stay, bits 4:2 become the top three column bits (8:6 in 2K, 9:7 in 4K), bits 8:5 (9:5 in 4K) the remaining middle bits. No 1-column wrap shift (unlike LL2).
  - Start margin: 1184 values in 2K, 2144 in 4K (the tail of the previous frame; decode through them). Found by maximising sharpness of the reconstruction; row offsets one row away give visible stripes. Same for all heights.
  - Reconstruction: the same inverse 2/6 stage as stage 2, applied to LL1 (from stage 2) + LH1/HL1/HH1, giving each colour field at w/2 x h/2. The four fields interleave into the raw Bayer mosaic; cell layout B G2 / G1 R (chosen by minimising colour fringes; weak evidence, a vertical or horizontal flip would only shift fringes by one pixel). Bilinear demosaic to w x h, then the same colour pipeline as LL1.
  - Speed in Dart (8 cores): about 40 frames/s for 2048x1024 clips, 7 frames/s for 4096x3072 (export); 120 frames/s at 2048x576.
- Colour (working, `rgbaFromDoubled` in `lib/wave/ll2.dart`): black level from the clip's dark frames, then the clip's own 3x3 matrix from the .kwi header (m5600K at 0x24, m3200K at 0x48, 9 floats each: RtoR, GtoR, BtoR, RtoG, ... blended by colorTemp as in `hdmi_lut1d.c`), exposure x0.85, then the camera's G18M3 display curve (gamma 1.8 with linear toe) with a black floor, a highlight shoulder and white for clipped green. See "Black level and look" below.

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

## Transport buttons, no stop after offload, black level and look (0.1.5+22)
- **Transport row** under the timeline (`_transport` in `clip_page.dart`): previous clip, play
  backwards, step back, play, pause, stop (pause + first frame), step forward, next clip. Same
  actions as the keys; the row sits in an `ExcludeFocus`, so a click never takes keyboard focus.
  `ClipPage` gets the folder's clip list (`clips`) from `ClipCard`; previous / next swap the page
  with `pushReplacement` and no animation, so Back still returns to the folder.
- **Offload followed by video export**: `showExportDialog(..., autoClose: true)` closes itself
  when the copy succeeds and the video dialog opens at once, with a "✓ Camera files: N folders,
  size" line. A failed or cancelled copy still waits for Close. Offload alone is unchanged.

### Black level and look
Reported: lifted purple blacks next to Wave Player (background about 60/26/40 of 255 instead
of 11/11/11), brighter towards the right of the frame.
- Cause: the black level was the 0.1% level of the first frame, one number per colour. True
  black is far above that (raw about 110 of 1023 where the estimate said 50 to 70) and it is not
  flat: the sensor has a column pattern (about 70 on the left, 120 on the right in 2K) and a
  smaller row pattern.
- Fix (`lib/wave/dark_frame.dart`): `DarkPair.parse` reads the two dark frames from the .kwi;
  `blackMap` blends them by the sensor temperature of the clip's first frame (frame header
  0xE2, tempCMV; `w = (T - cold) / (warm - cold)`, T limited to 0..70 as in
  `hdmiDarkFrameCreate`) and gives a level per picture row and column. The tables cover the
  4096 x 3072 sensor: columns map across the full width (2 table columns per pixel in 2K),
  rows are centred (`yStart = (3072 - h * 4096 / w) / 2`). After row + column are subtracted,
  black is a flat pedestal of 64 (`kBlackPedestal`; measured 60 to 66 on eight 2K clips at
  two gain settings and sensor temperatures of 28 to 43 °C, standard deviation 1 to 2 where
  the raw picture had 6 to 8). 4K follows the firmware source. Looked at on 2026-11-28 on
  three 4K clips (4096x3072 and 4096x704): the darkest areas sit at 11 to 14 of 255 with no
  left-right gradient. Not compared with a Wave Player export of a 4K clip.
- `ClipInfo.blackMap(imgW, imgH)` loads and keeps the map per picture size; the clip page,
  the paused full-res view and video export pass it to the decoders, thumbnails load it in
  their worker (`decodeThumbnail(kwiPath:)`). Without dark frames the old estimate is used
  (`estimateBlack`).
- Look, fitted pixel by pixel to Wave Player "Wave COLOR 1" exports of the same clips
  (`~/FOOTAGE/2026-11-27`, clips c0000-01 and c0010-01): mid-tones already matched with
  exposure 0.85 and G18M3. Added to the curve (`_displayCurve`, constants in `ll2.dart`):
  a soft black floor of 11/255 that fades out by 0.051 exposed linear, an exponential
  shoulder above 0.75 of the output range, and a push to white as raw green nears clipping
  (1700..2020 doubled units). Without the last one blown highlights are pink: the matrix row
  for green sums to 0.92, so a fully clipped pixel has red and blue at 1 and green below.
- Result against the native export, full resolution: mean absolute error 27.9 -> 2.7 of 255
  (c0000-01) and 31.9 -> 3.2 (c0010-01); background 12/12/12 against 13/12/13. Left over: blue
  in dim warm areas is about 6 lower than native. Colour stage time is unchanged (21 ms per
  2K frame).
- Wave Player cuts 8 rows (6 from the top and 2 from the bottom of our decode, see "Edge rows"
  below) and numbers sensor frames, see next.

## Several sensor frames per record (0.1.6+23)
At reduced heights one record (512 B header + 16 codestream slices) holds more than one
sensor frame, back to back in every codestream. Up to 0.1.5 the app took a record for a
frame and decoded only the first one, so at those heights the preview, the frame count, the
"real time" figures and the H.264 export had every 2nd, 3rd, 4th or 6th frame only. Camera-
file offload was never affected (it copies whole records). Found because Wave Player's frame
numbers for the same folders were 2x and 6x ours.

Facts (30 clips, half a million records):
- Frames per record is constant within a clip: 1 at 2048x1024, x960 and 4096x2048, x3072;
  2 at 2048x640 and x576; 3 at 2048x512; 6 at 2048x256; 4 at 4096x704. That is
  `floor(3w / 4h)`: as many frames as fit a height of three quarters of the width.
- It shows in the header: `csSize[0]` is exactly that many times the LL2 size of one frame
  (`5 * (w/8) * (h/8)` bytes, LL2 is raw). `framesPerRecord` (`kwi.dart`) uses this, not the
  formula; the formula is only the fallback when the first chunk cannot be read.
- `nFrame` counts records; `tFrameRead_us` advances by frames-per-record frame times.
  The clip header's fps is the sensor's frame rate, so times are frames / fps.
- Frame k of a record: in LL2 it starts `k * 40 * (w/8) * (h/8)` bits after the first; in
  the variable-length streams it simply follows frame k-1 (`4 * (w/8) * (h/8)` values per
  frame in every stream: four colours of w/8 x h/8 in stage 2, one of w/4 x h/4 in stage
  1). The start margins (3328 / 6336 values in stage 2, 1184 / 2144 in stage 1) come once,
  at the start of the record. The quantisers in the header apply to all its frames.
- Order in time is frame 0, 1, 2, ... then the next record (checked against Wave Player on a
  moving stretch of a 5411 fps clip, native frame n -> ours n, step by step across records).
- Frames at any place in a record match Wave Player's export as well as the first does:
  mean absolute error 3.3 of 255 for all six places (2048x256), 2.9 for both (2048x576).

Code:
- `ChunkIndex.subs`, set by `scanChunk` from the first record's header. `ClipIndex` counts
  frames: `frame(g)` gives a `FrameRef` with `sub` (place in the record), `after(g)` the
  record after g's (the end of a record's data is in the next record's slice; this replaces
  "frame g + 1" as the decoders' `next`), `records(a, b)` the records of a range plus the
  one after, `runs(a, b, spill:)` the same as byte runs for copying.
- LL2: `ll2StartBit` / `readLl2Stream` read from the byte the frame starts in;
  `decodeLl2Frame` reads and decodes.
- LL1 and full: `RecordReader` (`ll1.dart`) takes frames out of a record in order (`ll1()`,
  `readMosaic(reader)` in `full.dart`), `skip(n)` passes over frames without decoding
  (`skipVlc`, a table lookup per group of four values). `decodeLl1` / `decodeMosaic` take
  `sub:`. Going straight to frame k costs a pass over the k frames before it.
- Video export (`video_export.dart`): `VideoItem.refs` is now one entry per record, with
  `subs` and `first` (place of the first frame in refs[0]). Workers decode whole records,
  about four frames per batch, and get only their own records (`_Job`): the old code copied
  the whole reference list to the isolate for every batch. Measured, full resolution,
  2048x576: 120 frames/s (was 104).
- Offload copies whole records, so a range that starts or ends inside a record brings the
  record's other frames along (plus the record after the range, as before).
- Marks (`wavewiz.json`) are in frames and saved with `"unit": "frame"`. Entries without it
  are from before and count records: `AppStore.loadMarks(framesPerRecord:)` converts them
  on load (start * n, end * n + n - 1), `ClipMarks.of(clip)` passes `ClipInfo.subFrames`.
- Clip page: the status line shows the camera's record number and the place in the record
  (`camera #1234·2`) where a record holds several frames.
- Tests: `test/subframe_test.dart` (index, marks, every frame of a record at each size on a
  2K and a 4K clip, offload, export) and one clip-page test in `ui_test.dart`.

Test footage of 2026-11-28 (`~/Movies/wavewiz tests/261128`, a slate and a flip clock):
c0000 4096x3072 150 fps, c0001 4096x704 150, c0002 2048x960 360, c0003 and c0004 2048x512
360, c0005 2048x640 2408, c0006 4096x3072 300 (shutter 90), c0007 2048x512 2955.

## Edge rows cut from video exports (0.1.7+24)
Video frames are now the picture Wave Player exports: rows 6 .. h-3 of the full-resolution
decode (`kCropTop` 6, `kCropBottom` 2, `videoCrop` / `videoSize` in `video_export.dart`), so a
2048x576 clip gives 2048x568 as it does there. Half-res video loses one row at the top and
one at the bottom. The confirm dialog shows the cut size and says so. The clip page hides the
same rows from 0.1.8 on (next section).

Why those rows (measured 2026-11-28, mosaic rows of the same Bayer parity correlated):
- **The last two rows of a decoded frame are the first two rows of the next frame.** On a
  static scene they match the top rows (0.96 to 0.99) better than the rows just above them
  (0.84 to 0.97). So a frame's window in the streams starts at its sensor row 2 and ends
  with rows 0 and 1 of the frame after: our row r is true row r + 2. Two sensor rows are one
  row of a colour field, which points at the camera's stage-1 vertical wavelet pairing rows
  one field row late (an inference from the pictures, not read in the firmware source).
- **The first two rows are damaged** (correlation with the rows below 0.34 and -0.54 where
  the rest has 0.95 and more): at the top the encoder used the frame before as neighbour,
  the decoder clamps.
- **Wave Player's row y is our row y + 6** (best offset against its exports of c0000-01 and
  c0010-01 inside a detailed region: correlation of vertical edges 0.675 at 6, 0.658 at 5,
  0.653 at 7; the same from the luma error). So it drops the true first 8 rows of a frame
  and nothing at the bottom. With the 6 / 2 cut our exported mp4 and its mov line up at
  shift 0 on both clips.
- At a quarter size the stage-1 shift does not exist, but the last row is half this frame's
  bottom and half the next frame's top, and the first has the clamped edge: one row each.
- Not done: moving the two rows to where they belong (top of the next frame). Nobody needs
  them while Wave Player's area is the target.

Cost of the cut in exports (same 2048x576 clip, full resolution, 1200 frames, three runs
each, alternating): 117.5 frames/s before, 114.8 with it, about 2.5 % (one copy of the
frame). Do not replace that copy with a `Uint8List.sublistView`: frames then reach ffmpeg at
47 frames/s (measured; views take a slow path on the way to the pipe).

## Edge rows hidden on the clip page (0.1.8+25)
The clip page shows the picture area of the video export: sensor rows 6 .. h-3.
- `FrameView` (`ui/frame_image.dart`) replaces the `AspectRatio` + `RawImage` of the page. Its
  box has the shape of the cut picture, w : (h - 8). The image is drawn with
  `BoxFit.fitWidth`, so one that still has the edge rows overflows the box, and an alignment
  of 2 * top / (top + bottom) - 1 (0.5 for 6 and 2) splits what is left out between top and
  bottom. Nothing is decoded or copied differently for the preview.
- The LL2 preview keeps all its rows (an eighth of the height: the 6 + 2 rows are parts of
  its first and last row) and is cut by the box alone, at drawing time.
- The full-resolution picture of the paused frame is made without the rows
  (`toUiImage(im, top:, bottom:)`), so no trace of the next frame's rows can blend into the
  last line shown when the picture is scaled down. Here a `Uint8List.sublistView` is right:
  `decodeImageFromPixels` copies the pixels once either way (2048x576: 0.14 ms with the view,
  0.16 ms whole, 1.0 ms with a copy first).
- Both pictures cover the same sensor rows, so nothing moves when the full-resolution one
  replaces the preview.
- Measured offscreen (software drawing in `flutter test`, not the GPU of the real window):
  drawing a frame costs the same before and after (preview 256x72 into 1400 px: 3.33 ms and
  3.28 ms; full 2048x576: 6.1 ms and 6.0 ms).
- Thumbnails on the folder page are unchanged (every row of the LL2 picture).
