# Sign, install and keep your data

How to put the unsigned IPA from [Build the app](IOS_INSTALLATION.md) on an iPhone with a free Apple
account, keep it running, and not lose your history. These steps describe
[Sideloadly](https://sideloadly.io) on Windows or macOS; any tool that signs a standard IPA works,
because the app depends on none of them. Check the tool's and
[Apple's](https://developer.apple.com/help/account/basics/about-your-developer-account/) current
instructions, as both change.

## Limits of a free Apple account

- A signed app stops opening after **7 days** and must be signed again. Your data stays.
- Up to 3 sideloaded apps per phone and 10 App IDs per 7 days.
- A paid developer account signs for a year and removes these limits.

## First install

1. Install Sideloadly from its official site, and Apple's device components (on Windows, iTunes from
   Apple rather than the Microsoft Store if pairing fails).
2. Connect the phone by USB and trust the computer.
3. Drag the IPA in, enter your Apple ID and start. Turn on **Local Anisette** so sign-in data is
   generated on your computer.
4. On the phone, turn on **Settings → Privacy & Security → Developer Mode**, then trust your account
   under **Settings → General → VPN & Device Management**.
5. Note the **exact final bundle ID** that Sideloadly used.
6. Close the band's official app fully, open this one and pair the band.

If an install sits near 88%, opening the app on the phone and swiping it away has released it.

## Refresh before it expires

Sign the **same IPA over the installed app** with the same Apple ID and the same bundle ID. If the
automatic bundle-ID option would produce a different ID, turn it off and type the one you noted.
Data, pairing and settings stay.

- Sideloadly can refresh automatically over Wi-Fi while your computer is on. A running helper is not
  proof: look at the expiry in **Settings → Status** in the app. It also warns 48 and 24 hours ahead.
- Start with three days left, and use USB if Wi-Fi does not find the phone.
- **Never uninstall to fix signing.** Uninstalling deletes the database and the backups inside it.

## Back up your data

The automatic backups and the database live inside the app, so deleting it deletes both.

1. In **Settings → Your data**, use **Export an encrypted backup**. It includes progress photos.
2. Copy the file off the phone.
3. Keep the passphrase somewhere safe. It cannot be recovered.
4. Prove it once: restore it with **Import a file** on a spare install.

Do this before every new version, and before any change of bundle ID or Apple account.

## If it expired

1. Sign the same IPA again over the app, with the same Apple ID and bundle ID. This normally brings
   everything back.
2. Only if that fails, and you hold a backup you know restores, delete the app, install it again and
   import the backup.

## Updating

Install the new IPA over the old one, with the same Apple ID and bundle ID and a higher build
number. Database changes only go forward: an older build must not open a newer database. Keep the
previous IPA until the new one has proved itself.
