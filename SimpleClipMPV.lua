local mp = require("mp")
local assdraw = require("mp.assdraw")
local utils = require("mp.utils")
local msg = require("mp.msg")

math.randomseed(os.time())

local is_windows = package.config:sub(1, 1) == "\\"
local is_macos = (not is_windows) and (utils.file_info("/System/Library") ~= nil)
local mpv_bin = is_windows and "mpv.exe" or "mpv"

-- Easy settings you can tweak anytime
local options = {
    keybind = "W",          -- Shift+W to open/close menu
    clips_folder = "clips", -- Subfolder created next to the video (or ~/Videos/clips for streams)
    encoder = "auto",       -- "auto", "cpu", "nvenc", "amf", "qsv", "videotoolbox", "mf", "vp8"
    mp4_quality = "source", -- Default MP4 quality: "small", "balanced", "source", "lossless"
    hdr_tonemap = true,     -- Automatically tone-map HDR (PQ/HLG) clips to SDR
    gif_fps = 15,           -- GIF framerate
    gif_max_height = 480,   -- Max GIF height (keeps 480p DVDs native, shrinks 1080p)
    webm_crf = 30,          -- WebM VP9 quality (lower = higher quality / bigger file)
    webm_audio_kbps = 96,   -- WebM audio bitrate
    mp4_preset = "medium",  -- libx264 speed preset for non-lossless modes (fast, medium, slow)
    ui_scale = 1.0,         -- Overall UI scale multiplier (e.g. 0.85, 1.0, 1.2)
}

