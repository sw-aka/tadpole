<div align="center">

# Tadpole

**Private dictation for your Mac.**

Press a shortcut, talk, press it again. The text appears where you type.

**macOS 26+** · **Apple silicon** · **English only** · **Free and open source**

<picture>
  <source media="(prefers-reduced-motion: reduce) and (prefers-color-scheme: dark)" srcset="docs/screenshots/box-dark.png">
  <source media="(prefers-reduced-motion: reduce)" srcset="docs/screenshots/box-light.png">
  <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/dictation-dark.webp">
  <img alt="A dictation: a small box in the corner of the screen shows the voice as a line, the time and the words, and then that the text is pasted." src="docs/screenshots/dictation-light.webp" width="372">
</picture>

</div>

- **It stays on your Mac.** Your voice is turned into text by a speech model that runs on this Mac. No account, no cloud, no subscription.
- **It writes what you said.** No AI rewrites your text.
- **It does not lose recordings.** Every dictation is saved while you talk and can be transcribed again from the history.
- **It can use a second Mac.** A MacBook can let your faster Mac at home do the work.

## What you need

- A Mac with Apple silicon (M1 or later) and macOS 26 or later
- About 1 GB of free space: the speech model is a download of 731 MB
- English. Tadpole does not understand other languages.

## Install

1. Open the [latest release](../../releases/latest) and download `Tadpole-VERSION.zip`.
2. Double-click the file in your Downloads folder if it is not unpacked yet. You get **Tadpole**.
3. Drag **Tadpole** into your **Applications** folder.
4. Open it. macOS says **"Tadpole" Not Opened**. This is expected: Tadpole is not notarized, which means that Apple has not checked it. Click **Done**, not Move to Trash.
5. Open **System Settings > Privacy & Security** and scroll down to **Security**. Next to the message about Tadpole, click **Open Anyway**. Click **Open Anyway** once more and enter an administrator password.

You only do this once.

<details>
<summary><strong>For careful people: check the download first</strong></summary>

Download the `.sha256` file too. In Terminal, in the folder with both files:

```sh
shasum -a 256 -c Tadpole-VERSION.zip.sha256
ditto -x -k Tadpole-VERSION.zip .
codesign --verify --deep --strict Tadpole.app
codesign -d --extract-certificates=tadpole-certificate Tadpole.app
shasum -a 1 tadpole-certificate0
```

The last value must be the one in `scripts/signing-certificate.sha1`. Take that file from this repository, not from the release: whoever could replace the download could replace the files next to it too. The `.build.json` file of a release names the source commit and the checksum of each program.

</details>

## First start

Tadpole guides you through it:

1. **Speech.** Download the speech model. You can do the next steps meanwhile.
2. **Permissions.**
   - **Microphone**, to record.
   - **Pasting**, to put the text where you type. Without it, you copy the text yourself. It depends on your macOS:
     - **27.3 or later, System & App Protection Override:** click **+**, add Tadpole, click **Bypass System Protections** (or Override) and confirm. Do not click Choose Apps: Tadpole could then paste only in those apps.
     - **27.0 to 27.2, Device Control and Data Access:** turn on the switch next to Tadpole.
     - **26, Accessibility:** turn on the switch next to Tadpole.

     macOS warns you, because this lets an app control your Mac and see every window and key press. Tadpole uses it only to find the text field you type in, to read a few words before the cursor and to press Command-V. Some browsers and apps show their text fields only when asked, so Tadpole asks them while you dictate.
   - **Clipboard** (optional), to put back what you had copied before.
3. **Shortcut.** See below.
4. **Try it.**

Tadpole then lives in the menu bar. Closing its window does not stop it.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/setup-dark.png">
  <source media="(prefers-color-scheme: light)" srcset="docs/screenshots/setup-light.png">
  <img alt="The guided setup at the first start." src="docs/screenshots/setup-light.png">
</picture>

## Shortcut

| Choice | What it does |
| :--- | :--- |
| **Control + Option + Space** (default) | Works on every keyboard and leaves your keys as they are. If you use several keyboard layouts, macOS may use it to switch between them, which stops working then. VoiceOver uses Control + Option for its own commands, so choose another shortcut if you use it. Setup and Settings warn you about both. |
| **Dictation key** | The microphone key, F5 on most MacBooks. Tadpole makes that key send F13 and listens for F13. The key no longer starts Apple's Dictation. |

Press the shortcut to start, press it again to stop. **Escape** cancels. You can choose any other shortcut in Settings.

