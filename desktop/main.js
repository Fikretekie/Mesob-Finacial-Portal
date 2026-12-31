// Meksova desktop app (Windows + macOS).
//
// This is a thin Electron shell around the live web app. It loads
// https://app.meksova.com (or MEKSOVA_URL) in a native window, so login
// (Cognito, Google, Apple), payments (Stripe, PayPal, Plaid) and every web
// deploy work without a separate desktop release.

const { app, BrowserWindow, Menu, shell, session } = require("electron");
const path = require("path");
const fs = require("fs");

const APP_URL = process.env.MEKSOVA_URL || "https://app.meksova.com";
const APP_ORIGIN = new URL(APP_URL).origin;

// Hosts allowed to load inside the app window. Everything else opens in the
// user's default browser.
const IN_APP_HOSTS = [
  /(^|\.)meksova\.com$/,
  /\.amazoncognito\.com$/, // Cognito hosted sign-in
  /^accounts\.google\.com$/, // Google sign-in
  /^appleid\.apple\.com$/, // Sign in with Apple
  /(^|\.)stripe\.com$/, // Stripe checkout / billing portal
  /(^|\.)paypal\.com$/, // PayPal approval
  /(^|\.)plaid\.com$/, // Plaid Link
];

function isInAppUrl(url) {
  try {
    const u = new URL(url);
    if (u.protocol === "file:") return true;
    if (u.protocol !== "https:" && u.origin !== APP_ORIGIN) return false;
    return IN_APP_HOSTS.some((re) => re.test(u.hostname)) || u.origin === APP_ORIGIN;
  } catch {
    return false;
  }
}

function openExternal(url) {
  try {
    const { protocol } = new URL(url);
    if (["https:", "http:", "mailto:", "tel:"].includes(protocol)) shell.openExternal(url);
  } catch {
    /* ignore malformed URLs */
  }
}

// Google refuses sign-in from user agents that look like an embedded browser.
// Present a plain Chrome user agent (drop the "Electron/x" and app tokens).
function cleanUserAgent(ua) {
  return ua.replace(/\sElectron\/\S+/, "").replace(/\s(meksova-desktop|Meksova)\/\S+/i, "");
}

// ---- Window size/position persistence ------------------------------------
const stateFile = () => path.join(app.getPath("userData"), "window-state.json");

function loadWindowState() {
  try {
    return JSON.parse(fs.readFileSync(stateFile(), "utf8"));
  } catch {
    return { width: 1320, height: 860 };
  }
}

function saveWindowState(win) {
  try {
    const bounds = win.getNormalBounds();
    fs.writeFileSync(stateFile(), JSON.stringify({ ...bounds, maximized: win.isMaximized() }));
  } catch {
    /* non-fatal */
  }
}

// ---- Main window ---------------------------------------------------------
let mainWindow = null;

function attachNavigationGuards(contents) {
  // Links that try to leave the allowed hosts open in the default browser.
  contents.on("will-navigate", (event, url) => {
    if (!isInAppUrl(url)) {
      event.preventDefault();
      openExternal(url);
    }
  });

  // window.open / target=_blank: sign-in and payment popups stay in the app,
  // everything else goes to the default browser.
  contents.setWindowOpenHandler(({ url }) => {
    // about:blank is allowed because PayPal opens a blank popup and then
    // navigates it; the navigation guard above still applies to the popup.
    if (isInAppUrl(url) || url === "about:blank" || url === "") {
      return {
        action: "allow",
        overrideBrowserWindowOptions: {
          width: 520,
          height: 720,
          parent: mainWindow || undefined,
          autoHideMenuBar: true,
          backgroundColor: "#0A0A0B",
          webPreferences: { contextIsolation: true, sandbox: true, nodeIntegration: false },
        },
      };
    }
    openExternal(url);
    return { action: "deny" };
  });
}

