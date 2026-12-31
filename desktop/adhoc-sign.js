// Runs after electron-builder packs the app. Apple Silicon Macs refuse to open
// an app with no signature at all ("Meksova is damaged"), so without a
// Developer ID certificate we give the Mac app a free ad-hoc signature. Users
// still have to allow it once in Privacy & Security.
const path = require("path");
const { execFileSync } = require("child_process");

const UNIVERSAL = 4; // builder-util Arch.universal

module.exports = async ({ electronPlatformName, arch, appOutDir, packager }) => {
  // The x64 and arm64 halves are packed first; only the merged app is signed.
  if (electronPlatformName !== "darwin" || arch !== UNIVERSAL || process.env.CSC_LINK) return;
  const app = path.join(appOutDir, `${packager.appInfo.productFilename}.app`);
  execFileSync("codesign", ["--force", "--deep", "--sign", "-", app], { stdio: "inherit" });
};
