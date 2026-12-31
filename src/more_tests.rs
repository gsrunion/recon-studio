use super::*;
use std::sync::atomic::{AtomicU64, Ordering};

static NEXT_TEST_DIR: AtomicU64 = AtomicU64::new(1);

struct TestDirectory(PathBuf);

impl TestDirectory {
    fn new(label: &str) -> Self {
        let path = env::temp_dir().join(format!(
            "recon-test-{label}-{}-{}",
            std::process::id(),
            NEXT_TEST_DIR.fetch_add(1, Ordering::Relaxed)
        ));
        fs::create_dir_all(&path).unwrap();
        Self(path)
    }

    fn path(&self) -> &Path {
        &self.0
    }
}

impl Drop for TestDirectory {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}

fn parse(args: &[&str]) -> Result<Option<Arguments>, String> {
    parse_arguments(args.iter().map(|arg| (*arg).to_owned()))
}

fn image_file(path: &Path) {
    fs::create_dir_all(path.parent().unwrap()).unwrap();
    fs::write(path, b"image fixture").unwrap();
}

fn fixture_input(root: &Path) -> PathBuf {
    let input = root.join("photos");
    image_file(&input.join("images/frame.jpg"));
    input
}

fn fake_bridge(root: &Path, script: &str) -> Vec<u8> {
    let path = root.join("bridge.sh");
    fs::write(&path, script.as_bytes()).unwrap();
    fs::read(path).unwrap()
}

#[test]
fn cli_help_short_circuits_missing_or_invalid_arguments() {
    assert!(parse(&["--help"]).unwrap().is_none());
    assert!(
        parse(&["--input", "/does/not/exist", "--help"])
            .unwrap()
            .is_none()
    );
    assert!(parse(&["-h", "--bogus"]).unwrap().is_none());
}

#[test]
fn cli_requires_input() {
    assert_eq!(parse(&[]).unwrap_err(), "--input is required (try --help)");
}

#[test]
fn cli_input_flag_requires_a_value() {
    assert_eq!(parse(&["--input"]).unwrap_err(), "--input requires a value");
    assert_eq!(parse(&["-i"]).unwrap_err(), "-i requires a value");
}

#[test]
fn cli_rejects_empty_input_and_output_paths() {
    assert_eq!(
        parse(&["--input", ""]).unwrap_err(),
        "input path cannot be empty"
    );
    let root = TestDirectory::new("empty-output");
    let input = fixture_input(root.path());
    assert_eq!(
        parse(&["--input", input.to_str().unwrap(), "--output", ""]).unwrap_err(),
        "output path cannot be empty"
    );
}

#[test]
fn cli_output_flag_requires_a_value() {
    let root = TestDirectory::new("output-flag");
    let input = fixture_input(root.path());
    assert_eq!(
        parse(&["--input", input.to_str().unwrap(), "--output"]).unwrap_err(),
        "--output requires a value"
    );
}

#[test]
fn cli_usdz_flag_requires_a_value() {
    assert_eq!(
        parse(&["--input", "/photos", "--usdz"]).unwrap_err(),
        "--usdz requires a value"
    );
}

#[test]
fn cli_rejects_unknown_flags() {
    assert_eq!(
        parse(&["--bogus"]).unwrap_err(),
        "unknown argument '--bogus' (try --help)"
    );
}

#[test]
fn cli_rejects_unknown_detail_levels() {
    let root = TestDirectory::new("bad-detail");
    let input = fixture_input(root.path());
    for invalid in ["reduced,unexpected", "PREVIEW", "customized"] {
        let error = parse(&["--input", input.to_str().unwrap(), "--usdz", invalid]).unwrap_err();
        assert!(error.starts_with("unknown USDZ detail"));
    }
}

#[test]
fn cli_accepts_all_detail_levels() {
    let root = TestDirectory::new("all-details");
    let input = fixture_input(root.path());
    let levels = DETAIL_LEVELS.join(",");
    let args = parse(&["--input", input.to_str().unwrap(), "--usdz", &levels])
        .unwrap()
        .unwrap();
    assert_eq!(
        args.details,
        DETAIL_LEVELS
            .iter()
            .map(|detail| (*detail).to_owned())
            .collect::<Vec<_>>()
    );
}

