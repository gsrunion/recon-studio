use std::{
    collections::HashMap,
    net::SocketAddr,
    path::{Path, PathBuf},
    sync::{
        Arc, Mutex,
        atomic::{AtomicU64, Ordering},
    },
    time::{SystemTime, UNIX_EPOCH},
};

use axum::{
    Json, Router,
    body::Body,
    extract::{Path as RoutePath, State},
    http::{HeaderValue, Response, StatusCode, header},
    response::{Html, IntoResponse},
    routing::get,
};
use serde::{Deserialize, Serialize};
use tokio::net::TcpListener;
use tokio_util::io::ReaderStream;

use super::{DETAIL_LEVELS, default_output, run_capture};

static NEXT_JOB_ID: AtomicU64 = AtomicU64::new(1);

#[derive(Clone)]
struct AppState {
    jobs: Arc<Mutex<HashMap<String, Job>>>,
}

#[derive(Clone, Serialize)]
#[serde(rename_all = "snake_case")]
enum JobStatus {
    Queued,
    Running,
    Completed,
    Failed,
}

#[derive(Clone)]
struct Artifact {
    name: String,
    path: PathBuf,
}

#[derive(Clone)]
struct Job {
    id: String,
    sequence: u64,
    status: JobStatus,
    input: PathBuf,
    output: PathBuf,
    logs: Vec<String>,
    artifacts: Vec<Artifact>,
    error: Option<String>,
}

#[derive(Serialize)]
struct JobView {
    id: String,
    status: JobStatus,
    input: PathBuf,
    output: PathBuf,
    logs: Vec<String>,
    artifacts: Vec<ArtifactView>,
    error: Option<String>,
}

#[derive(Serialize)]
struct ArtifactView {
    name: String,
    url: String,
}

#[derive(Deserialize)]
struct CreateJob {
    input: String,
    output: Option<String>,
    #[serde(default = "default_details")]
    usdz: Vec<String>,
    #[serde(default = "default_true")]
    bounds: bool,
}

#[derive(Serialize)]
struct ErrorView {
    error: String,
}

#[derive(Debug)]
struct ApiError(StatusCode, String);

impl IntoResponse for ApiError {
    fn into_response(self) -> axum::response::Response {
        (self.0, Json(ErrorView { error: self.1 })).into_response()
    }
}

fn default_details() -> Vec<String> {
    vec!["reduced".to_owned()]
}

fn default_true() -> bool {
    true
}

pub async fn serve(address: SocketAddr) -> Result<(), String> {
    let listener = TcpListener::bind(address)
        .await
        .map_err(|error| format!("cannot bind web server to {address}: {error}"))?;
    let bound = listener
        .local_addr()
        .map_err(|error| format!("cannot read web server address: {error}"))?;
    println!("Recon Studio web UI: http://{bound}/");
    let state = AppState {
        jobs: Arc::new(Mutex::new(HashMap::new())),
    };
    axum::serve(listener, router(state))
        .await
        .map_err(|error| format!("web server failed: {error}"))
}

fn router(state: AppState) -> Router {
    Router::new()
        .route("/", get(index))
        .route("/api/health", get(health))
        .route("/api/jobs", get(list_jobs).post(create_job))
        .route("/api/jobs/{job_id}", get(get_job))
        .route(
            "/api/jobs/{job_id}/artifacts/{name}",
            get(download_artifact),
        )
        .with_state(state)
}

async fn index() -> Html<&'static str> {
    Html(include_str!("../web/index.html"))
}

async fn health() -> Json<serde_json::Value> {
    Json(serde_json::json!({ "status": "ok" }))
}

async fn list_jobs(State(state): State<AppState>) -> Json<Vec<JobView>> {
    let mut jobs: Vec<Job> = state
        .jobs
        .lock()
        .expect("job store mutex poisoned")
        .values()
        .cloned()
        .collect();
    jobs.sort_by_key(|job| std::cmp::Reverse(job.sequence));
    Json(jobs.iter().map(to_view).collect())
}

