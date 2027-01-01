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
- Website URLs are optional when creating a login
- Supports create, view, edit, delete, restore from trash, and permanent delete
- Supports favorites, custom fields (text / hidden / boolean), multiple URIs, and master-password re-prompt
- Supports type, favorite, trash, and folder filters, plus keyword search
- Supports creating, renaming, and deleting folders, and choosing a folder while editing an item
- Syncs organization items you have access to, supports filtering by organization or collection, and lists an item's collections in its details
- Respects server permissions for viewing passwords and editing, deleting, or restoring organization items
- Supports quick copy for username, password, TOTP, and other common fields, plus context menus

### Bitwarden Send

- Create, edit, disable, and delete encrypted text and file Sends. Copy the link or share it through the system share menu
- Set, change, or remove an access password, and configure an access limit, expiration time, and automatic deletion time
- Hide the sender's email address or keep the contents of a text Send hidden by default
- Files are encrypted before upload. Creating file Sends depends on server support and account permissions, and is subject to server upload limits and storage quotas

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
- Saves generator history, with copy, single-item delete, and clear all. History updates live in split view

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
- Add a 2×4 home screen widget to open Vault, TOTP, Generator, Send, or Sure2Share directly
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
- Open links directly from the cleaned result or share history. Goofish profile links try to open the Goofish app first and fall back to the web page
- Copy the full result or the link only
- Saves share history with search, multi-select, and batch delete. History updates live in split view

## Not supported yet

- Autofill (HarmonyOS has not exposed the related capability to third-party apps yet)
- Passkey sign-in and verification (HarmonyOS has not exposed the related capability to third-party apps yet)
- Password health checks
- Organization and collection administration (such as creating collections or managing members), creating organization items, and changing their collection assignments
- Vault item attachments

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

- ArkTS / ArkUI / OpenHarmony API 26+
- `@ohos/axios`: Bitwarden HTTP APIs
- `@huozhiniao/argon2`: Argon2id key derivation
- `@abner/datastore`: preference storage
- `@nzy/logger`: logging
- Native ZBar QR decoding (OpenHarmony only)

## OpenHarmony CI toolchain

The OpenHarmony release workflow uses the API 26 (platform version 26.0.0) public SDK and Linux x64 build tools. The SDK is downloaded from HuaweiCloud's OpenHarmony 7.0 Release public archive; the Hvigor and OHPM package comes from HuaweiCloud `harmonyos/compiler/hvigor/26.0.0.621` (Beta). The installer pins and verifies both archive SHA-256 digests, then checks SDK metadata and required tool files both after installation and after cache restore. The workflow provides Node.js 24 through `actions/setup-node`.

## Notes

- This is an unofficial OpenHarmony client for Bitwarden
- It has not been independently audited and should not be your only copy of vault data
- The database key lives in the system asset store and is not stored as a persistent asset, so uninstalling the app clears local data
- For self-hosted servers, enter the full address your device can reach, including any non-standard port or subpath, and make sure HTTPS is configured correctly
- Exported files are plaintext vaults; store them safely and delete them when no longer needed

## Sponsorship

If Homowarden is useful to you, you can support the author through:

- [ko-fi](https://ko-fi.com/dreamist)
- [afdian.com](https://afdian.com/a/dreamist_w)

**Note**: All features of this app are free forever. It performs no telemetry and collects no user data.

## License

This project is licensed under the MIT License. See the LICENSE file for details.

Third-party components in this repository (such as ZBar and Argon2) follow their own licenses.