#[test]
fn cli_defaults_to_reduced_and_bounds() {
    let root = TestDirectory::new("defaults");
    let input = fixture_input(root.path());
    let args = parse(&["--input", input.to_str().unwrap()])
        .unwrap()
        .unwrap();
    assert_eq!(args.input, input);
    assert_eq!(args.output, default_output(&input));
    assert_eq!(args.details, vec!["reduced"]);
    assert!(args.bounds);
}

#[test]
fn cli_accepts_short_flags_and_explicit_output() {
    let root = TestDirectory::new("short-flags");
    let input = fixture_input(root.path());
    let output = root.path().join("custom-output");
    let args = parse(&[
        "-i",
        input.to_str().unwrap(),
        "-o",
        output.to_str().unwrap(),
        "--usdz",
        "preview,medium",
        "--no-bounds",
    ])
    .unwrap()
    .unwrap();
    assert_eq!(args.input, input);
    assert_eq!(args.output, output);
    assert_eq!(args.details, vec!["preview", "medium"]);
    assert!(!args.bounds);
}

#[test]
fn cli_last_request_option_wins() {
    let root = TestDirectory::new("last-option");
    let input = fixture_input(root.path());
    let args = parse(&[
        "--input",
        input.to_str().unwrap(),
        "--usdz",
        "preview",
        "--usdz",
        "raw",
        "--no-bounds",
        "--bounds",
    ])
    .unwrap()
    .unwrap();
    assert_eq!(args.details, vec!["raw"]);
    assert!(args.bounds);
}

#[test]
fn empty_usdz_list_disables_model_requests() {
    let root = TestDirectory::new("empty-usdz");
    let input = fixture_input(root.path());
    let args = parse(&["--input", input.to_str().unwrap(), "--usdz", ""])
        .unwrap()
        .unwrap();
    assert!(args.details.is_empty());
    assert!(args.bounds);
}

#[test]
fn cli_rejects_missing_input_paths_and_non_zip_files() {
    let root = TestDirectory::new("invalid-input");
    let missing = root.path().join("missing");
    assert!(
        parse(&["--input", missing.to_str().unwrap()])
            .unwrap_err()
            .contains("input does not exist")
    );

    let file = root.path().join("photos.txt");
    fs::write(&file, b"not an image directory or zip").unwrap();
    assert_eq!(
        parse(&["--input", file.to_str().unwrap()]).unwrap_err(),
        "input must be a directory or a .zip archive"
    );
}

#[test]
fn cli_accepts_a_zip_extension_without_opening_it_during_parsing() {
    let root = TestDirectory::new("zip-arg");
    let zip = root.path().join("photos.ZIP");
    fs::write(&zip, b"archive").unwrap();
    let args = parse(&["--input", zip.to_str().unwrap()]).unwrap().unwrap();
    assert_eq!(args.input, zip);
}

#[test]
fn bind_address_defaults_to_loopback() {
    assert_eq!(
        parse_bind_address(&[]).unwrap(),
        Some("127.0.0.1:8080".parse().unwrap())
    );
}

#[test]
fn bind_address_accepts_ipv4_and_ipv6() {
    assert_eq!(
        parse_bind_address(&["--bind".to_owned(), "0.0.0.0:9090".to_owned()]).unwrap(),
        Some("0.0.0.0:9090".parse().unwrap())
    );
    assert_eq!(
        parse_bind_address(&["--bind".to_owned(), "[::1]:8081".to_owned()]).unwrap(),
        Some("[::1]:8081".parse().unwrap())
    );
}

#[test]
fn bind_address_rejects_missing_invalid_and_unknown_arguments() {
    assert_eq!(
        parse_bind_address(&["--bind".to_owned()]).unwrap_err(),
        "--bind requires a socket address"
    );
    assert!(
        parse_bind_address(&["--bind".to_owned(), "nope".to_owned()])
            .unwrap_err()
            .starts_with("invalid bind address")
    );
    assert_eq!(
        parse_bind_address(&["--port".to_owned()]).unwrap_err(),
        "unknown serve argument '--port'"
    );
}

