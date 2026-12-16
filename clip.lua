local mp = require("mp")
local assdraw = require("mp.assdraw")
local utils = require("mp.utils")
local msg = require("mp.msg")

local is_windows = package.config:sub(1, 1) == "\\"
local mpv_bin = is_windows and "mpv.exe" or "mpv"

-- Easy settings you can tweak anytime
local options = {
    keybind = "W",          -- Shift+W to open/close menu
    clips_folder = "clips", -- Subfolder created next to the video
    gif_fps = 15,           -- GIF framerate
    gif_max_height = 480,   -- Max GIF height (keeps 480p DVDs native, shrinks 1080p)
    webm_crf = 30,          -- WebM quality (lower = higher quality / bigger file)
    webm_audio_kbps = 96,   -- WebM audio bitrate
    mp4_crf = 16,           -- MP4 quality (16 = visually lossless; 0 = mathematically lossless)
    mp4_preset = "medium",  -- libx264 preset (fast, medium, slow)
    mp4_audio_kbps = 192,   -- MP4 audio bitrate
    font_size = 26,
}

local state = {
    visible = false,
    start_time = nil,
    end_time = nil,
    previewing = false,
    encode_handle = nil,
    encode_out_path = nil,
    encode_cancelled = false,
}

local function notify(text, duration)
    mp.osd_message(text, duration or 4)
end

local function fmt_time(sec, for_filename)
    if not sec then return "not set" end
    local h = math.floor(sec / 3600)
    local m = math.floor((sec % 3600) / 60)
    local s = math.floor(sec % 60)
    local sep = for_filename and "." or ":"
    if h > 0 then
        return string.format("%d%s%02d%s%02d", h, sep, m, sep, s)
    end
    if for_filename then
        return string.format("%02d.%02d", m, s)
    end
    return string.format("%02d:%02d.%02d", m, s, math.floor((sec % 1) * 100))
end

local function fmt_size(filepath)
    local info = utils.file_info(filepath)
    if not info or not info.size then return "" end
    if info.size >= 1024 * 1024 then
        return string.format(" (%.1f MB)", info.size / (1024 * 1024))
    end
    return string.format(" (%d KB)", math.floor(info.size / 1024))
end

local function is_abs_path(p)
    if is_windows then
        return p:match("^%a:[/\\]") ~= nil or p:match("^\\\\") ~= nil
    end
    return p:match("^/") ~= nil
end

local function get_clips_dir(video_path)
    local dir = utils.split_path(video_path)
    if dir == "" or not is_abs_path(dir) then
        dir = utils.join_path(utils.getcwd(), dir)
    end
    if is_windows then
        dir = dir:gsub("/", "\\"):gsub("\\+$", "")
    else
        dir = dir:gsub("/%./", "/"):gsub("/+$", "")
    end
    return utils.join_path(dir, options.clips_folder)
end

local function ensure_dir(dir)
    if utils.file_info(dir) then return end
    if is_windows then
        mp.command_native({
            name = "subprocess",
            args = { "cmd", "/c", "mkdir", dir },
            playback_only = false,
        })
    else
        mp.command_native({
            name = "subprocess",
            args = { "mkdir", "-p", dir },
            playback_only = false,
        })
    end
end

local function path_to_file_uri(filepath)
    local encoded = filepath:gsub("([^A-Za-z0-9_%.~/-])", function(c)
        return string.format("%%%02X", string.byte(c))
    end)
    return "file://" .. encoded
end

