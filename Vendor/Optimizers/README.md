# Image optimizers

Unmodified upstream archives for the programs behind **Optimize Images**. `scripts/build-optimizers.sh` checks them against `SHA256SUMS` and builds them; nothing is downloaded during a build or at run time. The files in `config/` replace what each project's `configure` step would generate.

The set of programs and the way they are combined come from [ImageOptim](https://github.com/ImageOptim/ImageOptim). Each one is a separate executable that the app starts as its own process.

| Program | Version | Source | Licence |
|---|---|---|---|
| AdvPNG (AdvanceCOMP) | 2.6 | https://github.com/amadvance/advancecomp/releases/download/v2.6/advancecomp-2.6.tar.gz | GPL-3.0-or-later |
| Gifsicle | 1.100 | https://github.com/kohler/gifsicle/archive/refs/tags/v1.100.tar.gz | GPL-2.0-only |
| Guetzli (with Butteraugli) | 1.0.1 | https://github.com/google/guetzli/archive/refs/tags/v1.0.1.tar.gz | Apache-2.0 |
| JpegOptim | 1.5.7 | https://github.com/tjko/jpegoptim/archive/refs/tags/v1.5.7.tar.gz | GPL-3.0-or-later |
| jpegtran and libjpeg (MozJPEG) | 4.1.5 | https://github.com/mozilla/mozjpeg/archive/refs/tags/v4.1.5.tar.gz | IJG, BSD-3-Clause, zlib |
| OxiPNG | 10.2.1 | https://github.com/oxipng/oxipng/releases/tag/v10.2.1 (Apple silicon and Intel release binaries) | MIT |
| PNGCrush | 1.8.13 | https://pmt.sourceforge.io/pngcrush/ (the "nolib" source, as packaged by Ubuntu) | zlib-style |
| pngquant | 2.17.0 | https://github.com/kornelski/pngquant/archive/refs/tags/2.17.0.tar.gz | GPL-3.0-or-later |
| libimagequant | 2.17.0 | https://github.com/ImageOptim/libimagequant/archive/refs/tags/2.17.0.tar.gz | GPL-3.0-or-later |
| ZopfliPNG | commit `ba79a65` | https://github.com/ImageOptim/zopfli (ImageOptim's fork, which adds `--timelimit`) | Apache-2.0 |
| SVGO | 4.1.0 | https://registry.npmjs.org/svgo/-/svgo-4.1.0.tgz | MIT |
| libpng | 1.6.59 | https://github.com/pnggroup/libpng/archive/refs/tags/v1.6.59.tar.gz | libpng-2.0 |

OxiPNG is the only program included as a binary, because building it would require a Rust toolchain. SVGO is JavaScript: `NativeApp/Helpers/svgo.swift` runs it in the system's JavaScriptCore, so Node.js is not needed.

PNGOUT, which ImageOptim also uses, is proprietary and licensed only to ImageOptim. It is not included; the app uses it if you have installed `pngout` yourself.

To update a program, replace its archive, update `SHA256SUMS`, this table and the version in `scripts/build-optimizers.sh`, then run `./scripts/test.sh`.
