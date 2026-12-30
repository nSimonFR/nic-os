// Runs in Steam's SharedJSContext. Resolves to the error to show, or "" once started.
(async () => {
  const deck = () => [...RemotePlayStore_SteamUI.devices].find((d) => d.clientName === "steamdeck");
  if (!deck()) return "Steam does not see the Deck. Wake it up and try again.";
  if (deck().status === "Streaming") {
    RemotePlayStore_SteamUI.StopStreamingToDevice(deck());
    for (let i = 0; i < 20 && deck()?.status !== "Connected"; i++) await new Promise((r) => setTimeout(r, 500));
  }
  if (deck()?.status !== "Connected") return `The Deck is not ready (${deck()?.status}). Wake it up and try again.`;
  SteamClient.RemotePlay.StartDesktopStream(deck().clientId);
  return "";
})()