local function copy_file_to_clipboard(filepath, on_done)
    if is_windows then
        local win_path = filepath:gsub("/", "\\")
        local ps_path = win_path:gsub("'", "''")
        mp.command_native_async({
            name = "subprocess",
            args = {
                "powershell",
                "-NoProfile",
                "-NonInteractive",
                "-WindowStyle", "Hidden",
                "-STA",
                "-Command",
                "Set-Clipboard -LiteralPath '" .. ps_path .. "'",
            },
            playback_only = false,
            capture_stderr = true,
        }, function(success, res)
            local ok = success and res and res.status == 0
            if not ok then
                msg.error("Clipboard copy failed:", res and res.stderr or "")
            end
            if on_done then on_done(ok) end
        end)
    else
        local uri = path_to_file_uri(filepath)
        mp.commandv("run", "sh", "-c",
            'if [ -n "$WAYLAND_DISPLAY" ] && command -v wl-copy >/dev/null 2>&1; then ' ..
            '  printf "%s\\r\\n" "$1" | wl-copy -t text/uri-list; ' ..
            'elif command -v xclip >/dev/null 2>&1; then ' ..
            '  printf "%s\\r\\n" "$1" | xclip -selection clipboard -t text/uri-list -i; ' ..
            'fi',
            "_", uri
        )
        if on_done then on_done(true) end
    end
end

local function get_selected_tracks()
    local tracks = { vid = nil, aid = nil, sub = nil }
    local sub_visible = mp.get_property_bool("sub-visibility", true)
    for _, t in ipairs(mp.get_property_native("track-list") or {}) do
        if t.selected then
            if t.type == "video" then
                tracks.vid = t.id
            elseif t.type == "audio" then
                tracks.aid = t.id
            elseif t.type == "sub" and sub_visible then
                tracks.sub = t
            end
        end
    end
    return tracks
end

local function stop_preview()
    if state.previewing then
        mp.set_property("ab-loop-a", "no")
        mp.set_property("ab-loop-b", "no")
        state.previewing = false
    end
end

local function draw()
    if not state.visible then return end
    local w, h = mp.get_osd_size()
    local scale = h / 720
    local ass = assdraw.ass_new()
    ass:new_event()
    ass:append("{\\an7}")
    ass:pos(12 * scale, 12 * scale)
    ass:append(string.format("{\\fs%.1f}", options.font_size * scale))

    local subs_status = mp.get_property_bool("sub-visibility", true) and "ON" or "OFF"
    ass:append("{\\b1}Quick Clipper{\\b0}  (Subs: " .. subs_status .. " — v to toggle)\\N\\N")

    if state.encode_handle then
        ass:append("{\\b1}Encoding in progress...{\\b0}  (press {\\b1}x{\\b0} to cancel)\\N\\N")
    end

    ass:append("{\\b1}1:{\\b0} Set start  (" .. fmt_time(state.start_time) .. ")   [! jump]\\N")
    ass:append("{\\b1}2:{\\b0} Set end    (" .. fmt_time(state.end_time) .. ")   [@ jump]\\N")

    if state.start_time and state.end_time and state.end_time > state.start_time then
        ass:append(string.format("   Duration: %.1fs\\N", state.end_time - state.start_time))
    elseif state.start_time and not state.end_time then
        ass:append("   (end defaults to current position)\\N")
    end

    ass:append("{\\b1}p:{\\b0} " .. (state.previewing and "Stop preview" or "Preview loop") .. "\\N\\N")
    ass:append("{\\b1}g:{\\b0} Export GIF  (no audio)\\N")
    ass:append("{\\b1}w:{\\b0} Export WebM (small, with audio)\\N")
    ass:append("{\\b1}m:{\\b0} Export MP4  (source quality, with audio)\\N")
    ass:append("{\\b1}o:{\\b0} Open clips folder\\N\\N")
    ass:append("{\\b1}ESC:{\\b0} Close")

    mp.set_osd_ass(w, h, ass.text)
end

local hide_menu

