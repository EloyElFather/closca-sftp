<p align="center">
  <img src="App/SFTPClient/Assets.xcassets/AppIcon.appiconset/icon-256.png" width="128" height="128" alt="Closca SFTP icon">
</p>

# Closca SFTP

Dual-pane SFTP client for macOS. Native and open source.

Local files on one side, the server on the other. It connects through the `ssh` that comes with macOS, so your keys, agent and `known_hosts` are the ones you already use. SFTP only.

From `~/.ssh/config` it takes the host names and the options that say where and how to connect: host, user, port, keys, algorithms and one jump host. It does not apply anything that runs a command or opens a tunnel, such as `ProxyCommand` or forwardings; if your configuration sets one, the log of the connection says so.

This is a beta. It has been tested only on macOS 27, on Apple Silicon.

## Install

Download the `.dmg` from [Releases](../../releases), open it and drag the app to Applications.

The app is not notarized by Apple, because that needs a paid developer account. The first time, macOS will refuse to open it: go to System Settings > Privacy & Security and choose Open Anyway. You only do this once per version.

Each release lists the SHA-256 of its `.dmg`, and the same value is written in the annotation of its git tag (`git tag -n99 v0.1.0`). Check it before opening:

```
shasum -a 256 closca-sftp-0.1.0.dmg
```

With Homebrew, if you prefer it:

```
brew tap eloyelfather/closca && brew trust eloyelfather/closca && brew install closca-sftp
```

It installs the same `.dmg`, so macOS shows the same warning the first time. Update later with `brew upgrade closca-sftp`.

After an update, macOS may ask for your Mac password before the app can read a password it saved in the keychain. That is also because the app is not signed with a paid account.

## Build

You need Xcode. Tested with Xcode 27.

```
git clone https://github.com/eloyelfather/closca-sftp.git
cd closca-sftp
scripts/package.sh
```

The disk image is left in `dist/`. Building twice does not give the same bytes yet, so your image will not have the SHA-256 of the release. To work on it, open `App/SFTPClient.xcodeproj`. The engine is the Swift package in `Core/`, and its tests run with `swift test`.

## Security

See [SECURITY.md](SECURITY.md) to report a vulnerability.

## Contributing

Bug reports and ideas are welcome in the issues. I don't take code changes from outside for now.

## License

GPLv3. The name and the icon are not part of the license: a fork has to use its own.
