# Homowarden

[中文](README.md) | [English](README.en.md)

Homowarden is an unofficial Bitwarden client for HarmonyOS / OpenHarmony, written in ArkTS. It runs on phones, tablets, and 2-in-1 devices, works with official and self-hosted servers, and keeps vault data end-to-end encrypted.

Homowarden is available on Huawei AppGallery:

<a href="https://appgallery.huawei.com/app/detail?id=com.dreamist.homowarden&channelId=SHARE&source=appshare" target="_blank"><img src="./Huawei_AppGallery_white_badge_EN.png" width="300" /></a>

## Features

### Account and authentication

- Supports `bitwarden.com`, `bitwarden.eu`, and self-hosted Vaultwarden servers
- Supports two-step verification (authenticator app, email code)
- Supports new-device email verification
- Supports remembering the email address
- Prevents duplicate submissions of login and verification requests

### Vault

- Syncs the vault from the server into a local encrypted database
- Caches data in a local relational database, encrypts sensitive fields, and supports offline browsing and search
- Supports logins, secure notes, cards, and identities
- Supports create, view, edit, delete, restore from trash, and permanent delete
- Supports favorites, custom fields (text / hidden / boolean), multiple URIs, and master-password re-prompt
- Supports type, favorite, trash, and folder filters, plus keyword search
- Supports creating, renaming, and deleting folders, and choosing a folder while editing an item
- Supports quick copy for username, password, TOTP, and other common fields, plus context menus

### TOTP

- Shows live codes in item details and in a dedicated list
- Parses `otpauth://` links and extracts secrets
- Supports typing or pasting secrets
- Supports camera scanning and recognizing QR codes from gallery images

### Password and username generator

- Generates passwords with the system secure random source
- Configurable length, upper/lowercase letters, digits, symbols, and minimum counts
- Supports random-word usernames and email aliases
- Can generate and fill values while adding or editing a login
- Saves generator history, with copy, single-item delete, and clear all

### Import and export

- Imports plaintext Bitwarden JSON / CSV files, with an item-count preview before importing
- Exports the personal vault as plaintext Bitwarden JSON / CSV
- Requires master-password verification before export; the file contains plaintext passwords and the app warns you to store it safely
- Only supported items and fields are processed; encrypted JSON import is not supported

### Devices and interaction

- Runs on phones, tablets, and PCs
- Floating bottom navigation on phones, side rail on wide screens
- Split list/detail layout on tablets in landscape and in large windows
- Supports keyboard submission, list quick actions, and a leave prompt for unsaved changes
- Supports desktop long-press shortcuts (TOTP, generator, Sure2Share) after signing in
- Supports interface language (Chinese / English) and interface color (light / dark), either following the system and reacting to system language and dark-mode changes
- Supports screen reader accessibility
- Supports creating one app clone with separate accounts and local data
- Tray residency on PCs (HarmonyOS only)

### Security

- Database key stored in the system asset store; sensitive data is encrypted at rest
- Master-password unlock, biometric unlock (screen lock, fingerprint, face), and auto-lock
- Supports screenshot blocking and background privacy masking
- Clears the local vault, generator history, and credentials on sign-out
- Supports global anti-peeping protection so others cannot see the app content (HarmonyOS only)

### Sure2Share

- Strips tracking parameters from common share links and extracts the link
- Copy the full result or the link only
- Saves share history with search, multi-select, and batch delete

## Not supported yet

- Autofill (HarmonyOS has not exposed the related capability to third-party apps yet)
- Passkey sign-in and verification (HarmonyOS has not exposed the related capability to third-party apps yet)
- Password health checks
- Organizations, attachments, and other fuller Bitwarden enterprise features

## Project structure

```text
.
├── AppScope/                    # app-level config (bundle name, version, clone mode)
├── entry/
│   └── src/main/
│       ├── ets/
│       │   ├── component/       # UI components
│       │   ├── domain/          # display mapping
│       │   ├── entryability/    # app entry Ability
│       │   ├── entrybackupability/ # backup extension
│       │   ├── localization/    # locale state and i18n helpers
│       │   ├── model/           # data models
│       │   ├── network/         # Bitwarden APIs and endpoint resolution
│       │   ├── pages/           # pages
│       │   ├── utils/           # crypto, database, assets, QR, link parsing
│       │   └── viewmodel/       # page state and business logic
│       ├── cpp/                 # native ZBar QR decoder (libqrscanner)
│       └── resources/           # resources, strings, routing, shortcuts
├── third_party/                 # Argon2 Har package and ZBar sources
├── scripts/                     # localization catalog and patch scripts
├── .github/                     # build/release workflows and release notes
└── build-profile.example.json5  # local build template (no signing material)
```

## Project dependencies

- ArkTS / ArkUI / OpenHarmony API 23+
- `@ohos/axios`: Bitwarden HTTP APIs
- `@huozhiniao/argon2`: Argon2id key derivation
- `@abner/datastore`: preference storage
- `@nzy/logger`: logging
- Native ZBar QR decoding (OpenHarmony only)

## Notes

- This is an unofficial OpenHarmony client for Bitwarden
- It has not been independently audited and should not be your only copy of vault data
- The database key lives in the system asset store and is not stored as a persistent asset, so uninstalling the app clears local data
- Self-hosted servers usually need a valid HTTPS setup
- Vaultwarden's `DOMAIN` should be the full address clients actually use, including non-standard ports and sub-paths. When `/api/config` reports `/api` and `/identity` endpoints under the same base address, the app reuses the server address you entered, which tolerates a reverse proxy that differs from the container address; endpoints on a separate domain or custom path are still resolved from the server configuration
- Exported files are plaintext vaults; store them safely and delete them when no longer needed

## Sponsorship

If Homowarden is useful to you, you can support the author through:

- [ko-fi](https://ko-fi.com/dreamist)
- [afdian.com](https://afdian.com/a/dreamist_w)

**Note**: All features of this app are free forever. It performs no telemetry and collects no user data.

## License

This project is licensed under the MIT License. See the LICENSE file for details.

Third-party components in this repository (such as ZBar and Argon2) follow their own licenses.
