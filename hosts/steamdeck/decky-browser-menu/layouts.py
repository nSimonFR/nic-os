"""Writes our controller layouts next to Steam's own, as template://browser_menu_<browser|t3>_<pad>.vdf.

Steam's templates don't fit: the web browser one scrolls in steps and has no PlayStation version,
the gamepad one makes a trackpad click press the right stick instead of the mouse.
"""

import os

FOLDER = os.path.expanduser("~/.local/share/Steam/controller_base/templates")


def block(name, items, depth):
    tab = "\t" * depth
    body = "".join(
        block(k, v, depth + 1)
        if isinstance(v, (dict, list))
        else f'{tab}\t"{k}"\t\t"{v}"\n'
        for k, v in (items.items() if isinstance(items, dict) else items)
    )
    return f'{tab}"{name}"\n{tab}{{\n{body}{tab}}}\n'


def press(*bindings, on="Full_Press", **settings):
    return {
        "activators": {
            on: {
                "bindings": [("binding", b) for b in bindings],
                **({"settings": settings} if settings else {}),
            }
        }
    }


def pad(button):
    return press(f"xinput_button {button}")


def key(*names):
    return press(*(f"key_press {n}" for n in names))


def mouse(button, **how):
    return press(f"mouse_button {button}", **how)


def repeat(direction):
    return press(f"mouse_wheel {direction}", hold_repeats=1, repeat_rate=50)


KEYBOARD = press("controller_action SHOW_KEYBOARD")
ARROWS = {
    f"dpad_{d}": key(f"{k}_ARROW")
    for d, k in dict(north="UP", south="DOWN", east="RIGHT", west="LEFT").items()
}
POINTER = ("absolute_mouse", {"click": mouse("LEFT", on="Soft_Press")}, {})
# Steam's names: button_escape is ☰ (Options), button_menu is View (Create).
LAYOUTS = {
    # Pages get plain keys, so everything but the scrolling works everywhere. Only the left stick is a
    # gamepad's: brave/pad.js reads it.
    "browser": (
        "Browser with tabs",
        {
            "button_diamond": (
                "four_buttons",
                {
                    "button_a": key("RETURN"),
                    "button_b": mouse("BACK"),
                    "button_x": KEYBOARD,
                    "button_y": key(
                        "LEFT_CONTROL", "LEFT_SHIFT", "RETURN"
                    ),  # open the link in a new tab
                },
                {},
            ),
            "dpad": ("dpad", ARROWS, {"requires_click": 0, "layout": 0}),
            "joystick": ("joystick_move", {"click": mouse("LEFT")}, {}),
            "right_joystick": (
                "joystick_mouse",
                {"click": mouse("LEFT")},
                {"output_joystick": 2, "sensitivity": 200, "curve_exponent": 4},
            ),
            "left_trackpad": (
                "dpad",
                {
                    "dpad_north": repeat("SCROLL_UP"),
                    "dpad_south": repeat("SCROLL_DOWN"),
                },
                {"requires_click": 0, "layout": 0},
            ),
            "right_trackpad": POINTER,
            "left_trigger": ("trigger", {"edge": mouse("RIGHT")}, {}),
            "right_trigger": ("trigger", {"edge": mouse("LEFT")}, {}),
            "switch": (
                "switches",
                {
                    "button_escape": key("ESCAPE"),
                    "button_menu": press(
                        "key_press LEFT_CONTROL", "key_press W", on="Long_Press"
                    ),
                    "left_bumper": key("LEFT_CONTROL", "LEFT_SHIFT", "TAB"),
                    "right_bumper": key("LEFT_CONTROL", "TAB"),
                    "always_on_action": press(
                        "controller_action ts_n"
                    ),  # a real touchscreen, as in Steam's
                },
                {},
            ),
        },
    ),
    # T3 reads a whole gamepad; the right trackpad is a mouse.
    "t3": (
        "T3 Code",
        {
            "button_diamond": (
                "four_buttons",
                {f"button_{b}": pad(b.upper()) for b in "abxy"},
                {},
            ),
            "dpad": (
                "dpad",
                {
                    f"dpad_{d}": pad(f"dpad_{p}")
                    for d, p in dict(
                        north="up", south="down", east="right", west="left"
                    ).items()
                },
                {"requires_click": 0, "layout": 0},
            ),
            "joystick": ("joystick_move", {"click": pad("JOYSTICK_LEFT")}, {}),
            "right_joystick": ("joystick_move", {"click": pad("JOYSTICK_RIGHT")}, {}),
            "right_trackpad": POINTER,
            "left_trigger": ("trigger", {}, {"output_trigger": 1}),
            "right_trigger": ("trigger", {}, {"output_trigger": 2}),
            "switch": (
                "switches",
                {
                    "button_escape": pad("start"),
                    "button_menu": pad("select"),
                    "left_bumper": pad("shoulder_left"),
                    "right_bumper": pad("shoulder_right"),
                },
                {},
            ),
        },
    ),
}


def layout(title, sources, controller):
    items = [
        ("version", 3),
        ("title", title),
        ("description", "nic-os"),
        ("controller_type", f"controller_{controller}"),
    ]
    active = {}
    for i, (source, (mode, inputs, settings)) in enumerate(sources.items()):
        group = {"id": i, "mode": mode, "inputs": inputs}
        items.append(("group", {**group, "settings": settings} if settings else group))
        active[str(i)] = f"{source} active"
    items.append(
        ("preset", {"id": 0, "name": "Default", "group_source_bindings": active})
    )
    items.append(("settings", {"left_trackpad_mode": 0, "right_trackpad_mode": 0}))
    return block("controller_mappings", items, 0)


if os.path.isdir(FOLDER):
    for name, (title, sources) in LAYOUTS.items():
        for controller in ("neptune", "ps4", "ps5"):
            path = f"{FOLDER}/browser_menu_{name}_{controller}.vdf"
            text = layout(title, sources, controller)
            if not os.path.exists(path) or open(path).read() != text:
                with open(path, "w") as f:
                    f.write(text)
