# Meksova desktop app (Windows + Mac)

An Electron window around the live web app at https://app.meksova.com.
Because it loads the live site, every web deploy shows up in the desktop app
right away. A new installer is only needed when this `desktop/` folder changes.

## Run it locally

```
cd desktop
npm install
npm start              # production site
npm run start:staging  # staging.meksova.com
```

## Build installers

- **Windows** (on a Windows PC): `npm run dist:win` → `dist/Meksova-Setup-<version>.exe`
- **Mac** (has to be built on a Mac): `npm run dist:mac` → `dist/Meksova-<version>-mac.dmg`
- **Both, on GitHub**: run the **Desktop app** workflow from the Actions tab, or
  push a tag such as `desktop-v1.0.0`. The installers show up under the run's
  Artifacts, and tagged builds also attach them to a GitHub Release. The Mac
  `.dmg` is attached only when the signing secrets exist; otherwise upload a
  signed and notarized one to the release by hand (as for 1.0.3).

Bump `version` in `package.json` before each release.

## What the shell does

- Keeps Meksova, Cognito, Google, Apple, Stripe, PayPal and Plaid pages in the
  app. Any other link opens in the default browser.
- Sends a plain Chrome user agent so Google sign-in isn't blocked.
- Remembers window size and position, allows only one running copy, and shows
  an offline screen with Retry when there's no connection.
- Location and notification permissions are granted only to the Meksova site.

## Signing

- **Windows:** SmartScreen shows "Windows protected your PC". Click
  *More info → Run anyway*. Fix it with a code-signing certificate
  (`CSC_LINK` / `CSC_KEY_PASSWORD`).
- **Mac:** builds are signed and notarized once the secrets listed at the top of
  `.github/workflows/desktop.yml` exist. Without them (up to and including
  1.0.2) the app is only ad-hoc signed, so the first launch is blocked: open
  *System Settings → Privacy & Security* and click *Open Anyway*.

## Building on Windows without Developer Mode

If `dist:win` fails with "Cannot create symbolic link", extract
electron-builder's signing tools without the Mac files:

```
7za x <cache>\winCodeSign\<n>.7z -o<cache>\winCodeSign\winCodeSign-2.6.0 -xr!darwin
```

where `<cache>` is `%LOCALAPPDATA%\electron-builder\Cache`. You can also turn
on Windows Developer Mode, which allows creating symlinks.
