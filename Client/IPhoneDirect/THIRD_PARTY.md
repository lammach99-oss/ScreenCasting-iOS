# IPhoneDirect third-party crates

Both iOS targets resolve to the same 128 third-party runtime crates. The table
uses the license expressions in Cargo metadata for the checked-in lockfile.
It excludes the library itself, build-only dependencies and procedural macros.
This inventory describes the dependency graph before linker dead-code removal.

**License review flags**

- `memchr` offers the Unlicense outside the requested list. MIT is an alternative.
- `adler2` offers 0BSD. MIT and Apache-2.0 are alternatives.
- `webpki-roots` 1.0.9 (CDLA-Permissive-2.0) comes from the idevice HTTP
  feature. The TSS client uses only the separately supplied Apple Root CA
  in `certs/AppleRootCA.cer`.
- `ring` requires both Apache-2.0 and ISC.
- Cargo metadata also includes `zlib-rs` 0.6.8 (Zlib) through feature unification.
  Neither target's normal dependency tree includes it.

## Modified dependency

`idevice` 0.1.68 comes from [jkcoxson/idevice](https://github.com/jkcoxson/idevice/commit/49e95846aede47a819177fcd51fcfbf92f1087a1)
at commit `49e95846aede47a819177fcd51fcfbf92f1087a1`. Run `bash prepare.sh`
to populate the ignored local path and apply `patches/idevice.patch`.
The patch removes sensitive diagnostics, verifies the peer during setup and
verification, wipes secret buffers, authenticates TLS Finished and fixes
buffered TLS writes. It also separates device personalization from signing
and limits TSS to a single authenticated HTTPS request to gs.apple.com,
with no redirects and a bounded response. Existing records without both peer
pins require fresh pair-setup with the modified library. IPhoneDirect never
initiates pairing.

## Reproduction

For each of `aarch64-apple-ios` and `x86_64-apple-ios`, substitute the target
triple for `$target`. Match the unique name and version pairs in the tree to
the metadata packages and read the `license` field. The legacy slash spelling
denotes a choice between licenses.

```sh
cargo metadata --offline --locked --format-version 1 --filter-platform "$target"
cargo tree --offline --locked --target "$target" -e normal,no-proc-macro -p iphone-direct --prefix none --format '{p}'
```

## Runtime dependencies

| Crate | Version | License expression |
| --- | --- | --- |
| `adler2` | 2.0.1 | 0BSD OR MIT OR Apache-2.0 |
| `aead` | 0.5.2 | MIT OR Apache-2.0 |
| `aes` | 0.8.4 | MIT OR Apache-2.0 |
| `async-stream` | 0.3.6 | MIT |
| `base64` | 0.21.7 | MIT OR Apache-2.0 |
| `base64` | 0.22.1 | MIT OR Apache-2.0 |
| `base64` | 0.23.1 | MIT OR Apache-2.0 |
| `base64ct` | 1.8.3 | Apache-2.0 OR MIT |
| `block-buffer` | 0.10.4 | MIT OR Apache-2.0 |
| `block-buffer` | 0.12.1 | MIT OR Apache-2.0 |
| `block-padding` | 0.3.3 | MIT OR Apache-2.0 |
| `bytes` | 1.12.1 | MIT |
| `cbc` | 0.1.2 | MIT OR Apache-2.0 |
| `cfg-if` | 1.0.5 | MIT OR Apache-2.0 |
| `chacha20` | 0.10.2 | MIT OR Apache-2.0 |
| `chacha20` | 0.9.1 | Apache-2.0 OR MIT |
| `chacha20poly1305` | 0.10.1 | Apache-2.0 OR MIT |
| `cipher` | 0.4.4 | MIT OR Apache-2.0 |
| `const-oid` | 0.9.6 | Apache-2.0 OR MIT |
| `cpufeatures` | 0.2.17 | MIT OR Apache-2.0 |
| `cpufeatures` | 0.3.1 | MIT OR Apache-2.0 |
| `crc32fast` | 1.5.2 | MIT OR Apache-2.0 |
| `crypto-common` | 0.1.7 | MIT OR Apache-2.0 |
| `crypto-common` | 0.2.2 | MIT OR Apache-2.0 |
| `curve25519-dalek` | 5.1.0 | BSD-3-Clause |
| `der` | 0.7.10 | Apache-2.0 OR MIT |
| `deranged` | 0.5.9 | MIT OR Apache-2.0 |
| `digest` | 0.10.7 | MIT OR Apache-2.0 |
| `digest` | 0.11.3 | MIT OR Apache-2.0 |
| `ed25519` | 3.0.0 | Apache-2.0 OR MIT |
| `ed25519-dalek` | 3.0.0 | BSD-3-Clause |
| `equivalent` | 1.0.3 | Apache-2.0 OR MIT |
| `flate2` | 1.1.10 | MIT OR Apache-2.0 |
| `futures` | 0.3.34 | MIT OR Apache-2.0 |
| `futures-channel` | 0.3.34 | MIT OR Apache-2.0 |
| `futures-core` | 0.3.34 | MIT OR Apache-2.0 |
| `futures-executor` | 0.3.34 | MIT OR Apache-2.0 |
| `futures-io` | 0.3.34 | MIT OR Apache-2.0 |
| `futures-sink` | 0.3.34 | MIT OR Apache-2.0 |
| `futures-task` | 0.3.34 | MIT OR Apache-2.0 |
| `futures-util` | 0.3.34 | MIT OR Apache-2.0 |
| `generic-array` | 0.14.7 | MIT |
| `getrandom` | 0.2.17 | MIT OR Apache-2.0 |
| `getrandom` | 0.3.4 | MIT OR Apache-2.0 |
| `getrandom` | 0.4.3 | MIT OR Apache-2.0 |
| `hashbrown` | 0.17.1 | MIT OR Apache-2.0 |
| `hkdf` | 0.12.4 | MIT OR Apache-2.0 |
| `hmac` | 0.12.1 | MIT OR Apache-2.0 |
| `hybrid-array` | 0.4.15 | MIT OR Apache-2.0 |
| `idevice` | 0.1.68 | MIT |
| `idevice-srp` | 0.6.0 | MIT OR Apache-2.0 |
| `indexmap` | 2.14.2 | Apache-2.0 OR MIT |
| `inout` | 0.1.4 | MIT OR Apache-2.0 |
| `itoa` | 1.0.18 | MIT OR Apache-2.0 |
| `jktcp` | 0.1.8 | MIT |
| `lazy_static` | 1.5.1 | MIT OR Apache-2.0 |
| `libc` | 0.2.191 | MIT OR Apache-2.0 |
| `libm` | 0.2.16 | MIT |
| `md-5` | 0.10.6 | MIT OR Apache-2.0 |
| `memchr` | 2.8.3 | Unlicense OR MIT |
| `miniz_oxide` | 0.9.1 | MIT OR Zlib OR Apache-2.0 |
| `mio` | 1.2.4 | MIT |
| `ns-keyed-archive` | 0.1.5 | MIT OR Apache-2.0 |
| `nskeyedarchiver_converter` | 0.1.3 | MIT OR Apache-2.0 |
| `num-bigint` | 0.4.8 | MIT OR Apache-2.0 |
| `num-bigint-dig` | 0.8.6 | MIT/Apache-2.0 |
| `num-conv` | 0.2.2 | MIT OR Apache-2.0 |
| `num-integer` | 0.1.47 | MIT OR Apache-2.0 |
| `num-iter` | 0.1.46 | MIT OR Apache-2.0 |
| `num-traits` | 0.2.19 | MIT OR Apache-2.0 |
| `once_cell` | 1.21.4 | MIT OR Apache-2.0 |
| `opaque-debug` | 0.3.1 | MIT OR Apache-2.0 |
| `pem-rfc7468` | 0.7.0 | Apache-2.0 OR MIT |
| `pin-project-lite` | 0.2.17 | Apache-2.0 OR MIT |
| `pkcs1` | 0.7.5 | Apache-2.0 OR MIT |
| `pkcs8` | 0.10.2 | Apache-2.0 OR MIT |
| `plist` | 1.10.1 | MIT |
| `plist-macro` | 0.1.6 | MIT |
| `poly1305` | 0.8.0 | Apache-2.0 OR MIT |
| `powerfmt` | 0.2.1 | MIT OR Apache-2.0 |
| `ppv-lite86` | 0.2.21 | MIT OR Apache-2.0 |
| `quick-xml` | 0.42.0 | MIT |
| `rand` | 0.10.3 | MIT OR Apache-2.0 |
| `rand` | 0.8.8 | MIT OR Apache-2.0 |
| `rand` | 0.9.5 | MIT OR Apache-2.0 |
| `rand_chacha` | 0.3.1 | MIT OR Apache-2.0 |
| `rand_chacha` | 0.9.0 | MIT OR Apache-2.0 |
| `rand_core` | 0.10.1 | MIT OR Apache-2.0 |
| `rand_core` | 0.6.4 | MIT OR Apache-2.0 |
| `rand_core` | 0.9.5 | MIT OR Apache-2.0 |
| `ring` | 0.17.14 | Apache-2.0 AND ISC |
| `rsa` | 0.9.10 | MIT OR Apache-2.0 |
| `rustls` | 0.23.46 | Apache-2.0 OR ISC OR MIT |
| `rustls-pki-types` | 1.15.1 | MIT OR Apache-2.0 |
| `rustls-webpki` | 0.103.15 | ISC |
| `serde` | 1.0.229 | MIT OR Apache-2.0 |
| `serde_core` | 1.0.229 | MIT OR Apache-2.0 |
| `serde_json` | 1.0.154 | MIT OR Apache-2.0 |
| `sha1` | 0.10.7 | MIT OR Apache-2.0 |
| `sha2` | 0.10.9 | MIT OR Apache-2.0 |
| `sha2` | 0.11.3 | MIT OR Apache-2.0 |
| `signature` | 2.2.0 | Apache-2.0 OR MIT |
| `signature` | 3.0.0 | Apache-2.0 OR MIT |
| `simd-adler32` | 0.3.10 | MIT |
| `siphasher` | 1.0.4 | MIT OR Apache-2.0 |
| `slab` | 0.4.12 | MIT |
| `smallvec` | 1.16.3 | MIT OR Apache-2.0 |
| `socket2` | 0.6.5 | MIT OR Apache-2.0 |
| `spin` | 0.9.9 | MIT |
| `spki` | 0.7.3 | Apache-2.0 OR MIT |
| `subtle` | 2.6.1 | BSD-3-Clause |
| `thiserror` | 2.0.21 | MIT OR Apache-2.0 |
| `time` | 0.3.55 | MIT OR Apache-2.0 |
| `time-core` | 0.1.9 | MIT OR Apache-2.0 |
| `tokio` | 1.54.0 | MIT |
| `tokio-rustls` | 0.26.6 | MIT OR Apache-2.0 |
| `tracing` | 0.1.44 | MIT |
| `tracing-core` | 0.1.36 | MIT |
| `typenum` | 1.20.1 | MIT OR Apache-2.0 |
| `universal-hash` | 0.5.1 | MIT OR Apache-2.0 |
| `untrusted` | 0.9.0 | ISC |
| `uuid` | 1.28.0 | Apache-2.0 OR MIT |
| `web-time` | 1.1.0 | MIT OR Apache-2.0 |
| `webpki-roots` | 1.0.9 | CDLA-Permissive-2.0 |
| `x25519-dalek` | 3.0.0 | BSD-3-Clause |
| `zerocopy` | 0.8.63 | BSD-2-Clause OR Apache-2.0 OR MIT |
| `zeroize` | 1.9.1 | Apache-2.0 OR MIT |
| `zmij` | 1.0.23 | MIT |
