# Recon Studio

Recon Studio's default implementation is Rust-first. Rust owns the CLI, web
UI/API, input discovery, job orchestration, and artifact serving. A small Swift
RealityKit adapter invokes `PhotogrammetrySession`, Apple's Object Capture API.

## Requirements

- macOS 15 or newer
- Rust toolchain and Xcode or Command Line Tools (`swiftc`)
- Apple Silicon or a supported ray-tracing GPU for reconstruction

## Build and run the Rust implementation

```sh
cargo build --release
target/release/recon --input building.zip --output building.recon \
  --usdz reduced,medium --bounds
```

ZIPs are extracted to a temporary directory, nested image folders are
discovered automatically, and outputs are written to the selected folder.

Start the Rust web UI/API:

```sh
target/release/recon serve
```

Open <http://127.0.0.1:8080/> and enter an image-folder or ZIP path on the
machine running Recon. The page starts reconstructions, polls live status and
logs, and provides artifact downloads. Only one reconstruction runs at a time.

Rust API:

- `GET /api/health`
- `GET /api/jobs`
- `POST /api/jobs` with `{"input":"/path/to/photos.zip","output":"/path/to/out","usdz":["reduced"],"bounds":true}`
- `GET /api/jobs/{id}`
- `GET /api/jobs/{id}/artifacts/{name}`

The server binds to loopback by default. It has no authentication and can read
local paths, so do not expose it to an untrusted network.

Cargo compiles `platform/macos/ObjectCaptureBridge.swift` with `swiftc` and
embeds the helper executable in the Rust binary. Rust extracts it into a
temporary work directory at runtime. The Rust slice currently supports USDZ
detail requests and bounds; JSON options, transforms, OBJ, point cloud, and
poses are not implemented yet.

## Existing Swift targets

The native Swift UI and daemon remain available and are built and smoke-tested
in CI. The Swift daemon has a broader options API, event polling, cancellation,
configurable concurrency, and output-file management; those capabilities have
not all been ported to Rust yet.

```sh
swift build -c release --product recon
swift build -c release --product ReconStudio
```

## Checks

```sh
cargo fmt --check
cargo clippy --all-targets -- -D warnings
cargo test
cargo build --release
```

The Rust tests cover CLI parsing, image discovery, ZIP extraction,
temporary-directory lifecycle, bridge process arguments/output, API validation
and job lifecycle, and artifact download path boundaries. Tests use a fake
bridge and do not require GPU reconstruction.
