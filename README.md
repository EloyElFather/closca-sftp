<div align="center">
  <img src="App/SFTPClient/Assets.xcassets/AppIcon.appiconset/icon-256.png" width="128" height="128" alt="Closca SFTP icon">
  <h1>Closca SFTP</h1>
  <p>Dual-pane SFTP client for macOS. Native and open source.</p>
  <p>
    <a href="https://github.com/eloyrastrero/closca-sftp/releases/latest"><img src="https://img.shields.io/github/v/release/eloyrastrero/closca-sftp?style=flat-square&label=download" alt="Latest release"></a>
    <img src="https://img.shields.io/badge/macOS-Apple%20Silicon-lightgrey?style=flat-square" alt="macOS, Apple Silicon">
    <a href="LICENSE"><img src="https://img.shields.io/github/license/eloyrastrero/closca-sftp?style=flat-square" alt="License"></a>
  </p>
</div>

![The window of Closca: this Mac on the left, the server on the right, and the transfers below](docs/screenshot.png)

Your Mac on one side, the server on the other. Copy files between them, edit files of the server with your own editor, and keep working while transfers run.

It connects with the `ssh` that comes with macOS, so your keys, agent, `known_hosts` and the hosts of `~/.ssh/config` are the ones you already use.

> This is a beta. It has been tested only on macOS 27, on Apple Silicon.

## Install

**Download.** Get the `.dmg` from [Releases](https://github.com/eloyrastrero/closca-sftp/releases/latest), open it and drag Closca to Applications.

**Or with Homebrew.**

```
brew tap eloyrastrero/closca && brew trust eloyrastrero/closca && brew install closca-sftp
```

### The first time you open it

macOS refuses to open the app, because it is not notarized by Apple: that needs a paid developer account.

1. Open **System Settings > Privacy & Security**.
2. Scroll down and choose **Open Anyway**.

You do this once per version.

## Good to know

- **SFTP only.** No FTP, FTPS, S3 or WebDAV.
- **In English, Spanish and Catalan.** It follows the language of your Mac.
- **Saved passwords** go to the macOS keychain. After an update, macOS asks for your Mac password once before the app can read them.
- **Your `~/.ssh/config`** is read for host, user, port, keys, algorithms and one jump host. Options that run a command or open a tunnel, such as `ProxyCommand` or forwardings, are not applied; the log of the connection says so.
- **To check a download**, compare `shasum -a 256` of the `.dmg` with the value in the release notes. The same value is in the annotation of the git tag.

## Build

You need Xcode. Tested with Xcode 27.

```
git clone https://github.com/eloyrastrero/closca-sftp.git
cd closca-sftp
scripts/package.sh
```

The disk image is left in `dist/`. To work on the code, open `App/SFTPClient.xcodeproj`. The engine is the Swift package in `Core/`; its tests run with `swift test`.

## Security

See [SECURITY.md](SECURITY.md) to report a vulnerability and for what the app does and does not do.

## Contributing

Bug reports and ideas are welcome in the [issues](https://github.com/eloyrastrero/closca-sftp/issues). I don't take code changes from outside for now.

## License

Copyright (C) 2026 Eloy Rastrero.

Licensed under the GNU General Public License, version 3 only (GPL-3.0-only). See [LICENSE](LICENSE). It comes with no warranty.

The name and the icon are not part of the license: a fork has to use its own, and keep the copyright notices.
