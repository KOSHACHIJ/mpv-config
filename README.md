# Personal [mpv](https://github.com/mpv-player/mpv) configuration for macOS
[Installation](docs/Installation.md) · [Keyboard shortcuts](docs/Controls.md) · [Wiki](docs/Home.md) · [Troubleshooting](docs/Troubleshooting.md) 

This config only for Mac users with M-series chip and Apple Display. Tested on macOS 26 with [latest nightly build](https://nightly.link/mpv-player/mpv/workflows/build/master).

It pairs a quiet [uosc](https://github.com/tomasklaen/uosc) interface with source-aware scaling, SDR ambient light correction and HDR profiles for an XDR display.                                          

## Try it on one file

Use a recent **mpv 0.42 series** build with Lua, `gpu-next`, Vulkan, `macvk` and AVFoundation. The bundled Ziggy helper targets macOS arm64. From the repository root or the directory containing the extracted `mpv` folder, run the following command.

```sh
mpv --config-dir="$PWD/mpv" --terminal=yes "/path/to/video.mkv"
```

This selects the bundled settings for one session. Press **Shift+d** to see the source decision, **d** to compare presets and **Ctrl+d** to restore automatic selection. Press **i**, then **2** to inspect the actual render passes. Press **q** to quit.

**Before installing**, review the [installation and privacy notes](docs/Installation.md). This setup opens in fullscreen, replaces the built-in key map, favors Japanese audio and Ukrainian subtitles, and keeps local playback and clipboard history. uosc delete actions bypass Trash by default.

## What happens to a frame

The player makes two decisions. The Lua script picks a **source preset** when a video track loads. The renderer picks a **scaling path** from the actual image and output sizes. A Blu-ray file can select Standard and still skip the neural network entirely.

| Step | What it does | When it runs |
| --- | --- | --- |
| [Edge-aware hdeband](docs/Edge-aware-debanding.md) | Smooths small steps in gradients while checking for thin lines and local extrema. | First, on the available image planes |
| [ArtCNN and RAVU](docs/Luma-scaling.md) | Uses RAVU for small enlargements. ArtCNN doubles luma for larger ones, with Hermite reduction or a RAVU finish as needed. | When both luma dimensions grow |
| [Directional CfL](docs/Chroma-reconstruction.md) | Reconstructs subsampled color from nearby chroma and the detail in luma. Limits unreliable predictions at edges. | On eligible subsampled video |
| [RGB SSIM Hermite](docs/RGB-downscaling.md) | Reduces the assembled image and restores some local contrast within neighborhood limits. | On a genuine reduction, in place of luma enlargement |

For example, 1080p video shown at 2880 × 1620 takes the 1.5× route. ArtCNN produces a 2× estimate and the luma reducer brings it back to the target size. A 4K frame on the same canvas takes the RGB reduction route. Running both reducers on that frame would waste work.

## How the source presets differ

| Preset | Typical source | ArtCNN weights | Debanding | Chroma cleanup |
| --- | --- | --- | ---: | ---: |
| Standard | Blu-ray, high-rate H.264 or HEVC | Standard | 0.45 | 0.45 |
| Web | YouTube, AV1, VP9, lower-rate HEVC | DS | 0.90 | 0.90 |
| Legacy | DVD, older encodes, lower-rate H.264 | DS | 0.45 | 0.90 |

The selector uses path rules, release labels, codec and video bitrate. It adjusts the bitrate threshold for resolution and frame rate. These are estimates. If a web encode loses subtle fabric or line texture, compare Standard on the same paused frame. A filename tag such as `[mpv-standard]` makes the choice repeatable.

The [downscale profile](docs/RGB-downscaling.md) uses its own fixed filter list. [HDR handling](docs/HDR.md) is independent of the quality preset.

## Scripts you will notice

| Component | Role |
| --- | --- |
| [ArtCNN Quality](docs/ArtCNN-Quality.md) | Chooses the three shader variants and explains the decision on demand. |
| [Ambient Gamma](docs/Ambient-Gamma.md) | Reads ambient light asynchronously for SDR. PQ and HLG start at neutral gamma. |
| [Chapter Playlist](docs/Chapter-Playlist.md) | Steps through chapters, then adjacent playlist entries. Brackets flash only the timeline. |
| [Track Folders](docs/Track-Folders.md) | Searches for external tracks in named folders, including Cyrillic names, with a bounded cache. |
| [Bundled integrations](docs/Integrations.md) | Add previews, watch history, subtitle search, clipboard actions and sibling-file loading. |

## Repository guide

- [mpv/](mpv/) contains everything needed at runtime, including fonts and component notices.
- [docs/](docs/Home.md) contains the English wiki and [shader parameter reference](docs/Shader-parameters.md).
- [RELEASING.md](RELEASING.md) describes the offline checks, package builder and GitHub Wiki export.
- [Source credits and terms](mpv/LICENSES/SOURCES.md) cover modified components and the bundled projects. Upstream code retains its own terms.

The release checks cover software rendering and configuration logic. Hardware-specific checks for macOS, XDR, the light sensor and playback timing are listed in [Validation](docs/Validation.md).

## Useful links

- [Latest reference manual](https://mpv.io/manual/master)Reference manual
- [Mathematically Evaluating mpv's Resampling Algorithms](https://artoriuz.github.io/blog/mpv_upscaling.htm)
