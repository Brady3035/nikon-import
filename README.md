# Nikon Import

<img src="icon.png" width="128" alt="">

A small Mac app that copies photos off a Nikon camera over USB, into a folder per day. It only copies: it never deletes or changes anything on the camera.

<img src="screenshot.png" width="900" alt="Nikon Import window with photo thumbnails grouped by day, three of them selected to import">

## Install

You need an Apple Silicon Mac (M1 or newer) with macOS 14 or later. Tested with JPEGs on a Z 6II. Other Nikons, RAW and video are untested.

1. Download the `.dmg` from the [latest release](https://github.com/Brady3035/nikon-import/releases/latest) and drag Nikon Import into Applications.
2. Open it. macOS will say it can't check the app, because it isn't notarized by Apple. Click Done.
3. Go to System Settings > Privacy & Security, scroll down and click **Open Anyway**. You only need to do this once.

## Use

1. Quit Photos and Image Capture, then plug the camera in and turn it on.
2. Click photos to select them (shift-click for a range) and choose Import Selected, or use Import All New.
3. Photos go in `~/Pictures/Nikon`. Click Change at the bottom left to pick another folder.

## Build

It's plain Swift with no Xcode project. With Xcode or its command line tools installed:

```sh
./build.sh      # builds the app into ~/Applications
./package.sh    # makes a disk image in dist/
```

The app talks PTP to the camera directly. Apple's ImageCaptureCore took about 45 seconds to list 1,086 photos, against about 3 this way.

## License

[MIT](LICENSE)
