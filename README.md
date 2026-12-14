# MapOfScars (Enhanced)

A lightweight top-of-screen compass AddOn for World of Warcraft 1.12.1 / Turtle WoW, forked from
[yutsuku/MapOfScars](https://github.com/yutsuku/MapOfScars) (a backport of
[Lanrutcon/MapOfScars](https://github.com/Lanrutcon/MapOfScars)).

## Client Mods Used

None of these are required — the addon works like stock `MapOfScars` with no DLL mods installed.

| Mod | Purpose in this addon | Required? |
|---|---|---|
| **ClassicAPI** (`ClassicAPI.dll`) | Native `GetPlayerFacing()`; `C_Map.GetPlayerMapPosition(..., buf)` for zero-alloc live unit tracking (independent of `WorldMapFrame`, with `C_Map.GetMapInfo` parent-zone fallback for subzones); `C_Map.GetMapWorldSize` (cached) for real yard distance on fixed POIs/waypoints; `C_Map.GetUserWaypointPositionForMap` + `USER_WAYPOINT_UPDATED` to auto-pin map waypoints; `UnitGUID` + `UnitTokenFromGUID` GUID tracking fallback; `UnitDistanceSquared` / `UnitInLineOfSight` for unit yard distance and terrain-aware LoS hiding; `C_Timer.NewTicker` to throttle POI distance/LoS updates to 5x/sec | Optional |
| **UnitXP SP3** (`UnitXP_SP3.dll`) | Fallback for yard distance (`distanceBetween`) and line of sight (`inSight`) when ClassicAPI is not installed | Optional |
| **SuperWoW** (`SuperWoWhook.dll`) | Keys and queries unit-tracked POIs directly by GUID (from `UnitExists(unit)`) so switching targets does not hijack an existing marker | Optional |
| **Nampower** (`nampower.dll`) | Fallback for direct GUID unit tracking (`GetUnitGUID`) when SuperWoW is not installed | Optional |

Run `/mosstatus` in-game at any time to see which mods are detected and active.

## Features

- **Top-of-Screen Compass:** Smooth per-frame cardinal direction labels (`N` / `S` / `E` / `W`).
- **Minimap Ping Markers:** Automatically pins temporary markers on `MINIMAP_PING` with fade-out.
- **Live Unit Tracking:** Pin a compass marker (with yard distance label when ClassicAPI or UnitXP SP3 is present) to any unit token (`/mos track target`, `mouseover`, `party1`, etc.) or via `/run MapOfScars_AddPOIForUnit("target")`.
- **User Waypoint Tracking:** Automatically pins ClassicAPI map waypoints (`USER_WAYPOINT_UPDATED`) onto the compass with yard distance.
- **Line-of-Sight Culling:** Hides unit-tracked markers when occluded by terrain or buildings (with ClassicAPI or UnitXP SP3).

## What Was Added / Improved

- **Fixed `updatePOIDistances()` iteration bug:** Switched from `table.getn(POITable)` (which skipped all string-keyed unit and ping POIs) to `pairs(POITable)` so unit positions, distances, LoS state, and dead/out-of-range cleanup actually run.
- **Fixed `getPlayerFacingAngle()` angle corruption:** Stopped mutating the module-level `playerAngle` upvalue when multiple POIs are active in the same frame.
- **Fixed frame leak & stuck icons:** Pooled and reused POI frames instead of creating duplicate global frames on every ping; properly hid frames when POIs expire or units disappear; reset alpha, texture, dimensions, and flags on reuse.
- **Fixed SuperWoW GUID tracking:** Stored and queried the unit's GUID (rather than `"target"`) when SuperWoW is present, preventing target switches from hijacking an existing marker.
- **Fixed missing texture green-square:** Replaced missing `Icons\Marker` / `Icons\Enemy` paths with built-in WoW 1.12 textures (`UI-RaidTargetingIcon_1` and `Minimap\Ping\ping2`).
- **Added `/mos` slash commands & distance display:** Added `/mos track [unit]`, `/mos clear`, `/mos toggle`, `/mos status`, and yard distance labels (`XXy`) under tracked POIs.
- **Performance & Lua 5.0 hardening:** Moved mod detection to `PLAYER_LOGIN`, skipped POI updates when `POITable` is empty, prioritized `C_Map` for player position, and guarded `LegacyGetPlayerFacing()` and `C_Map` / `UnitDistanceSquared` calls.

## Usage

- `/mos track [unit]` — Pin a compass marker to a unit (defaults to `target`).
- `/mos clear` — Remove all active compass markers.
- `/mos toggle` — Show or hide the compass.
- `/mosstatus` (or `/mos status`) — Print detected client mods and active integrations.
- `/run MapOfScars_AddPOIForUnit("target")` — Macro/API helper to track a unit.
- `/run MapOfScars_ClearPOIs()` — Macro/API helper to clear all markers.

## Credits

- Original addon: Lanrutcon
- 1.12.1 backport: yutsuku / moh
- Client-mod integrations & fixes: this fork
