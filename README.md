# Mixer

Mixer lets apps play audio at the same time and gives each one its own controls. A Control Center player has a page for every app that is playing, and a volume mixer has a slider for each. When a new sound starts over another, a button offers to pause the rest.

**Made for iOS 14 to 26. Tested on iOS 14, 15 and 17.**

![Mixer](images/0-mixer.png)

## Features

### Audio mixing

- **Play together**: a new sound plays alongside the one already playing instead of stopping it. Calls, Siri, alarms, ringtones and recording are left alone.
- **Chosen Apps**: with Only Chosen Apps on, a sound mixes only when it or the one playing comes from a chosen app.
- **Never Mix**: these apps interrupt and are interrupted as usual, even when chosen.
- **Web Audio**: sound from websites can follow its app's setting, count as chosen, or never mix.
- Enable Audio Mixing turns mixing off without turning off the player and mixer.

### Control Center player

- **A page for every app**: each app playing gets its own page in the Mixer Player module. Swipe between them; each page's buttons control its own app.
- **Output and mixer buttons** on every page: one picks where the audio plays, the other opens the volume mixer. Long pressing the player opens it too.
- **Closed apps**: pressing play on an app that is no longer running opens it in the background and starts it, instead of starting Apple Music.
- **Skip buttons**: apps that skip by seconds, such as podcast apps, get back and forward buttons with their own intervals. Live streams that can't pause get a stop button. In apps that only skip, dragging the progress bar skips by the distance dragged.
- **Web pages** (iOS 17 and later): sound from a website gets its own page under the browser's name, with its own controls.

### Volume mixer

- **Volume per app**: a slider for every app playing, each with its own output button.
- **Always Show**: keeps an app's row while the app is open, so its volume can be set before it plays.
- **App Audio**: Settings > App Audio lists every app. Pick one to set its volume, and on iOS 17 and later its output, before it plays.
- **Time Remaining**: shows the time left instead of the length.
- **Mixer Volumes**: a Control Center module for the mixer alone. As a button it opens the mixer; at Medium or Large (Settings > Volume Mixer) it shows the mixer rows right in Control Center, one app per page at Medium.

### Outputs (iOS 17 and later)

- **Per-app output**: an app's output button picks where it plays. An app set to iPhone Speaker plays there while the others play on AirPods, headphones or a car. Each button shows the device its app plays on.
- **Inside apps**: an app's own output button (Music's, for example) opens the same choice for that app, with Other Outputs for iOS's picker. While the app plays on the speaker, its button shows the iPhone and its volume slider sets the speaker's volume.
- **Headphones removed**: apps on the iPhone speaker keep playing, with no pause or gap.
- **Speaker Boost**: raises the iPhone speaker to 150% or 200% while apps play there, through the Volume Boost limiter. Settings > Volume Boost.
- **Output Volume modules** for Control Center:
  - **iPhone Speaker Volume** sets the level of apps sent to the iPhone speaker. It is the speaker's own media volume, the same one used with nothing connected. Alarms and ringtones keep their own level.
  - **Main Output Volume** sets the phone's own output, like the stock volume slider.
  - **Output Volume** does either: a long press picks which.
  - The sliders look like the stock volume slider, and show on the lock screen. In landscape they are three tall.
- **Headphone controls**: the expanded Output Volume module has noise control, Conversation Awareness and Spatial Audio for headphones that have them, with their battery levels. Battery levels also show in the output choices in Mixer and inside apps.
- **Volume buttons**: while the phone plays through headphones or another output, the buttons change the iPhone speaker by the same step, and a slider for each output shows in iOS's own volume style. Settings > Volume Buttons > Change All Outputs (on by default).
- **App sliders**: beside those two, each app playing gets a slider with its icon, for its own volume (up to Maximum Boost, resting at 100%). An app keeps its slider for a while after it stops: Settings > Volume Buttons > Stopped Apps (2 minutes by default), which also keeps it in the mixer.
- **Output button** under each app slider: shows where the app plays, and a tap moves it between the phone's output and the iPhone speaker.
- The iPhone speaker's volume can be set whether or not anything plays there.

### Equalizer

- **Off by default**: turn it on in Settings under Equalizer. The EQ button at the top of Mixer Volumes opens it.
- **10 bands**, 31 Hz to 16 kHz, -12 to +12 dB. Double-tap a band to set it back to 0.
- **Presets**: Flat, Bass Boost, Treble Boost, Vocal, Loudness and Late Night. Save Curve keeps the current curve as a preset of its own.
- **Per output**: the iPhone speaker, Bluetooth and other outputs each keep their own curve, and the right one is used as the output changes. Same Curve for All Outputs uses one curve everywhere.
- **Preamp**: Automatic Preamp lowers the level by the largest boost so boosted bands don't distort; turned off, the Preamp slider sets it. While any band is boosted, the limiter runs.
- **iOS 14 and later**. Untested on iOS 16.

