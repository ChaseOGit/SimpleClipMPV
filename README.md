# mpv-quick-clip

A lightweight, cross-platform (Windows & Linux) Lua script for `mpv` to quickly export **GIFs** (without audio) and **WebMs** (with audio) with burned-in subtitles, organized into a `clips/` folder and automatically copied to your clipboard for instant `Ctrl+V` sharing (Google Chat, Discord, etc.).

## Features
- Flat single-screen menu (`Shift+W`) with no nested submenus
- Exports **GIF** (palette-optimized, no audio) and **WebM** (VP9/Opus with audio)
- Burns in active subtitles (including custom `.ass` styles and embedded fonts)
- Saves clips to a `clips/` folder next to the video file
- Automatically copies exported files to the clipboard (Windows PowerShell, Linux Wayland `wl-copy`, and X11 `xclip`)
- Background encoding with cancel support, A-B loop preview, and live duration/file size display

## Installation
1. Copy `quick-clip.lua` into your `mpv` scripts folder:
   - **Linux:** `~/.config/mpv/scripts/`
   - **Windows:** `%APPDATA%\mpv\scripts\`
2. *(Linux only)* Ensure `wl-clipboard` (Wayland) or `xclip` (X11) is installed for clipboard copying.

## Controls
Press **`Shift+W`** to toggle the menu:
- **`1` / `2`** — Set start / end time (`Shift+1` / `Shift+2` to jump to markers)
- **`p`** — Preview loop
- **`v`** — Toggle subtitles on/off
- **`g`** — Export GIF (no audio)
- **`w`** — Export WebM (with audio)
- **`o`** — Open `clips/` folder
- **`x`** — Cancel active encode
- **`ESC`** — Close menu

## Credits & License
Inspired by and adapted from [**mpv-webm**](https://github.com/ekisu/mpv-webm) by **ekisu** (MIT License).

Licensed under the [MIT License](LICENSE).
