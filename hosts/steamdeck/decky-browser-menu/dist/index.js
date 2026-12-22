// Adds "Browser" to the Steam menu, under Store: starts Brave (launch.sh), or returns to it.
// Plain ES module on Decky's globals (DFL, SP_REACT), so there is no build step.
// Game Mode only shows windows Steam launched, hence one hidden non-Steam shortcut per account.
const NAME = "Web Browser";
const EXE = "/bin/sh";
const LAUNCHER = "/home/deck/homebrew/plugins/Browser Menu/launch.sh";
// Each Steam account gets its own browser profile, so logins are not shared.
const options = () => `"${LAUNCHER}" ${App.m_CurrentUser.strSteamID}`;
// Steam's ID for "nobody", on the login screen.
const NO_ACCOUNT = "76561197960265728";
const signedIn = () => !!App.m_CurrentUser?.strSteamID && App.m_CurrentUser.strSteamID !== NO_ACCOUNT;
const SHORTCUT_TYPE = 1073741824;
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const log = (...a) => console.log("[Browser Menu]", ...a);

const findShortcut = () =>
  appStore.allApps.find((a) => a.app_type === SHORTCUT_TYPE && a.display_name === NAME);

const isRunning = (app) => !!app && SteamUIStore.RunningApps.some((a) => a.appid === app.appid);

async function ensureShortcut() {
  const existing = findShortcut();
  if (existing) {
    // Always this account's profile, whatever the shortcut was created with.
    SteamClient.Apps.SetShortcutLaunchOptions(existing.appid, options());
    return existing;
  }
  // The real executable from the start: Steam assigns Proton to an unknown path.
  const id = await SteamClient.Apps.AddShortcut(NAME, EXE, "/bin", options());
  for (let i = 0; i < 50 && !appStore.GetAppOverviewByAppID(id); i++) await sleep(100);
  SteamClient.Apps.SetShortcutName(id, NAME);
  SteamClient.Apps.SetShortcutExe(id, `"${EXE}"`);
  SteamClient.Apps.SetShortcutLaunchOptions(id, options());
  await sleep(500);
  const app = appStore.GetAppOverviewByAppID(id);
  if (!app) throw new Error("Steam did not create the shortcut");
  collectionStore.SetAppsAsHidden([id], true);
  return app;
}

// Steam gives an unknown shortcut a gamepad layout, whose buttons a browser ignores. Select its own
// web browser layout (D-pad = arrows, A = Enter, B = Back, View = Escape) on the Deck's controls.
// Once per account and shortcut, so a layout chosen by hand later is kept.
const LAYOUT = "template://controller_neptune_webbrowser.vdf";
const DECK_CONTROLLER = 4;
// Layouts live in Steam Cloud: sync before and upload after, as Steam's own screen does. A change
// outside that sequence makes Steam ask "cloud or local layout?" at the next launch.
function syncLayouts() {
  return new Promise((resolve) => {
    const done = (ok) => {
      clearTimeout(timer);
      sub?.unregister();
      resolve(ok);
    };
    const timer = setTimeout(() => done(false), 10000);
    const sub = SteamClient.Input.RegisterForControllerConfigCloudStateChanges((s) => {
      if (s.bSyncConflict || s.bSyncError) done(false);
      else if (s.bSyncDone) done(true);
    });
    SteamClient.Input.SyncCloudedControllerConfigs();
  });
}
async function ensureLayout(app) {
  const key = `browser-menu-layout-${App.m_CurrentUser.strSteamID}`;
  if (localStorage.getItem(key) === String(app.appid)) return;
  const config = (i) =>
    Promise.race([SteamClient.Input.GetConfigForAppAndController(app.appid, i).catch(() => null), sleep(500)]);
  const configs = await Promise.all(Array.from({ length: 16 }, (_, i) => config(i)));
  const index = configs.findIndex((c) => c?.nControllerType === DECK_CONTROLLER);
  if (index < 0) return log("built-in controls not found, layout left as is");
  if (!(await syncLayouts())) {
    SteamClient.Input.DecrementCloudedControllerConfigsCounter();
    return log("layouts not in sync with Steam Cloud, trying again next time");
  }
  SteamClient.Input.SetSelectedConfigForApp(app.appid, index, LAYOUT, false, 1);
  SteamClient.Input.UploadChangesForCloudedControllerConfigs();
  localStorage.setItem(key, String(app.appid));
}

