// Swaps the fork's server build into upstream's macOS app and re-signs it ad hoc.
//
//   repack-mac.mjs <dir holding the one T3 Code .app> <server dist dir> <out zip>
//
// The app's asar integrity hash covers the archive header, so it is recomputed.
import fs from "node:fs";
import path from "node:path";
import { execFileSync } from "node:child_process";
import { swapServer } from "./asar-swap.mjs";

const [work, dist, outZip] = process.argv.slice(2);
const app = path.join(work, fs.readdirSync(work).find((name) => name.endsWith(".app")));

const hash = await swapServer(path.join(app, "Contents/Resources"), dist);

const plist = path.join(app, "Contents/Info.plist");
execFileSync("plutil", ["-replace", "ElectronAsarIntegrity", "-json", JSON.stringify({ "Resources/app.asar": { algorithm: "SHA256", hash } }), plist]);
execFileSync("codesign", ["--force", "--deep", "-s", "-", app], { stdio: "inherit" });
fs.rmSync(outZip, { force: true });
execFileSync("ditto", ["-c", "-k", "--sequesterRsrc", "--keepParent", app, outZip], { stdio: "inherit" });
console.log("done", outZip, hash);
