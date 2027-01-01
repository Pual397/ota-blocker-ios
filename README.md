# OTA Blocker

iOS utility for TrollStore and jailbroken (including RootHide) environments to disable or restore iOS OTA system updates.

## Features

- Disable OTA system updates (terminates update daemons, resets `/var/MobileSoftwareUpdate/MobileAsset/AssetsV2/`, sets `0777` and `mobile:mobile`, and applies `SF_IMMUTABLE`).
- Restore OTA system updates (recursively clears `SF_IMMUTABLE` flags under `/var/MobileSoftwareUpdate/MobileAsset/`).
- Real-time status inspection.

## Requirements

- TrollStore or jailbreak environment (standard signing certificates cannot grant the required entitlements).
