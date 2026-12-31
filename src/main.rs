use std::{
    collections::BTreeMap,
    env,
    ffi::OsStr,
    fs,
    io::{self, BufRead, BufReader},
    path::{Path, PathBuf},
    process::{Command, ExitCode, Stdio},
    sync::mpsc,
    thread,
    time::{Duration, SystemTime, UNIX_EPOCH},
};

#[cfg(unix)]
use std::os::unix::fs::PermissionsExt;

#[cfg(test)]
mod more_tests;
mod web;

const IMAGE_EXTENSIONS: &[&str] = &["jpg", "jpeg", "png", "heic", "heif", "tif", "tiff"];
const DETAIL_LEVELS: &[&str] = &["preview", "reduced", "medium", "full", "raw", "custom"];
const CAPTURE_BRIDGE: &[u8] = include_bytes!(env!("RECON_CAPTURE_BRIDGE"));

#[derive(Debug)]
struct Arguments {
    input: PathBuf,
    output: PathBuf,
    details: Vec<String>,
    bounds: bool,
}

struct TemporaryDirectory(PathBuf);

impl Drop for TemporaryDirectory {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}

#[tokio::main]
async fn main() -> ExitCode {
    let args: Vec<String> = env::args().skip(1).collect();
    if args.first().is_some_and(|arg| arg == "serve") {
        return match parse_bind_address(&args[1..]) {
            Ok(Some(address)) => match web::serve(address).await {
                Ok(()) => ExitCode::SUCCESS,
                Err(message) => {
                    eprintln!("error: {message}");
                    ExitCode::FAILURE
                }
            },
            Ok(None) => {
                print!("{SERVE_USAGE}");
                ExitCode::SUCCESS
            }
            Err(message) => {
                eprintln!("error: {message}");
                ExitCode::FAILURE
            }
        };
    }
    run_cli(args)
}

fn parse_bind_address(args: &[String]) -> Result<Option<std::net::SocketAddr>, String> {
    let mut address = "127.0.0.1:8080"
        .parse()
        .expect("valid default socket address");
    let mut args = args.iter();
    while let Some(arg) = args.next() {
        match arg.as_str() {
            "--bind" => {
                let value = args.next().ok_or("--bind requires a socket address")?;
                address = value
                    .parse()
                    .map_err(|error| format!("invalid bind address '{value}': {error}"))?;
            }
            "--help" | "-h" => return Ok(None),
            _ => return Err(format!("unknown serve argument '{arg}'")),
        }
    }
    Ok(Some(address))
}

fn run_cli(args: Vec<String>) -> ExitCode {
    let result: Result<ExitCode, String> = (|| {
        let Some(arguments) = parse_arguments(args.into_iter())? else {
            print!("{USAGE}");
            return Ok(ExitCode::SUCCESS);
        };
        run_capture(
            &arguments.input,
            &arguments.output,
            &arguments.details,
            arguments.bounds,
            |line| println!("{line}"),
        )?;
        Ok(ExitCode::SUCCESS)
    })();

    match result {
        Ok(code) => code,
        Err(message) => {
            eprintln!("error: {message}");
            ExitCode::FAILURE
        }
    }
}

fn run_capture(
    input: &Path,
    output: &Path,
    details: &[String],
    bounds: bool,
    on_line: impl FnMut(String),
) -> Result<(), String> {
    run_capture_with_bridge(input, output, details, bounds, CAPTURE_BRIDGE, on_line)
}

