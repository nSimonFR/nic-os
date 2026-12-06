// Swaps the fork's server build into upstream's x86_64 AppImage.
//
//   repack-appimage.mjs <official AppImage> <server dist dir> <out AppImage>
//
// An AppImage is the runtime (an ELF, ending where its section headers end)
// followed by a squashfs, so the runtime is kept byte for byte and only the
// filesystem is rebuilt. Needs unsquashfs and mksquashfs; runs on any arch.
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { execFileSync } from "node:child_process";
import { swapServer } from "./asar-swap.mjs";

const [image, dist, out] = process.argv.slice(2);

const head = Buffer.alloc(64);
const fd = fs.openSync(image, "r");
fs.readSync(fd, head, 0, 64, 0);
fs.closeSync(fd);
if (head.toString("latin1", 1, 4) !== "ELF") throw new Error("not an ELF AppImage");
const offset = Number(head.readBigUInt64LE(0x28)) + head.readUInt16LE(0x3a) * head.readUInt16LE(0x3c);

const work = fs.mkdtempSync(path.join(os.tmpdir(), "appimage-"));
const root = path.join(work, "squashfs-root");
execFileSync("unsquashfs", ["-no-progress", "-o", String(offset), "-d", root, image], { stdio: "inherit" });

await swapServer(path.join(root, "resources"), dist);

const sqfs = path.join(work, "fs.squashfs");
execFileSync("mksquashfs", [root, sqfs, "-noappend", "-no-progress", "-root-owned", "-comp", "zstd", "-b", "131072"], { stdio: "inherit" });
const runtime = Buffer.alloc(offset);
const src = fs.openSync(image, "r");
fs.readSync(src, runtime, 0, offset, 0);
fs.closeSync(src);
fs.rmSync(out, { force: true });
fs.writeFileSync(out, runtime);
fs.appendFileSync(out, fs.readFileSync(sqfs));
fs.chmodSync(out, 0o755);
fs.rmSync(work, { recursive: true });
console.log("done", out);
