# Modern Bulk Rail Loaders: Pooled

A pooled-inventory rework of the bulk rail loader concept. Every station has
**one** hidden cargo inventory (the *pool*); each visible silo is a Factorio 2.0
`proxy-container` — a physical window onto that shared pool. Because there is
only one inventory per station:

* Contents can never get unbalanced between wagons. A train's order completes
  whenever the **station total** suffices — no stuck partial loads.
* There is no balancing logic and no recurring UPS cost for it.
* Factory inserters/loaders can feed or drain **any** silo; it all lands in the
  same pool.

Requires **Factorio ≥ 2.1.0**.

## Usage

1. Open a train stop and use the **Bulk loaders** panel: pick the wagon count,
   locomotive gap, and the station mode (**Load** / **Unload**).
2. Silos are placed automatically over each wagon slot; blocked positions get
   ghosts that turn into silos by themselves once the obstruction is cleared.
   Silos have no recipe: they are always placed for free.
3. Loading stations show a hopper structure over each wagon; unloading
   stations show a tipper grate beneath the track.

### Blueprints

Stations can be copied with blueprints: the train stop, the silos and their
circuit wires are placed as usual, and each silo remembers whether its station
loads or unloads. Silo ghosts turn into silos by themselves once their train
stop is built and nothing blocks them, so no silo items are needed. Copying a
train stop's settings onto another stop (shift + right click, shift + left
click) also copies the station mode.

### Circuit network / Cybersyn

Wire **exactly one** silo (any of them) to your circuit network or Cybersyn
combinator — every silo reports the full shared pool, so wiring two silos
doubles the reading.

### Cybersyn 2: exact loading

With [Cybersyn 2](https://mods.factorio.com/mod/cybersyn2) installed, a train
that arrives at a loading station on a Cybersyn 2 delivery is loaded with
**exactly** that delivery's items and amounts; everything else stays in the
pool, so one station can provide several items. Trains without a Cybersyn 2
delivery are loaded with the whole pool as before. The map setting
*Cybersyn 2: load exact delivery amounts* turns this off.

**Unload stations need an inactivity timeout.** Silos unload a whole train in
one tick, so the train leaves before the circuit network shows the new stock,
and Cybersyn 2 then orders the same delivery again. On the station combinator
of every unload station, set *Inactivity mode* to **After delivery** with a
timeout of at least 1 second.

## Design notes

* The pool is a hidden, indestructible container placed at the train stop. Its
  usable size is `silo capacity × silo count`, enforced with an inventory bar.
* Mining a silo loses nothing (items live in the pool). Removing the *last*
  silo of a station spills the pool contents on the ground rather than voiding
  them.
* Stations are uniform: the whole station either loads or unloads. Mixed
  stations would mix incoming and outgoing cargo in one pool.
* Silos only exist as part of a station: a silo built from a blueprint (or
  any other way) joins the train stop on whose track it sits, the nearest one
  along that track. A silo ghost waits until such a stop exists, so robots
  can build a station blueprint in any order.

## Licensing / attribution

* Code: original to this mod.
* All graphics (`graphics/loader-*.png`, `graphics/unloader-*.png`) are from
  [railloader by mspielberg (therax)](https://github.com/mspielberg/factorio-railloader),
  licensed **LGPL-3.0** (see `LICENSE-railloader-graphics`). Keep that license
  file and this attribution if you redistribute the mod. The unloader images
  are modified: shortened from 6 to 4 tiles to match the silo, with a
  wall drawn around the pit. The loader images are modified too: upscaled
  to double resolution with Real-ESRGAN, given a brushed-metal finish on the
  frame, and their baked shadow is lighter and soft-edged. The vertical
  loader also gets the horizontal one's ribbed front panel over the top of
  its track opening.
  The silo icons (`graphics/icon-silo.png`, `graphics/icon-silo-unload.png`)
  are the vertical loader and unloader images, cropped and scaled down to
  64 × 64.

## Development

Symlink into your mods folder under the mod's name (the folder name must match
`info.json`):

```
ln -s /path/to/this/repo ~/.factorio/mods/modern-bulk-rail-loader-pooled
```