function createWindow() {
  const state = loadWindowState();

  mainWindow = new BrowserWindow({
    x: state.x,
    y: state.y,
    width: state.width || 1320,
    height: state.height || 860,
    minWidth: 380,
    minHeight: 600,
    title: "Meksova",
    backgroundColor: "#0A0A0B", // matches the app's dark background, no white flash
    icon: path.join(__dirname, "build", "icon.png"),
    show: false,
    webPreferences: {
      contextIsolation: true,
      sandbox: true,
      nodeIntegration: false,
      spellcheck: true,
    },
  });

  if (state.maximized) mainWindow.maximize();
  mainWindow.once("ready-to-show", () => mainWindow.show());
  mainWindow.on("close", () => saveWindowState(mainWindow));
  mainWindow.on("closed", () => {
    mainWindow = null;
  });

  // Show a friendly offline page instead of a blank window.
  mainWindow.webContents.on("did-fail-load", (_e, errorCode, _desc, url, isMainFrame) => {
    // -3 = ERR_ABORTED (normal during redirects)
    if (!isMainFrame || errorCode === -3) return;
    mainWindow.loadFile(path.join(__dirname, "offline.html"), {
      query: { retry: url && url.startsWith("http") ? url : APP_URL },
    });
  });

  mainWindow.loadURL(APP_URL);
}

// ---- Menu ----------------------------------------------------------------
function buildMenu() {
  const isMac = process.platform === "darwin";
  const template = [
    ...(isMac ? [{ role: "appMenu" }] : []),
    {
      label: "File",
      submenu: [
        {
          label: "Home",
          accelerator: "CmdOrCtrl+Shift+H",
          click: () => mainWindow && mainWindow.loadURL(APP_URL),
        },
        {
          label: "Open in Browser",
          click: () => mainWindow && openExternal(mainWindow.webContents.getURL()),
        },
        { type: "separator" },
        isMac ? { role: "close" } : { role: "quit" },
      ],
    },
    { role: "editMenu" },
    {
      label: "View",
      submenu: [
        {
          label: "Back",
          accelerator: isMac ? "Cmd+[" : "Alt+Left",
          click: () => mainWindow && mainWindow.webContents.navigationHistory.canGoBack() && mainWindow.webContents.navigationHistory.goBack(),
        },
        {
          label: "Forward",
          accelerator: isMac ? "Cmd+]" : "Alt+Right",
          click: () => mainWindow && mainWindow.webContents.navigationHistory.canGoForward() && mainWindow.webContents.navigationHistory.goForward(),
        },
        { type: "separator" },
        { role: "reload" },
        { role: "forceReload" },
        { type: "separator" },
        { role: "resetZoom" },
        { role: "zoomIn" },
        { role: "zoomOut" },
        { type: "separator" },
        { role: "togglefullscreen" },
        { role: "toggleDevTools" },
      ],
    },
    { role: "windowMenu" },
    {
      role: "help",
      submenu: [
        { label: "Meksova Website", click: () => openExternal("https://meksova.com") },
      ],
    },
  ];
  Menu.setApplicationMenu(Menu.buildFromTemplate(template));
}

// ---- App lifecycle -------------------------------------------------------
if (!app.requestSingleInstanceLock()) {
  app.quit();
} else {
  app.on("second-instance", () => {
    if (mainWindow) {
      if (mainWindow.isMinimized()) mainWindow.restore();
      mainWindow.focus();
    }
  });

  app.whenReady().then(() => {
    app.userAgentFallback = cleanUserAgent(app.userAgentFallback);
    session.defaultSession.setUserAgent(cleanUserAgent(session.defaultSession.getUserAgent()));

    // Allow the permissions the web app uses (location for mileage, clipboard,
    // notifications, file pickers) only for the Meksova site itself.
    const allowed = new Set(["geolocation", "notifications", "clipboard-read", "clipboard-sanitized-write", "fullscreen", "media"]);
    session.defaultSession.setPermissionRequestHandler((wc, permission, callback) => {
      let origin = "";
      try {
        origin = new URL(wc.getURL()).origin;
      } catch {}
      callback(allowed.has(permission) && origin === APP_ORIGIN);
    });

    app.on("web-contents-created", (_e, contents) => attachNavigationGuards(contents));

    buildMenu();
    createWindow();

    app.on("activate", () => {
      if (BrowserWindow.getAllWindows().length === 0) createWindow();
    });
  });

  app.on("window-all-closed", () => {
    if (process.platform !== "darwin") app.quit();
  });
}
