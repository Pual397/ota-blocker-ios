# OTA Blocker

iOS utility for TrollStore and jailbroken (including RootHide) environments to disable or restore iOS OTA system updates and clear discovered update banners/caches.

## Features

- Disable OTA system updates (terminates update daemons, resets `/var/MobileSoftwareUpdate/MobileAsset/AssetsV2/`, sets `0777` and `mobile:mobile`, and applies `SF_IMMUTABLE`).
- Restore OTA system updates (recursively clears `SF_IMMUTABLE` flags under `/var/MobileSoftwareUpdate/MobileAsset/`).
- Clear discovered OTA update info (top-left button): clears cached update descriptors, Settings badge, and the Settings home page `com.apple.SoftwareUpdateServices.followup` banner while keeping Automatic Updates OFF and preserving the `AssetsV2` lock state.
- Real-time status inspection.

## Requirements

- TrollStore or jailbreak environment (standard signing certificates cannot grant the required entitlements).
