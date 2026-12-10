"""Show a web page as the desktop wallpaper on a wlroots/Hyprland session.

One borderless WebKit view per monitor on the layer-shell background layer: under
every window, above hyprpaper's image (which stays as the fallback while the page
loads or when this process is gone). Clicks on the desktop reach the page; links
that leave the page open in the default browser. The page keeps its localStorage
in ~/.local/share/homepage-wallpaper.

The page is zoomed out until it fits the screen's height (never zoomed in), and
re-fitted every minute as its tiles fill in. --transparent drops the page's own
background so hyprpaper's image shows around and behind it.

usage: homepage-wallpaper URL [--monitor MODEL_SUBSTRING]... [--transparent]
"""

import argparse
import ctypes
import json
import os
import sys

# Hyprland hands its children an ambient capability (CAP_WAKE_ALARM) and WebKit's
# bwrap sandbox refuses to start with one ("Unexpected capabilities"). Ambient sets
# are per thread: clear it before GTK starts any thread, so every child execs bare.
ctypes.CDLL(None).prctl(47, 4, 0, 0, 0)  # PR_CAP_AMBIENT, PR_CAP_AMBIENT_CLEAR_ALL

import gi  # noqa: E402

gi.require_version("Gdk", "4.0")
gi.require_version("Gtk", "4.0")
gi.require_version("Gtk4LayerShell", "1.0")
gi.require_version("WebKit", "6.0")
from gi.repository import Gdk, Gio, GLib, Gtk, WebKit  # noqa: E402
from gi.repository import Gtk4LayerShell as Layer  # noqa: E402

RETRY_SECONDS = 30
REFIT_SECONDS = 60
MIN_ZOOM = 0.4

# Bottom of the lowest element, in CSS px: scrollHeight never drops below the
# viewport, so it cannot tell how much room is left.
CONTENT_HEIGHT = """JSON.stringify([innerHeight, Math.max(0, ...Array.from(
  document.body ? document.body.querySelectorAll("*") : [],
  (e) => e.getBoundingClientRect().bottom + scrollY))])"""

TRANSPARENT_CSS = """html, body { background: transparent !important; }
:root { color-scheme: normal !important; }"""


def data_dirs():
    data = os.path.join(GLib.get_user_data_dir(), "homepage-wallpaper")
    cache = os.path.join(GLib.get_user_cache_dir(), "homepage-wallpaper")
    return data, cache


def same_page(home, uri):
    """A navigation stays in the wallpaper only when it stays on the home page."""
    return uri.split("#")[0].rstrip("/") == home.split("#")[0].rstrip("/")


def open_outside(uri):
    Gio.AppInfo.launch_default_for_uri_async(uri, None, None, None, None)


def on_policy(view, decision, kind, home):
    if kind != WebKit.PolicyDecisionType.NAVIGATION_ACTION:
        return False
    uri = decision.get_navigation_action().get_request().get_uri()
    if same_page(home, uri) or uri.startswith(("about:", "data:", "blob:")):
        return False
    decision.ignore()
    open_outside(uri)
    return True


def on_create(view, action):
    open_outside(action.get_request().get_uri())
    return None


def on_failed(view, event, uri, error):
    GLib.timeout_add_seconds(RETRY_SECONDS, lambda: view.load_uri(uri) and False)
    return False


def measure(view, then):
    """Call then(fits, spare) once the page's bottom is measured at the current zoom."""

    def measured(view, result):
        try:
            viewport, bottom = json.loads(
                view.evaluate_javascript_finish(result).to_string()
            )
        except (GLib.Error, ValueError, TypeError):
            return
        if bottom > 0:
            then(bottom + 8 <= viewport, viewport / (bottom + 8))

    view.evaluate_javascript(CONTENT_HEIGHT, -1, None, None, None, measured)