-- Neutral obsidian & warm muted palette (ASS uses BBGGRR hex order)
local THEME = {
    bg        = "121212", -- neutral dark obsidian
    bg_a      = "58",     -- smoked glass transparency (00=opaque, FF=invisible)
    border    = "545250", -- subtle hairline border
    key_bg    = "262626", -- neutral keycap fill
    track     = "42403E", -- bar track
    accent    = "8AD4E8", -- warm champagne gold (#E8D48A)
    green     = "8FC49E", -- muted sage (#9EC48F)
    amber     = "72AEE0", -- warm ochre (#E0AE72)
    red       = "8282DE", -- soft terracotta (#DE8282)
    text      = "F4F2EE", -- crisp off-white
    secondary = "D8D4CE", -- high-contrast light neutral (never greyed out)
}

local MP4_QUALITY_ORDER = { "small", "balanced", "source", "lossless" }
local MP4_PRESETS = {
    small    = { crf = 26, hw_q = 28, hw_bitrate = 2500,  audio = 128, label = "small • compact",         action_hint = "small • with audio",       color = THEME.green  },
    balanced = { crf = 21, hw_q = 23, hw_bitrate = 6000,  audio = 160, label = "balanced • standard",     action_hint = "balanced • with audio",    color = THEME.text   },
    source   = { crf = 16, hw_q = 18, hw_bitrate = 12000, audio = 192, label = "source • near-lossless",  action_hint = "source • with audio",      color = THEME.accent },
    lossless = { crf = 0,  hw_q = 0,  hw_bitrate = 50000, audio = 320, label = "lossless • huge/editors", action_hint = "lossless • huge file",     color = THEME.amber  },
}

local overlay = mp.create_osd_overlay("ass-events")

local state = {
    visible = false,
    start_time = nil,
    end_time = nil,
    previewing = false,
    encoder_mode = options.encoder,
    mp4_quality = MP4_PRESETS[options.mp4_quality] and options.mp4_quality or "source",
    resolved_mp4 = nil,
    resolved_webm = nil,
    available_ovcs = nil,
    -- Active encode tracking
    encode_handle = nil,
    encode_out_path = nil,
    encode_prog_file = nil,
    encode_cancelled = false,
    encode_format = nil,
    encode_tag = nil,
    encode_start_t = 0,
    encode_end_t = 0,
    encode_started_at = 0,
    encode_pct = 0,
    encode_has_pos = false,
    -- Overwrite prompt
    prompt = nil,
    -- Toast notification
    toast = nil,
    toast_timer = nil,
    -- UI refresh timer (active only while menu open or encoding)
    ui_timer = nil,
    anim_tick = 0,
}

-- Probe available encoders once in the background
mp.command_native_async({
    name = "subprocess",
    args = { mpv_bin, "--no-config", "--ovc=help" },
    playback_only = false,
    capture_stdout = true,
}, function(success, res)
    if not (success and res and res.stdout) then return end
    local ovcs = {}
    for codec in res.stdout:gmatch("%-%-ovc=([%w_%-]+)") do
        ovcs[codec] = true
    end
    state.available_ovcs = ovcs
end)

local function clamp(val, lo, hi)
    if val < lo then return lo end
    if val > hi then return hi end
    return val
end

local function ass_escape(s)
    return tostring(s or "")
        :gsub("\\", "\\\226\128\139")
        :gsub("{", "\\{")
        :gsub("}", "\\}")
end

local function truncate_text(s, max_len)
    s = tostring(s or "")
    if #s <= max_len then return s end
    return s:sub(1, max_len - 1) .. "…"
end

local function has_ovc(name)
    if not state.available_ovcs then return true end
    return state.available_ovcs[name] == true
end

local function filter_available(list)
    local out = {}
    local seen = {}
    for _, enc in ipairs(list) do
        if has_ovc(enc) and not seen[enc] then
            table.insert(out, enc)
            seen[enc] = true
        end
    end
    return out
end

local function get_encoder_cycle()
    local modes = { "auto", "cpu" }
    if is_macos then
        if has_ovc("h264_videotoolbox") then table.insert(modes, "videotoolbox") end
    elseif is_windows then
        if has_ovc("h264_nvenc") then table.insert(modes, "nvenc") end
        if has_ovc("h264_amf") then table.insert(modes, "amf") end
        if has_ovc("h264_qsv") then table.insert(modes, "qsv") end
        if has_ovc("h264_mf") then table.insert(modes, "mf") end
    else
        if has_ovc("h264_nvenc") then table.insert(modes, "nvenc") end
        if has_ovc("h264_qsv") then table.insert(modes, "qsv") end
        if has_ovc("h264_amf") then table.insert(modes, "amf") end
    end
    if has_ovc("libvpx") then table.insert(modes, "vp8") end
    return modes
end

local function get_encoder_candidates(format)
    if format == "gif" then return { "gif" } end

    local mode = state.encoder_mode
    if format == "mp4" then
        if state.mp4_quality == "lossless" then
            if mode == "nvenc" then
                return filter_available({ "h264_nvenc", "libx264" })
            end
            return filter_available({ "libx264", "h264_nvenc" })
        end

        if mode == "auto" then
            if state.resolved_mp4 then return { state.resolved_mp4 } end
            if is_macos then
                return filter_available({ "h264_videotoolbox", "libx264", "libopenh264" })
            elseif is_windows then
                return filter_available({ "h264_nvenc", "h264_amf", "h264_qsv", "h264_mf", "libx264", "libopenh264" })
            else
                return filter_available({ "h264_nvenc", "h264_qsv", "h264_amf", "libx264", "libopenh264" })
            end
        elseif mode == "cpu" or mode == "vp8" then
            return filter_available({ "libx264", "libopenh264" })
        else
            local map = {
                nvenc = "h264_nvenc",
                amf = "h264_amf",
                qsv = "h264_qsv",
                videotoolbox = "h264_videotoolbox",
                mf = "h264_mf",
            }
            return filter_available({ map[mode] or "libx264", "libx264", "libopenh264" })
        end
    else
        if mode == "auto" then
            if state.resolved_webm then return { state.resolved_webm } end
            return filter_available({ "vp9_qsv", "libvpx-vp9", "libvpx" })
        elseif mode == "vp8" then
            return filter_available({ "libvpx", "libvpx-vp9" })
        elseif mode == "qsv" then
            return filter_available({ "vp9_qsv", "libvpx-vp9", "libvpx" })
        else
            return filter_available({ "libvpx-vp9", "libvpx" })
        end
    end
end

local function fmt_time(sec, for_filename)
    if not sec then return "--:--" end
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
        return string.format("%.1f MB", info.size / (1024 * 1024))
    end
    return string.format("%d KB", math.floor(info.size / 1024))
end

local function decode_file_uri(p)
    if not p or not p:match("^file://") then return p end
    local decoded = p:gsub("^file://", ""):gsub("%%(%x%x)", function(hex)
        return string.char(tonumber(hex, 16))
    end)
    if is_windows and decoded:match("^/%a:") then
        decoded = decoded:sub(2)
    end
    return decoded
end

local function is_url(p)
    p = decode_file_uri(p)
    return p and p:match("^[%a][%w+.-]*://") ~= nil
end

local function is_abs_path(p)
    if is_windows then
        return p:match("^%a:[/\\]") ~= nil or p:match("^\\\\") ~= nil
    end
    return p:match("^/") ~= nil
end

local function normalize_path(p)
    if not p or p == "" then return p end
    local ok, res = pcall(mp.command_native, { "normalize-path", p })
    if ok and type(res) == "string" and res ~= "" then
        p = res
    end
    if is_windows then
        p = p:gsub("/", "\\")
        local unc = p:match("^\\\\") and "\\\\" or ""
        local rest = (unc ~= "") and p:sub(3) or p
        rest = rest:gsub("\\+", "\\")
        p = (unc .. rest):gsub("\\+$", "")
        if p:match("^%a:$") then p = p .. "\\" end
    else
        p = p:gsub("/+", "/"):gsub("/+$", "")
        if p == "" then p = "/" end
    end
    return p
end

local function join_normalized(a, b)
    return normalize_path(utils.join_path(a, b))
end

local function get_home_dir()
    if is_windows then
        local up = os.getenv("USERPROFILE")
        if up and up ~= "" then return normalize_path(up) end
        local d, p = os.getenv("HOMEDRIVE"), os.getenv("HOMEPATH")
        if d and p then return normalize_path(d .. p) end
    end
    return normalize_path(os.getenv("HOME") or mp.get_property("working-directory") or utils.getcwd())
end

local function get_temp_dir()
    if is_windows then
        return normalize_path(os.getenv("TEMP") or os.getenv("TMP") or get_home_dir())
    end
    return normalize_path(os.getenv("TMPDIR") or "/tmp")
end

local function get_clips_dir(video_path)
    video_path = decode_file_uri(video_path)
    local dir
    if is_url(video_path) then
        dir = join_normalized(get_home_dir(), "Videos")
    else
        dir = utils.split_path(video_path)
        if dir == "" or not is_abs_path(dir) then
            local wd = mp.get_property("working-directory") or utils.getcwd()
            dir = utils.join_path(wd, dir)
        end
    end
    return join_normalized(dir, options.clips_folder)
end

local function sanitize_filename(name)
    name = (name or "clip"):gsub('[<>:"/\\|?*%c]', ""):gsub("%s+", " "):match("^%s*(.-)%s*$")
    if name == "" then name = "clip" end
    if #name > 80 then name = name:sub(1, 80):match("^(.-)%s*$") end
    return name
end

local function find_unique_filename(clips_dir, base_name, start_t, end_t, format)
    local stem = string.format("%s [%s-%s]", base_name, fmt_time(start_t, true), fmt_time(end_t, true))
    local n = 2
    while true do
        local candidate = string.format("%s (%d).%s", stem, n, format)
        local candidate_path = join_normalized(clips_dir, candidate)
        if not utils.file_info(candidate_path) then
            return candidate, candidate_path, n
        end
        n = n + 1
    end
end

local function ensure_dir(dir)
    dir = normalize_path(dir)
    if utils.file_info(dir) then return true end
    if is_windows then
        local ps_path = dir:gsub("'", "''")
        mp.command_native({
            name = "subprocess",
            args = {
                "powershell",
                "-NoProfile",
                "-NonInteractive",
                "-WindowStyle", "Hidden",
                "-Command",
                "[void][System.IO.Directory]::CreateDirectory('" .. ps_path .. "')",
            },
            playback_only = false,
        })
    else
        mp.command_native({
            name = "subprocess",
            args = { "mkdir", "-p", dir },
            playback_only = false,
        })
    end
    return utils.file_info(dir) ~= nil
end

local function ensure_progress_reporter()
    local reporter_path = join_normalized(get_temp_dir(), "mpv_quick_clip_reporter_v1.lua")
    if utils.file_info(reporter_path) then return reporter_path end
    local f = io.open(reporter_path, "w")
    if not f then return nil end
    f:write([[
local mp = require("mp")
local out = mp.get_opt("qc_prog")
if not out or out == "" then return end
local last = -1
mp.observe_property("time-pos", "number", function(_, val)
    if not val then return end
    local now = mp.get_time()
    if now - last < 0.1 then return end
    last = now
    local f = io.open(out, "w")
    if f then
        f:write(string.format("%.3f", val))
        f:close()
    end
end)
]])
    f:close()
    return reporter_path
end

local function path_to_file_uri(filepath)
    local encoded = filepath:gsub("([^A-Za-z0-9_%.~/-])", function(c)
        return string.format("%%%02X", string.byte(c))
    end)
    return "file://" .. encoded
end

local function copy_file_to_clipboard(filepath, on_done)
    filepath = normalize_path(filepath)
    if is_windows then
        local ps_path = filepath:gsub("'", "''")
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
    elseif is_macos then
        local apple_path = filepath:gsub("\\", "\\\\"):gsub('"', '\\"')
        mp.command_native_async({
            name = "subprocess",
            args = {
                "osascript", "-e",
                'set the clipboard to (POSIX file "' .. apple_path .. '")',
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

-- =========================================================================
-- Visual Drawing Helpers (ASS Vector Graphics)
-- =========================================================================

local function draw_round_box(ass, x0, y0, x1, y1, radius, fill_hex, fill_alpha, border_hex, border_size)
    if x1 <= x0 or y1 <= y0 then return end
    local r = math.min(radius or 0, math.floor((x1 - x0) / 2), math.floor((y1 - y0) / 2))
    local bord = border_size or 0
    local tags = string.format("{\\an7\\pos(0,0)\\bord%g\\shad0\\1c&H%s&\\1a&H%s&",
        bord, fill_hex, fill_alpha or "00")
    if bord > 0 and border_hex then
        tags = tags .. string.format("\\3c&H%s&\\3a&H48&", border_hex)
    end
    tags = tags .. "}"
    ass:new_event()
    ass:append(tags)
    ass:draw_start()
    if r > 0 then
        ass:round_rect_cw(x0, y0, x1, y1, r)
    else
        ass:rect_cw(x0, y0, x1, y1)
    end
    ass:draw_stop()
end

local function draw_text(ass, x, y, size, color_hex, text, align, bold)
    ass:new_event()
    ass:append(string.format("{\\an%d\\pos(%.1f,%.1f)\\bord0.8\\shad0\\3c&H000000&\\3a&H66&\\fs%.1f\\1c&H%s&\\b%d}%s",
        align or 7, x, y, size, color_hex or THEME.text, bold and 1 or 0, text))
end

local function draw_keycap(ass, x, y, key_label, s)
    local kw = math.max(22 * s, (#key_label * 9 + 12) * s)
    local kh = 20 * s
    draw_round_box(ass, x, y, x + kw, y + kh, 4 * s, THEME.key_bg, "28", THEME.border, 1)
    draw_text(ass, x + kw / 2, y + kh / 2, 13 * s, THEME.accent, ass_escape(key_label), 5, true)
    return kw
end

local function draw_progress_bar(ass, x, y, w, h, pct, has_pos, format, anim_tick, s)
    local r = h / 2
    draw_round_box(ass, x, y, x + w, y + h, r, THEME.track, "30", nil, 0)

    local finalizing_gif = (format == "gif") and has_pos and (pct >= 0.98)
    if has_pos and not finalizing_gif then
        local fill_w = math.max(h, w * clamp(pct, 0, 1))
        local bar_col = (pct >= 0.99) and THEME.green or THEME.accent
        draw_round_box(ass, x, y, x + fill_w, y + h, r, bar_col, "00", nil, 0)
    else
        local base_col = finalizing_gif and THEME.green or THEME.accent
        if finalizing_gif then
            draw_round_box(ass, x, y, x + w, y + h, r, base_col, "88", nil, 0)
        end
        local seg_w = w * 0.28
        local phase = (anim_tick % 20) / 20
        local sx = x + (w - seg_w) * (0.5 - 0.5 * math.cos(phase * math.pi * 2))
        draw_round_box(ass, sx, y, sx + seg_w, y + h, r, base_col, "00", nil, 0)
    end
end

local render

local function poll_encode_progress()
    if not state.encode_prog_file then return end
    local f = io.open(state.encode_prog_file, "r")
    if not f then return end
    local content = f:read("*a")
    f:close()
    local pos = tonumber(content)
    if pos then
        local dur = state.encode_end_t - state.encode_start_t
        if dur > 0 then
            state.encode_pct = clamp((pos - state.encode_start_t) / dur, 0, 1)
            state.encode_has_pos = true
        end
    end
end

local function update_ui_timer()
    local need_timer = state.visible or (state.encode_handle ~= nil)
    if need_timer and not state.ui_timer then
        state.ui_timer = mp.add_periodic_timer(0.1, function()
            state.anim_tick = state.anim_tick + 1
            if state.encode_handle then
                poll_encode_progress()
            end
            render()
        end)
    elseif not need_timer and state.ui_timer then
        state.ui_timer:kill()
        state.ui_timer = nil
    end
end

local function show_toast(kind, title, subtitle, detail, duration)
    if state.toast_timer then
        state.toast_timer:kill()
        state.toast_timer = nil
    end
    state.toast = {
        kind = kind or "info",
        title = title or "",
        subtitle = subtitle,
        detail = detail,
    }
    render()
    state.toast_timer = mp.add_timeout(duration or 4.5, function()
        state.toast = nil
        state.toast_timer = nil
        render()
    end)
end

local function draw_toast_card(ass, x, y, w, s)
    local t = state.toast
    if not t then return 0 end

    local accent = THEME.accent
    local icon = "●"
    if t.kind == "success" then
        accent = THEME.green
        icon = "✓"
    elseif t.kind == "warn" then
        accent = THEME.amber
        icon = "!"
    elseif t.kind == "error" then
        accent = THEME.red
        icon = "✕"
    end

    local pad = 13 * s
    local h = pad * 2 + 20 * s
    if t.subtitle and t.subtitle ~= "" then h = h + 18 * s end
    if t.detail and t.detail ~= "" then h = h + 17 * s end

    draw_round_box(ass, x, y, x + w, y + h, 8 * s, THEME.bg, THEME.bg_a, THEME.border, 1)

    local tx = x + 16 * s
    local cy = y + pad
    draw_text(ass, tx, cy, 16 * s, accent, icon, 7, true)
    draw_text(ass, tx + 18 * s, cy, 16 * s, THEME.text, ass_escape(truncate_text(t.title, 44)), 7, true)
    cy = cy + 20 * s

    if t.subtitle and t.subtitle ~= "" then
        draw_text(ass, tx + 18 * s, cy, 13.5 * s, THEME.secondary, ass_escape(truncate_text(t.subtitle, 54)), 7, false)
        cy = cy + 18 * s
    end
    if t.detail and t.detail ~= "" then
        draw_text(ass, tx + 18 * s, cy, 12.5 * s, THEME.secondary, ass_escape(truncate_text(t.detail, 56)), 7, false)
    end
    return h
end

local function draw_prompt_card(ass, x, y, w, s)
    local p = state.prompt
    if not p then return 0 end

    local ix = x + 16 * s
    local iw = w - 32 * s
    local h = 158 * s

    draw_round_box(ass, x, y, x + w, y + h, 10 * s, THEME.bg, THEME.bg_a, THEME.border, 1)

    local cy = y + 14 * s
    draw_text(ass, ix, cy, 17 * s, THEME.amber, "!", 7, true)
    draw_text(ass, ix + 16 * s, cy, 17 * s, THEME.text, "Clip already exists", 7, true)

    cy = cy + 24 * s
    local existing_label = truncate_text(p.filename, 42)
    if p.existing_size ~= "" then
        existing_label = existing_label .. " (" .. p.existing_size .. ")"
    end
    draw_text(ass, ix, cy, 13 * s, THEME.secondary, ass_escape(existing_label), 7, false)

    cy = cy + 22 * s
    draw_round_box(ass, ix, cy, ix + iw, cy + 1, 0, THEME.border, "66", nil, 0)
    cy = cy + 12 * s

    local kwr = draw_keycap(ass, ix, cy, "r", s)
    draw_text(ass, ix + kwr + 10 * s, cy + 2 * s, 14.5 * s, THEME.text, "Save as new", 7, true)
    draw_text(ass, ix + iw, cy + 3 * s, 13 * s, THEME.accent,
        ass_escape(string.format("… (%d).%s", p.alt_num, p.format)), 9, true)

    cy = cy + 28 * s
    local kwy = draw_keycap(ass, ix, cy, "y", s)
    draw_text(ass, ix + kwy + 10 * s, cy + 2 * s, 14.5 * s, THEME.amber, "Overwrite existing", 7, true)

    cy = cy + 28 * s
    local kwn = draw_keycap(ass, ix, cy, "n", s)
    draw_text(ass, ix + kwn + 10 * s, cy + 2 * s, 14.5 * s, THEME.secondary, "Cancel", 7, false)
    draw_text(ass, ix + iw, cy + 3 * s, 12.5 * s, THEME.secondary, "ESC cancel", 9, false)

    return h
end

local function draw_floating_progress(ass, x, y, w, s)
    local pad = 14 * s
    local h = 92 * s

    draw_round_box(ass, x, y, x + w, y + h, 8 * s, THEME.bg, THEME.bg_a, THEME.border, 1)

    local ix = x + 16 * s
    local iw = w - 32 * s
    local cy = y + pad

    local fmt_name = (state.encode_format or ""):upper()
    local finalizing_gif = (state.encode_format == "gif") and state.encode_has_pos and (state.encode_pct >= 0.98)
    local title = finalizing_gif and ("Finalizing " .. fmt_name .. " palette…") or ("Encoding " .. fmt_name)
    draw_text(ass, ix, cy, 16 * s, THEME.text, ass_escape(title), 7, true)

    local pct_str
    if finalizing_gif then
        pct_str = "99%"
    elseif state.encode_has_pos then
        pct_str = string.format("%d%%", math.floor(state.encode_pct * 100 + 0.5))
    else
        pct_str = "…"
    end
    draw_text(ass, ix + iw, cy, 16 * s, finalizing_gif and THEME.green or THEME.accent, pct_str, 9, true)

    cy = cy + 26 * s
    draw_progress_bar(ass, ix, cy, iw, 10 * s, state.encode_pct, state.encode_has_pos, state.encode_format, state.anim_tick, s)

    cy = cy + 20 * s
    local elapsed = math.max(0, mp.get_time() - state.encode_started_at)
    local clip_dur = math.max(0, state.encode_end_t - state.encode_start_t)
    local left_meta = string.format("%.1fs elapsed  •  %.1fs clip  •  %s", elapsed, clip_dur, state.encode_tag or "")
    draw_text(ass, ix, cy, 12.5 * s, THEME.secondary, ass_escape(truncate_text(left_meta, 44)), 7, false)
    draw_text(ass, ix + iw, cy, 12 * s, THEME.secondary, "Shift+W → x cancel", 9, false)

    return h
end

local function draw_main_menu(ass, x, y, w, s)
    local ix = x + 16 * s
    local iw = w - 32 * s

    local is_encoding = (state.encode_handle ~= nil)
    local card_h = (is_encoding and 410 or 364) * s

    draw_round_box(ass, x, y, x + w, y + card_h, 10 * s, THEME.bg, THEME.bg_a, THEME.border, 1)

    local cy = y + 14 * s

    -- Header row
    draw_text(ass, ix, cy, 20 * s, THEME.text, "Quick Clipper", 7, true)
    local subs_on = mp.get_property_bool("sub-visibility", true)
    local pill_col = subs_on and THEME.green or THEME.red
    local pill_txt = subs_on and "● SUBS ON" or "○ SUBS OFF"
    draw_text(ass, ix + iw, cy + 3 * s, 13.5 * s, pill_col, pill_txt .. " {\\1c&H" .. THEME.secondary .. "&}[v]", 9, true)

    cy = cy + 30 * s
    draw_round_box(ass, ix, cy, ix + iw, cy + 1, 0, THEME.border, "66", nil, 0)
    cy = cy + 12 * s

    -- Start / End timestamps
    local kw1 = draw_keycap(ass, ix, cy, "1", s)
    draw_text(ass, ix + kw1 + 8 * s, cy + 2 * s, 14.5 * s, THEME.secondary, "Start ", 7, false)
    draw_text(ass, ix + kw1 + 52 * s, cy + 2 * s, 14.5 * s,
        state.start_time and THEME.text or THEME.secondary, fmt_time(state.start_time), 7, true)

    local mid_x = ix + iw * 0.52
    local kw2 = draw_keycap(ass, mid_x, cy, "2", s)
    draw_text(ass, mid_x + kw2 + 8 * s, cy + 2 * s, 14.5 * s, THEME.secondary, "End ", 7, false)
    draw_text(ass, mid_x + kw2 + 42 * s, cy + 2 * s, 14.5 * s,
        state.end_time and THEME.text or THEME.secondary, fmt_time(state.end_time), 7, true)

    -- Mini visual timeline bar
    cy = cy + 30 * s
    local bar_h = 8 * s
    local total_dur = mp.get_property_number("duration") or 0
    local now_pos = mp.get_property_number("time-pos") or 0
    draw_round_box(ass, ix, cy, ix + iw, cy + bar_h, bar_h / 2, THEME.track, "30", nil, 0)

    if total_dur > 0 then
        local eff_end = state.end_time
        local live_end = false
        if state.start_time and not eff_end and now_pos > state.start_time then
            eff_end = now_pos
            live_end = true
        end

        if state.start_time and eff_end and eff_end > state.start_time then
            local sx = ix + iw * clamp(state.start_time / total_dur, 0, 1)
            local ex = ix + iw * clamp(eff_end / total_dur, 0, 1)
            if ex - sx < 4 * s then ex = math.min(ix + iw, sx + 4 * s) end
            draw_round_box(ass, sx, cy, ex, cy + bar_h, bar_h / 2,
                live_end and THEME.amber or THEME.accent, live_end and "28" or "00", nil, 0)
        elseif state.start_time then
            local sx = ix + iw * clamp(state.start_time / total_dur, 0, 1)
            draw_round_box(ass, sx - 1.5 * s, cy - 2 * s, sx + 1.5 * s, cy + bar_h + 2 * s, 1, THEME.accent, "00", nil, 0)
        end

        local px = ix + iw * clamp(now_pos / total_dur, 0, 1)
        draw_round_box(ass, px - 1.5 * s, cy - 3 * s, px + 1.5 * s, cy + bar_h + 3 * s, 1, THEME.text, "00", nil, 0)
    end

    -- Duration badge & jump hints
    cy = cy + 16 * s
    local disp_end = state.end_time or (state.start_time and now_pos > state.start_time and now_pos or nil)
    if state.start_time and disp_end and disp_end > state.start_time then
        local dur = disp_end - state.start_time
        local dur_col = (dur <= 12) and THEME.green or ((dur <= 30) and THEME.amber or THEME.red)
        local suffix = state.end_time and "" or " (live)"
        draw_text(ass, ix, cy, 13.5 * s, dur_col, string.format("● Clip: %.1fs%s", dur, suffix), 7, true)
    else
        draw_text(ass, ix, cy, 13 * s, THEME.secondary, "Press 1 for start, then 2 (or export directly)", 7, false)
    end
    draw_text(ass, ix + iw, cy, 12.5 * s, THEME.secondary, "! / @ jump", 9, false)

    cy = cy + 26 * s

    -- Preview, Encoder & MP4 Quality rows
    local kwp = draw_keycap(ass, ix, cy, "p", s)
    draw_text(ass, ix + kwp + 10 * s, cy + 2 * s, 14.5 * s,
        state.previewing and THEME.green or THEME.text,
        state.previewing and "■ Stop preview loop" or "Preview loop", 7, state.previewing)

    cy = cy + 28 * s
    local kwe = draw_keycap(ass, ix, cy, "e", s)
    local enc_label = state.encoder_mode
    if enc_label == "auto" and state.resolved_mp4 then
        enc_label = "auto → " .. state.resolved_mp4
    end
    draw_text(ass, ix + kwe + 10 * s, cy + 2 * s, 14.5 * s, THEME.text, "Encoder", 7, false)
    draw_text(ass, ix + iw, cy + 2 * s, 14 * s, THEME.accent, ass_escape(enc_label), 9, true)

    cy = cy + 28 * s
    local kwq = draw_keycap(ass, ix, cy, "q", s)
    local q_preset = MP4_PRESETS[state.mp4_quality] or MP4_PRESETS.source
    draw_text(ass, ix + kwq + 10 * s, cy + 2 * s, 14.5 * s, THEME.text, "MP4 Quality", 7, false)
    draw_text(ass, ix + iw, cy + 2 * s, 14 * s, q_preset.color, ass_escape(q_preset.label), 9, true)

    cy = cy + 30 * s
    draw_round_box(ass, ix, cy, ix + iw, cy + 1, 0, THEME.border, "66", nil, 0)
    cy = cy + 12 * s

    -- Export actions
    local actions = {
        { "g", "Export GIF",        "no audio • palette" },
        { "w", "Export WebM",       "small • with audio" },
        { "m", "Export MP4",        q_preset.action_hint },
        { "o", "Open clips folder", "" },
    }
    for _, act in ipairs(actions) do
        local kw = draw_keycap(ass, ix, cy, act[1], s)
        draw_text(ass, ix + kw + 10 * s, cy + 2 * s, 14.5 * s, THEME.text, act[2], 7, true)
        if act[3] ~= "" then
            local hint_col = (act[1] == "m" and state.mp4_quality == "lossless") and THEME.amber or THEME.secondary
            draw_text(ass, ix + iw, cy + 3 * s, 12.5 * s, hint_col, act[3], 9, false)
        end
        cy = cy + 27 * s
    end

    -- Inline progress bar if currently encoding while menu is open
    if is_encoding then
        cy = cy + 4 * s
        local pct_txt = state.encode_has_pos and string.format("%d%%", math.floor(state.encode_pct * 100 + 0.5)) or "…"
        draw_text(ass, ix, cy, 13 * s, THEME.accent,
            "Encoding " .. (state.encode_format or ""):upper() .. " (" .. pct_txt .. ")", 7, true)
        draw_text(ass, ix + iw, cy, 12.5 * s, THEME.red, "[x] Cancel", 9, true)
        cy = cy + 19 * s
        draw_progress_bar(ass, ix, cy, iw, 8 * s, state.encode_pct, state.encode_has_pos, state.encode_format, state.anim_tick, s)
    end

    -- Footer hint
    cy = y + card_h - 24 * s
    draw_text(ass, ix, cy, 12 * s, THEME.secondary, "Space / ← → scrub  •  , . frame step", 7, false)
    draw_text(ass, ix + iw, cy, 12 * s, THEME.secondary, "ESC close", 9, false)

    return card_h
end

render = function()
    local has_content = state.visible or (state.prompt ~= nil) or (state.encode_handle ~= nil) or (state.toast ~= nil)
    if not has_content then
        overlay:remove()
        return
    end

    local w, h = mp.get_osd_size()
    if not w or w <= 0 or not h or h <= 0 then return end

    local res_y = 720
    local res_x = math.floor(res_y * (w / h) + 0.5)
    overlay.res_x = res_x
    overlay.res_y = res_y

    local s = options.ui_scale
    local margin = 18 * s
    local card_w = math.min(430 * s, res_x - margin * 2)
    local ass = assdraw.ass_new()
    local next_y = margin

    if state.prompt then
        local prh = draw_prompt_card(ass, margin, next_y, card_w, s)
        next_y = next_y + prh + 10 * s
    elseif state.visible then
        local mh = draw_main_menu(ass, margin, next_y, card_w, s)
        next_y = next_y + mh + 10 * s
    elseif state.encode_handle then
        local ph = draw_floating_progress(ass, margin, next_y, math.min(400 * s, res_x - margin * 2), s)
        next_y = next_y + ph + 10 * s
    end

    if state.toast then
        draw_toast_card(ass, margin, next_y, card_w, s)
    end

    overlay.data = ass.text
    overlay:update()
end

-- =========================================================================
-- Overwrite Prompt Lifecycle
-- =========================================================================

local PROMPT_KEYS = { "r", "y", "n", "ESC" }

local function close_overwrite_prompt()
    if not state.prompt then return end
    state.prompt = nil
    for _, key in ipairs(PROMPT_KEYS) do
        mp.remove_key_binding("qc_prompt_" .. key)
    end
    render()
end

local function show_overwrite_prompt(filename, out_path, alt_filename, alt_out_path, alt_num, format, on_choose)
    close_overwrite_prompt()
    state.prompt = {
        filename = filename,
        out_path = out_path,
        existing_size = fmt_size(out_path),
        alt_filename = alt_filename,
        alt_out_path = alt_out_path,
        alt_num = alt_num,
        format = format,
    }

    mp.add_forced_key_binding("r", "qc_prompt_r", function()
        close_overwrite_prompt()
        on_choose(alt_filename, alt_out_path)
    end)
    mp.add_forced_key_binding("y", "qc_prompt_y", function()
        close_overwrite_prompt()
        on_choose(filename, out_path)
    end)
    local function cancel_prompt()
        close_overwrite_prompt()
        show_toast("info", "Export cancelled", "Existing clip was kept.", nil, 2.5)
    end
    mp.add_forced_key_binding("n", "qc_prompt_n", cancel_prompt)
    mp.add_forced_key_binding("ESC", "qc_prompt_ESC", cancel_prompt)

    render()
end

-- =========================================================================
-- Encoding Engine
-- =========================================================================

local HDR_TONEMAP_FILTER = "zscale=t=linear:npl=100,format=gbrpf32le,zscale=p=bt709,tonemap=tonemap=hable:desat=0,zscale=t=bt709:m=bt709:r=tv"

local function build_encode_cmd(path, out_path, start_t, end_t, format, encoder, tracks, use_tonemap, reporter_path, prog_file, mp4_quality_key)
    local cmd = {
        mpv_bin, path,
        "--no-config",
        "--start=" .. string.format("%.3f", start_t),
        "--end=" .. string.format("%.3f", end_t),
        "--loop-file=no",
        "--no-pause",
    }

    if reporter_path and prog_file then
        table.insert(cmd, "--script=" .. reporter_path)
        table.insert(cmd, "--script-opts-append=qc_prog=" .. prog_file)
    end

    if is_url(path) then
        local ytdl_fmt = mp.get_property("ytdl-format")
        if ytdl_fmt and ytdl_fmt ~= "" then
            table.insert(cmd, "--ytdl-format=" .. ytdl_fmt)
        end
    end

    if tracks.vid then table.insert(cmd, "--vid=" .. tostring(tracks.vid)) end

    if tracks.sub then
        if tracks.sub.external and tracks.sub["external-filename"] then
            table.insert(cmd, "--sub-file=" .. tracks.sub["external-filename"])
        else
            table.insert(cmd, "--sid=" .. tostring(tracks.sub.id))
        end
        local sub_delay = mp.get_property_number("sub-delay", 0)
        if sub_delay ~= 0 then
            table.insert(cmd, "--sub-delay=" .. tostring(sub_delay))
        end
    else
        table.insert(cmd, "--sid=no")
    end

    local deint = mp.get_property("deinterlace") == "yes"
    local vparams = mp.get_property_native("video-params") or {}
    local vid_w = vparams.w or 0
    local vid_h = vparams.h or 0
    local disp_w = vparams.dw or vid_w
    local disp_h = vparams.dh or vid_h
    local is_anamorphic = (vid_w > 0 and vid_h > 0) and (math.abs(disp_w - vid_w) > 1 or math.abs(disp_h - vid_h) > 1)
    local is_odd_dim = (vid_w % 2 == 1) or (vid_h % 2 == 1)

    local vrot_str = mp.get_property("video-rotate")
    local vrot_num = tonumber(vrot_str) or 0

    if format == "gif" then
        table.insert(cmd, "--aid=no")
        table.insert(cmd, "--ovc=gif")

        local vf = {
            string.format("trim=start=%.3f:end=%.3f", start_t, end_t),
        }
        if deint then
            table.insert(vf, "yadif=mode=1")
        end
        if use_tonemap then
            table.insert(vf, HDR_TONEMAP_FILTER .. ",format=yuv420p")
        end
        table.insert(vf, "fps=" .. tostring(options.gif_fps))

        if is_anamorphic then
            table.insert(vf, "scale=trunc(iw*sar/2)*2:trunc(ih/2)*2:flags=lanczos,setsar=1")
        elseif is_odd_dim then
            table.insert(vf, "scale=trunc(iw/2)*2:trunc(ih/2)*2")
        end

        if options.gif_max_height > 0 and disp_h > options.gif_max_height then
            table.insert(vf, "scale=-2:" .. tostring(options.gif_max_height) .. ":flags=lanczos")
        end

        if vrot_num == 90 then
            table.insert(vf, "transpose=1")
        elseif vrot_num == 270 then
            table.insert(vf, "transpose=2")
        elseif vrot_num == 180 then
            table.insert(vf, "transpose=1,transpose=1")
        end

        table.insert(cmd, "--vf-add=lavfi=[[in]" .. table.concat(vf, ",") .. "[out]]")
        if tracks.sub then
            table.insert(cmd, "--vf-add=sub")
        end
        table.insert(cmd, "--vf-add=lavfi=[[in]split[a][b];[a]palettegen[p];[b][p]paletteuse=diff_mode=rectangle:dither=bayer:bayer_scale=2[out]]")

    else
        if deint then
            table.insert(cmd, "--deinterlace=yes")
        end
        if vrot_str and vrot_str ~= "" and vrot_str ~= "0" and vrot_str ~= "no" then
            table.insert(cmd, "--video-rotate=" .. vrot_str)
        end
        if use_tonemap then
            table.insert(cmd, "--vf-add=lavfi=[[in]" .. HDR_TONEMAP_FILTER .. "[out]]")
        end
        if is_odd_dim then
            table.insert(cmd, "--vf-add=lavfi=[scale=trunc(iw/2)*2:trunc(ih/2)*2]")
        end

        if format == "mp4" then
            local q = MP4_PRESETS[mp4_quality_key] or MP4_PRESETS.source
            local is_lossless = (mp4_quality_key == "lossless")

            if tracks.aid then
                table.insert(cmd, "--aid=" .. tostring(tracks.aid))
                table.insert(cmd, "--oac=aac")
                table.insert(cmd, "--oacopts=b=" .. tostring(q.audio) .. "k")
            else
                table.insert(cmd, "--aid=no")
            end

            table.insert(cmd, "--ovc=" .. encoder)

            if encoder == "libx264" then
                if is_lossless then
                    table.insert(cmd, "--ovcopts=crf=0,preset=fast")
                else
                    table.insert(cmd, string.format("--ovcopts=crf=%d,preset=%s", q.crf, options.mp4_preset))
                end
                table.insert(cmd, "--vf-add=format=yuv420p")
            elseif encoder == "h264_nvenc" then
                if is_lossless then
                    table.insert(cmd, "--ovcopts=tune=lossless,rc=constqp,qp=0")
                else
                    table.insert(cmd, string.format("--ovcopts=rc=vbr,cq=%d,b=0,preset=p5", q.hw_q))
                end
                table.insert(cmd, "--vf-add=format=yuv420p")
            elseif encoder == "h264_amf" then
                table.insert(cmd, string.format("--ovcopts=rc=cqp,qp_i=%d,qp_p=%d,quality=quality", q.hw_q, q.hw_q))
                table.insert(cmd, "--vf-add=format=nv12")
            elseif encoder == "h264_qsv" then
                table.insert(cmd, string.format("--ovcopts=global_quality=%d,preset=medium", q.hw_q))
                table.insert(cmd, "--vf-add=format=nv12")
            elseif encoder == "h264_videotoolbox" then
                table.insert(cmd, string.format("--ovcopts=b=%dk", q.hw_bitrate))
                table.insert(cmd, "--vf-add=format=yuv420p")
            elseif encoder == "h264_mf" then
                table.insert(cmd, string.format("--ovcopts=b=%dk", q.hw_bitrate))
                table.insert(cmd, "--vf-add=format=nv12")
            else
                table.insert(cmd, string.format("--ovcopts=b=%dk", q.hw_bitrate))
                table.insert(cmd, "--vf-add=format=yuv420p")
            end

            table.insert(cmd, "--ofopts=movflags=+faststart")

        else -- webm
            if tracks.aid then
                table.insert(cmd, "--aid=" .. tostring(tracks.aid))
                if encoder == "libvpx" then
                    table.insert(cmd, "--oac=libvorbis")
                else
                    table.insert(cmd, "--oac=libopus")
                end
                table.insert(cmd, "--oacopts=b=" .. tostring(options.webm_audio_kbps) .. "k")
            else
                table.insert(cmd, "--aid=no")
            end

            table.insert(cmd, "--ovc=" .. encoder)
            if encoder == "libvpx-vp9" then
                table.insert(cmd, string.format(
                    "--ovcopts=crf=%d,b=0,deadline=good,cpu-used=4,row-mt=1,threads=4",
                    options.webm_crf
                ))
                table.insert(cmd, "--vf-add=format=yuv420p")
            elseif encoder == "vp9_qsv" then
                table.insert(cmd, string.format("--ovcopts=global_quality=%d,preset=medium", options.webm_crf))
                table.insert(cmd, "--vf-add=format=nv12")
            else
                table.insert(cmd, "--ovcopts=crf=10,b=0,quality=good,cpu-used=2,threads=4")
                table.insert(cmd, "--vf-add=format=yuv420p")
            end
        end
    end

    table.insert(cmd, "--o=" .. out_path)
    return cmd
end

local function stop_preview()
    if state.previewing then
        mp.set_property("ab-loop-a", "no")
        mp.set_property("ab-loop-b", "no")
        state.previewing = false
    end
end

local hide_menu

local function cleanup_encode_state()
    state.encode_handle = nil
    state.encode_out_path = nil
    if state.encode_prog_file then
        os.remove(state.encode_prog_file)
        state.encode_prog_file = nil
    end
    state.encode_format = nil
    state.encode_tag = nil
    state.encode_pct = 0
    state.encode_has_pos = false
    update_ui_timer()
end

local function export_clip(format)
    if state.encode_handle then
        show_toast("warn", "Already encoding", "Press Shift+W then x to cancel the current job.", nil, 3.5)
        return
    end

    local tracks = get_selected_tracks()
    if not tracks.vid then
        show_toast("error", "No video track found", "Audio-only files cannot be exported as video/GIF.", nil, 4)
        return
    end

    local start_t = state.start_time
    local end_t = state.end_time

    if start_t and not end_t then
        local now = mp.get_property_number("time-pos")
        if now and now > start_t then
            end_t = now
            state.end_time = end_t
        end
    end

    if not start_t or not end_t then
        show_toast("warn", "Set start & end times first", "Press 1 at start, then 2 at end (or export directly).", nil, 3.5)
        return
    end
    if end_t <= start_t then
        show_toast("warn", "Invalid time range", "End time must be after start time.", nil, 3.5)
        return
    end

    local path = mp.get_property("path")
    if not path then return end

    local mp4_quality_key = state.mp4_quality
    local candidates = get_encoder_candidates(format)
    if #candidates == 0 then
        show_toast("error", "No compatible encoder found", "Your mpv build lacks a " .. format:upper() .. " encoder.", nil, 4.5)
        return
    end

    local gamma = mp.get_property("video-params/gamma") or ""
    local is_hdr = options.hdr_tonemap and (gamma == "pq" or gamma == "hlg")
    local jobs = {}
    if is_hdr then
        for _, enc in ipairs(candidates) do
            table.insert(jobs, { encoder = enc, tonemap = true })
        end
    end
    for _, enc in ipairs(candidates) do
        table.insert(jobs, { encoder = enc, tonemap = false })
    end

    hide_menu()

    local clips_dir = get_clips_dir(path)
    if not ensure_dir(clips_dir) then
        show_toast("error", "Could not create clips folder", clips_dir, nil, 5)
        return
    end

    local raw_name = is_url(path) and mp.get_property("media-title") or mp.get_property("filename/no-ext")
    local base_name = sanitize_filename(raw_name)
    local filename = string.format("%s [%s-%s].%s",
        base_name, fmt_time(start_t, true), fmt_time(end_t, true), format)
    local out_path = join_normalized(clips_dir, filename)

    local function start_encode(final_filename, final_out_path)
        local reporter_path = ensure_progress_reporter()
        local prog_file = nil
        if reporter_path then
            prog_file = join_normalized(get_temp_dir(),
                string.format("mpv_qc_prog_%d_%d.txt", os.time(), math.random(100000, 999999)))
        end

        state.encode_cancelled = false
        state.encode_out_path = final_out_path
        state.encode_prog_file = prog_file
        state.encode_format = format
        state.encode_start_t = start_t
        state.encode_end_t = end_t
        state.encode_started_at = mp.get_time()
        state.encode_pct = 0
        state.encode_has_pos = false

        local function try_next(idx)
            local job = jobs[idx]
            if not job then
                cleanup_encode_state()
                os.remove(final_out_path)
                show_toast("error", "Encode failed", "Press ` to open the mpv console for error details.", nil, 5)
                render()
                return
            end

            os.remove(final_out_path)
            if prog_file then os.remove(prog_file) end
            state.encode_pct = 0
            state.encode_has_pos = false

            local tag_parts = { job.encoder }
            if format == "mp4" then table.insert(tag_parts, mp4_quality_key) end
            if job.tonemap then table.insert(tag_parts, "HDR→SDR") end
            local tag = table.concat(tag_parts, " • ")

            state.encode_tag = tag
            local cmd = build_encode_cmd(path, final_out_path, start_t, end_t, format, job.encoder, tracks, job.tonemap, reporter_path, prog_file, mp4_quality_key)
            msg.info("Running: " .. table.concat(cmd, " "))

            state.encode_handle = mp.command_native_async({
                name = "subprocess",
                args = cmd,
                playback_only = false,
                capture_stdout = true,
                capture_stderr = true,
            }, function(success, res)
                if state.encode_cancelled then
                    state.encode_cancelled = false
                    cleanup_encode_state()
                    os.remove(final_out_path)
                    show_toast("warn", "Encode cancelled", "Partial clip removed.", nil, 3)
                    return
                end

                if success and res and res.status == 0 then
                    local elapsed = math.max(0.1, mp.get_time() - state.encode_started_at)
                    cleanup_encode_state()

                    if state.encoder_mode == "auto" then
                        if format == "mp4" and mp4_quality_key ~= "lossless" then
                            state.resolved_mp4 = job.encoder
                        end
                        if format == "webm" then
                            state.resolved_webm = job.encoder
                        end
                    end

                    local size_str = fmt_size(final_out_path)
                    local sep = is_windows and "\\" or "/"
                    local sub_info = string.format("%s  •  %s  •  %.1fs", size_str ~= "" and size_str or "done", tag, elapsed)
                    local rel_path = options.clips_folder .. sep .. final_filename

                    copy_file_to_clipboard(final_out_path, function(copied)
                        if copied then
                            show_toast("success", "Saved & copied to clipboard!", sub_info, rel_path, 5)
                        else
                            show_toast("warn", "Saved (clipboard copy failed)", sub_info, rel_path, 5)
                        end
                    end)
                else
                    msg.warn("Attempt (" .. tag .. ") failed, trying fallback...", res and res.stderr or "")
                    try_next(idx + 1)
                end
            end)

            update_ui_timer()
            render()
        end

        try_next(1)
    end

    if utils.file_info(out_path) then
        local alt_filename, alt_out_path, alt_num = find_unique_filename(clips_dir, base_name, start_t, end_t, format)
        show_overwrite_prompt(filename, out_path, alt_filename, alt_out_path, alt_num, format, start_encode)
    else
        start_encode(filename, out_path)
    end
end

local function open_clips_folder()
    local path = mp.get_property("path")
    if not path then
        show_toast("warn", "No file loaded", nil, nil, 3)
        return
    end
    local clips_dir = get_clips_dir(path)
    if not ensure_dir(clips_dir) then
        show_toast("error", "Could not create clips folder", clips_dir, nil, 5)
        return
    end

    show_toast("info", "Opening clips folder", clips_dir, nil, 3)

    if is_windows then
        local ps_path = clips_dir:gsub("'", "''")
        local ps_cmd =
            "$p = [System.IO.Path]::GetFullPath('" .. ps_path .. "'); " ..
            "if (Test-Path -LiteralPath $p) { (New-Object -ComObject Shell.Application).Open($p) } else { exit 1 }"
        mp.command_native_async({
            name = "subprocess",
            args = {
                "powershell",
                "-NoProfile",
                "-NonInteractive",
                "-WindowStyle", "Hidden",
                "-STA",
                "-Command",
                ps_cmd,
            },
            playback_only = false,
            capture_stderr = true,
        }, function(success, res)
            if not (success and res and res.status == 0) then
                msg.error("Failed to open folder:", res and res.stderr or "")
                show_toast("error", "Could not open clips folder", "Press ` to check the mpv console.", nil, 4)
            end
        end)
    elseif is_macos then
        mp.command_native_async({
            name = "subprocess",
            args = { "open", clips_dir },
            playback_only = false,
            capture_stderr = true,
        }, function(success, res)
            if not (success and res and res.status == 0) then
                msg.error("Failed to open folder:", res and res.stderr or "")
                show_toast("error", "Could not open clips folder", "Press ` to check the mpv console.", nil, 4)
            end
        end)
    else
        mp.command_native_async({
            name = "subprocess",
            args = {
                "sh", "-c",
                'if command -v xdg-open >/dev/null 2>&1; then xdg-open "$1"; ' ..
                'elif command -v kioclient >/dev/null 2>&1; then kioclient openUrl "$1"; ' ..
                'elif command -v gio >/dev/null 2>&1; then gio open "$1"; ' ..
                'else exit 1; fi',
                "_", clips_dir,
            },
            playback_only = false,
            capture_stderr = true,
        }, function(success, res)
            if not (success and res and res.status == 0) then
                msg.error("Failed to open folder:", res and res.stderr or "")
                show_toast("error", "Could not open clips folder", "Press ` to check the mpv console.", nil, 4)
            end
        end)
    end
end

-- =========================================================================
-- Keybindings & Lifecycle
-- =========================================================================

local menu_keys = {
    ["1"] = function()
        state.start_time = mp.get_property_number("time-pos")
        if state.end_time and state.start_time and state.end_time <= state.start_time then
            state.end_time = nil
        end
        render()
    end,
    ["2"] = function()
        state.end_time = mp.get_property_number("time-pos")
        render()
    end,
    ["!"] = function()
        if state.start_time then
            mp.set_property_number("time-pos", state.start_time)
            render()
        end
    end,
    ["@"] = function()
        if state.end_time then
            mp.set_property_number("time-pos", state.end_time)
            render()
        end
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
            show_toast("warn", "Cannot preview", "Set both start (1) and end (2) times first.", nil, 3)
        end
        render()
    end,
    ["e"] = function()
        local modes = get_encoder_cycle()
        local idx = 1
        for i, m in ipairs(modes) do
            if m == state.encoder_mode then
                idx = i
                break
            end
        end
        state.encoder_mode = modes[(idx % #modes) + 1]
        render()
    end,
    ["q"] = function()
        local idx = 1
        for i, q in ipairs(MP4_QUALITY_ORDER) do
            if q == state.mp4_quality then
                idx = i
                break
            end
        end
        state.mp4_quality = MP4_QUALITY_ORDER[(idx % #MP4_QUALITY_ORDER) + 1]
        render()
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
    update_ui_timer()
    render()
end

local function toggle_menu()
    if state.prompt then
        close_overwrite_prompt()
    end
    if state.visible then
        hide_menu()
    else
        state.visible = true
        for key, fn in pairs(menu_keys) do
            mp.add_forced_key_binding(key, "qc_" .. key, fn)
        end
        update_ui_timer()
        render()
    end
end

mp.add_key_binding(options.keybind, "quick-clip-toggle", toggle_menu)
mp.observe_property("sub-visibility", "bool", render)
mp.observe_property("osd-width", "number", render)
mp.observe_property("osd-height", "number", render)

mp.register_event("file-loaded", function()
    close_overwrite_prompt()
    state.start_time = nil
    state.end_time = nil
    stop_preview()
    if state.visible then render() end
end)

mp.register_event("shutdown", function()
    if state.encode_prog_file then
        os.remove(state.encode_prog_file)
    end
end)
