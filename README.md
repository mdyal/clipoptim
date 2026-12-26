# clipoptim

Automatically compresses images and PDFs when you copy them, and replaces the clipboard with the smaller version.

## Requirements

- macOS (Apple Silicon or Intel)
- [Homebrew](https://brew.sh) compressors: `brew install pngquant oxipng jpegoptim gifsicle`
- Xcode Command Line Tools: `xcode-select --install`
- For PDFs (optional): `brew install qpdf ghostscript`. `qpdf` alone gives lossless compression; Ghostscript adds much stronger, lossy compression (images downsampled to about 150 dpi). Without `qpdf`, PDFs are left alone.

## Install

```sh
./install.sh
```

This builds `~/.local/bin/clipoptim` and adds a login item so it runs in the background. Run it again after editing the code.

## Usage

Just copy things as usual:

- **Images** (screenshots, "Copy Image" in a browser, Preview): PNG, JPEG, GIF and TIFF are compressed in place on the clipboard.
- **Files copied in Finder** (PNG, JPEG, GIF, PDF): compressed copies are put on the clipboard. Originals are never changed.

A small panel in the bottom-right corner shows how much was saved. Drag its thumbnail to use the compressed file elsewhere, or click **Restore original** to undo. It hides after 5 seconds, or stays while the pointer is on it.

Metadata such as location is removed from JPEGs; orientation, DPI and the colour profile are kept.

Images get up to 4 seconds and PDFs up to 15 seconds; if compression takes longer, the clipboard is left as it was.

Clipboard content that includes text (for example from Word or Keynote) is left alone.

Quality settings (`pngQuality`, `jpegMaxQuality`) and the panel duration (`panelSeconds`) are at the top of `clipoptim.swift`.

Log: `~/Library/Logs/clipoptim.log`

## Uninstall

```sh
launchctl bootout gui/$(id -u)/local.clipoptim
rm ~/Library/LaunchAgents/local.clipoptim.plist ~/.local/bin/clipoptim
```