async fn create_job(
    State(state): State<AppState>,
    Json(request): Json<CreateJob>,
) -> Result<(StatusCode, Json<JobView>), ApiError> {
    let input_value = request.input.trim();
    if input_value.is_empty() {
        return Err(ApiError(
            StatusCode::BAD_REQUEST,
            "input path is required".to_owned(),
        ));
    }
    let input = PathBuf::from(input_value);
    if !input.exists() {
        return Err(ApiError(
            StatusCode::BAD_REQUEST,
            format!("input does not exist: {}", input.display()),
        ));
    }
    if !input.is_dir()
        && !input
            .extension()
            .and_then(|ext| ext.to_str())
            .is_some_and(|ext| ext.eq_ignore_ascii_case("zip"))
    {
        return Err(ApiError(
            StatusCode::BAD_REQUEST,
            "input must be a directory or a .zip archive".to_owned(),
        ));
    }
    if request
        .usdz
        .iter()
        .any(|detail| !DETAIL_LEVELS.contains(&detail.as_str()))
    {
        return Err(ApiError(
            StatusCode::BAD_REQUEST,
            "usdz entries must be preview, reduced, medium, full, raw, or custom".to_owned(),
        ));
    }
    if request.usdz.is_empty() && !request.bounds {
        return Err(ApiError(
            StatusCode::BAD_REQUEST,
            "enable at least one output request".to_owned(),
        ));
    }

    let output = request
        .output
        .filter(|value| !value.trim().is_empty())
        .map(PathBuf::from)
        .unwrap_or_else(|| default_output(&input));
    let sequence = NEXT_JOB_ID.fetch_add(1, Ordering::Relaxed);
    let timestamp = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_millis();
    let id = format!("{timestamp}-{sequence}");
    let job = Job {
        id: id.clone(),
        sequence,
        status: JobStatus::Queued,
        input: input.clone(),
        output: output.clone(),
        logs: vec!["Queued.".to_owned()],
        artifacts: Vec::new(),
        error: None,
    };
    {
        let mut jobs = state.jobs.lock().expect("job store mutex poisoned");
        if jobs
            .values()
            .any(|job| matches!(job.status, JobStatus::Queued | JobStatus::Running))
        {
            return Err(ApiError(
                StatusCode::CONFLICT,
                "another reconstruction is already active".to_owned(),
            ));
        }
        jobs.insert(id.clone(), job);
    }

    let worker_state = state.clone();
    let worker_id = id.clone();
    let details = request.usdz;
    let bounds = request.bounds;
    tokio::task::spawn_blocking(move || {
        update_job(&worker_state, &worker_id, |job| {
            job.status = JobStatus::Running;
            push_log(job, "Reconstruction started.".to_owned());
        });
        let output_root = output.clone();
        let result = run_capture(&input, &output, &details, bounds, |line| {
            record_line(&worker_state, &worker_id, &output_root, line);
        });
        update_job(&worker_state, &worker_id, |job| match result {
            Ok(()) => {
                job.status = JobStatus::Completed;
                push_log(job, "Reconstruction complete.".to_owned());
            }
            Err(error) => {
                job.status = JobStatus::Failed;
                job.error = Some(error.clone());
                push_log(job, format!("Failed: {error}"));
            }
        });
    });

    let view = get_job_view(&state, &id)?;
    Ok((StatusCode::ACCEPTED, Json(view)))
}

async fn get_job(
    State(state): State<AppState>,
    RoutePath(job_id): RoutePath<String>,
) -> Result<Json<JobView>, ApiError> {
    Ok(Json(get_job_view(&state, &job_id)?))
}

async fn download_artifact(
    State(state): State<AppState>,
    RoutePath((job_id, name)): RoutePath<(String, String)>,
) -> Result<Response<Body>, ApiError> {
    let (path, output) = {
        let jobs = state.jobs.lock().expect("job store mutex poisoned");
        let job = jobs
            .get(&job_id)
            .ok_or_else(|| ApiError(StatusCode::NOT_FOUND, "job not found".to_owned()))?;
        let artifact = job
            .artifacts
            .iter()
            .find(|artifact| artifact.name == name)
            .ok_or_else(|| ApiError(StatusCode::NOT_FOUND, "artifact not found".to_owned()))?;
        (artifact.path.clone(), job.output.clone())
    };

    let canonical_output = tokio::fs::canonicalize(&output).await.map_err(|_| {
        ApiError(
            StatusCode::NOT_FOUND,
            "output directory unavailable".to_owned(),
        )
    })?;
    let canonical_path = tokio::fs::canonicalize(&path)
        .await
        .map_err(|_| ApiError(StatusCode::NOT_FOUND, "artifact unavailable".to_owned()))?;
    if !canonical_path.starts_with(&canonical_output) || !canonical_path.is_file() {
        return Err(ApiError(
            StatusCode::NOT_FOUND,
            "artifact unavailable".to_owned(),
        ));
    }

    let file = tokio::fs::File::open(&canonical_path)
        .await
        .map_err(|_| ApiError(StatusCode::NOT_FOUND, "artifact unavailable".to_owned()))?;
    let body = Body::from_stream(ReaderStream::new(file));
    let content_type = match canonical_path.extension().and_then(|ext| ext.to_str()) {
        Some("json") => "application/json",
        _ => "application/octet-stream",
    };
    let mut response = Response::new(body);
    response
        .headers_mut()
        .insert(header::CONTENT_TYPE, HeaderValue::from_static(content_type));
    let disposition = HeaderValue::from_str(&format!("attachment; filename=\"{name}\""))
        .map_err(|error| ApiError(StatusCode::INTERNAL_SERVER_ERROR, error.to_string()))?;
    response
        .headers_mut()
        .insert(header::CONTENT_DISPOSITION, disposition);
    Ok(response)
}

