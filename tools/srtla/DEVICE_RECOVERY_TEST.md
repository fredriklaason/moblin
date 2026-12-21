# Physical device recovery test

This runbook tests `experiment/srtla-failover-recovery` (`73b6b7431`) on the paired iPhone. The same steps work for
`t3/srtla-reconnect-hardening` after the tag below is swapped.

## Signing status (checked 2026-12-21, read only)

| Item | State |
|---|---|
| Device | `Fredrik's iPhone (2)`, iPhone 18 Pro, iOS 27.3, UDID `00008160-00196C3014E00036`, paired, Developer Mode on |
| Signing identities in the keychain | One `Apple Development: Fredrik Laason (V7S7MP99F3)`, issued to `OU=7H4787VJ8B` (Challengermode AB). **Do not use it.** |
| Provisioning profiles | Three, all team `7H4787VJ8B` (`com.challengermode.labs`, `com.challengermode.ios` development and store). None for Moblin. |
| Xcode accounts | `Fredrik Laason (Personal Team)`, team `D68UW7JV3P`, free provisioning. No certificate for it in the keychain yet. |
| `Config/User.xcconfig` | Template values (`DEVELOPMENT_TEAM = L82N7LD4N5`, `com.eerimoq.Mobs`) that do not belong to this account |

The build cannot be signed yet. It needs a personal Apple Development certificate and a unique bundle identifier.

## One-time setup by the user

1. Xcode > Settings > Accounts > `Fredrik Laason (Personal Team)` > Manage Certificates > `+` > Apple Development.
   Check that the new identity reads `OU=D68UW7JV3P`:

   ```sh
   security find-certificate -a -c "Apple Development" -p | openssl x509 -noout -subject
   ```

2. Change `Config/User.xcconfig` in the checkout you build to exactly:

   ```
   DEVELOPMENT_TEAM = D68UW7JV3P
   BASE_PRODUCT_BUNDLE_IDENTIFIER = com.laason.moblin.recovery
   CAPABILITIES = free
   ```

   The free team allows 10 new App IDs a week and three sideloaded apps on the phone. Its profiles expire after 7 days.
   The Moblin scheme registers five App IDs: the app, Watch, widget, Live Activity and screen recording.

## Build and install

Use a separate worktree so the main checkout stays on its branch.

```sh
git -C /Users/laason/Code/moblin worktree add /tmp/moblin-device experiment/srtla-failover-recovery
cp /Users/laason/Code/moblin/Config/User.xcconfig /tmp/moblin-device/Config/User.xcconfig
cd /tmp/moblin-device
xcodebuild build -scheme Moblin -configuration Debug \
    -destination 'platform=iOS,id=00008160-00196C3014E00036' \
    -derivedDataPath /tmp/moblin-device-dd -allowProvisioningUpdates DEVELOPMENT_TEAM=D68UW7JV3P
xcrun devicectl device install app --device 00008160-00196C3014E00036 \
    /tmp/moblin-device-dd/Build/Products/Debug-iphoneos/Moblin.app
xcrun devicectl device process launch --console --terminate-existing \
    --device 00008160-00196C3014E00036 com.laason.moblin.recovery | tee device-recovery.log
```

On first launch, trust the developer under Settings > General > VPN & Device Management. Debug builds print every log
line to stdout, so `--console` records the whole run. The same lines are available under Settings > Debug > Log.

## App configuration

- Stream: SRT(LA) URL `srtla://<receiver>:<port>`, a receiver reachable over both cellular and Wi-Fi.
  Use a DNS name for row 9.
- Stream > SRT > SRTLA implementation: Experimental failover. Connection priorities: Cellular and WiFi enabled.
- Settings > Debug: Debug logging on, `SRTLA reconnect supervisor` on.
- Background streaming off for rows 4 and 5, then on for a repeat of both.

## Test matrix

Run the rows in order with both links bonded. Rows 1 to 6 take about five minutes.

| # | Action | Expected behavior | Expected log lines |
|---|---|---|---|
| 1 | Go live for 30 s | Both links register, no reconnect | `srtla: WiFi: State waitForRegisterResponse -> registered`, same for `Cellular` |
| 2 | Restart the receiver, down under 3 s | Live again within about 1 s of the receiver returning, no 5 s wait | `srtla: Group expired on all registered paths`, `stream: SRTLA reconnect supervisor waiting (failures 1)`, `srtla: Reconnect probe answered on Cellular` or `WiFi`, `stream: Reconnecting (SRTLA supervisor)` |
| 3 | Stop the receiver for 20 s | Probes every 0.25, 0.5, then 1 s on both paths. With no answer, a reconnect every 5 s. The failure count grows | `stream: Reconnecting (SRTLA supervisor)` about every 5 s, then `failures 2`, `failures 3` |
| 4 | During row 3, go to the home screen for 10 s, restart the receiver, return | Background streaming off: the stream stops on background and no reconnect fires. On: live again while in the background | Off: no `Reconnecting (SRTLA supervisor)` after backgrounding. On: `Reconnect probe answered` while in the background |
| 5 | Repeat row 4 with the screen locked instead | Same as row 4 | Same as row 4 |
| 6 | During a probe wait, stop the stream in the UI, then restart the receiver and wait 10 s | Stays stopped, a late probe answer has no effect | No `Reconnecting (SRTLA supervisor)` and no `Reconnect probe answered` after the stop |
| 7 | During a probe wait, turn Wi-Fi off in Control Center, restart the receiver, turn Wi-Fi on after it is live | Reconnects over cellular. Wi-Fi rejoins the group after it comes back | `Reconnect probe answered on Cellular`, later `srtla: WiFi: State waitForRegisterResponse -> registered` |
| 8 | While live, turn Wi-Fi off for 3 s, then on | Stream stays live on cellular. Wi-Fi rejoins. `73b6b7431` rebuilds every 5 s. The hardening branch rebuilds after 1, 1 and 1 s, then every 5 s | `srtla: WiFi: Stop with reason: No packet received in 5 seconds`, then `Connection timeout` at the rebuild interval |
| 9 | With a DNS name, point the record at a second receiver and stop the first | The supervisor reconnects to the new address. The prober resolves the name again for every wait | `Reconnect probe answered`, `srtla: Using destination address <new address>` |
| 10 | Tap stop and go live three times within 5 s during a probe wait | One live session, no duplicate reconnect | Exactly one `stream: Reconnecting (SRTLA supervisor)` per wait |

Collect `device-recovery.log`, the receiver log and the time of each action. A row fails on a crash, a reconnect after a
UI stop, two live sessions, or a reconnect more than 2 s after the receiver answers a probe.
