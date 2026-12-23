# Cooling for the Omarchy bar

[Русский](README.ru.md)

Fans and temperatures for any machine: the processor's temperature in the bar, coloured as it heats,
and a popup with every fan the kernel reports and its speed, temperatures by group, and the power mode.

![Cooling](preview.png)

| English | Русский |
|---|---|
| ![the popup](docs/preview-en.png) | ![окно](docs/preview-ru.png) |

- **Fans**: every `fanN_input` hwmon reports (hp-wmi, thinkpad_acpi, asus-wmi, dell-smm, nct6775,
  it87, acpi_fan…), their speed against the fastest one, a spinning icon while the popup is open.
  When Linux sees no fan, it says so.
- **Temperatures**: processor (package and the hottest core), graphics, SSD, board.
  A discrete NVIDIA GPU is read with `nvidia-smi` only while the popup is open, and only when it is
  awake: a sleeping GPU is never woken (that would drain the battery).
- **The last 10 minutes** of the processor's temperature as a chart, with the line where "hot" starts and
  the peak. On Intel it also says for how long the processor was slowed down by heat, when it was
  (the kernel's own `thermal_throttle` counter).
- **Modes — whatever this computer offers**, never a fixed list:
  - every profile power-profiles-daemon has (no root), quietest first, with plain names
    (power-saver → Quiet, balanced → Medium, performance → Powerful; an unknown name as it is);
  - **Auto** (the default, when there are two or more): Performance while the charger is plugged in (put
    back at once if something else switches it); on battery the quietest profile while the computer
    rests, medium while it works (load or 70°+), never the loudest, changed only after its reason held 20 s.
    If the Max helper is installed, the popup asks whether Auto may use it (off until you say yes).
    One yes is enough; after a no, it asks again when you next click Auto. The `autoFans` setting takes the
    yes back. Allowed, it also runs the fans at full speed when the processor averages 75° or
    more over half a minute, and hands them back at 60°, after a minute at least;
  - **Max**, only where a full-speed switch exists: fans at full speed. The first click opens the
    installer of a small root helper — your password is the only thing to type — and Max turns on as
    soon as it is in place; after that it needs no password. Where it works:

    | Hardware | How | Back to automatic |
    |---|---|---|
    | hp-wmi, asus-wmi, nct67xx, it87, f718xx, w836xx | hwmon `pwmN_enable = 0`, documented by these drivers as "no control, full speed" | the values from before are put back exactly |
    | any other hwmon fan (dell-smm, pwm-fan …) | manual mode at 255 (`0` can mean "off" there) | mode and value from before are put back |
    | ThinkPad (`thinkpad_acpi fan_control=1`) | `/proc/acpi/ibm/fan` `level full-speed` | `level auto` |
    | MSI (`msi-ec`) | `cooler_boost on` | `off` |

    Graphics cards are never touched. With none of these the Max button does not appear.
  - The mode shown is read from `platform_profile`, so it is always the one in force.
  - Right click on the bar steps through the modes (Max left out).
- The figure in the bar is the average of the last 10 seconds: one reading can be 30° off the next.
- Colours: cool, warm from 75°, hot near the processor's limit (or 90°).

## Light on the system

`discover.py` finds the sensors once (and when the popup opens); after that sensor files are re-read in
place every `interval` seconds, with no process. The chart keeps every fifth second of the same readings. While the popup is closed only the processor's
sensors are read (plus the load and the mode in force while Auto decides); fans, SSD and board wait for
the popup, which is built the first time it opens. In Auto the widget runs `powerprofilesctl set` when
it changes the mode, the Max helper when it switches the fans (only if you allowed it), and nothing else.

## The Max helper (optional)

The widget runs `helper/install.sh` itself the first time Max is clicked, or when the installed helper
fails. An installed helper is kept as it is: an update of the widget never asks for your password
again; run `helper/install.sh` yourself to get a newer helper. It puts in place, and `helper/install.sh remove` takes out:

- `/usr/local/libexec/ismoil-fans-max` — takes one word, `max` or `auto`, nothing else. It sets its own
  file mask and `PATH`, keeps what it changed in `/run/ismoil-fans` (driver names and numbers, never a
  path; a folder that is not root's alone, or a link in its place, is removed and not trusted) and puts
  it back; `/run/ismoil-fans/max` tells the widget Max is on;
- a polkit action for it, and a rule letting administrators (`wheel`) run this one helper without a
  password: the shell runs in the user's systemd manager, outside the login session, where polkit has
  no agent to ask one (so the rule cannot require an active local session either);
- `ismoil-fans-auto.service`, which sets known fans (hp, asus, ThinkPad, MSI) back to automatic at boot.

## Install

```bash
omarchy plugin add https://github.com/ismoil77/omarchy-cooling --enable
```

Update with `omarchy plugin update ismoil.fans`.

## Remove

If you ever clicked Max, take its root helper out **first** (the script goes away with the plugin):

```bash
~/.config/omarchy/plugins/ismoil.fans/helper/install.sh remove
omarchy plugin remove ismoil.fans
```

Without Max nothing else is left behind.

## Settings

| Setting | Default | |
|---|---|---|
| `mode` | auto | `auto`: the widget switches the power profile itself: Performance on the charger, on battery quiet at rest and medium at work; `manual`: the mode you click stays. Clicking a mode sets this. |
| `autoFans` | false | lets Auto start the Max helper, as root and without asking each time, while the processor stays hot |
| `interval` | 3 | seconds between reads |
| `language` | auto | `en`, `ru`, or the system locale |
| `textSize` | Normal | Normal, Large, Extra large |
| `animations` | true | spinning fan icons |

## Requirements

`python3` (stdlib only). Optional: `power-profiles-daemon` for the mode switch, `nvidia-smi` for an
NVIDIA GPU. The widget itself never writes to `/sys` and needs no root; only the optional helper does,
through polkit.

## Tests

```bash
tests/run.sh   # discover.py and the helper against a fake /sys, /proc and /run; Model.js and Strings.js in Node; omarchy plugin validate
```

## License

MIT
