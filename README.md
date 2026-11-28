# Scanner

A small macOS app for scanning paper into searchable PDFs with a network scanner or
all-in-one printer. No drivers, no vendor software, no account.

[![CI](https://github.com/tomkp/scanner/actions/workflows/ci.yml/badge.svg)](https://github.com/tomkp/scanner/actions/workflows/ci.yml)

## What it does

- **Finds your scanner by itself.** Anything that speaks eSCL (also called AirScan or
  Mopria Scan) works: most HP, Canon, Epson and Brother devices made in the last decade.
- **One PDF per document, saved as you go.** Press Scan for each page. Every page is
  added to the same PDF in `Documents/Scans`; there is no Save button to forget.
- **Searchable.** Text is read on your Mac and laid invisibly over each page, so
  Spotlight finds the document and you can select and copy from it.
- **Names documents for you.** The first page's text becomes the file name ("Acme
  Insurance Renewal Notice March 2026"). On macOS 26 or later with Apple Intelligence
  this uses the on-device model; otherwise it uses the page's headline and date.
- **Fix-ups.** Rotate, reorder and delete pages, or reopen an earlier scan (⌘O) to add
  more. Rotating never re-compresses the image.
- **Makes old scans searchable.** Drop existing scanned PDFs on the window. Pages are
  copied as they are, with text added on top; the originals go to the Bin.
- **Flatbed or document feeder,** single- or double-sided, where the scanner has one.

## Privacy

Nothing leaves your Mac. Text recognition and naming run on-device, and the only network
traffic is between the app and your scanner, over HTTPS where the scanner offers it.
There is no telemetry and no update check.

## Install

Download the latest `Scanner-x.y.zip` from
[Releases](https://github.com/tomkp/scanner/releases), unzip it, and drag Scanner to
Applications. Requires macOS 14 or later.

The first time you scan, macOS asks whether Scanner may find devices on your local
network. It needs that to reach the scanner.

## Build from source

Requires Xcode 26 or later. There is no Xcode project: it builds with Swift Package Manager.

```sh
./build.sh          # build and install into ~/Applications
swift test          # run the tests
```

`build.sh` signs with your Developer ID certificate if you have one, and ad hoc
otherwise. To make a notarised, universal build for other people:

```sh
# once: store your notarisation credentials in the keychain
xcrun notarytool store-credentials scanner-notary --apple-id you@example.com --team-id TEAMID

VERSION=1.1 ./build.sh release      # -> build/Scanner-1.1.zip
gh release create v1.1 build/Scanner-1.1.zip --generate-notes
```

## How it works

| File | What's in it |
| --- | --- |
| `ESCL.swift` | The scanner protocol: capabilities, scan settings, the HTTP client |
| `Discovery.swift` | Finding scanners with Bonjour |
| `Pages.swift` | Pages, writing PDFs, and reading scanned PDFs back |
| `TextRecognition.swift` | Reading text (Vision) and naming documents |
| `SearchablePDF.swift` | Adding a text layer to existing PDFs |
| `ScanModel.swift` | The document: scanning, autosave, naming |
| `ScannerApp.swift` | The window (SwiftUI) |

eSCL is plain HTTP and XML: `GET /eSCL/ScannerCapabilities` says what the scanner can
do, `POST /eSCL/ScanJobs` starts a scan, and `GET <job>/NextDocument` returns each page
as a JPEG. That JPEG is embedded in the PDF untouched.

## Known limits

- Developed against one HP flatbed. Document feeders and other makes are supported from
  the specification but untested on real hardware, so
  [reports](https://github.com/tomkp/scanner/issues) are welcome.
- Scanners serve HTTPS with self-signed certificates, which can't be verified. The app
  accepts them, as every AirScan client does: this keeps scans private from anyone
  listening on the network, but doesn't prove the device is the one it claims to be.
- Making an existing PDF searchable keeps its pages, title and author, but not
  bookmarks, links or form fields.
- Text is read in your Mac's preferred languages, where Vision supports them.

## Licence

[MIT](LICENSE)
