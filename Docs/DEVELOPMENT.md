# Working on Maestro PDF

## Building

- Xcode 27 and a Rust toolchain with the `aarch64-apple-darwin` target.
- `make bridge` builds the Rust engine as `MaestroCore.xcframework` and generates its Swift bindings.
- `make build`, `make run`, `make test`.

## Credits

Maestro PDF's PDF engine comes from [PdfCraft](https://github.com/storytold/pdfcraft) by Storyteller and its
contributors, used under the MIT and Apache-2.0 licences (LICENSE-MIT, LICENSE-APACHE, NOTICE). Third-party crates
and assets are listed in ATTRIBUTION.md and LICENSES.toml. Maestro PDF is not affiliated with or endorsed by
Storyteller or ArtCraft.
