-- Hyprland 0.57 reads Lua only. Loaded by home-manager (nsimon) and symlinked for alfie.

local mainMod = "SUPER"

-- NVIDIA Wayland environment variables
hl.env("LIBVA_DRIVER_NAME", "nvidia")
hl.env("GBM_BACKEND", "nvidia-drm")
hl.env("__GLX_VENDOR_LIBRARY_NAME", "nvidia")
hl.env("WLR_NO_HARDWARE_CURSORS", "1")
hl.env("__GL_GSYNC_ALLOWED", "1")
hl.env("__GL_VRR_ALLOWED", "1")

-- GTK4 renderer: ngl handles VRAM pressure gracefully (gpu renderer SIGSEGVs on alloc failure)
hl.env("GSK_RENDERER", "ngl")

-- Qt/Application environment
hl.env("QT_STYLE_OVERRIDE", "Adwaita-Dark")
hl.env("QT_QPA_PLATFORMTHEME", "qt5ct")

-- Monitors
local lg   = "desc:LG Electronics 38GN950 008NTKFBE741"
local acer = "desc:Acer Technologies GN246HL LW3EE0058532"

-- vrr = 3: only fullscreen windows with content "game" (rules below). Below 48 fps NVIDIA's
-- Linux driver swings the panel between 48 and 160 Hz, seen as flicker (NSI-132).
hl.monitor({ output = lg,   mode = "3840x1600@160", position = "1080x0", scale = 1, vrr = 3 })
hl.monitor({ output = acer, mode = "1920x1080@60",  position = "0x0",    scale = 1, transform = 3 })
hl.monitor({ output = "",   mode = "preferred",     position = "auto",   scale = 1 })

hl.config({
    input = {
        kb_layout    = "",
        kb_variant   = "",
        kb_model     = "",
        kb_rules     = "",
        kb_options   = "ctrl:nocaps",
        repeat_rate  = 50,
        repeat_delay = 300,
        follow_mouse = 1,

        sensitivity    = 0,
        accel_profile  = "flat",
        force_no_accel = false,
    },

    general = {
        layout      = "dwindle",
        gaps_in     = 8,
        gaps_out    = 16,
        border_size = 2,
        col = {
            active_border   = 0xFFFFFFFF,
            inactive_border = 0x070707AE,
        },
    },

    master = {
        mfact = 0.33,
    },

    decoration = {
        rounding = 2,
    },

    animations = {
        enabled = true,
    },

    cursor = {
        min_refresh_rate = 48, -- the LG's VRR floor
    },

    xwayland = {
        force_zero_scaling = true,
    },
})

hl.curve("slow",     { type = "bezier", points = { {0, 0.85},   {0.3, 1}   } })
hl.curve("overshot", { type = "bezier", points = { {0.7, 0.6},  {0.1, 1.1} } })
hl.animation({ leaf = "windows",    enabled = true, speed = 5, bezier = "overshot", style = "slide" })
hl.animation({ leaf = "workspaces", enabled = true, speed = 6, bezier = "overshot" })

-- Bindings
hl.bind(mainMod .. " + Q",                 hl.dsp.window.close())
hl.bind(mainMod .. " + SHIFT + R",         hl.dsp.reload_config())
hl.bind(mainMod .. " + CTRL + Q",          hl.dsp.exec_cmd("hyprlock"))
hl.bind(mainMod .. " + CTRL + Delete",     hl.dsp.exit())

hl.bind(mainMod .. " + Return",    hl.dsp.exec_cmd("ghostty"))
hl.bind(mainMod .. " + Space",     hl.dsp.exec_cmd("rofi -no-lazy-grab -show drun -modi run -theme ~/.config/rofi/launcher/theme.rasi"))
hl.bind(mainMod .. " + V",         hl.dsp.exec_cmd("cliphist list | rofi -dmenu -theme ~/.config/rofi/spotlight/theme.rasi | cliphist decode | wl-copy"))
hl.bind(mainMod .. " + backslash", hl.dsp.exec_cmd("rbw unlocked 2>/dev/null || rbw unlock && rofi-rbw"))
hl.bind(mainMod .. " + period",    hl.dsp.exec_cmd('BEMOJI_PICKER_CMD="rofi -dmenu -theme ~/.config/rofi/spotlight/theme.rasi" bemoji -t'))

hl.bind("CTRL + SHIFT + Page_Up",   hl.dsp.exec_cmd("wpctl set-volume @DEFAULT_AUDIO_SINK@ 5%+"))
hl.bind("CTRL + SHIFT + Page_Down", hl.dsp.exec_cmd("wpctl set-volume @DEFAULT_AUDIO_SINK@ 5%-"))

