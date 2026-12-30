// Adds "Browser" and "T3 Code" to the Steam menu, under Store: starts Brave, or returns to it.
// Plain ES module on Decky's globals (DFL, SP_REACT), so there is no build step.
// Game Mode only shows windows Steam launched, hence hidden non-Steam shortcuts, one per entry and account.
const EXE = "/bin/sh";
const FOLDER = "/home/deck/homebrew/plugins/Browser Menu";
const ours = (name, pad) => `template://browser_menu_${name}_${pad}.vdf`;
const BROWSER = {
  key: "browser-menu",
  label: "Browser",
  name: "Web Browser",
  launcher: "launch.sh",
  // Controller mode has its own layout (layouts.py). Steam's: D-pad = arrows, A = Enter, B = Back,
  // ☰ = Escape, View = Ctrl+W; none for PlayStation pads.
  layout: (pad) =>
    padMode() ? ours("browser", pad) : pad === "neptune" ? "template://controller_neptune_webbrowser.vdf" : null,
  icon: ["M2 12h20M12 2c3 3 4 6.5 4 10s-1 7-4 10c-3-3-4-6.5-4-10s1-7 4-10z", "M12 2a10 10 0 1 0 0 20 10 10 0 0 0 0-20z"],
};
const T3 = {
  key: "t3-menu",
  label: "T3 Code",
  name: "T3 Code",
  launcher: "t3/launch.sh",
  // T3 reads the controller itself; the right trackpad is a mouse.
  layout: (pad) => ours("t3", pad),
  icon: ["M8 8l-5 4 5 4M16 8l5 4-5 4M13.5 5l-3 14"],
};
// Only for the accounts that turned it on in the plugin's panel: it drives coding agents.
const t3Key = () => `browser-menu-t3-${App.m_CurrentUser?.strSteamID}`;
const entries = () => (localStorage.getItem(t3Key()) === "1" ? [BROWSER, T3] : [BROWSER]);
const padKey = () => `browser-menu-pad-${App.m_CurrentUser?.strSteamID}`;
const padMode = () => localStorage.getItem(padKey()) === "1";
// Each Steam account gets its own browser profile, so logins are not shared.
const options = (entry) =>
  `"${FOLDER}/${entry.launcher}" ${App.m_CurrentUser.strSteamID}${entry === BROWSER && padMode() ? " pad" : ""}`;
// Steam's ID for "nobody", on the login screen.
const NO_ACCOUNT = "76561197960265728";
const signedIn = () => !!window.App?.m_CurrentUser?.strSteamID && App.m_CurrentUser.strSteamID !== NO_ACCOUNT;
const SHORTCUT_TYPE = 1073741824;
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const log = (...a) => console.log("[Browser Menu]", ...a);

const findShortcut = (entry) =>
  appStore.allApps.find((a) => a.app_type === SHORTCUT_TYPE && a.display_name === entry.name);

const isRunning = (app) => !!app && SteamUIStore.RunningApps.some((a) => a.appid === app.appid);

async function ensureShortcut(entry) {
  const existing = findShortcut(entry);
  if (existing) {
    // Always this account's profile, whatever the shortcut was created with.
    SteamClient.Apps.SetShortcutLaunchOptions(existing.appid, options(entry));
    return existing;
  }
  // The real executable from the start: Steam assigns Proton to an unknown path.
  const id = await SteamClient.Apps.AddShortcut(entry.name, EXE, "/bin", options(entry));
  for (let i = 0; i < 50 && !appStore.GetAppOverviewByAppID(id); i++) await sleep(100);
  SteamClient.Apps.SetShortcutName(id, entry.name);
  SteamClient.Apps.SetShortcutExe(id, `"${EXE}"`);
  SteamClient.Apps.SetShortcutLaunchOptions(id, options(entry));
  await sleep(500);
  const app = appStore.GetAppOverviewByAppID(id);
  if (!app) throw new Error("Steam did not create the shortcut");
  collectionStore.SetAppsAsHidden([id], true);
  return app;
}

// Steam gives an unknown shortcut a shooter layout: select the entry's own on each connected pad.
// Once per account, shortcut, pad and layout, so one chosen by hand later is kept.
const PADS = { 4: "neptune", 34: "ps4", 45: "ps5" };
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
async function ensureLayout(entry, app) {
  const config = (i) =>
    Promise.race([SteamClient.Input.GetConfigForAppAndController(app.appid, i).catch(() => null), sleep(500)]);
  const configs = await Promise.all(Array.from({ length: 16 }, (_, i) => config(i)));
  const todo = configs.flatMap((c, index) => {
    const pad = PADS[c?.nControllerType];
    const layout = pad && entry.layout(pad);
    if (!layout) return [];
    const key = `${entry.key}-layout-${App.m_CurrentUser.strSteamID}${pad === "neptune" ? "" : `-${pad}`}`;
    const value = `${app.appid} ${layout}`;
    return localStorage.getItem(key) === value ? [] : [{ index, layout, key, value }];
  });
  if (!todo.length) return;
  if (!(await syncLayouts())) {
    SteamClient.Input.DecrementCloudedControllerConfigsCounter();
    return log("layouts not in sync with Steam Cloud, trying again next time");
  }
  for (const t of todo) SteamClient.Input.SetSelectedConfigForApp(app.appid, t.index, t.layout, false, 1);
  SteamClient.Input.UploadChangesForCloudedControllerConfigs();
  for (const t of todo) localStorage.setItem(t.key, t.value);
}