local function export_clip(format)
    if state.encode_handle then
        notify("Already encoding! Press Shift+W then x to cancel.")
        return
    end

    local start_t = state.start_time
    local end_t = state.end_time

    -- Convenience: if only start is set, use current playback position as end
    if start_t and not end_t then
        local now = mp.get_property_number("time-pos")
        if now and now > start_t then
            end_t = now
            state.end_time = end_t
        end
    end

    if not start_t or not end_t then
        notify("Set start (1) and end (2) times first!")
        return
    end
    if end_t <= start_t then
        notify("End time must be after start time!")
        return
    end

    local path = mp.get_property("path")
    if not path then return end

    hide_menu()

    local clips_dir = get_clips_dir(path)
    ensure_dir(clips_dir)

    local base_name = (mp.get_property("filename/no-ext") or "clip"):gsub('[<>:"/\\|?*]', "")
    local ext = format
    local filename = string.format("%s [%s-%s].%s",
        base_name, fmt_time(start_t, true), fmt_time(end_t, true), ext)
    local out_path = utils.join_path(clips_dir, filename)
    if is_windows then
        out_path = out_path:gsub("/", "\\")
    end

    local tracks = get_selected_tracks()
    local cmd = {
        mpv_bin, path,
        "--no-config",
        "--start=" .. string.format("%.3f", start_t),
        "--end=" .. string.format("%.3f", end_t),
        "--loop-file=no",
        "--no-pause",
    }

    if tracks.vid then table.insert(cmd, "--vid=" .. tostring(tracks.vid)) end

    if tracks.sub then
        if tracks.sub.external and tracks.sub["external-filename"] then
            table.insert(cmd, "--sub-file=" .. tracks.sub["external-filename"])
        else
            table.insert(cmd, "--sid=" .. tostring(tracks.sub.id))
        end
    else
        table.insert(cmd, "--sid=no")
    end

    if format == "gif" then
        table.insert(cmd, "--aid=no")
        table.insert(cmd, "--ovc=gif")

        local vf = {
            string.format("trim=start=%.3f:end=%.3f", start_t, end_t),
            "fps=" .. tostring(options.gif_fps),
        }
        local vid_h = mp.get_property_number("height") or 0
        if options.gif_max_height > 0 and vid_h > options.gif_max_height then
            table.insert(vf, "scale=-2:" .. tostring(options.gif_max_height) .. ":flags=lanczos")
        end
        table.insert(cmd, "--vf-add=lavfi=[[in]" .. table.concat(vf, ",") .. "[out]]")
        if tracks.sub then
            table.insert(cmd, "--vf-add=sub")
        end
        table.insert(cmd, "--vf-add=lavfi=[[in]split[a][b];[a]palettegen[p];[b][p]paletteuse=diff_mode=rectangle:dither=bayer:bayer_scale=2[out]]")
    elseif format == "mp4" then
        if tracks.aid then
            table.insert(cmd, "--aid=" .. tostring(tracks.aid))
            table.insert(cmd, "--oac=aac")
            table.insert(cmd, "--oacopts=b=" .. tostring(options.mp4_audio_kbps) .. "k")
        else
            table.insert(cmd, "--aid=no")
        end
        table.insert(cmd, "--ovc=libx264")
        table.insert(cmd, string.format(
            "--ovcopts=crf=%d,preset=%s",
            options.mp4_crf, options.mp4_preset
        ))
        table.insert(cmd, "--vf-add=format=yuv420p")
        table.insert(cmd, "--ofopts=movflags=+faststart")
    else -- webm
        if tracks.aid then
            table.insert(cmd, "--aid=" .. tostring(tracks.aid))
            table.insert(cmd, "--oac=libopus")
            table.insert(cmd, "--oacopts=b=" .. tostring(options.webm_audio_kbps) .. "k")
        else
            table.insert(cmd, "--aid=no")
        end
        table.insert(cmd, "--ovc=libvpx-vp9")
        table.insert(cmd, string.format(
            "--ovcopts=crf=%d,b=0,deadline=good,cpu-used=4,row-mt=1,threads=4",
            options.webm_crf
        ))
    end

    table.insert(cmd, "--o=" .. out_path)

    state.encode_cancelled = false
    state.encode_out_path = out_path

    notify(string.format("Encoding %.1fs %s...", end_t - start_t, ext:upper()), 60)
    msg.info("Running: " .. table.concat(cmd, " "))

    state.encode_handle = mp.command_native_async({
        name = "subprocess",
        args = cmd,
        playback_only = false,
        capture_stdout = true,
        capture_stderr = true,
    }, function(success, res)
        state.encode_handle = nil
        local finished_path = state.encode_out_path
        state.encode_out_path = nil

        if state.encode_cancelled then
            state.encode_cancelled = false
            if finished_path then os.remove(finished_path) end
            notify("Encode cancelled.", 3)
            draw()
            return
        end

        if success and res and res.status == 0 then
            local size_str = fmt_size(finished_path)
            copy_file_to_clipboard(finished_path, function(copied)
                local sep = is_windows and "\\" or "/"
                if copied then
                    notify("Saved & copied to clipboard!" .. size_str .. "\n" .. options.clips_folder .. sep .. filename, 5)
                else
                    notify("Saved" .. size_str .. " (clipboard copy failed):\n" .. options.clips_folder .. sep .. filename, 5)
                end
            end)
        else
            msg.error("Encode failed:", res and res.stderr or "")
            notify("Encode failed! Check mpv console (`) for details.", 5)
        end
        draw()
    end)