#[test]
fn bind_address_help_short_circuits_invalid_arguments() {
    assert!(
        parse_bind_address(&["--help".to_owned()])
            .unwrap()
            .is_none()
    );
    assert!(
        parse_bind_address(&["-h".to_owned(), "--unknown".to_owned()])
            .unwrap()
            .is_none()
    );
}

#[test]
fn zip_extension_check_is_case_insensitive() {
    assert!(is_zip(Path::new("capture.zip")));
    assert!(is_zip(Path::new("capture.ZIP")));
    assert!(!is_zip(Path::new("capture.zipx")));
    assert!(!is_zip(Path::new("capture")));
}

#[test]
fn default_output_replaces_archive_extension() {
    assert_eq!(
        default_output(Path::new("/tmp/building.zip")),
        PathBuf::from("/tmp/building.recon")
    );
}

#[test]
fn default_output_uses_directory_name_and_supports_relative_paths() {
    assert_eq!(
        default_output(Path::new("/tmp/photos")),
        PathBuf::from("/tmp/photos.recon")
    );
    assert_eq!(
        default_output(Path::new("building.zip")),
        PathBuf::from("building.recon")
    );
}

#[test]
fn image_discovery_prefers_the_nested_directory_with_the_most_images() {
    let root = TestDirectory::new("discovery-largest");
    let images = root.path().join("nested/images");
    let extras = root.path().join("other");
    fs::create_dir_all(&extras).unwrap();
    for name in ["one.JPG", "two.heic", "three.PNG"] {
        image_file(&images.join(name));
    }
    fs::write(extras.join("not-image.txt"), []).unwrap();

    assert_eq!(find_images_dir(root.path()).unwrap(), (images, 3));
}

#[test]
fn image_discovery_counts_all_supported_extensions_case_insensitively() {
    let root = TestDirectory::new("discovery-extensions");
    for (index, extension) in IMAGE_EXTENSIONS.iter().enumerate() {
        image_file(
            &root
                .path()
                .join(format!("image-{index}.{}", extension.to_uppercase())),
        );
    }
    assert_eq!(
        find_images_dir(root.path()).unwrap(),
        (root.path().to_path_buf(), 7)
    );
}

#[test]
fn image_discovery_ignores_hidden_files_and_directories() {
    let root = TestDirectory::new("discovery-hidden");
    let visible = root.path().join("visible");
    image_file(&visible.join("capture.jpg"));
    image_file(&root.path().join(".hidden/hidden.jpg"));
    image_file(&root.path().join(".hidden.jpg"));

    assert_eq!(find_images_dir(root.path()).unwrap(), (visible, 1));
}

#[test]
fn image_discovery_reports_empty_and_unreadable_roots() {
    let root = TestDirectory::new("discovery-empty");
    assert!(
        find_images_dir(root.path())
            .unwrap_err()
            .contains("no supported image files")
    );
    assert!(
        find_images_dir(&root.path().join("missing"))
            .unwrap_err()
            .contains("cannot read")
    );
}

#[test]
fn materialize_returns_a_directory_without_copying_it() {
    let root = TestDirectory::new("materialize-dir");
    let input = fixture_input(root.path());
    let work = root.path().join("work");
    fs::create_dir(&work).unwrap();
    assert_eq!(materialize(&input, &work).unwrap(), input);
}

#[test]
fn materialize_extracts_nested_images_from_a_zip() {
    let root = TestDirectory::new("materialize-zip");
    let source = root.path().join("archive-root");
    image_file(&source.join("collection/images/capture.jpg"));
    let archive = root.path().join("photos.zip");
    let status = Command::new("/usr/bin/ditto")
        .args(["-c", "-k", "--sequesterRsrc"])
        .arg(&source)
        .arg(&archive)
        .status()
        .unwrap();
    assert!(status.success());

    let work = root.path().join("work");
    fs::create_dir(&work).unwrap();
    let extracted = materialize(&archive, &work).unwrap();
    assert_eq!(find_images_dir(&extracted).unwrap().1, 1);
}

#[test]
fn materialize_reports_corrupt_zip_archives() {
    let root = TestDirectory::new("materialize-corrupt");
    let archive = root.path().join("broken.zip");
    fs::write(&archive, b"not a zip file").unwrap();
    let work = root.path().join("work");
    fs::create_dir(&work).unwrap();
    assert!(
        materialize(&archive, &work)
            .unwrap_err()
            .contains("failed to extract ZIP archive")
    );
}

