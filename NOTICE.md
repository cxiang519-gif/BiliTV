# Notices and attribution

BiliTV is an unofficial, non-commercial project. It is not
affiliated with, endorsed by, or sponsored by Bilibili Inc.
"Bilibili" and "哔哩哔哩" are trademarks of Bilibili Inc. Playback
uses the user's own Bilibili account; stream availability and
maximum quality are decided by Bilibili's servers for that account.

## Third-party components

- **BiliKit** (in `DanmuTV/Packages/BiliKit`, fetched at build
  time) — from DanmuTV by CurryFishBalls9527 and contributors,
  GPL-3.0. https://github.com/CurryFishBalls9527/DanmuTV
  Two local patches are carried in `patches/` and applied by
  `build.sh`.

- **atv-core / atv-cli** (in `bridge/`) — originally by corvofeng,
  MIT License (full text in `bridge/LICENSE`). This fork changes the
  input layer (touch streaming to the host app, key mappings,
  session timing), removes the debug web UI and the Android target,
  and drops notification/display-sleep side effects.

## License of this project

The combined work is distributed under the GNU General Public
License v3.0 (see `LICENSE`), because it links GPL-3.0 code.
MIT-licensed parts retain their original license terms.
The complete corresponding source code is this repository:
the application in `app/`, the bridge fork in `bridge/`, and
the two BiliKit patches in `patches/` (BiliKit itself is fetched
from its upstream repository at a pinned commit by `build.sh`).

## Content, interfaces, and risk

- All videos, live streams, danmaku, comments, and other content
  remain the property of Bilibili and the respective creators.
  BiliTV does not host, cache for redistribution, or distribute
  any content; it only plays back, on the user's own machine,
  what Bilibili's servers deliver to the user's own account.
- The interfaces used are not official public APIs. Using a
  third-party client may conflict with Bilibili's user agreement
  or trigger account risk controls; that risk is borne by the
  user. Quality limits, membership checks, and regional limits
  are enforced by Bilibili's servers and are not bypassed.

## Privacy

BiliTV collects nothing: no analytics, no telemetry, no crash
reports, no third-party SDKs. The login credential is stored
only in the user's own Application Support folder on their Mac
and is sent only to Bilibili. The bridge listens only on the
local network for the owner's paired phone.
