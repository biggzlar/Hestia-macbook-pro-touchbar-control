# Hestia: Touch Bar Brightness

A small menu bar app that stops the white flashing on MacBook Pro Touch Bars in low light, by letting you set the Touch Bar brightness yourself.

> **Tested on two machines:**
> - 13" MacBook Pro M1, 2020 (MacBookPro17,1), macOS 15.5, through Apple's private CoreBrightness and DFRBrightness classes.
> - 13" MacBook Pro Intel with the T2 chip, 2020 (MacBookPro16,2), macOS 26.3.1, through the Touch Bar's USB HID backlight (see below). Checked there: detection, setting 60% (read back as 219.0 nits), and restoring automatic brightness on quit and after a force-quit. Not checked: that the flicker is gone over time, and a full sleep/wake cycle.
>
> It may work on other Touch Bar Macs, but that is untested. It relies on undocumented behaviour, which a macOS update can change.

## Intel Macs with a T2 chip

On these Macs macOS does not list the Touch Bar as a CoreBrightness display, so the Apple-silicon method finds nothing. Hestia then looks for the built-in USB HID device "Touch Bar Backlight" (05ac:8102, usage page 0xff12) and sets its brightness and its automatic mode through IOKit HID feature reports. It only writes to a device that answers like the Touch Bar backlight, and every write is read back.

Differences on Intel/T2:

- **Dim before turning off** and **Turn off Touch Bar** are greyed out. The T2 keeps its own idle dimming and switch-off, and Hestia leaves them alone, so the dim stage 30 to 45 seconds after your last input is still the macOS one.
- There is no ambient light reading in the menu.
- Quit, crash and force-quit restore automatic brightness, as on Apple silicon.

## Credits

The idea of skipping the dim stage comes from [c0ldsheep/macbook-touch-bar-flicker-fix](https://github.com/c0ldsheep/macbook-touch-bar-flicker-fix), which also documents the T2 USB HID backlight protocol used for Intel Macs (`docs/TECHNICAL.md`).

## The problem

On some Touch Bars, the panel flickers or flashes white in dim rooms. macOS lowers the Touch Bar brightness in low light and dims it further before it switches off when idle. At these low levels, an ageing panel becomes unstable. On the test machine, the flicker happened at about 100–155 nits and never at 219 nits or more.

## What it does

Click the icon in the menu bar:

- **Brightness slider**, with the current level in percent and nits. The reading turns orange below 200 nits, where flicker is likely.
- **Ambient light** and the brightness macOS would choose for it.
- **Adjust brightness in low light**: macOS automatic brightness. Leave it off to use the slider.
- **Dim before turning off**: off by default, so the bar switches straight off when idle instead of dimming first.
- **Turn off Touch Bar**: keeps the bar dark.
- **Report a Flicker Now** / **Show Log**: logs the moment you see a flash, together with the brightness and light level. The log is `~/Library/Logs/Hestia.log` and keeps only the last 5 minutes.
- **Open at Login** and **Quit**.

It starts at a fixed 60% (about 219 nits) with automatic brightness off.

## Download

Get `Hestia.zip` from [Releases](https://github.com/biggzlar/Hestia-macbook-pro-touchbar-control/releases), unzip it, and move `Hestia.app` to `/Applications`. The app isn't notarized by Apple, so macOS blocks the first launch. Allow it under System Settings → Privacy & Security → **Open Anyway**, or run `xattr -dr com.apple.quarantine /Applications/Hestia.app`.

## Build

You need the Xcode Command Line Tools (`xcode-select --install`). No sudo, and SIP stays on.

```bash
git clone https://github.com/biggzlar/Hestia-macbook-pro-touchbar-control.git
cd Hestia-macbook-pro-touchbar-control
./build.sh
mv Hestia.app /Applications/
open /Applications/Hestia.app
```

Move the app to its final place before you turn on **Open at Login**.

## Uninstall

1. Choose **Quit and Restore macOS Defaults** from the menu.
2. Delete `Hestia.app`.
3. Optionally, remove its settings and log:
   ```bash
   defaults delete local.hestia.TouchBarBrightness
   rm ~/Library/Logs/Hestia.log
   ```

## Safety

When the app quits, crashes or is force-quit, the Touch Bar goes back to macOS defaults: switched on, automatic brightness on, normal idle dimming (on Intel/T2: automatic brightness on). A small helper process (`HestiaGuard`) does this even if the app itself crashes, and both read the settings back to confirm them. If the bar ever stays dark, open the app and quit it again, or restart the Mac.

## License

GPL-3.0-or-later. See [LICENSE](LICENSE).