#[test]
fn temporary_directories_are_unique_and_removed_on_drop() {
    let first = make_temp_dir().unwrap();
    let second = make_temp_dir().unwrap();
    assert_ne!(first.0, second.0);
    let first_path = first.0.clone();
    let second_path = second.0.clone();
    drop(first);
    drop(second);
    assert!(!first_path.exists());
    assert!(!second_path.exists());
}

#[test]
fn pipe_lines_preserves_stdout_and_marks_stderr() {
    let (sender, receiver) = mpsc::channel();
    let stdout = pipe_lines(
        io::Cursor::new(b"first\nsecond\n".to_vec()),
        false,
        sender.clone(),
    );
    let stderr = pipe_lines(io::Cursor::new(b"warning\n".to_vec()), true, sender);
    stdout.join().unwrap();
    stderr.join().unwrap();
    let lines: Vec<String> = receiver.try_iter().collect();
    assert!(lines.contains(&"first".to_owned()));
    assert!(lines.contains(&"second".to_owned()));
    assert!(lines.contains(&"stderr: warning".to_owned()));
}

#[test]
fn run_capture_rejects_invalid_input_before_starting_the_bridge() {
    let root = TestDirectory::new("capture-invalid");
    let output = root.path().join("out");
    let error = run_capture_with_bridge(
        &root.path().join("missing"),
        &output,
        &[],
        true,
        b"invalid bridge",
        |_| {},
    )
    .unwrap_err();
    assert!(error.contains("input does not exist"));
    assert!(!output.exists());

    let input = root.path().join("plain.txt");
    fs::write(&input, b"not a folder").unwrap();
    let error =
        run_capture_with_bridge(&input, &output, &[], true, b"invalid bridge", |_| {}).unwrap_err();
    assert_eq!(error, "input must be a directory or a .zip archive");
}

#[test]
fn run_capture_fails_early_when_no_images_are_found() {
    let root = TestDirectory::new("capture-no-images");
    let input = root.path().join("empty");
    fs::create_dir(&input).unwrap();
    let output = root.path().join("out");
    let error = run_capture_with_bridge(
        &input,
        &output,
        &["preview".to_owned()],
        true,
        b"invalid bridge",
        |_| {},
    )
    .unwrap_err();
    assert!(error.contains("no supported image files"));
    assert!(!output.exists());
}

#[test]
fn run_capture_passes_options_and_streams_bridge_output() {
    let root = TestDirectory::new("capture-success");
    let input = fixture_input(root.path());
    let output = root.path().join("out");
    let bridge = fake_bridge(
        root.path(),
        "#!/bin/sh\nprintf 'input:%s\\noutput:%s\\ndetails:%s\\nbounds:%s\\n' \"$1\" \"$2\" \"$3\" \"$4\"\nprintf 'bridge-warning\\n' >&2\n",
    );
    let mut lines = Vec::new();

    run_capture_with_bridge(
        &input,
        &output,
        &["preview".to_owned(), "medium".to_owned()],
        true,
        &bridge,
        |line| lines.push(line),
    )
    .unwrap();

    assert!(lines.iter().any(|line| line.contains("1 images")));
    assert!(
        lines
            .iter()
            .any(|line| line == &format!("input:{}", input.join("images").display()))
    );
    assert!(
        lines
            .iter()
            .any(|line| line == &format!("output:{}", output.display()))
    );
    assert!(lines.iter().any(|line| line == "details:preview,medium"));
    assert!(lines.iter().any(|line| line == "bounds:true"));
    assert!(lines.iter().any(|line| line == "stderr: bridge-warning"));
    assert!(output.is_dir());
}

#[test]
fn run_capture_reports_bridge_nonzero_exit_status() {
    let root = TestDirectory::new("capture-failure");
    let input = fixture_input(root.path());
    let bridge = fake_bridge(root.path(), "#!/bin/sh\nprintf 'started\\n'\nexit 7\n");
    let error = run_capture_with_bridge(
        &input,
        &root.path().join("out"),
        &[],
        false,
        &bridge,
        |_| {},
    )
    .unwrap_err();
    assert!(error.contains("status 7"));
}
