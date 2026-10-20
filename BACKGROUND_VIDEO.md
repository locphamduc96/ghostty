# Background video (macOS)

> This is an unofficial modification of
> [Ghostty](https://github.com/ghostty-org/ghostty), not affiliated with or
> endorsed by the Ghostty project. These notes cover only the background video
> feature added on top of it.

Plays a looping video behind every terminal window. macOS only.

## Quick start

1. For YouTube links, install `yt-dlp` and a JavaScript runtime it can use:
   `brew install yt-dlp deno`. Local files and direct links need nothing.
2. Open **View > Background Video…** (Cmd+Shift+B), paste a link or choose a
   file, and press **Play**.

The panel saves its values to `~/.config/ghostty/background-video.conf`
(`$XDG_CONFIG_HOME` is respected). That file is loaded after every other config
file, so it wins over the same options set elsewhere.

## Sources

- A local file path.
- A direct link to a video file or an HLS stream (`.m3u8`).
- A page URL such as a YouTube video or live stream, resolved with `yt-dlp`.

H.264 only: AVFoundation cannot play YouTube's VP9/WebM streams.

## The panel

| Control | What it does |
| --- | --- |
| Link field, **Choose File…**, **Play**, **Turn Off** | Pick the video, start it, or remove it. |
| **Pause** / **Resume** | Pauses by hand until resumed or until another video is played. Also in **View > Pause Background Video** (Opt+Cmd+B). |
| Progress bar | Elapsed time, a slider and the length. Drag the slider to jump: the video seeks when you let go, and the slider stays at the time you picked while a web stream buffers, so only the picture catches up late. Live streams show `Live` instead, and the bar is disabled until a video is ready. |
| **Dim** | How strongly the terminal background color covers the video. |
| **Blur** | Blur radius applied to the video. |
| **Volume** | Volume, `Off` by default. Only streams that carry audio have any. |
| **Frame rate** | Highest frame rate to use, 30 or 60, for web links. |
| **Boxes** | Opacity of the cells programs paint with a background color, see [Boxes](#boxes). |
| **Keep playing in background** | Do not pause while the windows are covered or minimized. |
| **Round and outline boxes** | Round the corners of those boxes and draw a thin outline around them. |
| **Show controls at the bottom** | Show the control bar and the progress line in the windows, see [Controls in the window](#controls-in-the-window). |
| **YouTube account** | **Sign In…** / **Sign Out**, see [YouTube notes](#youtube-notes). |

Dim, Blur and Volume apply live, Boxes and its toggle once the slider
settles. Changing the frame rate resolves a web link again, which takes a few
seconds.

## Config keys

| Key | Default | Meaning |
| --- | --- | --- |
| `background-video` | unset | Path or link of the video. |
| `background-video-opacity` | `0.3` | How strongly the background color covers the video, `0` to `1`. |
| `background-video-blur` | `2` | Blur radius in points, `0` for sharp. |
| `background-video-volume` | `0` | `0` (muted) to `1`. |
| `background-video-play-in-background` | `false` | Keep playing while no window showing the video is visible. |
| `background-video-max-fps` | `60` | Highest frame rate for sources that offer several. |
| `background-video-controls` | `true` | Show the control bar and the progress line in the windows. |
| `cell-background-opacity` | follows video | Opacity of cells with an explicit background color, `0` to `1`. |
| `cell-background-rounded` | follows video | Round and outline blocks of cells that share a background color. |

The last two are not tied to a video, see [Boxes](#boxes). Unset, they follow
`background-video`, which is why the boxes look the way they do out of the box.
`background-video-cell-opacity` and `background-video-cell-rounded` are their
old names and still work.

While a video is set, `background-opacity` does not apply; it applies again
once the video is turned off.

### Boxes without a video

The boxes are drawn by the terminal, not by the video layer, so they do not
need a video. Set the two `cell-background-*` keys yourself and they stay after
the video is turned off:

```
cell-background-opacity = 0.5
cell-background-rounded = true
```

Alone, that draws the boxes as rounded, outlined cards tinted towards the
window background. For the look of a video without one, give them something to
show through to: `background-image` for a still picture, or `background-opacity`
with `background-blur` for the blurred desktop.

The panel's two controls do the same thing, and it only writes a key once you
move that control. Until then the key is left out, so it keeps following the
video: the boxes become cards when you start a video and go flat when you turn
it off. Move one control and that one is pinned for good, video or not.

## Controls in the window

You do not need the panel to pause, jump around or change the volume. Move the
mouse to the bottom edge of a window, within about 56 points of it, and a bar
fades in at the bottom right. It goes away 1.5 seconds after the mouse leaves
that area, but not while the mouse is over the bar or you are holding one of
its sliders. From left to right it has:

- A pause / play button, the same manual pause as in the panel.
- The progress: elapsed time, a slider and the length. Drag the slider to jump;
  the video seeks when you let go, and the slider holds the time you picked
  while a web stream buffers. Live streams show `Live` instead.
- A speaker button that mutes, and brings the volume back when clicked again.
  It remembers the last volume you had, or goes to half when there was none.
  Next to it is the volume slider.
- A button that opens the panel.

Volume changes made here are saved like those made in the panel, which shows
them too.

While the bar is hidden, a 2-pixel line along the very bottom edge shows how
far the video has played: brighter for the played part, fainter for the rest.
Live streams and videos that have not loaded yet have no line.

The hidden bar never takes mouse events: they all go to the terminal. While the
bar is shown, only the bar itself takes the mouse and the rest of the window
still goes to the terminal. The terminal under the bar is not told to ignore
the pointer though: while the bar is up, programs with mouse reporting may still
see the pointer move under it.

Turn **Show controls at the bottom** off, or set `background-video-controls =
false`, to have neither the bar nor the line.

## Boxes

Claude Code, Codex and other programs draw their prompt and message boxes by
giving a run of cells a background color. Drawn opaque, those boxes would hide
the video, so while a video is set:

- Cells with an explicit background color are drawn at
  `cell-background-opacity`. Selected and inverse cells stay opaque, so
  they remain easy to read. The terminal's default background is never drawn
  over the video.
- With `cell-background-rounded`, every block of cells that share the
  exact same background color grows a little past its cells, about 0.4 of a
  cell sideways and a little up and down, so text at its edge, such as the `❯`
  that starts a Claude Code message, is not pressed against the outline. It
  only grows over cells without a background color of their own, and into the
  window padding. It gets rounded outer corners and an outline about 1 pixel
  wide, lighter than a dark fill and darker than a light one. Inner corners of
  L-shaped blocks stay square, and blocks of different colors that touch, such
  as removed and added diff lines, share one outline.
- Selected and inverse cells, the cursor of Claude Code's input for one, are
  neither grown nor rounded, so the letters next to them stay readable.

The terminal cannot tell a prompt box from any other colored cells, so this
applies to all of them: diff lines, status lines and the small meters of
programs such as htop, which become little pills. Turn the toggle off if that
looks wrong for a program you use.

The boxes are not blurred more than the video behind them. The video is drawn
by a separate layer the terminal renderer cannot read, so a stronger blur under
the boxes would need a second blurred copy of the video, masked to their shape.

## How it behaves

- One video is shared by every window and tab, so they decode a single stream.
- With the default `macos-titlebar-style = transparent`, the video also fills
  the titlebar area, so it covers the whole window. Other titlebar styles were
  not tested.
- It pauses while no window showing it is visible, unless **Keep playing in
  background** is on. It stops while no window is open.
- Resolution is capped at 1080p. HLS is preferred over single-file streams.
- The frame rate cap picks the `yt-dlp` format and filters HLS variants by
  their `FRAME-RATE`. Local files and direct links play at their own rate. At
  30 fps a 60 fps source may only offer lower resolutions: the HLS list of the
  video this was tested with had 30 fps variants only up to 480p.
- Stream URLs from `yt-dlp` expire after a few hours, and networks drop. A
  stream that fails or does not start within 30 seconds is resolved again with
  an increasing delay, from 5 seconds up to 5 minutes.
- The position is remembered for each link, so the video continues where you
  left off. The link counts as written: `youtu.be/X` and
  `youtube.com/watch?v=X` are different videos. The last 50 links are kept, in
  the app's user defaults.
- It resumes the next time the video plays, after quitting, and after a reload
  (expired stream URL, frame rate change, sign-in).
- Live streams are never resumed. A position in the last 10 seconds starts the
  video over. Once the video plays to the end, it starts over and the saved
  position counts from the top again.

## YouTube notes

- `yt-dlp` needs a JavaScript runtime for YouTube; `deno` works.
- **VPNs such as Cloudflare WARP** can make YouTube answer `Sign in to confirm
  you're not a bot`, and then the video does not load. Turn the VPN off, or sign
  in as described below.
- **Sign In…** opens Google's sign-in page in a web view of its own, apart from
  your browsers. Once signed in, the cookies are saved to
  `~/Library/Application Support/<bundle id>/youtube-cookies.txt`, readable
  only by you. They are a **fallback**: a plain `yt-dlp` run goes first, and the
  cookies are used only when YouTube asks to confirm the request is not a bot.
  A signed-in session changes which formats `yt-dlp` can see, and the HLS ones
  can disappear. **Sign Out** deletes the file and clears the web view's data.
- Google may ask for extra verification when signing in from a new device, for
  example a video selfie. The web view may not be able to complete it.
- A video that offers no HLS format falls back to a single-file video-only
  format, which has no sound. This is not fixed.
- A long video with no HLS format cannot be streamed: the player does not start
  its single-file stream. Download a clip and use **Choose File…** instead.

## Saving CPU

- Use 30 fps.
- Lower the blur, which costs more the larger the frame is.
- Prefer a local file.
- Leave **Keep playing in background** off.

## Building

`zig build -Doptimize=ReleaseFast` with Zig 0.16 builds the app to
`macos/build/ReleaseLocal/Ghostty.app`. It is signed ad hoc and keeps the
official bundle id `com.mitchellh.ghostty`, so macOS may ask again for
permissions you gave the official app. Add `auto-update = off` to your config so
an official update does not replace it.

## Where the code is

- `macos/Sources/Features/Terminal/BackgroundVideo.swift`: player, `yt-dlp`, HLS.
- `macos/Sources/Features/Terminal/BackgroundVideoPanel.swift`: the panel and
  `background-video.conf`.
- `macos/Sources/Features/Terminal/BackgroundVideoControls.swift`: the control
  bar and the progress line in the windows.
- `macos/Sources/Features/Terminal/BackgroundVideoLogin.swift`: YouTube sign-in.
- `src/config/Config.zig`: the `background-video-*` keys.