### Volume Boost

- **Off by default**: turn it on in Settings under Volume Boost. Turning it off puts boosted volumes back to 100%.
- **Per app up to 200%**: each app's slider goes past 100%, to 150% or 200% (Maximum Boost). A notch marks 100%, and the slider snaps there with a small buzz.
- **Master Boost (iOS 17 and later)**: a slider at the top of Mixer Volumes raises every app at once, to the Maximum Boost.
- **Limiter**: boosted sound is held under a ceiling, so it gets louder without distorting. It can be turned off (boosted sound can then distort).
- **Ceiling**: the highest level the limiter lets through, -12 to 0 dB (default -1). Higher is louder; lower leaves more headroom for Bluetooth headphones.
- **Release**: how fast it recovers after a peak, 10 to 500 ms (default 80). Shorter is louder but can pump.
- **Hold**: how long it waits before recovering, 0 to 50 ms (default 5). Longer sounds steadier.
- **Loudness**: rounds off peaks before the limiter, 0 to 100% (default 50). Higher is louder and fuller; lower is cleaner.
- **iOS 14 and later**. Untested on iOS 16: if no output can be limited there, volumes stay at 100%.

### Solo button

- When a new sound starts while another plays, a button offers to pause the others.
- **Auto-Solo** pauses them on its own once the button's ring fills; with **Tap to Mix**, a tap keeps everything playing.
- **Auto-Solo Apps** pause the others right away. Long press the button to add an app to that list, or swipe the button away.
- **Cooldown** keeps the button away from an app that played a few seconds ago, such as one paused and played again.
- The button can be turned off. Its shape, colors, size, opacity and position can be changed, with a live preview.

### Other

