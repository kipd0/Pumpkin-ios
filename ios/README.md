# Pumpkin on iPhone and iPad

Download the **Pumpkin** artifact from a successful **Pumpkin iOS IPA** workflow, unzip it, and import `Pumpkin.ipa` into SideStore. Use the same SideStore app identity for updates so iOS retains the existing container. Deleting the app can delete its data.

Start the server in Pumpkin. With default settings, connect from Java Edition 26.3 to the iPad's Wi-Fi IP on port 25565, or use `127.0.0.1:25565` for a compatible client on the same device. The launcher leaves Pumpkin's Java and Bedrock networking and authentication settings in place. Bedrock uses the server's configured NetherNet transport.

Server files are under **Files → On My iPad → Pumpkin**. Stop the server before editing configuration or world data. Stop also saves player data and worlds. The app requests the same save when backgrounded, using the finite background time granted by iOS. Keep Pumpkin in the foreground during play.

Use **Export Logs** for the current `logs/latest.log`. Starting another session archives the earlier log as `logs/session-*.log`. Plugin files can be kept in `plugins/`. Plugin execution, multicast LAN discovery, the desktop management endpoint, update checks, and telemetry are disabled in this build. Direct Minecraft connections require no JIT.

## Source and references

The port and launcher are distributed under Pumpkin's GPL-3.0 license. The embedded-server approach adapts [Pumpkin-homerun](https://github.com/hintjen/Pumpkin-homerun) and [pocketgpu's GPL-3.0 Pumpkin bridge](https://github.com/tsurutanmen/pocketgpu/tree/main/mc/pumpkin-ios). The iOS socket compatibility fix follows [pocketgpu's nix patch](https://github.com/tsurutanmen/pocketgpu/blob/main/mc/patch_nix_ios.py), adapted to the locked dependency. The unsigned Xcode and IPA packaging approach follows [nova-ios](https://github.com/kipd0/nova-ios).
