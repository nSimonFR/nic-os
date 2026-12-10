"""Show a web page as the desktop wallpaper on a wlroots/Hyprland session.

One borderless WebKit view per monitor on the layer-shell background layer: under
every window, above hyprpaper's image (which stays as the fallback while the page
loads or when this process is gone). Clicks on the desktop reach the page; links
that leave the page open in the default browser. The page keeps its localStorage
in ~/.local/share/homepage-wallpaper.

usage: homepage-wallpaper URL [--monitor MODEL_SUBSTRING]
"""

import argparse
import ctypes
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


def wallpaper(app, monitor, session, url):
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
    view.connect("decide-policy", on_policy, url)
    view.connect("create", on_create)
    view.connect("load-failed", on_failed)
    win.set_child(view)
    view.load_uri(url)
    win.present()


def main(argv=None):
    parser = argparse.ArgumentParser(prog="homepage-wallpaper")
    parser.add_argument("url")
    parser.add_argument("--monitor", help="only monitors whose model contains this")
    args = parser.parse_args(argv)

    if not Layer.is_supported():
        sys.exit("homepage-wallpaper: the compositor has no layer-shell")

    app = Gtk.Application(application_id="fr.nsimon.HomepageWallpaper")

    def activate(app):
        session = WebKit.NetworkSession.new(*data_dirs())
        monitors = app_monitors()
        if args.monitor:
            monitors = [m for m in monitors if args.monitor in (m.get_model() or "")]
        for monitor in monitors:
            wallpaper(app, monitor, session, args.url)

    app.connect("activate", activate)
    app.hold()
    return app.run([sys.argv[0]])


def app_monitors():
    found = Gdk.Display.get_default().get_monitors()
    return [found.get_item(i) for i in range(found.get_n_items())]


if __name__ == "__main__":
    sys.exit(main())
