# Trio 1.1.0 (3) is killed for memory, 2026-12-27

Question: the user saw about two crashes after the 2026-12-26 build. What happened?

## Proven (reports pulled from the phone over Wi-Fi with devicectl)
- No `Trio-*.ips` crash report exists after 2026-12-26 15:16. The app does not crash in code.
- iOS killed Trio twice with `per-process-limit` at 3376 MB: 2026-12-26 17:33 (26 min after launch) and 19:32 (22 min after launch). The process UUID 15E2745F-0460-35B0-93DA-6A1135B34273 is build 3 (commit 407b45c14).
- A third memory report, 2026-12-27 00:26, shows Trio at 1075 MB, 22 min after launch, not killed.
- `LiveActivityExtension.diskwrites_resource-2026-12-27-074936.ips` names 19 different originating pids between 00:02 and 07:49. The first, 560, is Trio. If all are Trio, it restarted about every 25 min all night. The reports do not say why.
- Build 1.0.2 (20261218) ran as one process for over 7 days at 1.5 to 1.6 GB. So the high memory is old; hitting the limit within half an hour is new.
- The three watchdog reports from 2026-12-26 15:15 (1.1.0 build 1, before the watch fix) show the main thread waiting while WatchConnectivity is still in `loadOutstandingUserInfoTransfers`: 74 s, 29 s and 11 s after launch.

## Cause (log and app folder read from the phone, 2026-12-27 22:15)
A very large queue of old watch transfers on disk. WatchConnectivity loads all of it into memory after launch. `cancelQueuedWatchStates` (d882cfeb7) then read every payload and cancelled the entries one by one. Memory ran out before that finished, and the next launch started over.
- `Library/Application Support/com.apple.watchconnectivity/<UUID>/UserInfoTransfers`: the folder entry alone is 7.3 MB. At 32 bytes per entry that is about 228,000 transfers (computed; listing the folder timed out).
- Launch times (`Documents/telemetryColdLaunchTimes.plist`) and `Documents/logs/AppLog.sqlite`: 74 launches from 2026-12-26 15:34 (build 2, the first with the watch fix) to 2026-12-27 21:56, most of them 23 to 26 min long. All 74 logged "Watch session activated", none logged "Cancelled N outdated watch states".
- 1.0.2 on the same queue ran 97 min on 2026-12-26 from 13:36 until 1.1.0 was installed.

## Fix (uncommitted at the time of writing)
`WatchTransferQueue.swift`: before the session is activated, an overgrown queue folder is renamed into the temporary folder unread and deleted in the background. `cancelQueuedWatchStates` is removed.
Proof on the phone: the log says "Discarded an overgrown watch transfer queue", and one Trio process lives for hours with far less memory.

## Not a way out
- TestFlight build 2 has the same watch fix.
- 1.0.2 and 1.1.0 build 1 freeze at launch on the same queue.

## Tried without result
Listing the app container with devicectl hung at 19:55 and worked at 22:15, without recursion; copying single files works too. No debugger was attached: it would pause an app that doses insulin.

## Separate finding
`LiveActivityExtension` uses about 16 s of CPU in one go at 98 % (first seen 2026-12-25 on 1.0.2) and wrote 1 GB in 8 h. iOS took no action. Not investigated.