- **Hidden Apps**: no player page or mixer row. Their audio still plays.
- **Play and Pause All** (off by default): a play or pause press on AirPods or other headphones, RemoteCompanion's play and pause, and `mixerctl play`/`pause` with no app named act on every app playing, not only the Now Playing one. A pause remembers what it paused, and the next play resumes those apps.
- **YTHideProgress**: when [YTHideProgress](https://github.com/GoldenAppleGuy/ythideprogress) hides YouTube's progress bar in Now Playing, Mixer Player and Mixer Volumes hide it too.
- **Settings** in the Settings app, grouped by topic. Getting Started walks through first use, and a shortcut opens Control Center settings for adding the modules.
- **Audio restart**: when the audio service started without Mixer (after safe mode, for example), Mixer restarts it after the next respring while nothing plays. Otherwise the mixer shows a note; a tap restarts it.

### RemoteCompanion

With [RemoteCompanion](https://github.com/saihgupr/remotecompanion) 4.5 or later, Mixer adds an add-on there:

- **Actions**: set or change an app's volume, reset all app volumes to 100%, mute an app, set Master Boost, turn the Equalizer on or off or pick a preset, show the volume sliders, open the App Audio page of the app in front, play, pause or skip in a given app, hide or show an app, turn mixing on or off, switch between all apps and chosen apps, set Web Audio, turn Mixer on or off, and read its status.
- **Trigger**: an app starting to play, or the last one stopping.
- **Conditions**: how many apps are playing, and whether mixing is on.
- **Settings**: Mixer's main settings, including Volume Boost, Maximum Boost, the limiter settings and Loudness, on the add-on's page in RemoteCompanion.

### Command line

`mixerctl` controls Mixer from a terminal or a script (the add-on uses it):

```
mixerctl volume <app> <0-200|up|down|mute|unmute> | volume reset
mixerctl boost [100-200|off|status]
mixerctl eq [on|off|toggle|status] | eq preset <name> | eq band <1-10|Hz> <dB> | eq reset
mixerctl play|pause|toggle|next|previous [app]
mixerctl hide|unhide <app>
mixerctl mixing [on|off|toggle]
mixerctl mix [all|chosen]
mixerctl web [app|chosen|never]
mixerctl enabled [on|off|toggle]
mixerctl speaker [0-100]
mixerctl appaudio open [app]
mixerctl pills
mixerctl status | playing | last
```

`<app>` is an app's name or bundle ID. Volumes above 100 need Volume Boost on.

## Requirements

- iOS 14 to 26, jailbroken: rootless, roothide or rootful.
- PreferenceLoader and CCSupport.

## Tested

| Device | iOS | Jailbreak |
| --- | --- | --- |
| iPhone 15 | 17.0 | rootless |
| iPhone 12 mini | 15.4.1 | rootless |
| iPhone 8 | 14.3 | rootful |

iOS 16 and iOS 18 to 26 have not been tried yet; reports are welcome. The roothide package builds but has not been run on a device.

## Building

Needs [Theos](https://theos.dev). `./build.sh` builds all three packages into `packages/`:

- `*_iphoneos-arm64.deb`: rootless
- `*_iphoneos-arm64e.deb`: roothide (needs [roothide's Theos](https://github.com/roothide/theos), at `~/theos-roothide` or `$THEOS_ROOTHIDE`)
- `*_iphoneos-arm.deb`: rootful

Or one at a time: `make package` (rootless), `make package THEOS=<roothide Theos> THEOS_PACKAGE_SCHEME=roothide` (roothide) or `make package THEOS_PACKAGE_SCHEME=` (rootful).

## Publishing

Released through the [GoldenAppleGuy repo](https://goldenappleguy.github.io/repo/) ([GoldenAppleGuy/repo](https://github.com/GoldenAppleGuy/repo)). To publish a new version:

1. Raise `Version` in `control` and add it to the changelog in `tools/depiction.json`; commit.
2. `./build.sh` (all three packages into `packages/`).
3. `python3 tools/update_repo.py <checkout of GoldenAppleGuy/repo>`, then commit and push that checkout. The package icon goes in `icons/` there, named after the package.
4. Tag and release here with the packages attached.

## Layout

| Path | What |
| --- | --- |
| `Tweak.x` | SpringBoard: player pages, the volume mixer, the solo button, Now Playing handling, and the commands `mixerctl` sends |
| `audio/` | Mixing, Volume Boost and per-app output in `audiomxd` (iOS 17 and later); `audio/Outputs.h` is per-app output and the speaker volume, `audio/Boost.h` is the limiter (also used by `audio14/` and `audio15/`), tested by `tools/boost-test.c` on a Mac; `audio/EQ.h` is the equalizer, tested by `tools/eq-test.c` |
| `audio15/`, `audio14/` | Mixing in `mediaserverd` (iOS 14 to 16) |
| `app/` | Helper inside media apps: reports each app's own playing state |
| `playermodule/` | Mixer Player, the Control Center player (CCSupport bundle) |
| `ccmodule/` | Mixer Volumes, the Control Center volume mixer (CCSupport bundle) |
| `outputmodule/` | Output Volume, iPhone Speaker Volume and Main Output Volume (one source, three CCSupport bundles) |
| `prefs/` | Settings page (PreferenceLoader bundle) |
| `ctl/` | `mixerctl` |
| `layout/` | PreferenceLoader entry, and the RemoteCompanion add-on (`Library/RemoteCompanion/AddOns/mixer.json`) |
| `art/` | Icon and image scripts |
| `tools/update_repo.py`, `tools/depiction.json` | Publishing to the package repo, and its Sileo package page |

## How it works

**Mixing.** iOS decides which audio session interrupts which in one daemon: `audiomxd` on iOS 17 and later, `mediaserverd` before that. Mixer hooks that decision (`CMSUtility_ShouldInterrupt`) and answers no when both sessions are ordinary media, so the new sound plays alongside the old one. The daemon reads the Chosen Apps, Never Mix and Web Audio settings from a file SpringBoard writes.

**Control.** MediaRemote sends commands for an app that isn't Now Playing to the Now Playing app instead. While a page is shown, Mixer makes its app Now Playing, so the page's buttons reach it. A helper inside each media app reports the app's own playing state, because MediaRemote keeps listing apps that lost Now Playing as paused.

**Volume.** The audio daemon lowers each app's audio sessions to the level its slider sets, the same way iOS ducks sound under a notification. Above 100%, a limiter on the output keeps the boosted sound under its ceiling.

**Output.** iOS already sends alarms to the iPhone speaker while headphones are connected. Mixer gives an app's audio sessions that same destination, so the app plays on the speaker while the rest stay on the phone's output. The speaker volume is applied to that output inside the audio daemon.

## Settings

Stored in the `com.goldenappleguy.mixer` domain.

## Credits

- [AudioMix](https://kingpuffdaddi.github.io/depictions/?p=com.kingpuffdaddi.audiomix) by KingPuffdaddi, which plays audio from several apps at once, and [VolumeMixer](https://github.com/brendonjkding/VolumeMixer) by brendonjkding, which gives each app its own volume. Mixer is inspired by both.
- [CCSupport](https://github.com/opa334/CCSupport) and [AltList](https://github.com/opa334/AltList) by opa334.
- [PreferenceLoader](https://github.com/DHowett/preferenceloader).
- [RemoteCompanion](https://github.com/saihgupr/remotecompanion) by saihgupr, which runs the add-on. saihgupr also wrote the first version of Play and Pause All.
- [Theos](https://theos.dev) and [roothide's Theos](https://github.com/roothide/theos).

## License

MIT. See [LICENSE](LICENSE).
