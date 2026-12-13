# MileageLog → LifeData trip sync: file format v1

MileageLog (Android, package `nz.mileagelog.app`) writes every finished car trip
to a Dropbox folder. LifeData reads that folder. This document is everything the
LifeData side needs to build the reader. Nothing goes the other way: MileageLog
never reads what LifeData writes, and LifeData should never change or delete
files in this folder.

## 1. Location

- Default folder: `/LifeData/MileageLog` (from the top of the user's Dropbox).
  The user can change it in MileageLog under More > LifeData sync > Folder.
- MileageLog uses its own Dropbox app with **Full Dropbox** access, so it can
  write anywhere. If LifeData's Dropbox app uses **App folder** access, set the
  MileageLog folder to a path inside LifeData's app folder, e.g.
  `/Apps/<LifeData app folder>/MileageLog`; LifeData then sees it as `/MileageLog`.
- Dropbox's desktop and phone apps sync the same folder, so a reader can also
  work from the local Dropbox copy instead of the API.

## 2. Folder layout

```
<folder>/
  manifest.json                  index of every current trip (written last)
  places.json                    places the user has named (Home, Work, ...)
  trips/<year>/<trip id>.json    one file per trip; year = local start year
  deleted/<trip id>.json         one small file per trip that was deleted or merged
```

- `<trip id>` is a UUID that never changes for the life of the trip
  (renaming, moving to another vehicle, re-running lookups and backup/restore all
  keep it).
- Files are UTF-8 JSON. Each write replaces the whole file (Dropbox "overwrite"),
  never appends.

## 3. When files are written

- A trip is written once MileageLog has saved it, which happens the next time the
  app is opened after a drive (the recorder runs in a background service and the
  app brings recordings into its database on open). Expect trips to arrive from
  minutes to hours after they end.
- About 5–45 seconds later the trip may be written again with traffic-light,
  road-type and weather details added (those come from online lookups).
- A trip is rewritten whenever anything in it changes: renamed, notes edited,
  moved to another vehicle, merged with another, a toll or parking cost added,
  a place named nearby, etc. An unchanged trip is never rewritten.
- Every sync that changed anything ends by writing `manifest.json`. So:
  **read `manifest.json` first; it is the commit point.** A trip file present on
  disk but not in the manifest is either mid-sync (it will appear in the next
  manifest) or left over; ignore it until the manifest lists it.

## 4. How a reader should import (recommended)

1. Read `manifest.json`.
2. For each entry in `trips`: if you have never seen this `id`, or your stored
   `revision` differs, read the file at `path` and upsert it by `id`.
   Otherwise skip it.
3. Any trip you imported earlier whose `id` is **not** in `trips` has been
   removed. Look it up in `deleted` (or `deleted/<id>.json`):
   - `reason: "merged"` with `merged_into: "<other id>"`: the trip was joined
     into another trip (that one now covers both time spans). Delete yours, or
     re-point anything attached to it at `merged_into`.
   - `reason: "deleted"`: the user deleted it. Delete yours.
   - Not listed (possible after a reinstall): treat as deleted.
4. Store each trip's `revision` so step 2 can skip unchanged ones.

`revision` is a hash of the trip's content. It changes exactly when the content
changes; `written_at` changes on every write and should not be compared.

If two `instance_id` values ever appear (two phones writing the same folder),
trip ids still never collide.

## 5. `manifest.json`

```json
{
  "schema": "mileagelog.manifest",
  "schema_version": 1,
  "generator": { "app": "MileageLog", "version": "0.27.0+45", "instance_id": "m3x9k2..." },
  "written_at": "2026-12-13T19:12:05Z",
  "includes_track": true,
  "trip_count": 2,
  "trips": [
    { "id": "6f1c...", "path": "trips/2026/6f1c....json", "revision": "a1b2c3d4e5f60718",
      "start_utc": "2026-12-12T19:05:10Z", "end_utc": "2026-12-12T19:31:44Z" }
  ],
  "deleted": [
    { "id": "9e2a...", "deleted_at": "2026-12-13T19:12:05Z", "merged_into": "6f1c..." }
  ]
}
```

`trips` is sorted by start time. `includes_track` false means the user turned off
"Include the GPS route", so trip files have `"track": null`.

## 6. Trip file `trips/<year>/<id>.json`

All times are given twice: `time` is local time with its UTC offset as it was on
the phone (e.g. `+13:00` in NZ summer), `time_utc` is the same instant in UTC.
Distances are km, speeds km/h unless the name says otherwise, durations seconds.
Any field can be `null` when unknown (older trips, lookups turned off, no GPS fix).

```json
{
  "schema": "mileagelog.trip",
  "schema_version": 1,
  "id": "6f1c0d7e-...",
  "revision": "a1b2c3d4e5f60718",
  "written_at": "2026-12-13T19:12:05Z",

  "name": "Trip Sun 13 Dec, 08:05",
  "title": "Home → Work",
  "notes": null,
  "vehicle": { "id": "…", "name": "Corolla", "kind": "petrol", "ownership": "own" },
  "started_by": "bluetooth",

  "start": { "time": "2026-12-13T08:05:10+13:00", "time_utc": "2026-12-12T19:05:10Z",
             "lat": -36.8501, "lon": 174.7001, "place": { "id": "p1", "name": "Home" },
             "odometer_km": null },
  "end":   { "time": "2026-12-13T08:31:44+13:00", "time_utc": "2026-12-12T19:31:44Z",
             "lat": -36.8602, "lon": 174.7503, "place": { "id": "p2", "name": "Work" },
             "odometer_km": null },

  "distance_km": 14.212,
  "duration_s": 1594,
  "moving_s": 1310,
  "stopped_s": 284,
  "avg_kmh": 32.1,
  "moving_avg_kmh": 39.1,
  "max_kmh": 82.4,

  "stops": [
    { "arrive": "2026-12-13T08:15:02+13:00", "arrive_utc": "2026-12-12T19:15:02Z",
      "depart": "2026-12-13T08:19:40+13:00", "depart_utc": "2026-12-12T19:19:40Z",
      "duration_s": 278, "lat": -36.8550, "lon": 174.7200, "name": null, "place": null }
  ],

  "driving": { "short_stops": 9, "harsh_braking": 0, "harsh_acceleration": 1, "climb_m": 64,
               "speed_band_km": { "urban": 9.1, "open_road": 2.3, "motorway": 2.8 } },
  "roads": { "road_km": { "motorway": 2.8, "main": 5.0, "suburban": 4.1, "local": 2.3, "other": 0 },
             "traffic_lights_passed": 11, "stopped_at_lights": 4, "red_phases": 5,
             "wait_at_lights_s": 212, "toll_roads": [] },
  "weather": { "temp_c": 17.5, "rain_mm": 0, "wmo_code": 2, "label": "Partly cloudy",
               "wind_kmh": 14, "wind_from_deg": 230 },
  "phone_battery": { "start_pct": 81, "end_pct": 78, "charging": false },
  "expenses": [
    { "id": "…", "kind": "parking", "description": "Parking", "amount": 4.0,
      "currency": "NZD", "time": "2026-12-13T08:31:00+13:00" }
  ],

  "track": {
    "fields": ["t_utc", "lat", "lon", "speed_mps", "alt_m", "accuracy_m"],
    "points": [
      [1765566310, -36.850100, 174.700100, 0.0, 41.2, 5],
      [1765566312, -36.850130, 174.700250, 3.4, 41.3, 5]
    ]
  }
}
```

Field notes:

| Field | Meaning |
|---|---|
| `title` | What MileageLog shows. "Home → Work", "From Home", "Round trip from Home" when the trip still has its automatic name and an end is at a named place; otherwise the same as `name`. Best label for display. |
| `name` | The stored name; automatic ones look like "Trip Sun 13 Dec, 08:05". |
| `vehicle.kind` | `petrol`, `diesel`, `hybrid`, `phev`, `ev`. `ownership`: `own`, `loan`, `rental`. |
| `started_by` | `manual` (button, widget, notification) or `bluetooth` (car connected). |
| `start` / `end` | `time` is when recording started/stopped. `lat`/`lon` are the first/last GPS fix accurate to 50 m (null if none). `place` is a named place within 200 m, else null. `odometer_km` is rarely set. |
| `stops` | Stops of more than 2 minutes inside the trip (short traffic stops are only counted in `driving.short_stops`). Long queues at red lights may appear here too; `roads.wait_at_lights_s` covers those. `place` as for start/end. |
| `driving.speed_band_km` | Distance by speed: urban (under 60 km/h), open road (60–90), motorway (over 90). |
| `roads` | From OpenStreetMap after the trip: distance by road class, traffic lights passed, how many it stopped at, red phases waited through, total wait. `toll_roads` lists toll road names and km driven on each. Null until looked up or if the lookup is off. |
| `weather` | Open-Meteo, for the hour of the trip near its midpoint. `wmo_code` is the WMO weather code. |
| `expenses` | Tolls and parking the user linked to this trip, in NZD. |
| `track.points` | Every GPS sample in time order: UTC Unix seconds, lat, lon, speed m/s, altitude m, accuracy m (the last three may be null). Samples are every 2 s below 20 km/h, every 5 s or 25 m above, and every 15 s when parked. Samples with accuracy over 50 m are included; filter them if you need a clean line. |

A typical 30-minute trip file is 30–80 KB with the track, about 2 KB without.

## 7. `places.json`

```json
{
  "schema": "mileagelog.places",
  "schema_version": 1,
  "written_at": "2026-12-13T19:12:05Z",
  "radius_m": 200,
  "places": [ { "id": "p1", "name": "Home", "lat": -36.85, "lon": 174.70 } ]
}
```

Place ids are stable; names can change (rename in MileageLog rewrites every
trip whose `place` it affects). A point within `radius_m` of a place is "at" it.

## 8. `deleted/<id>.json`

```json
{ "schema": "mileagelog.deleted_trip", "schema_version": 1, "id": "9e2a...",
  "deleted_at": "2026-12-13T19:12:05Z", "reason": "merged", "merged_into": "6f1c..." }
```

`reason` is `deleted` or `merged`. If a deleted trip comes back (restored from a
backup), its tombstone is removed and the trip reappears in the manifest.

## 9. Versioning

- `schema_version` is 1 in every file. New **optional** fields may be added to
  version 1 at any time: readers must ignore fields they don't know.
- Renaming or removing a field, or changing a meaning or unit, bumps
  `schema_version` to 2. A reader seeing a higher version than it knows should
  skip those files and say so, not guess.
- When an app update adds fields, MileageLog rewrites every trip once, so old
  trips get the new fields too (their `revision` changes).

## 10. Resending everything

More > LifeData sync > "Send all trips again" rewrites every trip file and the
manifest. Changing the folder does the same into the new folder. Revisions of
unchanged trips stay the same, so a reader that follows section 4 does no extra
work.
