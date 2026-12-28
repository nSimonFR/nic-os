// Adds RomM's new games to Steam when Tender starts, and links the files already on this machine.
import { adoptExistingRom, getAppIdRomIdMap, getInstalledRom, logError, logInfo, syncApplyDelta, syncPreview } from "../api/backend";
import { waitUntilSteamServicesInitialized } from "./steamReadyForToasts";

const boundRoms = async () => Object.values(await getAppIdRomIdMap());

export async function syncOnStart(): Promise<void> {
  try {
    if (!(await waitUntilSteamServicesInitialized())) return;
    const before = (await boundRoms()).length;
    const preview = await syncPreview();
    if (preview.success) {
      const { new_count, remove_count } = preview.summary;
      if (remove_count > 0) {
        logInfo(`sync on start: ${remove_count} game(s) would be removed, left for the Sync button`);
      } else if (new_count > 0 && (await syncApplyDelta(preview.preview_id)).success) {
        // The run goes on in the background: up to 2 minutes for its tiles.
        for (let i = 0; i < 60 && (await boundRoms()).length < before + new_count; i++) {
          await new Promise((r) => setTimeout(r, 2000));
        }
      }
    }
    for (const romId of await boundRoms()) {
      if ((await getInstalledRom(romId)) === null) await adoptExistingRom(romId, null, null);
    }
  } catch (e) {
    logError(`sync on start failed: ${e}`);
  }
}