let opening = false;
async function openBrowser() {
  if (opening) return;
  opening = true;
  try {
    const app = await ensureShortcut();
    await ensureLayout(app).catch((e) => log("could not select the layout", e));
    DFL.Navigation.CloseSideMenus();
    if (isRunning(app)) {
      SteamUIStore.SetRunningApp(app.appid);
      SteamUIStore.NavigateToRunningApp();
    } else {
      SteamClient.Apps.RunGame(app.gameid ?? app.m_gameid, "", -1, 100);
    }
  } catch (e) {
    console.error("[Browser Menu]", e);
    DeckyPluginLoader.toaster?.toast({ title: "Browser", body: `Could not open it: ${e.message}` });
  } finally {
    opening = false;
  }
}

const icon = () =>
  SP_REACT.createElement(
    "svg",
    { viewBox: "0 0 24 24", fill: "none", stroke: "currentColor", strokeWidth: 2, width: "1em", height: "1em" },
    SP_REACT.createElement("circle", { cx: 12, cy: 12, r: 10 }),
    SP_REACT.createElement("path", { d: "M2 12h20M12 2c3 3 4 6.5 4 10s-1 7-4 10c-3-3-4-6.5-4-10s1-7 4-10z" }),
  );

const isItem = (e) => e?.props?.label && e.props.route && (e.props.onFocus || e.props.onGamepadFocus);

// Steam's item turns `route` into an `action` that navigates there, used by touch and the A
// button alike: render it, then swap that action for ours. One wrapper per Steam component:
// Model's hooks run inside it, so changing Model under the same wrapper crashes React.
const wrappers = new WeakMap();
function wrap(Model) {
  if (!wrappers.has(Model))
    wrappers.set(Model, (props) => SP_REACT.cloneElement(Model(props), { action: openBrowser }));
  return wrappers.get(Model);
}

// If a Steam update breaks our entry, lose the entry, not the whole menu.
class Guard extends SP_REACT.Component {
  state = { failed: false };
  static getDerivedStateFromError() {
    return { failed: true };
  }
  render() {
    return this.state.failed ? null : this.props.children;
  }
}

export function addItem(tree) {
  if (!signedIn()) return;
  const items = DFL.findInReactTree(tree, (n) => Array.isArray(n) && n.some(isItem));
  if (!items) return log("menu items not found; Valve may have changed the menu");
  if (items.some((e) => e?.key === "browser-menu")) return;
  // Not simply the first item: a running game's entry comes first and is another component.
  const at = items.findIndex((e) => isItem(e) && typeof e.type === "function" && e.props.route === "/library");
  const index = at >= 0 ? at : items.findIndex((e) => isItem(e) && typeof e.type === "function");
  if (index < 0) return log("no menu item to copy");
  const model = items[index];
  const running = isRunning(findShortcut());
  const { onFocus, onGamepadFocus } = model.props;
  const props = {
    route: "/browser-menu",
    label: "Browser",
    onFocus,
    onGamepadFocus,
  };
  if (running) {
    props.onSecondaryActionDescription = "Close browser";
    props.onSecondaryButton = () => SteamClient.Apps.TerminateApp(findShortcut().m_gameid, false);
  }
  if (model.props.icon) props.icon = icon();
  else props.children = icon();
  const item = SP_REACT.createElement(wrap(model.type), props);
  const store = items.findIndex((e) => isItem(e) && e.props.route === "/steamweb");
  items.splice((store >= 0 ? store : index) + 1, 0, SP_REACT.createElement(Guard, { key: "browser-menu" }, item));
}

export function patchMenu(root) {
  const node = DFL.findInReactTree(root, (n) => n?.memoizedProps?.navID === "MainNavMenuContainer")?.return;
  if (!node?.type) {
    log("menu root not found");
    return () => {};
  }
  const orig = node.type;
  let inner;
  let active = true;
  const set = (type) => {
    node.type = type;
    if (node.alternate) node.alternate.type = type;
  };
  const patched = (props) => {
    const ret = orig(props);
    if (!active) return ret;
    const child = ret?.props?.children?.props?.children?.[0];
    if (!child?.type) return ret;
    if (!inner) {
      DFL.afterPatch(child, "type", (_, tree) => {
        // Steam can keep our patched child after an unpatch (plugin update): do nothing then.
        if (!active) return tree;
        try {
          addItem(tree);
        } catch (e) {
          log("could not add the entry", e);
        }
        return tree;
      });
      inner = child.type;
    }
    child.type = inner;
    return ret;
  };
  set(patched);
  // Another plugin may have patched the menu after us: leave its patch in place.
  return () => {
    active = false;
    if (node.type === patched) set(orig);
  };
}

export default function plugin() {
  const unpatch = patchMenu(DFL.getReactRoot(document.getElementById("root")));
  return {
    title: SP_REACT.createElement("div", null, "Browser Menu"),
    icon: icon(),
    content: SP_REACT.createElement(DFL.ButtonItem, { onClick: openBrowser }, "Open the browser"),
    onDismount: unpatch,
  };
}