let opening = false;
async function open(entry) {
  if (opening) return;
  opening = true;
  try {
    const app = await ensureShortcut(entry);
    // Not under a running app: the browser may still be in the other mode.
    if (!isRunning(app)) await ensureLayout(entry, app).catch((e) => log("could not select the layout", e));
    DFL.Navigation.CloseSideMenus();
    if (isRunning(app)) {
      SteamUIStore.SetRunningApp(app.appid);
      SteamUIStore.NavigateToRunningApp();
    } else {
      SteamClient.Apps.RunGame(app.gameid ?? app.m_gameid, "", -1, 100);
    }
  } catch (e) {
    console.error("[Browser Menu]", e);
    DeckyPluginLoader.toaster?.toast({ title: entry.label, body: `Could not open it: ${e.message}` });
  } finally {
    opening = false;
  }
}

const icon = (entry) =>
  SP_REACT.createElement(
    "svg",
    { viewBox: "0 0 24 24", fill: "none", stroke: "currentColor", strokeWidth: 2, width: "1em", height: "1em" },
    ...entry.icon.map((d) => SP_REACT.createElement("path", { d })),
  );

const isItem = (e) => e?.props?.label && e.props.route && (e.props.onFocus || e.props.onGamepadFocus);

// Steam's item turns `route` into an `action` that navigates there, used by touch and the A
// button alike: render it, then swap that action for ours. One wrapper per Steam component:
// Model's hooks run inside it, so changing Model under the same wrapper crashes React.
const wrappers = new WeakMap();
function wrap(Model) {
  if (!wrappers.has(Model))
    wrappers.set(Model, ({ entry, ...props }) =>
      SP_REACT.cloneElement(Model(props), { action: () => open(entry) }),
    );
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
  const { onFocus, onGamepadFocus } = model.props;
  const added = entries().map((entry) => {
    const props = { entry, route: `/${entry.key}`, label: entry.label, onFocus, onGamepadFocus };
    if (isRunning(findShortcut(entry))) {
      props.onSecondaryActionDescription = `Close ${entry.label}`;
      props.onSecondaryButton = () => SteamClient.Apps.TerminateApp(findShortcut(entry).m_gameid, false);
    }
    if (model.props.icon) props.icon = icon(entry);
    else props.children = icon(entry);
    return SP_REACT.createElement(Guard, { key: entry.key }, SP_REACT.createElement(wrap(model.type), props));
  });
  const store = items.findIndex((e) => isItem(e) && e.props.route === "/steamweb");
  items.splice((store >= 0 ? store : index) + 1, 0, ...added);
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

function Toggle({ storageKey, label, description }) {
  const [on, setOn] = SP_REACT.useState(localStorage.getItem(storageKey) === "1");
  return SP_REACT.createElement(DFL.ToggleField, {
    label,
    description,
    checked: on,
    onChange: (value) => {
      localStorage.setItem(storageKey, value ? "1" : "0");
      setOn(value);
    },
  });
}

const Panel = () => [
  SP_REACT.createElement(Toggle, {
    key: "pad",
    storageKey: padKey(),
    label: "Browser controller mode",
    description: "Tabs on L1/R1 and smooth scrolling. For this Steam account, from the next start of the browser",
  }),
  SP_REACT.createElement(Toggle, {
    key: "t3",
    storageKey: t3Key(),
    label: "T3 Code in the Steam menu",
    description: "For this Steam account",
  }),
];

// Steam shows 0 minutes for a non-Steam game until Tender has loaded and written RomM's total, and
// again each time a game starts, as it then resends its library. Keep the last total per account and
// put it back within a second; Tender's value replaces it.
const playtimeKey = () => `browser-menu-playtime-${App.m_CurrentUser?.strSteamID}`;
const playtimes = () => JSON.parse(localStorage.getItem(playtimeKey()) ?? "{}");

// Tender sends this event after each total it writes.
export function savePlaytime({ detail }) {
  const minutes = appStore.GetAppOverviewByAppID(detail.appId)?.minutes_playtime_forever;
  if (!signedIn() || !minutes) return;
  localStorage.setItem(playtimeKey(), JSON.stringify({ ...playtimes(), [detail.appId]: minutes }));
}

// Steam's plain records do not redraw what is on screen when a field changes, so replace them, as
// Steam does itself. That also redraws a total Tender wrote before this plugin loaded.
const shown = new WeakSet();
export function restorePlaytimes() {
  if (!signedIn()) return;
  const replaced = [];
  for (const [id, minutes] of Object.entries(playtimes())) {
    const app = window.appStore?.GetAppOverviewByAppID(Number(id));
    if (!app || shown.has(app)) continue;
    const total = Math.max(app.minutes_playtime_forever || 0, minutes);
    if (app.BHasObservables()) {
      if (app.minutes_playtime_forever !== total) app.minutes_playtime_forever = total;
      continue;
    }
    const copy = Object.assign(new app.constructor(), app, { minutes_playtime_forever: total });
    shown.add(copy);
    appStore.m_mapApps.set(copy.appid, copy);
    replaced.push(copy);
  }
  if (replaced.length) collectionStore.OnAppOverviewChange(replaced, []);
}

export default function plugin() {
  const unpatch = patchMenu(DFL.getReactRoot(document.getElementById("root")));
  window.addEventListener("romm_playtime_changed", savePlaytime);
  const restoring = setInterval(restorePlaytimes, 1000);
  return {
    title: SP_REACT.createElement("div", null, "Browser Menu"),
    icon: icon(BROWSER),
    content: SP_REACT.createElement(Panel),
    onDismount: () => {
      clearInterval(restoring);
      window.removeEventListener("romm_playtime_changed", savePlaytime);
      unpatch();
    },
  };
}