fn run_capture_with_bridge(
    input: &Path,
    output: &Path,
    details: &[String],
    bounds: bool,
    bridge: &[u8],
    mut on_line: impl FnMut(String),
) -> Result<(), String> {
    if !input.exists() {
        return Err(format!("input does not exist: {}", input.display()));
    }
    if !input.is_dir() && !is_zip(input) {
        return Err("input must be a directory or a .zip archive".to_owned());
    }
    let temp =
        make_temp_dir().map_err(|error| format!("cannot create temporary directory: {error}"))?;
    let root = materialize(input, &temp.0)?;
    let (images_dir, image_count) = find_images_dir(&root)?;
    on_line(format!(
        "Input: {} ({image_count} images)",
        images_dir.display()
    ));

    fs::create_dir_all(output)
        .map_err(|error| format!("cannot create output directory: {error}"))?;

    let bridge_path = temp.0.join("recon-object-capture");
    fs::write(&bridge_path, bridge)
        .map_err(|error| format!("cannot prepare Object Capture bridge: {error}"))?;
    let mut permissions = fs::metadata(&bridge_path)
        .map_err(|error| format!("cannot inspect Object Capture bridge: {error}"))?
        .permissions();
    permissions.set_mode(0o700);
    fs::set_permissions(&bridge_path, permissions)
        .map_err(|error| format!("cannot enable Object Capture bridge: {error}"))?;

    let mut child = Command::new(bridge_path)
        .arg(&images_dir)
        .arg(output)
        .arg(details.join(","))
        .arg(if bounds { "true" } else { "false" })
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .map_err(|error| format!("cannot launch Object Capture bridge: {error}"))?;

    let stdout = child.stdout.take().expect("stdout is piped");
    let stderr = child.stderr.take().expect("stderr is piped");
    let (sender, receiver) = mpsc::channel();
    let stdout_reader = pipe_lines(stdout, false, sender.clone());
    let stderr_reader = pipe_lines(stderr, true, sender);

    let mut status = None;
    loop {
        match receiver.recv_timeout(Duration::from_millis(100)) {
            Ok(line) => on_line(line),
            Err(mpsc::RecvTimeoutError::Timeout) => {}
            Err(mpsc::RecvTimeoutError::Disconnected) => break,
        }
        if status.is_none() {
            status = child
                .try_wait()
                .map_err(|error| format!("cannot wait for Object Capture bridge: {error}"))?;
        }
    }
    let status = status
        .map(Ok)
        .unwrap_or_else(|| child.wait())
        .map_err(|error| format!("cannot wait for Object Capture bridge: {error}"))?;
    let _ = stdout_reader.join();
    let _ = stderr_reader.join();
    if !status.success() {
        return Err(format!(
            "Object Capture bridge exited with status {}",
            status.code().unwrap_or(1)
        ));
    }
    Ok(())
}

fn pipe_lines<R: io::Read + Send + 'static>(
    pipe: R,
    is_stderr: bool,
    sender: mpsc::Sender<String>,
) -> thread::JoinHandle<()> {
    thread::spawn(move || {
        for line in BufReader::new(pipe).lines() {
            match line {
                Ok(line) => {
                    let line = if is_stderr {
                        format!("stderr: {line}")
                    } else {
                        line
                    };
                    if sender.send(line).is_err() {
                        return;
                    }
                }
                Err(error) => {
                    let _ = sender.send(format!("output read error: {error}"));
                    return;
                }
            }
        }
    })
}

fn parse_arguments(args: impl Iterator<Item = String>) -> Result<Option<Arguments>, String> {
    let mut args = args.peekable();
    let mut input = None;
    let mut output = None;
    let mut details = vec!["reduced".to_owned()];
    let mut bounds = true;

    while let Some(arg) = args.next() {
        match arg.as_str() {
            "--help" | "-h" => return Ok(None),
            "--input" | "-i" => {
                let path = value(&mut args, &arg)?;
                if path.is_empty() {
                    return Err("input path cannot be empty".to_owned());
                }
                input = Some(PathBuf::from(path));
            }
            "--output" | "-o" => {
                let path = value(&mut args, &arg)?;
                if path.is_empty() {
                    return Err("output path cannot be empty".to_owned());
                }
                output = Some(PathBuf::from(path));
            }
            "--usdz" => {
                let raw = value(&mut args, &arg)?;
                let parsed = if raw.is_empty() {
                    Vec::new()
                } else {
                    raw.split(',').map(str::to_owned).collect()
                };
                for detail in &parsed {
                    if !DETAIL_LEVELS.contains(&detail.as_str()) {
                        return Err(format!("unknown USDZ detail '{detail}'"));
                    }
                }
                details = parsed;
            }
            "--bounds" => bounds = true,
            "--no-bounds" => bounds = false,
            _ => return Err(format!("unknown argument '{arg}' (try --help)")),
        }
    }

    let input = input.ok_or_else(|| "--input is required (try --help)".to_owned())?;
    if !input.exists() {
        return Err(format!("input does not exist: {}", input.display()));
    }
    if !input.is_dir() && !is_zip(&input) {
        return Err("input must be a directory or a .zip archive".to_owned());
    }

    let output = output.unwrap_or_else(|| default_output(&input));
    Ok(Some(Arguments {
        input,
        output,
        details,
        bounds,
    }))
}

