# CelnetDesk opt-in remote quality presets

This branch adds an **opt-in** 60 FPS preset based on the controlled local
baseline. It deliberately does not change the default quality or FPS.

## Preset

| Field | Value |
| --- | --- |
| UI label | `60 FPS (50%)` |
| `image_quality` | `custom` |
| `custom_image_quality` | `50` |
| `custom-fps` | `60` |

Where to find it: Settings → Default Image Quality → Custom → **60 FPS (50%)**.
The chip writes the three user options above; the existing custom sliders then
show 50% and 60 FPS. Defaults remain Balanced (0.67) / 30 FPS. There is no
change to server defaults or fixed-policy handling.

The preset is still only a **request**:

- Server QoS can reduce FPS/bitrate when the client reports congestion or high
  delay. `Set fps to 60` is a target, not a guarantee.
- RustDesk limits `custom-fps > 30` on a public server unless the connection is
  direct (`allow_more`); use the self-hosted server for the validated path.
- 50% custom bitrate is the locally validated 1440×2560 setting, not a
  universal 4K setting.

## Validation data (controlled local baseline)

Source: `/Users/a1234/Desktop/小雨/06项目日记/远程项目/输出/2026-12-31-CelnetDesk-端到端性能基线/REPORT.md`.
Environment: YJ.local, 1440×2560@60Hz, H.265 `hevc_videotoolbox`, local Docker
hbbs/hbbr 1.1.16 on 127.0.0.1, synthetic 1280×720@60fps window, 20s runs.

| Run | QoS FPS median / mean | Target CPU median | Controller CPU median | Target steady out |
| --- | --- | --- | --- | --- |
| build72 direct custom 50 / 60fps | 60 / 57.2 (16→32→38→60) | 12.0% | 38.9% | 139.5 KB/s |
| build74 direct custom 50 / 60fps | 60 / 57.0 | 12.3% | 38.8% | 144.2 KB/s |
| build72 relay custom 50 / 60fps | 60 / 57.2 | 13.3% | 42.65% | 480 KB/s* |

\* Relay nettop bytes include loopback/Docker accounting and are not directly
comparable with direct runs. `braked=false` / `reduce_bitrate=false` in the
20s local runs; this does not represent WAN congestion. This is **not** a 4K60
result: the test display was not 4K, both ends shared one host, and the test
window was 720p.

## 4K60 PoC checklist (not executed; requires approved hardware/network)

Prerequisites: 4K60-capable display on the target test Mac, a second dedicated
test Mac as controller, wired gigabit or controlled Wi-Fi 6, stable WAN with
measured RTT/loss, and an approved window. Do not use the 60 managed devices.

1. Record baseline: build/version, codec/encoder, display mode, RTT/loss,
   direct vs relay, custom quality/FPS preset, initial quality.
2. Run 1080p30, 1440p/2560@30, 4K30, 4K60 with custom 50/60; 3–5 minutes each
   or until steady state; capture controller `Received first video frame`,
   FPS/delay/ratio/braked/reduce_bitrate, target capture/encode errors, CPU,
   memory, and nettop bytes.
3. Acceptance (proposal, pending owner approval): actual FPS reaches the
   configured target and stays stable; no repeated encoder failures/switch;
   QoS does not chronically brake; CPU/thermal headroom acceptable; reconnect
   works; no duplicate open/password-stale behavior.
4. If 4K60 does not meet criteria, keep 1440p/1080p presets and revisit network
   or engine options; do not claim 4K60 from the local 1440×2560 baseline.

## Tests

`flutter/test/remote_quality_presets_test.dart` checks the preset values,
exact-match behavior, that applying it writes only the three options, and that
the default constants remain unchanged. `flutter analyze`/`flutter test` on
this branch are run in CelnetDesk CI.