end

local function open_clips_folder()
    local path = mp.get_property("path")
    if not path then return end
    local clips_dir = get_clips_dir(path)
    ensure_dir(clips_dir)
    if is_windows then
        mp.commandv("run", "explorer.exe", clips_dir)
    else
        mp.commandv("run", "xdg-open", clips_dir)
    end
end

local menu_keys = {
    ["1"] = function()
        state.start_time = mp.get_property_number("time-pos")
        if state.end_time and state.start_time and state.end_time <= state.start_time then
            state.end_time = nil
        end
        draw()
    end,
    ["2"] = function()
        state.end_time = mp.get_property_number("time-pos")
        draw()
    end,
    ["!"] = function()
        if state.start_time then mp.set_property_number("time-pos", state.start_time) end
    end,
    ["@"] = function()
        if state.end_time then mp.set_property_number("time-pos", state.end_time) end
    end,
    ["p"] = function()
        if state.previewing then
            stop_preview()
        elseif state.start_time and state.end_time and state.end_time > state.start_time then
            mp.set_property_number("ab-loop-a", state.start_time)
            mp.set_property_number("ab-loop-b", state.end_time)
            mp.set_property_number("time-pos", state.start_time)
            mp.set_property_bool("pause", false)
            state.previewing = true
        else
            notify("Set valid start (1) and end (2) times to preview.")
        end
        draw()
    end,
    ["g"] = function() export_clip("gif") end,
    ["w"] = function() export_clip("webm") end,
    ["m"] = function() export_clip("mp4") end,
    ["o"] = function() open_clips_folder() end,
    ["x"] = function()
        if state.encode_handle then
            state.encode_cancelled = true
            mp.abort_async_command(state.encode_handle)
        end
    end,
    ["ESC"] = function() hide_menu() end,
}

hide_menu = function()
    if not state.visible then return end
    state.visible = false
    stop_preview()
    for key in pairs(menu_keys) do
        mp.remove_key_binding("qc_" .. key)
    end
    local w, h = mp.get_osd_size()
    mp.set_osd_ass(w, h, "")
end

local function toggle_menu()
    if state.visible then
        hide_menu()
    else
        state.visible = true
        for key, fn in pairs(menu_keys) do
            mp.add_forced_key_binding(key, "qc_" .. key, fn)
        end
        draw()
    end
end

mp.add_key_binding(options.keybind, "quick-clip-toggle", toggle_menu)
mp.observe_property("sub-visibility", "bool", draw)
mp.observe_property("osd-width", "number", draw)
mp.observe_property("osd-height", "number", draw)
mp.register_event("file-loaded", function()
    state.start_time = nil
    state.end_time = nil
    stop_preview()
    if state.visible then draw() end
end)