def fit(view):
    """Largest zoom (at most 1) at which the whole page fits the screen's height.
    Zooming out widens the CSS viewport and the page reflows into more columns,
    so height is not proportional to zoom: bisect instead of scaling once."""
    if getattr(view, "fitting", False):
        return
    view.fitting = True

    def check(fits, spare):
        # Already fitting with little room to grow: nothing to do (no flicker).
        if fits and (view.get_zoom_level() >= 1.0 or spare < 1.08):
            view.fitting = False
            return
        step(MIN_ZOOM, 1.0, MIN_ZOOM)

    def step(lo, hi, best):
        if hi - lo < 0.02:
            view.set_zoom_level(best)
            view.fitting = False
            return
        mid = (lo + hi) / 2
        view.set_zoom_level(mid)

        def judged(fits, _spare):
            if fits:
                step(mid, hi, mid)
            else:
                step(lo, mid, best)

        GLib.timeout_add(300, lambda: measure(view, judged) and False)

    measure(view, check)


def on_loaded(view, event):
    if event == WebKit.LoadEvent.FINISHED:
        fit(view)
        # The tiles fill in over the first seconds and push the bottom down.
        for delay in (2, 5, 10, 20):
            GLib.timeout_add_seconds(delay, lambda: fit(view) and False)


def wallpaper(app, monitor, session, url, transparent):
    win = Gtk.Window(application=app, decorated=False)
    Layer.init_for_window(win)
    Layer.set_namespace(win, "homepage-wallpaper")
    Layer.set_layer(win, Layer.Layer.BACKGROUND)
    Layer.set_monitor(win, monitor)
    Layer.set_exclusive_zone(win, -1)
    Layer.set_keyboard_mode(win, Layer.KeyboardMode.ON_DEMAND)
    for edge in (Layer.Edge.TOP, Layer.Edge.BOTTOM, Layer.Edge.LEFT, Layer.Edge.RIGHT):
        Layer.set_anchor(win, edge, True)

    view = WebKit.WebView(network_session=session)
    if transparent:
        win.add_css_class("homepage-wallpaper")
        view.set_background_color(Gdk.RGBA(0, 0, 0, 0))
        view.get_user_content_manager().add_style_sheet(
            WebKit.UserStyleSheet(
                TRANSPARENT_CSS,
                WebKit.UserContentInjectedFrames.ALL_FRAMES,
                WebKit.UserStyleLevel.USER,
                None,
                None,
            )
        )
    view.connect("load-changed", on_loaded)
    GLib.timeout_add_seconds(REFIT_SECONDS, lambda: fit(view) or True)
    view.connect("decide-policy", on_policy, url)
    view.connect("create", on_create)
    view.connect("load-failed", on_failed)
    win.set_child(view)
    view.load_uri(url)
    win.present()


def main(argv=None):
    parser = argparse.ArgumentParser(prog="homepage-wallpaper")
    parser.add_argument("url")
    parser.add_argument(
        "--monitor",
        action="append",
        help="only monitors whose model contains this (repeatable)",
    )
    parser.add_argument("--transparent", action="store_true")
    args = parser.parse_args(argv)

    if not Layer.is_supported():
        sys.exit("homepage-wallpaper: the compositor has no layer-shell")

    app = Gtk.Application(application_id="fr.nsimon.HomepageWallpaper")

    def activate(app):
        session = WebKit.NetworkSession.new(*data_dirs())
        if args.transparent:
            css = Gtk.CssProvider()
            css.load_from_string(
                "window.homepage-wallpaper, window.homepage-wallpaper * "
                "{ background: transparent; box-shadow: none; }"
            )
            # Above the user's own gtk.css, whose theme paints windows opaque.
            Gtk.StyleContext.add_provider_for_display(
                Gdk.Display.get_default(), css, Gtk.STYLE_PROVIDER_PRIORITY_USER + 100
            )
        monitors = app_monitors()
        if args.monitor:
            monitors = [
                m
                for m in monitors
                if any(w in (m.get_model() or "") for w in args.monitor)
            ]
        for monitor in monitors:
            wallpaper(app, monitor, session, args.url, args.transparent)

    app.connect("activate", activate)
    app.hold()
    return app.run([sys.argv[0]])


def app_monitors():
    found = Gdk.Display.get_default().get_monitors()
    return [found.get_item(i) for i in range(found.get_n_items())]


if __name__ == "__main__":
    sys.exit(main())