local spotify = "dbus-send --print-reply --dest=org.mpris.MediaPlayer2.spotify /org/mpris/MediaPlayer2 org.mpris.MediaPlayer2.Player."
hl.bind("CTRL + SHIFT + right", hl.dsp.exec_cmd(spotify .. "Next"))
hl.bind("CTRL + SHIFT + left",  hl.dsp.exec_cmd(spotify .. "Previous"))
hl.bind("CTRL + SHIFT + up",    hl.dsp.exec_cmd(spotify .. "PlayPause"))

hl.bind(mainMod .. " + Escape", hl.dsp.send_shortcut({ mods = "SUPER", key = "escape", window = "class:^(discord)$" }))

hl.bind(mainMod .. " + code:118",                  hl.dsp.exec_cmd("hyprshot -m window --clipboard-only"))
hl.bind(mainMod .. " + CTRL + code:118",           hl.dsp.exec_cmd("hyprshot -m window --clipboard-only"))
hl.bind(mainMod .. " + ALT + code:118",            hl.dsp.exec_cmd("hyprshot -m output --clipboard-only"))
hl.bind(mainMod .. " + SHIFT + code:118",          hl.dsp.exec_cmd("hyprshot -m region --clipboard-only"))
-- Mac-like screenshot shortcuts
hl.bind(mainMod .. " + CTRL + SHIFT + 3", hl.dsp.exec_cmd("hyprshot -m output --clipboard-only"))
hl.bind(mainMod .. " + CTRL + SHIFT + 4", hl.dsp.exec_cmd("hyprshot -m region --clipboard-only"))

hl.bind(mainMod .. " + F", hl.dsp.window.fullscreen({ mode = "fullscreen" }))
hl.bind(mainMod .. " + T", hl.dsp.window.float({ action = "toggle" }))

hl.bind(mainMod .. " + G",   hl.dsp.group.toggle())
hl.bind(mainMod .. " + CTRL + tab", hl.dsp.group.next())

-- hypr-alttab: releasing Super commits (modifier = super in its config.ini).
hl.bind(mainMod .. " + tab",         hl.dsp.exec_cmd("hypr-alttab-ctl next"))
hl.bind(mainMod .. " + SHIFT + tab", hl.dsp.exec_cmd("hypr-alttab-ctl prev"))
hl.layer_rule({ match = { namespace = "^hypr-alttab$" }, blur = true, ignore_alpha = 0.3, no_anim = true })

hl.bind("ALT + tab", function()
    hl.dispatch(hl.dsp.window.cycle_next())
    hl.dispatch(hl.dsp.window.alter_zorder({ mode = "top" }))
end)

for i = 1, 9 do
    hl.bind(mainMod .. " + " .. i,           hl.dsp.focus({ workspace = i }))
    hl.bind(mainMod .. " + SHIFT + " .. i,   hl.dsp.window.move({ workspace = i }))
end

local dirs = { left = "left", right = "right", up = "up", down = "down" }
for key, dir in pairs(dirs) do
    hl.bind(mainMod .. " + " .. key,           hl.dsp.focus({ direction = dir }))
    hl.bind(mainMod .. " + SHIFT + " .. key,   hl.dsp.window.move({ direction = dir }))
end

hl.bind(mainMod .. " + CTRL + left",  hl.dsp.focus({ workspace = "-1" }))
hl.bind(mainMod .. " + CTRL + right", hl.dsp.focus({ workspace = "+1" }))
hl.bind(mainMod .. " + CTRL + up",    hl.dsp.focus({ monitor = "l" }))
hl.bind(mainMod .. " + CTRL + down",  hl.dsp.focus({ monitor = "r" }))

hl.bind(mainMod .. " + ALT + left",  hl.dsp.layout("splitratio -0.1"))
hl.bind(mainMod .. " + ALT + right", hl.dsp.layout("splitratio +0.1"))
hl.bind(mainMod .. " + ALT + up",    hl.dsp.layout("splitratio -0.1"))
hl.bind(mainMod .. " + ALT + down",  hl.dsp.layout("splitratio +0.1"))

-- Mouse bindings for moving and resizing windows
hl.bind(mainMod .. " + mouse:272", hl.dsp.window.drag(),   { mouse = true })
hl.bind(mainMod .. " + mouse:273", hl.dsp.window.resize(), { mouse = true })