fn get_job_view(state: &AppState, id: &str) -> Result<JobView, ApiError> {
    let jobs = state.jobs.lock().expect("job store mutex poisoned");
    jobs.get(id)
        .map(to_view)
        .ok_or_else(|| ApiError(StatusCode::NOT_FOUND, "job not found".to_owned()))
}

fn to_view(job: &Job) -> JobView {
    JobView {
        id: job.id.clone(),
        status: job.status.clone(),
        input: job.input.clone(),
        output: job.output.clone(),
        logs: job.logs.clone(),
        artifacts: job
            .artifacts
            .iter()
            .map(|artifact| ArtifactView {
                name: artifact.name.clone(),
                url: format!("/api/jobs/{}/artifacts/{}", job.id, artifact.name),
            })
            .collect(),
        error: job.error.clone(),
    }
}

fn record_line(state: &AppState, id: &str, output: &Path, line: String) {
    update_job(state, id, |job| {
        if let Some(path) = line.strip_prefix("Artifact: ") {
            let path = PathBuf::from(path);
            let accepted = path
                .canonicalize()
                .ok()
                .zip(output.canonicalize().ok())
                .filter(|(artifact, root)| artifact.starts_with(root) && artifact.is_file())
                .and_then(|(artifact, _)| {
                    let name = artifact
                        .file_name()
                        .and_then(|name| name.to_str())
                        .map(str::to_owned)?;
                    Some(Artifact {
                        name,
                        path: artifact,
                    })
                });
            if let Some(artifact) = accepted
                && !job.artifacts.iter().any(|item| item.name == artifact.name)
            {
                job.artifacts.push(artifact);
            }
        }
        push_log(job, line);
    });
}

fn update_job(state: &AppState, id: &str, update: impl FnOnce(&mut Job)) {
    if let Some(job) = state
        .jobs
        .lock()
        .expect("job store mutex poisoned")
        .get_mut(id)
    {
        update(job);
    }
}

