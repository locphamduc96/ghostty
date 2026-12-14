# Image tray (macOS)

> This is an unofficial modification of
> [Ghostty](https://github.com/ghostty-org/ghostty), not affiliated with or
> endorsed by the Ghostty project. These notes cover only the image tray added
> on top of it.

Holds images back from a coding assistant (Claude Code, Codex or agy) until you
press enter, so you can look at them again and drop the ones you sent by
mistake. macOS only.

## Using it

While `claude`, `codex` or `agy` runs in the foreground of a terminal:

- **Drop** image files on the terminal, or **paste** an image with Cmd+V (a
  screenshot, or image files copied in Finder). They show up as a column of
  thumbnails along the right edge, above the assistant's prompt.
- **Click** a thumbnail to open it in Quick Look. Escape closes it.
- **✕** on a thumbnail removes it. **Clear** removes them all.
- **Enter** sends the message with the images that are left.

Only PNG, JPEG, GIF and WebP go to the tray, the formats the assistants take.
Other files are pasted as a path, as before. In a shell or any other program
nothing changes: a drop still pastes the path.

Ctrl+V is not touched: the assistants read the clipboard themselves for it, so
an image pasted that way goes straight to the assistant, without the tray.

## How enter works

Ghostty cannot reach into the assistant's own list of attachments, so the tray
sits in front of it. On enter, Ghostty:

1. pastes the paths of the images in one bracketed paste,
2. waits until the assistant shows one more image for each of them, at most 2
   seconds,
3. then sends the enter, and empties the tray.

How an image shows up differs per assistant:

| Assistant | Shows a taken image as                                              |
| --------- | ------------------------------------------------------------------- |
| `claude`  | `[Image #N]` in the prompt                                          |
| `codex`   | `[Image #N]` in the prompt                                          |
| `agy`     | `📎 N media attached` on the line above its prompt box, N the total |

For agy only the lines right above the last prompt box are read, up to a blank
line, the box being the rule followed by its `>` prompt. Such a line left on the
screen by an earlier run of agy would otherwise count, and agy wraps the line
itself in a narrow terminal.

The wait matters: the assistant turns a pasted path into an image a moment
later, so an enter sent right away would send the message without the images.
More enters pressed during the wait are dropped for the same reason. If the
images do not show up in time, the enter is not sent and a note says so; the
images are already in the assistant's prompt by then, so check it and press
enter yourself.

Shift+enter and other modified enters are passed through, so new lines in the
prompt still work.

While the tray holds images, enter always takes them along. Ghostty cannot see
whether the assistant shows its prompt or a menu, such as a permission question,
so clear the tray before answering one.

## Files

Pasted pictures are written to `~/Library/Caches/<bundle id>/image-tray/`,
because the assistants take images as paths. They are kept for a day, since the
assistant may read a file after the message is sent, and removed when Ghostty
starts.

## Config

| Key          | Default | Meaning                                                                         |
| ------------ | ------- | ------------------------------------------------------------------------------- |
| `image-tray` | `true`  | Hold images in the tray while an assistant runs. `false` pastes them as before. |

## Limits

- Only `claude`, `codex` and `agy` are detected, by the names their process
  answers to. Other assistants are not, as how they take pasted image paths is
  not checked.
- If an assistant changes how it shows a taken image, or agy its prompt box, the
  tray no longer sees the images: enter then times out with the note above
  instead of sending the message without them.
- The assistant has to be the foreground process of the terminal, as when it is
  started from a shell. Started directly as the terminal's `command`, it runs
  under `login` and is not detected.

## Where the code is

- `macos/Sources/Features/Terminal/ImageTray.swift`: the tray, the files, the
  send on enter and the thumbnail column.
- `macos/Sources/Ghostty/Ghostty.App.swift` (`readClipboard`): Cmd+V.
- `macos/Sources/Ghostty/Surface View/SurfaceView_AppKit.swift`: drops and
  enter.
- `src/apprt/embedded.zig` (`ghostty_clipboard_request_type`): tells a paste
  apart from a program reading the clipboard.
- `src/config/Config.zig`: `image-tray`.