-- Resize submap
hl.bind(mainMod .. " + R", hl.dsp.submap("resize"))
hl.define_submap("resize", function()
    hl.bind("left",  hl.dsp.window.resize({ x = -20, y = 0,  relative = true }))
    hl.bind("right", hl.dsp.window.resize({ x = 20,  y = 0,  relative = true }))
    hl.bind("up",    hl.dsp.window.resize({ x = 0,   y = -20, relative = true }))
    hl.bind("down",  hl.dsp.window.resize({ x = 0,   y = 20,  relative = true }))
    hl.bind("Escape",          hl.dsp.submap("reset"))
    hl.bind("Return",          hl.dsp.submap("reset"))
    hl.bind(mainMod .. " + R", hl.dsp.submap("reset"))
end)

-- Window rules
hl.window_rule({ match = { class = "^(org.pulseaudio.pavucontrol)$" }, float = true, size = "monitor_w*0.2 monitor_h*0.5" })

hl.window_rule({ match = { title = "^(Zen Twilight)$" }, workspace = "1" })

hl.window_rule({ match = { class = "^(steam)$" },             workspace = "2" })
hl.window_rule({ match = { class = "^(steam_app_default)$" }, workspace = "2" })

hl.window_rule({ match = { class = "^(rsi launcher\\.exe)$" }, suppress_event = "fullscreen maximize", workspace = "2" })

hl.window_rule({ match = { class = "^(Slack)$" }, workspace = "5" })
hl.window_rule({ match = { class = "^(com.t3tools.T3Code)$" }, workspace = "5" })

-- Vaultwarden (Bitwarden desktop) opens on the Acer's second workspace, off screen.
hl.window_rule({ match = { class = "^([Bb]itwarden)$" }, workspace = "7 silent" })

hl.window_rule({ match = { class = "^(discord)$" },   workspace = "6" })
hl.window_rule({ match = { class = "^(Spotify)$" },   workspace = "6" })
hl.window_rule({ match = { class = "^(steam)", title = "^(Friends List)$" }, workspace = "6" })

hl.window_rule({ match = { title = "^(Picture-in-Picture)$" }, float = true, pin = true })

hl.window_rule({ match = { class = "^(wineboot.exe)$" }, workspace = "3", no_initial_focus = true })

-- VRR for games. Players that declare "video" would get it too, at 24-30 fps.
hl.window_rule({ match = { class = "(?i)^(steam_app_.*|factorio)$" }, content = "game" })
hl.window_rule({ match = { content = "video" }, no_vrr = true })

-- Fixed 120 Hz while one of these is open: 30 and 60 fps then get an even 4 or 2 refreshes per frame.
-- At 160 Hz, 60 fps alternates 2 and 3, seen as ghosting. No VRR: they can drop below its 48 fps floor.
local at_120 = { ["vodka.exe"] = true, ["vodka-continued.exe"] = true, ["dolphin-emu"] = true }
hl.on("window.open", function(w)
    if at_120[w.class] then hl.monitor({ output = lg, mode = "3840x1600@119.98" }) end
end)
hl.on("window.close", function(w)
    if not at_120[w.class] then return end
    for _, o in ipairs(hl.get_windows()) do
        if o.address ~= w.address and at_120[o.class] then return end
    end
    hl.monitor({ output = lg, mode = "3840x1600@160" })
end)

-- Workspace rules
-- By ID, like the binds and window rules: "name:6" is a different workspace.
for i = 1, 5 do
    hl.workspace_rule({ workspace = tostring(i), monitor = lg })
end
for i = 6, 7 do
    hl.workspace_rule({ workspace = tostring(i), monitor = acer, layout_opts = { orientation = "top" } })
end

-- Programs
hl.on("hyprland.start", function()
    hl.exec_cmd("bitwarden")
    hl.exec_cmd("waybar")
    hl.exec_cmd("hyprpaper")
    hl.exec_cmd("wl-paste --type text --watch cliphist store")
    hl.exec_cmd("wl-paste --type image --watch cliphist store")
    hl.exec_cmd("lxqt-policykit-agent")
    hl.exec_cmd("hypridle")
    hl.exec_cmd("hyprsunset")
    hl.exec_cmd("zen-twilight")
    hl.exec_cmd("t3code-desktop")
    hl.exec_cmd("sleep 1 && steam")
    hl.exec_cmd("sleep 1 && discord")
    hl.exec_cmd("sleep 2 && spotify")
    hl.timer(function()
        hl.dispatch(hl.dsp.focus({ workspace = 1 }))
    end, { timeout = 3000, type = "oneshot" })
end)