fn value(args: &mut impl Iterator<Item = String>, flag: &str) -> Result<String, String> {
    args.next()
        .ok_or_else(|| format!("{flag} requires a value"))
}

fn is_zip(path: &Path) -> bool {
    path.extension()
        .and_then(OsStr::to_str)
        .is_some_and(|ext| ext.eq_ignore_ascii_case("zip"))
}

fn default_output(input: &Path) -> PathBuf {
    let stem = input
        .file_stem()
        .or_else(|| input.file_name())
        .unwrap_or_else(|| OsStr::new("reconstruction"));
    let mut output_name = stem.to_os_string();
    output_name.push(".recon");
    input
        .parent()
        .unwrap_or_else(|| Path::new("."))
        .join(output_name)
}

fn make_temp_dir() -> io::Result<TemporaryDirectory> {
    let timestamp = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_nanos();
    let path = env::temp_dir().join(format!("recon-{}-{timestamp}", std::process::id()));
    fs::create_dir(&path)?;
    Ok(TemporaryDirectory(path))
}

fn materialize(input: &Path, work_dir: &Path) -> Result<PathBuf, String> {
    if !is_zip(input) {
        return Ok(input.to_path_buf());
    }

    let destination = work_dir.join("images");
    fs::create_dir(&destination).map_err(|error| error.to_string())?;
    let status = Command::new("/usr/bin/ditto")
        .args(["-x", "-k", "--sequesterRsrc"])
        .arg(input)
        .arg(&destination)
        .status()
        .map_err(|error| format!("cannot start ditto: {error}"))?;
    if !status.success() {
        return Err(format!(
            "failed to extract ZIP archive: {}",
            input.display()
        ));
    }
    Ok(destination)
}

fn find_images_dir(root: &Path) -> Result<(PathBuf, usize), String> {
    let mut counts = BTreeMap::<PathBuf, usize>::new();
    count_images(root, &mut counts)?;
    counts
        .into_iter()
        .max_by_key(|(_, count)| *count)
        .ok_or_else(|| format!("no supported image files found under {}", root.display()))
}

fn count_images(root: &Path, counts: &mut BTreeMap<PathBuf, usize>) -> Result<(), String> {
    let entries =
        fs::read_dir(root).map_err(|error| format!("cannot read {}: {error}", root.display()))?;
    for entry in entries {
        let entry = entry.map_err(|error| error.to_string())?;
        if entry.file_name().to_string_lossy().starts_with('.') {
            continue;
        }
        let path = entry.path();
        let file_type = entry
            .file_type()
            .map_err(|error| format!("cannot inspect {}: {error}", path.display()))?;
        if file_type.is_dir() {
            count_images(&path, counts)?;
        } else if file_type.is_file()
            && path
                .extension()
                .and_then(OsStr::to_str)
                .is_some_and(|ext| IMAGE_EXTENSIONS.contains(&ext.to_ascii_lowercase().as_str()))
        {
            *counts
                .entry(path.parent().unwrap_or(root).to_path_buf())
                .or_default() += 1;
        }
    }
    Ok(())
}

const USAGE: &str = "\
recon — Apple Object Capture front-end

USAGE
  recon --input <images.zip|images-dir> [--output <dir>] [options]
  recon serve [--bind <ip:port>]

OPTIONS
  -i, --input <path>     ZIP archive or directory of images (required)
  -o, --output <dir>     Output directory (default: <input-name>.recon)
      --usdz <levels>    Comma-separated detail levels (default: reduced)
                         preview,reduced,medium,full,raw,custom
                         Pass an empty string to disable USDZ output
      --bounds           Write bounds.json (default)
      --no-bounds        Disable bounds output
  -h, --help             Show this help
";

const SERVE_USAGE: &str = "\
Usage: recon serve [--bind <ip:port>]

Default: 127.0.0.1:8080
";