fn push_log(job: &mut Job, message: String) {
    const MAX_LOG_LINES: usize = 2_000;
    job.logs.push(message);
    if job.logs.len() > MAX_LOG_LINES {
        let excess = job.logs.len() - MAX_LOG_LINES;
        job.logs.drain(..excess);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use axum::http::Request;
    use std::sync::atomic::{AtomicU64, Ordering};
    use tower::ServiceExt;

    static NEXT_TEST_DIR: AtomicU64 = AtomicU64::new(1);

    struct TestDirectory(PathBuf);

    impl TestDirectory {
        fn new() -> Self {
            let path = std::env::temp_dir().join(format!(
                "recon-api-test-{}-{}",
                std::process::id(),
                NEXT_TEST_DIR.fetch_add(1, Ordering::Relaxed)
            ));
            std::fs::create_dir_all(&path).unwrap();
            Self(path)
        }

        fn path(&self) -> &Path {
            &self.0
        }
    }

    impl Drop for TestDirectory {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.0);
        }
    }

    fn state_with_job(job: Job) -> AppState {
        AppState {
            jobs: Arc::new(Mutex::new(HashMap::from([(job.id.clone(), job)]))),
        }
    }

    fn job(id: &str, status: JobStatus, input: PathBuf, output: PathBuf) -> Job {
        Job {
            id: id.to_owned(),
            sequence: 1,
            status,
            input,
            output,
            logs: Vec::new(),
            artifacts: Vec::new(),
            error: None,
        }
    }

    fn post_job(body: &str) -> Request<Body> {
        Request::builder()
            .method("POST")
            .uri("/api/jobs")
            .header(header::CONTENT_TYPE, "application/json")
            .body(Body::from(body.to_owned()))
            .unwrap()
    }

    async fn response_json(response: axum::response::Response) -> serde_json::Value {
        let body = axum::body::to_bytes(response.into_body(), 1_000_000)
            .await
            .unwrap();
        serde_json::from_slice(&body).unwrap()
    }

    #[test]
    fn create_job_json_defaults_to_reduced_and_bounds() {
        let request: CreateJob = serde_json::from_str(r#"{"input":"/photos"}"#).unwrap();
        assert_eq!(request.usdz, ["reduced"]);
        assert!(request.bounds);
        assert!(request.output.is_none());
    }

    #[tokio::test]
    async fn health_and_frontend_routes_respond() {
        let app = router(state_with_job(job(
            "unused",
            JobStatus::Completed,
            PathBuf::new(),
            PathBuf::new(),
        )));
        let health = app
            .clone()
            .oneshot(Request::get("/api/health").body(Body::empty()).unwrap())
            .await
            .unwrap();
        assert_eq!(health.status(), StatusCode::OK);
        assert_eq!(response_json(health).await["status"], "ok");

        let page = app
            .oneshot(Request::get("/").body(Body::empty()).unwrap())
            .await
            .unwrap();
        assert_eq!(page.status(), StatusCode::OK);
        let bytes = axum::body::to_bytes(page.into_body(), 100_000)
            .await
            .unwrap();
        assert!(
            String::from_utf8(bytes.to_vec())
                .unwrap()
                .contains("Start reconstruction")
        );
    }

    #[tokio::test]
    async fn api_rejects_empty_missing_and_non_zip_file_inputs() {
        let root = TestDirectory::new();
        let not_zip = root.path().join("input.txt");
        std::fs::write(&not_zip, b"not a zip").unwrap();
        let app = router(state_with_job(job(
            "unused",
            JobStatus::Completed,
            PathBuf::new(),
            PathBuf::new(),
        )));
        for body in [
            r#"{"input":""}"#.to_owned(),
            r#"{"input":"/path/that/does/not/exist"}"#.to_owned(),
            serde_json::json!({"input": not_zip}).to_string(),
        ] {
            let response = app.clone().oneshot(post_job(&body)).await.unwrap();
            assert_eq!(response.status(), StatusCode::BAD_REQUEST);
            assert!(response_json(response).await["error"].is_string());
        }
    }

    #[tokio::test]
    async fn api_rejects_invalid_details_and_empty_request_sets() {
        let root = TestDirectory::new();
        let input = root.path().to_str().unwrap();
        let app = router(state_with_job(job(
            "unused",
            JobStatus::Completed,
            PathBuf::new(),
            PathBuf::new(),
        )));
        for body in [
            serde_json::json!({"input": input, "usdz": ["surprise"]}).to_string(),
            serde_json::json!({"input": input, "usdz": [], "bounds": false}).to_string(),
        ] {
            let response = app.clone().oneshot(post_job(&body)).await.unwrap();
            assert_eq!(response.status(), StatusCode::BAD_REQUEST);
        }
    }

    #[tokio::test]
    async fn api_accepts_a_job_then_reports_preflight_failure_and_job_history() {
        let root = TestDirectory::new();
        let input = root.path().join("empty-input");
        std::fs::create_dir(&input).unwrap();
        let expected_output = default_output(&input);
        let state = state_with_job(job(
            "existing",
            JobStatus::Completed,
            PathBuf::new(),
            PathBuf::new(),
        ));
        let app = router(state.clone());
        let request = serde_json::json!({"input": input}).to_string();
        let response = app.clone().oneshot(post_job(&request)).await.unwrap();
        assert_eq!(response.status(), StatusCode::ACCEPTED);
        let accepted = response_json(response).await;
        let id = accepted["id"].as_str().unwrap().to_owned();
        assert_eq!(
            accepted["output"].as_str().unwrap(),
            expected_output.to_string_lossy()
        );
        assert!(matches!(
            accepted["status"].as_str().unwrap(),
            "queued" | "running"
        ));

        let mut final_view = serde_json::Value::Null;
        for _ in 0..100 {
            let response = app
                .clone()
                .oneshot(
                    Request::get(format!("/api/jobs/{id}"))
                        .body(Body::empty())
                        .unwrap(),
                )
                .await
                .unwrap();
            final_view = response_json(response).await;
            if final_view["status"] == "failed" {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(10)).await;
        }
        assert_eq!(final_view["status"], "failed");
        assert!(
            final_view["error"]
                .as_str()
                .unwrap()
                .contains("no supported image files")
        );

        let response = app
            .oneshot(Request::get("/api/jobs").body(Body::empty()).unwrap())
            .await
            .unwrap();
        let jobs = response_json(response).await;
        assert!(
            jobs.as_array()
                .unwrap()
                .iter()
                .any(|entry| entry["id"] == id)
        );
    }

    #[tokio::test]
    async fn api_rejects_a_second_job_while_another_is_active() {
        let root = TestDirectory::new();
        let active = job("busy", JobStatus::Running, PathBuf::new(), PathBuf::new());
        let app = router(state_with_job(active));
        let request = serde_json::json!({
            "input": root.path(),
            "usdz": ["preview"],
            "bounds": false
        })
        .to_string();
        let response = app.oneshot(post_job(&request)).await.unwrap();
        assert_eq!(response.status(), StatusCode::CONFLICT);
    }

    #[tokio::test]
    async fn unknown_job_route_returns_not_found() {
        let app = router(state_with_job(job(
            "known",
            JobStatus::Completed,
            PathBuf::new(),
            PathBuf::new(),
        )));
        let response = app
            .oneshot(
                Request::get("/api/jobs/missing")
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(response.status(), StatusCode::NOT_FOUND);
    }

    #[tokio::test]
    async fn job_listing_is_newest_first() {
        let mut oldest = job(
            "oldest",
            JobStatus::Completed,
            PathBuf::new(),
            PathBuf::new(),
        );
        oldest.sequence = 1;
        let mut newest = job(
            "newest",
            JobStatus::Completed,
            PathBuf::new(),
            PathBuf::new(),
        );
        newest.sequence = 2;
        let state = AppState {
            jobs: Arc::new(Mutex::new(HashMap::from([
                ("oldest".to_owned(), oldest),
                ("newest".to_owned(), newest),
            ]))),
        };
        let Json(list) = list_jobs(State(state)).await;
        assert_eq!(list[0].id, "newest");
        assert_eq!(list[1].id, "oldest");
    }

    #[test]
    fn job_views_serialize_state_and_artifact_urls() {
        let mut job = job(
            "job-1",
            JobStatus::Running,
            PathBuf::from("/photos"),
            PathBuf::from("/out"),
        );
        job.artifacts.push(Artifact {
            name: "model-reduced.usdz".to_owned(),
            path: PathBuf::from("/out/model-reduced.usdz"),
        });
        let state = state_with_job(job);
        let value = serde_json::to_value(get_job_view(&state, "job-1").unwrap()).unwrap();
        assert_eq!(value["status"], "running");
        assert_eq!(
            value["artifacts"][0]["url"],
            "/api/jobs/job-1/artifacts/model-reduced.usdz"
        );
    }

    #[test]
    fn log_storage_keeps_only_the_most_recent_two_thousand_lines() {
        let mut job = job("job-1", JobStatus::Running, PathBuf::new(), PathBuf::new());
        for index in 0..2_005 {
            push_log(&mut job, format!("line-{index}"));
        }
        assert_eq!(job.logs.len(), 2_000);
        assert_eq!(job.logs.first().unwrap(), "line-5");
        assert_eq!(job.logs.last().unwrap(), "line-2004");
    }

    #[test]
    fn artifact_registration_rejects_outside_paths_and_deduplicates_names() {
        let root = TestDirectory::new();
        let output = root.path().join("output");
        std::fs::create_dir(&output).unwrap();
        let safe = output.join("model-reduced.usdz");
        let outside = root.path().join("outside.usdz");
        std::fs::write(&safe, b"inside").unwrap();
        std::fs::write(&outside, b"outside").unwrap();
        let state = state_with_job(job(
            "test",
            JobStatus::Running,
            PathBuf::new(),
            output.clone(),
        ));

        record_line(
            &state,
            "test",
            &output,
            format!("Artifact: {}", outside.display()),
        );
        assert!(get_job_view(&state, "test").unwrap().artifacts.is_empty());
        for _ in 0..2 {
            record_line(
                &state,
                "test",
                &output,
                format!("Artifact: {}", safe.display()),
            );
        }
        let artifacts = get_job_view(&state, "test").unwrap().artifacts;
        assert_eq!(artifacts.len(), 1);
        assert_eq!(artifacts[0].name, "model-reduced.usdz");
    }

    #[cfg(unix)]
    #[test]
    fn artifact_registration_rejects_symlinks_outside_output() {
        use std::os::unix::fs::symlink;

        let root = TestDirectory::new();
        let output = root.path().join("output");
        std::fs::create_dir(&output).unwrap();
        let outside = root.path().join("outside.usdz");
        let link = output.join("leak.usdz");
        std::fs::write(&outside, b"outside").unwrap();
        symlink(&outside, &link).unwrap();
        let state = state_with_job(job(
            "test",
            JobStatus::Running,
            PathBuf::new(),
            output.clone(),
        ));
        record_line(
            &state,
            "test",
            &output,
            format!("Artifact: {}", link.display()),
        );
        assert!(get_job_view(&state, "test").unwrap().artifacts.is_empty());
    }

    #[tokio::test]
    async fn artifact_download_streams_only_registered_output_files() {
        let root = TestDirectory::new();
        let output = root.path().join("output");
        std::fs::create_dir(&output).unwrap();
        let artifact_path = output.join("bounds.json");
        std::fs::write(&artifact_path, b"{\"center\":[0,0,0]}").unwrap();
        let mut job = job(
            "download",
            JobStatus::Completed,
            PathBuf::new(),
            output.clone(),
        );
        job.artifacts.push(Artifact {
            name: "bounds.json".to_owned(),
            path: artifact_path,
        });
        let state = state_with_job(job);
        let response = download_artifact(
            State(state.clone()),
            RoutePath(("download".to_owned(), "bounds.json".to_owned())),
        )
        .await
        .unwrap();
        assert_eq!(response.status(), StatusCode::OK);
        assert_eq!(response.headers()[header::CONTENT_TYPE], "application/json");
        assert_eq!(
            response.headers()[header::CONTENT_DISPOSITION],
            "attachment; filename=\"bounds.json\""
        );
        let contents = axum::body::to_bytes(response.into_body(), 100)
            .await
            .unwrap();
        assert_eq!(contents.as_ref(), b"{\"center\":[0,0,0]}");

        let error = download_artifact(
            State(state),
            RoutePath(("download".to_owned(), "missing.usdz".to_owned())),
        )
        .await
        .unwrap_err();
        assert_eq!(error.0, StatusCode::NOT_FOUND);
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn artifact_download_rechecks_symlink_targets() {
        use std::os::unix::fs::symlink;

        let root = TestDirectory::new();
        let output = root.path().join("output");
        std::fs::create_dir(&output).unwrap();
        let outside = root.path().join("outside.usdz");
        let artifact_path = output.join("model-reduced.usdz");
        std::fs::write(&artifact_path, b"initial artifact").unwrap();
        let mut job = job(
            "symlink",
            JobStatus::Completed,
            PathBuf::new(),
            output.clone(),
        );
        job.artifacts.push(Artifact {
            name: "model-reduced.usdz".to_owned(),
            path: artifact_path.clone(),
        });
        let state = state_with_job(job);

        std::fs::remove_file(&artifact_path).unwrap();
        std::fs::write(&outside, b"outside file").unwrap();
        symlink(&outside, &artifact_path).unwrap();
        let error = download_artifact(
            State(state),
            RoutePath(("symlink".to_owned(), "model-reduced.usdz".to_owned())),
        )
        .await
        .unwrap_err();
        assert_eq!(error.0, StatusCode::NOT_FOUND);
    }

    #[tokio::test]
    async fn malformed_json_is_not_accepted_as_a_job() {
        let app = router(state_with_job(job(
            "unused",
            JobStatus::Completed,
            PathBuf::new(),
            PathBuf::new(),
        )));
        let request = Request::builder()
            .method("POST")
            .uri("/api/jobs")
            .header(header::CONTENT_TYPE, "application/json")
            .body(Body::from("{"))
            .unwrap();
        let response = app.oneshot(request).await.unwrap();
        assert!(!response.status().is_success());
    }
}
