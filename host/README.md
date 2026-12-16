# iQuest — EverQuest Legends on iPhone/iPad

iQuest is an unofficial, fan-made fork of [BCD](https://github.com/thebcd69/bcd-games) that runs **EverQuest Legends** on iOS/iPadOS through Wine, FEX and DXMT. On top of BCD it adds **LAN game sync**: copy the patched game folder from your PC over a trusted home network instead of moving files with Apple Devices and the Files app.

Not affiliated with or endorsed by Daybreak Game Company, Game Jawn, or the BCD project. EverQuest Legends © Daybreak / Game Jawn and is **not included** — bring your own copy and account. Daybreak's launcher still patches the game on your PC (its `LaunchPad.exe` does not run reliably inside the iPad runtime), and the iPad launches `eqgame.exe patchme`. Running the client on an unsupported platform may be against the game's terms; that risk is yours.

## How it fits together

- **iQuest (this repo):** BCD's runtime plus an **EverQuest Legends · LAN Updates** screen. It imports game files into `Documents/wine/drive_c/Games/EverQuest Legends` and launches `eqgame.exe patchme`.
- **`host/iquest_share.py`:** serves the patched game folder from your PC to iQuest over the LAN.

## Share a patched folder from your computer

1. Update the game with Daybreak's launcher on your PC, then close it.
2. Run the share tool (Python 3.10+) from this folder, with the folder that contains `eqgame.exe` and the computer's private LAN IPv4 address:

   **Windows (PowerShell):**

   ```powershell
   py -3 .\host\iquest_share.py "C:\path\to\EverQuest Legends" --bind 192.168.1.50
   ```

   **Linux or macOS:**

   ```sh
   python3 host/iquest_share.py "/path/to/EverQuest Legends" --bind 192.168.1.50
   ```

3. Keep the host running. On the iPad, open **EverQuest Legends · LAN Updates**, enter the address and pairing code the tool prints, and tap **Download update**. Both devices must reach each other on the same trusted network; allow iQuest's Local Network permission when asked, and allow the chosen port in your host firewall for your private network only.
4. Tap **Play EverQuest Legends**. BCD's JIT setup is needed for Play, not for downloading. Restart iQuest Share after each patch so it builds a fresh file list and pairing code.

The first import downloads the full client; later runs verify what is installed and transfer only missing or changed files. Known local settings (`eqclient.ini`, `eqlsPlayerData.ini`, `UI_*.ini`) are left alone, and files absent from the host are never deleted. Every download is verified before an installed file is replaced; if installation itself is interrupted, run the update again before playing.

**Security:** plain HTTP for a trusted private LAN — not an Internet file server. The pairing code carries a per-run token and the manifest fingerprint, and all content is hash-checked against that manifest, but nothing is encrypted. Don't port-forward it or run it on public Wi-Fi, and share only the game folder — never a whole Wine prefix or home directory.

## Build the IPA on GitHub Actions

The workflow [`.github/workflows/build-ipa.yml`](../.github/workflows/build-ipa.yml) (adapted from BCD's own release workflow) builds on the `macos-26` runner image (Xcode 26.6 / iOS 26 SDK), compiling Wine, FEX, DXMT and the rest from source, and packages `Madeira-0.1.<N>-unsigned.ipa`. It is a **multi-hour** job (up to 6 hours allowed); the first cold build has no caches and each run saves what it finished, so a timeout is recovered by running it again.

The iOS 27-only TV-mode accessory (`BCDTVOutput.swift`) compiles only with an iOS 27 SDK, behind BCD's own `BCD_SDK_IOS27_1` flag — on Xcode 26 it compiles out (irrelevant for EverQuest). The `xcode-27` runner image would include it, but its pool repeatedly failed to acquire a runner while the probe got one instantly; set `runs-on: xcode-27` to try it.

1. Bump [`docs/local-build/BUILD-NUMBER`](../docs/local-build/BUILD-NUMBER) by one, commit (`Build N (GitHub)`), push.
2. Actions → **Build iQuest IPA (unsigned)** → **Run workflow**.
3. Download the **iQuest-unsigned-ipa** artifact from the run page and sideload it with AltStore, SideStore or Sideloadly under your own Apple ID. Keep the app extensions (the JIT helper is one) and follow BCD's normal device/JIT setup.

Notes:

- **Runner cost:** on a *private* repository, macOS runners bill at 10× minutes, so one multi-hour build can exhaust the free plan and barely fits GitHub Pro. On a public repository the build is free, but the artifact is then publicly downloadable, and the IPA embeds Microsoft-licensed redistributables that BCD strips from its own public packages (`tools/make-alpha-ipa.py`). Keep the repository private unless you have checked what you may redistribute; if you hand the IPA to anyone, ship the corresponding source and notices with it.
- The owner-only steps (BCD's certificate signing → private bucket) are skipped on this fork; the IPA is kept as a run artifact for 14 days.
- iQuest packages as `org.iquest.eqlegends`, so it installs alongside stock BCD and does not migrate stock BCD's game files or settings.
- The in-app update checker still points at BCD's public releases; ignore it for iQuest.

## Tests

```sh
python3 -m unittest discover -s host
```

BCD's own host checks run inside the build workflow.

## License

iQuest's own additions follow the repository's GPL-3.0 terms. BCD Material carries additional terms under GPL-3.0 section 7 (`LICENSE-BCD.md`): the app shows *"Includes work from BCD by thebcd69 (https://github.com/thebcd69/bcd-games)"* on its Credits section, and changed files are marked as modified. Wine (LGPL-2.1), DXMT (LGPL-2.1+) and the other components keep their own licenses — see `THIRD-PARTY-NOTICES.md`.
