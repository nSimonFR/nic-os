// Swaps the fork's server build into an Electron app's resources dir.
//
//   swapServer(<resources dir>, <server dist dir>) -> sha256 of the new asar header
//
// The unpacked native modules stay unpacked, so unpackDir is rebuilt from the
// package roots under app.asar.unpacked/node_modules.
import asar from "@electron/asar";
import fs from "node:fs";
import path from "node:path";
import crypto from "node:crypto";

export async function swapServer(res, dist) {
  const archive = path.join(res, "app.asar");
  const unpacked = path.join(res, "app.asar.unpacked");

  const nm = path.join(unpacked, "node_modules");
  const roots = [];
  for (const name of fs.readdirSync(nm)) {
    if (name.startsWith("@")) for (const sub of fs.readdirSync(path.join(nm, name))) roots.push(`${name}/${sub}`);
    else roots.push(name);
  }
  const unpackDir = `{${roots.map((r) => `node_modules/${r}`).join(",")}}`;
  console.log("unpackDir", unpackDir);

  const tmp = path.join(res, "asar-src");
  fs.rmSync(tmp, { recursive: true, force: true });
  asar.extractAll(archive, tmp);
  const target = path.join(tmp, "apps/server/dist");
  if (!fs.existsSync(target)) throw new Error("apps/server/dist missing in asar");
  fs.rmSync(target, { recursive: true });
  fs.cpSync(dist, target, { recursive: true, filter: (src) => !src.endsWith(".map") });

  // The repack writes the unpacked files with the extracted copies' modes.
  const modes = new Map();
  for (const entry of fs.readdirSync(unpacked, { recursive: true, withFileTypes: true })) {
    if (entry.isFile()) {
      const file = path.join(entry.parentPath, entry.name);
      modes.set(path.relative(unpacked, file), fs.statSync(file).mode & 0o7777);
    }
  }

  fs.rmSync(archive);
  fs.rmSync(unpacked, { recursive: true });
  await asar.createPackageWithOptions(tmp, archive, { unpackDir });
  for (const [rel, mode] of modes) {
    const file = path.join(unpacked, rel);
    if (fs.existsSync(file)) fs.chmodSync(file, mode);
  }
  fs.rmSync(tmp, { recursive: true });
  asar.extractFile(archive, "apps/server/dist/bin.mjs"); // throws when the swap lost the entry point

  // server-compile-cache is keyed to the original bundle; app-update.yml would
  // let the app update itself back to the official build.
  fs.rmSync(path.join(res, "app-update.yml"), { force: true });
  fs.rmSync(path.join(res, "server-compile-cache"), { recursive: true, force: true });

  const header = asar.getRawHeader(archive).headerString;
  return crypto.createHash("sha256").update(header).digest("hex");
}