Would you rather hold the key while you talk? Turn on **Hold to talk** in Settings. Then hold the shortcut, talk and let go. A short press still starts and stops.

Tadpole records with the built-in microphone of your Mac, also while you wear AirPods. You can choose another one in Settings. A Mac without its own microphone uses the one chosen in macOS.

Does Tadpole keep writing a name wrong? Add it under **Words** in Settings, for example **Christian** and **Cristian**. From then on, Tadpole changes that word in every new text. Leave out everyday words, because they change everywhere too.

If you switch to another place before the text is ready, Tadpole does not paste it there. It offers the text to copy, and you find it in the history.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/history-dark.png">
  <source media="(prefers-color-scheme: light)" srcset="docs/screenshots/history-light.png">
  <img alt="The history with earlier dictations." src="docs/screenshots/history-light.png">
</picture>

## If something does not work

- **The text is not pasted.** The box says why and offers the text to copy. If the menu of Tadpole shows **Finish setup**, click it and allow pasting there. Is Tadpole already on the list in System Settings? Then remove it and add it again.
- **"Not sure it arrived".** Tadpole could not see the text in the field. Look there first: it may be there. If not, press **Copy** in the box or take the text from **History**.
- **The shortcut does nothing.** Another app may use it. If macOS reports that, the menu of Tadpole says so. Choose another shortcut in Settings.
- **"Nothing recorded", or many wrong words.** Choose another microphone in Settings. The built-in one is off while the lid is closed. Tadpole then uses another microphone, if one is connected, and says so.
- **A text is missing.** Look in **History**. While the recording is still there, for 24 hours unless you change that, you can transcribe it again.

## Use a second Mac

