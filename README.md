<p align="center">
  <a href="https://macloving.app/apps/maestropdf"><img src="Docs/icon.png" width="128" height="128" alt="Maestro PDF app icon"></a>
</p>

<h1 align="center">Maestro PDF for Mac</h1>

<p align="center"><strong>Read, edit and sign PDFs, all on your Mac.</strong></p>

<p align="center">
  <img alt="macOS: 26+" src="https://img.shields.io/badge/macOS-26%2B-1f6feb">
  <img alt="Mac: Apple silicon" src="https://img.shields.io/badge/Mac-Apple%20silicon-444">
  <img alt="License: Apache-2.0 OR MIT" src="https://img.shields.io/badge/License-Apache--2.0%20OR%20MIT-2ea043">
  <img alt="Price: Free" src="https://img.shields.io/badge/Price-Free-8957e5">
</p>

<p align="center">
  <a href="https://macloving.app/download/maestropdf"><strong>Download</strong></a> ·
  <a href="https://macloving.app/apps/maestropdf">Website</a> ·
  <a href="#features">Features</a> ·
  <a href="#questions">Questions</a> ·
  <a href="https://macloving.app/support">Support</a>
</p>

Read, annotate, fill, sign, organize, convert, protect and redact PDFs, without uploading them anywhere.

<!-- screenshot: Docs/screenshot-light.png and Docs/screenshot-dark.png go here once they exist -->

## What it does

Maestro PDF is a PDF reader and editor for the Mac. Open a document to read and annotate it, fill in and sign forms, rearrange or combine pages, convert and protect files, or redact what shouldn't be shared.

Your documents stay on your Mac the whole time, with no account and no upload.

Use it to:

- Fill in and sign a form without printing it
- Put several documents together into one PDF
- Remove private details before you share a file

## Features

- **Comments:** Highlight, mark up and leave notes, then find them all in one panel.
- **Forms and signing:** Fill in form fields and add your signature.
- **Organize pages:** Reorder, rotate, delete and combine pages across documents.
- **Edit content:** Change text and images directly on the page.
- **Convert and optimize:** Export to other formats, reduce file size and run text recognition.
- **Protect and redact:** Add a password, or remove sensitive content for good.
- **Assistant:** Summarize a document and ask questions about it, with answers that cite pages.

## Install

1. [Download Maestro PDF](https://macloving.app/download/maestropdf) from macloving.app.
2. Open the disk image and drag Maestro PDF to Applications.
3. Open it. Maestro PDF checks macloving.app for updates and installs them when you agree.

The download is signed and notarized by Apple. It's free, with no Macloving account.

## Requirements

- macOS 26 or later
- A Mac with Apple silicon
- The Assistant needs Apple Intelligence turned on.

### Permissions

| Permission | Why |
| --- | --- |
| Contacts, optional | Only for Fill from My Card, which puts your own name, email, phone and address into a form. |

## Privacy

- **Network:** Only checks macloving.app for updates.
- **Your data:** Your documents are opened, edited and saved on your Mac. No account is needed.
- **AI:** The Assistant uses Apple Intelligence's on-device model, so nothing leaves your Mac.

Read the full [privacy policy](https://macloving.app/privacy).

## Build from source

You need Xcode 27 or later. You also need Rust with the `aarch64-apple-darwin` target, and XcodeGen.

```bash
git clone https://github.com/maclovingapp-org/maestropdf.git
cd maestropdf
./Scripts/build-bridge.sh debug
make project
open MaestroPDF.xcodeproj
```

Pick the **MaestroPDF** scheme, choose your own team under Signing & Capabilities, and press Run.

[Docs/DEVELOPMENT.md](Docs/DEVELOPMENT.md) explains how the code is laid out and tested.

## Help and contributing

- Found a bug or have an idea? [Open an issue](https://github.com/maclovingapp-org/maestropdf/issues).
- Want to send a change? Read [CONTRIBUTING.md](CONTRIBUTING.md) first.
- Found a security problem? Please report it privately. [SECURITY.md](SECURITY.md) explains how.

## More free Mac apps from Macloving

- [ArchiveKit](https://macloving.app/apps/archivekit): A focused archive studio for the Mac.
- [DietPDF](https://macloving.app/apps/dietpdf): Make PDFs smaller without losing what matters.
- [Mountwell](https://github.com/maclovingapp-org/Mountwell): Put S3 buckets, SFTP servers and WebDAV shares in Finder's sidebar and work with them like a drive.
- [NAS Guy](https://github.com/maclovingapp-org/NASGuy): Your NAS. Handled.

See [all apps](https://macloving.app/apps).

## License

Maestro PDF is released under the [Apache-2.0 OR MIT license](LICENSE-APACHE). Third-party parts keep their own licenses.

The Macloving and Maestro PDF names, logos and icons are not covered by that license. Please use your own if you publish a changed version.

© 2026 Macloving, a Space Cherries LLC product.
