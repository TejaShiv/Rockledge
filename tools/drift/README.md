# drift

Sets the simulated location on MOD from the phone itself. Apple Maps, Google
Maps and Find My all follow, because this uses the same developer channel
Xcode's own "simulate location" uses.

```
tally (health > location)  ──HTTP──>  driftd on the Mac  ──RemoteXPC──>  MOD
```

The Mac has to be in the loop: iOS gives every app its own CoreLocation feed,
so no app can override another app's location from inside its sandbox.

## Turning it on and off

```bash
tools/drift/drift start     # on  — the tunnel takes about half a minute
tools/drift/drift stop      # off — the phone reverts to its real location
tools/drift/drift status
```

Nothing installs itself: no launch agent, no login item. It runs only while
you have asked it to, and a reboot leaves it off. Run it when you want to
set a location and stop it when you are done — idle it costs about 110 MB
of memory and no measurable CPU, but it does hold a developer connection to
the phone the whole time.

It finds the paired device, brings the tunnel up, and prints the LAN address
to put in the app's settings:

```
[drift] device: MOD  (00008110-...)
[drift] tunnel up: fddd:2a6:38c8::1 59640
[drift] listening on http://192.168.1.242:8765  <- point the app here
```

| Method | Path        | Body                           |
|--------|-------------|--------------------------------|
| GET    | `/status`   | –                              |
| POST   | `/location` | `{"lat": 37.8, "lon": -122.4}` |
| POST   | `/clear`    | –                              |

## Verified on

iPhone 14, iOS 27.2.1, paired over Wi-Fi with no cable. macOS 26.6.2,
Xcode 26.6, pymobiledevice3 11.77.5. No root anywhere — `--native`
piggybacks Apple's own `remotepairingd` tunnel.

## Things that bite

- **Everything runs on this Mac.** Nothing on the phone holds the position.
  Measured: Wi-Fi off on the phone and it reverts in about thirty seconds.
  The Mac must be awake — a closed lid is a sleeping Mac is no fix — and on
  a network that lets the two talk. Campus and public Wi-Fi often isolate
  clients, which blocks it even with both devices sitting together.
- **The fix lives as long as the child process.** Each set restarts that
  child, so there is a brief flicker of real location between fixes. The
  watchdog restores it, and the tunnel, if either goes down.
- **Quitting tally does not stop it.** The app is only a remote control.
  Only `clear`, or stopping drift, reverts the phone.
- **The tunnel's RSD host and port change on every start.** driftd handles
  this; anything calling pymobiledevice3 directly must re-read them.
- **`--native` evicts remoted's connection**, so Xcode and driftd fight over
  the device. Do not debug while it runs — and see the warning below.
- **Find My lags** tens of seconds; it batches uploads.
- **Google Maps blends Wi-Fi positioning** and occasionally snaps back.

## Conflict with auto-rebuild — not yet handled

`tools/auto-rebuild` checks the phone answers over wireless debugging before
it does anything. That is the same channel driftd takes over. If driftd is
running when the weekly job fires, the rebuild can read the phone as away,
skip, and arm the retry agent — silently, and repeatedly.

That is the exact failure auto-rebuild exists to prevent. The fix is to stop
driftd around the rebuild, or have it drop its tunnel when idle. Neither is
done yet.
