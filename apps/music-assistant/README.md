# music-assistant

[Music Assistant](https://www.music-assistant.io/) is a music library manager
and player server with its own login. It runs on its own (web player, mobile
apps) and pairs with the Home Assistant app.

## Network

The server, Home Assistant and every player must be on one network (or VLAN).
The app therefore runs with `hostNetwork: true` and uses three ports on the
device:

| Port | Use | Who connects |
|---|---|---|
| `8095` | Web UI and API | Browser; Home Assistant (the integration's websocket) |
| `8097` | Audio stream server | Players fetch their audio from it |
| `8927` | Sendspin server | Players' control connection (web player, mobile apps, Sendspin speakers) |

`8095` and `8097` must be free. If `8927` is taken by something else on the
device, Music Assistant moves the Sendspin server to the next free port and
tells the players over mDNS.

`https://music-assistant.<base domain>` is the web UI. Players and Home
Assistant are told to use the device's LAN address, not that hostname.

## First run

The first account is created in Music Assistant's own setup: open
`https://music-assistant.<base domain>` and follow it.

Upstream accepts the first account for 15 minutes after each server start,
then closes the setup page. The app's liveness probe reopens it: with no
account yet and the window closed, the server is restarted and the setup page
is back within about a minute. Nothing needs to be done for that, and it
stops on its own once the account exists.

Until then the setup page, which has no login, is reachable for 15 of every
16 minutes on `https://music-assistant.<base domain>` and on port `8095` of
the device. Whoever opens it first creates the admin account, so finish the
setup after installing.

## Pairing with Home Assistant

1. Finish the Home Assistant app's onboarding first.
2. Create the Music Assistant admin account (see First run).
3. In Music Assistant: Settings → System → Home Assistant → Connect. Enter
   `https://home-assistant.<base domain>` and authorize in Home Assistant. Home
   Assistant's text-to-speech entities are now speech engines in Music
   Assistant, its AI task entities are AI engines.
4. In Home Assistant: Settings → Devices & services → the discovered Music
   Assistant server → Configure → log in with the Music Assistant admin
   account. The players appear as `media_player` entities in Home Assistant. If
   discovery misses, add the "Music Assistant" integration by hand with
   `http://<device LAN address>:8095`.
5. Optional: set Music Assistant's external URL to
   `https://music-assistant.<base domain>` in its webserver settings, so "Sign
   in with Home Assistant" started from that address returns there.

The two couplings are independent: step 3 lets Music Assistant reach into Home
Assistant, step 4 puts Music Assistant's players into Home Assistant.

## Data

Everything persistent is in one volume (`/data`): accounts, providers, the
library database and cache. Uninstalling the app keeps it; reinstalling finds
accounts and library as they were. On the default `nfs-client` storage class
the same volume directory survives even a deleted and recreated claim.

A music library on the device is not mounted yet; use one of the streaming or
network providers.