One Mac can transcribe for your others. Both need Tadpole, and both must be in the same [Tailscale](https://tailscale.com) or NordVPN Meshnet network, or in the same local network.

1. On the Mac that does the work: open **Transcription**, click **Share this Mac** and turn on **Let my other devices use this Mac**. For the local network, also turn on **Also allow on my local network**.
2. Copy its share code. Treat it like a password: whoever has it can use this Mac to transcribe.
3. On the other Mac: open **Transcription**, click **Use another Mac**, paste the code and click **Connect**.

The connection is always encrypted, and your Mac only accepts the exact certificate from the share code. The switch for the local network counts for every network you join, also in a cafe: strangers there can see that Tadpole is here, but cannot use it without the code.

Lost a device, or the code got into the wrong hands? Click **New code** on the Mac that does the work. This locks out every device that used the old one at once, also while that Mac has no network. Turning sharing off and on again keeps the code.

If the second Mac cannot be reached and the speech model is also on this Mac, this Mac does the work and says so.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/transcription-dark.png">
  <source media="(prefers-color-scheme: light)" srcset="docs/screenshots/transcription-light.png">
  <img alt="The Transcription page with the speech model and a second Mac." src="docs/screenshots/transcription-light.png">
</picture>

## Memory and storage

While the speech model is ready, it needs memory. After 15 minutes without dictation, Tadpole frees that memory. You can still talk at once then, only the first words appear a little later. **Transcription > Free up memory** changes the time.

**Delete speech model** on the same page frees 731 MB of storage. Without a model or a second Mac, Tadpole still records; you can transcribe those recordings later.

## Privacy

**Stays on your Mac:** recordings, texts and access codes, in `~/Library/Application Support/Tadpole`, readable only by you. Your settings are in `~/Library/Preferences`. Texts are deleted after 7 days and recordings after 24 hours. You can change both in Settings.

**Not in Time Machine.** Tadpole's folder is left out of Time Machine backups, so that a backup does not keep recordings and texts longer than you want. If you restore a Mac from a backup, this is gone:

- the history, up to 7 days of texts unless you changed that
- the share code: connect your other devices again with the new one
- the connection to your second Mac: connect it again with its share code
- the speech model: Tadpole downloads its 731 MB again when you ask for it

Your settings and the words you added are in the backup.

**Goes over the network, and nothing else:**

| What | Where to | When |
| :--- | :--- | :--- |
| Download of the speech model | Hugging Face | When you ask for it |
| Check for a new version | GitHub | Once a day, can be turned off in Settings, and when you press the button there |
| Download of a new version | GitHub | When you agree to it |
| Connection check, with the access code | Your own second Mac, if you connected one | When you connect it, open the Transcription page, press Test there, or transcribe on it |
| Recordings and their text | Your own second Mac | Only if you chose it |
| The text of recordings they send | Your own devices that have your share code | Only while you share this Mac |
| Whether Tadpole is ready, without any text | Any device that can reach this Mac on the shared network | Only while you share this Mac |

As with any website, Hugging Face and GitHub see your IP address. Tadpole sends them no texts, no recordings and no usage data.

## Updates

Tadpole tells you when there is a new version and installs it when you agree. It first checks that the new version is signed with the same certificate and that it starts. A copy that you build yourself does not look for updates.

## Status

Known limits:

- Tadpole borrows the clipboard to paste. If an app hangs for more than 15 seconds, or a web page is busy for more than 5, it may paste what you had copied before instead of your text. Only a password from a password manager does not come back then, nor when Tadpole cannot tell whether your text arrived: your text stays on the clipboard instead, and the box says so. If you dictate again before it recovers, the second text may appear twice. Your texts are in the history.
- Terminals, code editors and some web pages do not show Tadpole what is in their field. There, your earlier clipboard comes back after 2 seconds, so a window that is busy for longer may paste that instead. In terminals and code editors that includes a password. A check mark in a terminal or code editor means that the text was taken from the clipboard, not that it was seen in the field.
- If a chat sends or empties its field at once, or a web editor keeps its text somewhere else, Tadpole may say "Not sure it arrived" although it did.
- Some code editors do not say which part has the focus. If you click from the editor into its terminal before the text is ready, the text goes into the terminal.
- The next dictation and quitting Tadpole wait until a paste is done: up to 9 seconds for a busy page, about 22 for an app that hangs.

Tadpole is young software. Not tested so far:

- macOS 26, and macOS 27.3 or later. Tadpole is developed and tested on macOS 27.0.
- Sharing between two real Macs over Tailscale, Meshnet and local networks.
- An update from one published release to the next.
- Every kind of keyboard, microphone and app that you may paste into.

It is signed with the project's own certificate, not with an Apple Developer ID.

## Remove Tadpole

1. If you use the Dictation key, choose another shortcut in Settings first. This gives the key back to macOS.
2. Quit Tadpole from its menu and move it from Applications to the Trash.
3. In the Finder, choose **Go > Go to Folder**, enter `~/Library/Application Support`, and move the **Tadpole** folder to the Trash. It holds the speech model, the history and the access to your second Mac. Your settings are in the small file `com.alldeploy.tadpole.plist` in `~/Library/Preferences`.

If you skipped step 1, also delete `com.alldeploy.tadpole.dictation-key.plist` in `~/Library/LaunchAgents` and restart the Mac.

<details>
<summary><strong>The same in Terminal, with the permissions and preferences</strong></summary>

Quit Tadpole first.

```sh
launchctl bootout "gui/$(id -u)/com.alldeploy.tadpole.dictation-key" 2>/dev/null
rm -f ~/Library/LaunchAgents/com.alldeploy.tadpole.dictation-key.plist
tccutil reset All com.alldeploy.tadpole
rm -rf /Applications/Tadpole.app ~/Library/Application\ Support/Tadpole
defaults delete com.alldeploy.tadpole
```

The Dictation key works as before after a restart.

</details>

## Build from source

You need Xcode 27 or later, stable Rust through [rustup](https://rustup.rs), and cmake (`brew install cmake`).

```sh
make app
```

This puts the app into `dist/Tadpole.app`. `make install` builds it and copies it into `/Applications`, and `make install APPLICATIONS=~/Applications` into your own applications folder. The build downloads its Rust packages into the project folder and installs nothing else. Your copy has the version `0.0.0-dev` and no fixed signature, so macOS asks for the permissions again after each build. To keep them, set `TADPOLE_SIGN_IDENTITY` to a code-signing identity from `security find-identity -p codesigning`.

The app is in `app/` (Swift), the speech helper in `server/` (Rust, with [transcribe.cpp](https://github.com/handy-computer/transcribe.cpp)).

## License

Tadpole is free software under the **GNU Affero General Public License, version 3 only** (`AGPL-3.0-only`). See [LICENSE](LICENSE). It comes without any warranty.

The parts it contains keep their own licenses: see [NOTICE](NOTICE), and `Contents/Resources/Notices.txt` in the app for the full texts. The speech model, NVIDIA's Parakeet Unified, is not included. The app downloads it under the [NVIDIA Open Model License](https://www.nvidia.com/en-us/agreements/enterprise-software/nvidia-open-model-license/).
