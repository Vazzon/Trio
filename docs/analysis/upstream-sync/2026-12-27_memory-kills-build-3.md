# Trio 1.1.0 (3) is killed for memory, 2026-12-27

Question: the user saw about two crashes after the 2026-12-26 build. What happened?

## Proven (reports pulled from the phone over Wi-Fi with devicectl)
- No `Trio-*.ips` crash report exists after 2026-12-26 15:16. The app does not crash in code.
- iOS killed Trio twice with `per-process-limit` at 3376 MB: 2026-12-26 17:33 (26 min after launch) and 19:32 (22 min after launch). The process UUID 15E2745F-0460-35B0-93DA-6A1135B34273 is build 3 (commit 407b45c14).
- A third memory report, 2026-12-27 00:26, shows Trio at 1075 MB, 22 min after launch, not killed.
- `LiveActivityExtension.diskwrites_resource-2026-12-27-074936.ips` names 19 different originating pids between 00:02 and 07:49. The first, 560, is Trio. If all are Trio, it restarted about every 25 min all night. The reports do not say why.
- Build 1.0.2 (20261218) ran as one process for over 7 days at 1.5 to 1.6 GB. So the high memory is old; hitting the limit within half an hour is new.
- The three watchdog reports from 2026-12-26 15:15 (1.1.0 build 1, before the watch fix) show the main thread waiting while WatchConnectivity is still in `loadOutstandingUserInfoTransfers`: 74 s, 29 s and 11 s after launch.

## Most likely cause (not proven)
A very large queue of old watch transfers on disk. WatchConnectivity loads all of it into memory after launch. `cancelQueuedWatchStates` (d882cfeb7) then reads every payload and cancels the entries one by one. If memory runs out before that finishes, the next launch starts over.

Would prove it: the Trio log. "Watch session activated" with no later "Cancelled N outdated watch states" before the next launch supports it. A "Cancelled N" line followed by another memory kill disproves it.

Other candidates: a leak from the 1.1.0 merge. The voice meal screen is unlikely: nothing of it runs unless the sheet is open.

## Not a way out
- TestFlight build 2 has the same watch fix.
- 1.0.2 and 1.1.0 build 1 freeze at launch on the same queue.

## Tried without result
Listing the app container with devicectl hung (45 to 50 s timeouts), so the queue size and the Trio log were not read. No debugger was attached: it would pause an app that doses insulin.

## Separate finding
`LiveActivityExtension` uses about 16 s of CPU in one go at 98 % (first seen 2026-12-25 on 1.0.2) and wrote 1 GB in 8 h. iOS took no action. Not investigated.
