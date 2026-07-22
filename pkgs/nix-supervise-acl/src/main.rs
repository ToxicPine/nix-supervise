use exacl::{AclEntry, Perm, getfacl, setfacl};
use serde::Deserialize;
use std::collections::{BTreeMap, BTreeSet};
use std::env;
use std::ffi::CString;
use std::fs;
use std::io;
use std::os::unix::fs::MetadataExt;
#[cfg(any(test, target_os = "macos"))]
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::process::ExitCode;
use std::thread;
use std::time::{Duration, Instant};

const SUPERVISOR_PATH_TIMEOUT: Duration = Duration::from_secs(5);
const SUPERVISOR_PATH_POLL_INTERVAL: Duration = Duration::from_millis(25);

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
struct Manifest {
    schema_version: u32,
    services: BTreeMap<String, ServiceManifest>,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
struct ServiceManifest {
    #[serde(default = "default_service_type", rename = "type")]
    service_type: String,
    #[serde(default)]
    observable_by: ObserverPolicy,
}

fn default_service_type() -> String {
    "longrun".into()
}

#[derive(Debug, Default, Deserialize)]
struct ObserverPolicy {
    #[serde(default)]
    users: Vec<String>,
    #[serde(default)]
    groups: Vec<String>,
}

#[derive(Clone, Debug, Eq, Ord, PartialEq, PartialOrd)]
enum Principal {
    User(String),
    Group(String),
}

type Observers = BTreeSet<Principal>;
type ObserversByService = BTreeMap<String, Observers>;

impl Principal {
    fn name(&self) -> &str {
        match self {
            Self::User(name) | Self::Group(name) => name,
        }
    }

    fn exists_in_account_database(&self) -> bool {
        let Ok(name) = CString::new(self.name()) else {
            return false;
        };

        // Account database functions are process-global, but this program is
        // intentionally single-threaded and resolves all names before writes.
        unsafe {
            match self {
                Self::User(_) => !libc::getpwnam(name.as_ptr()).is_null(),
                Self::Group(_) => !libc::getgrnam(name.as_ptr()).is_null(),
            }
        }
    }
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
enum DirectoryPolicy {
    TraverseOnly,
    EventListener,
}

#[derive(Debug)]
enum ReconcileError {
    Configuration(String),
    Environment(String),
    Write(Vec<String>),
}

impl ReconcileError {
    fn exit_code(&self) -> u8 {
        match self {
            Self::Configuration(_) => 2,
            Self::Environment(_) => 3,
            Self::Write(_) => 1,
        }
    }

    fn report(&self) {
        match self {
            Self::Configuration(message) => {
                eprintln!("nix-supervise-acl: configuration: {message}")
            }
            Self::Environment(message) => eprintln!("nix-supervise-acl: environment: {message}"),
            Self::Write(messages) => {
                for message in messages {
                    eprintln!("nix-supervise-acl: write: {message}");
                }
            }
        }
    }
}

#[derive(Debug)]
struct LiveService {
    name: String,
    service_directory: PathBuf,
    supervise_directory: Option<PathBuf>,
    event_directory: Option<PathBuf>,
    observers: Observers,
}

fn main() -> ExitCode {
    match run() {
        Ok(()) => ExitCode::SUCCESS,
        Err(error) => {
            error.report();
            ExitCode::from(error.exit_code())
        }
    }
}

fn run() -> Result<(), ReconcileError> {
    let (runtime_directory, manifest_path) = parse_arguments()?;
    let manifest = read_manifest(&manifest_path)?;
    let observers_by_service = validate_manifest(&manifest)?;
    reconcile(&runtime_directory, &observers_by_service)
}

fn parse_arguments() -> Result<(PathBuf, PathBuf), ReconcileError> {
    let mut arguments = env::args_os();
    let program = arguments
        .next()
        .unwrap_or_else(|| "nix-supervise-acl".into());
    match (arguments.next(), arguments.next(), arguments.next()) {
        (Some(runtime_directory), Some(manifest_path), None) => Ok((
            PathBuf::from(runtime_directory),
            PathBuf::from(manifest_path),
        )),
        _ => Err(ReconcileError::Configuration(format!(
            "usage: {} TREE_RUNTIME_DIRECTORY MANIFEST",
            Path::new(&program).display()
        ))),
    }
}

fn read_manifest(path: &Path) -> Result<Manifest, ReconcileError> {
    let contents = fs::read(path).map_err(|error| {
        ReconcileError::Configuration(format!("cannot read {}: {error}", path.display()))
    })?;
    let manifest: Manifest = serde_json::from_slice(&contents).map_err(|error| {
        ReconcileError::Configuration(format!("cannot parse {}: {error}", path.display()))
    })?;
    if manifest.schema_version != 4 {
        return Err(ReconcileError::Configuration(format!(
            "unsupported manifest schema {}, expected 4",
            manifest.schema_version
        )));
    }
    Ok(manifest)
}

fn validate_manifest(manifest: &Manifest) -> Result<ObserversByService, ReconcileError> {
    let mut observers_by_service = BTreeMap::new();
    let mut declared_principals = BTreeSet::new();

    for (service_name, service) in &manifest.services {
        if !valid_service_name(service_name) {
            return Err(ReconcileError::Configuration(format!(
                "invalid service name {service_name:?}"
            )));
        }

        match service.service_type.as_str() {
            "longrun" => {}
            // Oneshots have no supervisor and therefore no live service
            // directory: they cannot declare observers and must not be
            // required to exist in the live database.
            "oneshot" => {
                if !service.observable_by.users.is_empty()
                    || !service.observable_by.groups.is_empty()
                {
                    return Err(ReconcileError::Configuration(format!(
                        "oneshot service {service_name:?} cannot declare observers"
                    )));
                }
                continue;
            }
            unsupported_type => {
                return Err(ReconcileError::Configuration(format!(
                    "unsupported service type {:?} for {service_name:?}",
                    unsupported_type
                )));
            }
        }

        let mut service_observers = BTreeSet::new();
        for user in &service.observable_by.users {
            validate_account_name("user", user)?;
            let principal = Principal::User(user.clone());
            declared_principals.insert(principal.clone());
            service_observers.insert(principal);
        }
        for group in &service.observable_by.groups {
            validate_account_name("group", group)?;
            let principal = Principal::Group(group.clone());
            declared_principals.insert(principal.clone());
            service_observers.insert(principal);
        }
        observers_by_service.insert(service_name.clone(), service_observers);
    }

    let unknown_principals: Vec<String> = declared_principals
        .iter()
        .filter(|principal| !principal.exists_in_account_database())
        .map(|principal| format!("{principal:?}"))
        .collect();
    if !unknown_principals.is_empty() {
        return Err(ReconcileError::Configuration(format!(
            "unknown account principals: {}",
            unknown_principals.join(", ")
        )));
    }

    Ok(observers_by_service)
}

fn validate_account_name(kind: &str, name: &str) -> Result<(), ReconcileError> {
    let name_without_machine_suffix = name.strip_suffix('$').unwrap_or(name);
    let mut characters = name_without_machine_suffix.chars();
    let first_is_valid = characters
        .next()
        .is_some_and(|character| character.is_ascii_alphabetic() || character == '_');
    let remainder_is_valid = characters
        .all(|character| character.is_ascii_alphanumeric() || character == '_' || character == '-');
    if first_is_valid && remainder_is_valid && !name_without_machine_suffix.contains('$') {
        Ok(())
    } else {
        Err(ReconcileError::Configuration(format!(
            "invalid {kind} name {name:?}"
        )))
    }
}

fn valid_service_name(name: &str) -> bool {
    !name.is_empty()
        && name.len() <= 200
        && name.chars().all(|character| {
            character.is_ascii_alphanumeric() || character == '_' || character == '-'
        })
}

fn reconcile(
    runtime_directory: &Path,
    observers_by_service: &ObserversByService,
) -> Result<(), ReconcileError> {
    let mut policy_writer = FilesystemPolicyWriter;
    reconcile_with_policy_writer(runtime_directory, observers_by_service, &mut policy_writer)
}

fn reconcile_with_policy_writer(
    runtime_directory: &Path,
    observers_by_service: &ObserversByService,
    policy_writer: &mut impl DirectoryPolicyWriter,
) -> Result<(), ReconcileError> {
    let runtime_directory = runtime_directory.canonicalize().map_err(|error| {
        ReconcileError::Environment(format!(
            "cannot resolve runtime directory {}: {error}",
            runtime_directory.display()
        ))
    })?;
    verify_runtime_directory_owner(&runtime_directory)?;

    let live_directory = runtime_directory
        .join("live")
        .canonicalize()
        .map_err(|error| {
            ReconcileError::Environment(format!("cannot resolve live state: {error}"))
        })?;
    ensure_path_is_beneath(&runtime_directory, &live_directory, "live state")?;

    let service_directory_root =
        live_directory
            .join("servicedirs")
            .canonicalize()
            .map_err(|error| {
                ReconcileError::Environment(format!(
                    "cannot resolve live service directory: {error}"
                ))
            })?;
    ensure_path_is_beneath(
        &live_directory,
        &service_directory_root,
        "live service directory",
    )?;
    if !service_directory_root.is_dir() {
        return Err(ReconcileError::Environment(format!(
            "missing live service directory {}",
            service_directory_root.display()
        )));
    }

    for (service_name, observers) in observers_by_service {
        if !observers.is_empty() {
            wait_for_supervisor_paths(&service_directory_root.join(service_name))?;
        }
    }

    let live_services = collect_live_services(&service_directory_root, observers_by_service)?;
    let shared_ancestor_observers: Observers = observers_by_service
        .values()
        .flat_map(|observers| observers.iter().cloned())
        .collect();

    let mut write_errors = Vec::new();
    // Leaves are made private before shared ancestors gain new traversal
    // entries. This prevents a new observer from seeing unrelated default-mode
    // service directories during a partially completed first reconcile.
    for service in &live_services {
        apply_service_policy(service, policy_writer, &mut write_errors);
    }

    if !write_errors.is_empty() {
        return Err(ReconcileError::Write(write_errors));
    }

    for path in [&runtime_directory, &live_directory, &service_directory_root] {
        apply_directory_policy(
            path,
            DirectoryPolicy::TraverseOnly,
            &shared_ancestor_observers,
            policy_writer,
            &mut write_errors,
        );
    }

    if write_errors.is_empty() {
        Ok(())
    } else {
        Err(ReconcileError::Write(write_errors))
    }
}

fn verify_runtime_directory_owner(runtime_directory: &Path) -> Result<(), ReconcileError> {
    let metadata = fs::metadata(runtime_directory).map_err(|error| {
        ReconcileError::Environment(format!(
            "cannot inspect {}: {error}",
            runtime_directory.display()
        ))
    })?;
    let effective_user_id = unsafe { libc::geteuid() };
    if metadata.uid() != effective_user_id {
        return Err(ReconcileError::Environment(format!(
            "runtime directory {} is owned by uid {}, current uid is {}",
            runtime_directory.display(),
            metadata.uid(),
            effective_user_id
        )));
    }
    Ok(())
}

fn ensure_path_is_beneath(
    root: &Path,
    path: &Path,
    description: &str,
) -> Result<(), ReconcileError> {
    if path.starts_with(root) {
        Ok(())
    } else {
        Err(ReconcileError::Environment(format!(
            "{description} {} escapes expected root {}",
            path.display(),
            root.display()
        )))
    }
}

fn wait_for_supervisor_paths(service_directory: &Path) -> Result<(), ReconcileError> {
    let required_paths = [
        service_directory.join("supervise"),
        service_directory.join("supervise/control"),
        service_directory.join("supervise/status"),
        service_directory.join("event"),
    ];
    let deadline = Instant::now() + SUPERVISOR_PATH_TIMEOUT;
    while !required_paths.iter().all(|path| path.exists()) {
        if Instant::now() >= deadline {
            return Err(ReconcileError::Environment(format!(
                "supervisor paths did not appear for {} within {} ms",
                service_directory.display(),
                SUPERVISOR_PATH_TIMEOUT.as_millis()
            )));
        }
        thread::sleep(SUPERVISOR_PATH_POLL_INTERVAL);
    }
    Ok(())
}

fn collect_live_services(
    service_directory_root: &Path,
    observers_by_service: &ObserversByService,
) -> Result<Vec<LiveService>, ReconcileError> {
    let mut directory_entries: Vec<_> = fs::read_dir(service_directory_root)
        .map_err(|error| {
            ReconcileError::Environment(format!(
                "cannot enumerate {}: {error}",
                service_directory_root.display()
            ))
        })?
        .collect::<Result<_, _>>()
        .map_err(|error| {
            ReconcileError::Environment(format!("cannot read service entry: {error}"))
        })?;
    directory_entries.sort_by_key(|entry| entry.file_name());

    let mut live_services = Vec::new();
    for entry in directory_entries {
        let path = entry.path();
        let file_type = entry.file_type().map_err(|error| {
            ReconcileError::Environment(format!(
                "cannot inspect service entry {}: {error}",
                path.display()
            ))
        })?;
        if file_type.is_symlink() {
            return Err(ReconcileError::Environment(format!(
                "service entry {} must not be a symbolic link",
                path.display()
            )));
        }
        if !file_type.is_dir() {
            continue;
        }
        let name = entry
            .file_name()
            .into_string()
            .map_err(|_| ReconcileError::Environment("non-UTF-8 service directory name".into()))?;
        if !valid_service_name(&name) {
            return Err(ReconcileError::Environment(format!(
                "unexpected service directory name {name:?}"
            )));
        }
        let observers = observers_by_service.get(&name).cloned().unwrap_or_default();
        let supervise_directory = validate_optional_subdirectory(&path, "supervise")?;
        let event_directory = validate_optional_subdirectory(&path, "event")?;
        live_services.push(LiveService {
            name,
            service_directory: path,
            supervise_directory,
            event_directory,
            observers,
        });
    }

    for service_name in observers_by_service.keys() {
        if !live_services
            .iter()
            .any(|service| service.name == *service_name)
        {
            return Err(ReconcileError::Environment(format!(
                "manifest service {service_name:?} is missing from live database"
            )));
        }
    }

    Ok(live_services)
}

fn validate_optional_subdirectory(
    parent: &Path,
    child_name: &str,
) -> Result<Option<PathBuf>, ReconcileError> {
    let path = parent.join(child_name);
    match fs::symlink_metadata(&path) {
        Ok(metadata) if metadata.is_dir() => Ok(Some(path)),
        Ok(_) => Err(ReconcileError::Environment(format!(
            "service path {} is not a directory",
            path.display()
        ))),
        Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(None),
        Err(error) => Err(ReconcileError::Environment(format!(
            "cannot inspect service path {}: {error}",
            path.display()
        ))),
    }
}

fn apply_service_policy(
    service: &LiveService,
    policy_writer: &mut impl DirectoryPolicyWriter,
    errors: &mut Vec<String>,
) {
    apply_directory_policy(
        &service.service_directory,
        DirectoryPolicy::TraverseOnly,
        &service.observers,
        policy_writer,
        errors,
    );

    if let Some(supervise_directory) = &service.supervise_directory {
        if let Err(error) = validate_supervisor_files(supervise_directory) {
            errors.push(format!("{}: {error}", supervise_directory.display()));
        } else {
            apply_directory_policy(
                supervise_directory,
                DirectoryPolicy::TraverseOnly,
                &service.observers,
                policy_writer,
                errors,
            );
        }
    }

    if let Some(event_directory) = &service.event_directory {
        if let Err(error) = validate_event_directory_mode(event_directory) {
            errors.push(format!("{}: {error}", event_directory.display()));
        } else {
            apply_directory_policy(
                event_directory,
                DirectoryPolicy::EventListener,
                &service.observers,
                policy_writer,
                errors,
            );
        }
    }
}

fn validate_supervisor_files(supervise_directory: &Path) -> io::Result<()> {
    let control_mode = read_non_symlink_metadata(&supervise_directory.join("control"))?.mode();
    if control_mode & 0o077 != 0 {
        return Err(io::Error::other("control is accessible by group or other"));
    }
    let status_mode = read_non_symlink_metadata(&supervise_directory.join("status"))?.mode();
    if status_mode & 0o404 != 0o404 {
        return Err(io::Error::other(
            "status is not readable by both owner and authorized traversal users",
        ));
    }
    Ok(())
}

fn read_non_symlink_metadata(path: &Path) -> io::Result<fs::Metadata> {
    let metadata = fs::symlink_metadata(path)?;
    if metadata.file_type().is_symlink() {
        Err(io::Error::other(format!(
            "{} is a symbolic link",
            path.display()
        )))
    } else {
        Ok(metadata)
    }
}

fn validate_event_directory_mode(event_directory: &Path) -> io::Result<()> {
    let mode = fs::metadata(event_directory)?.mode();
    if mode & 0o3000 != 0o3000 {
        return Err(io::Error::other(
            "event directory lacks sticky or setgid bit",
        ));
    }
    Ok(())
}

fn apply_directory_policy(
    path: &Path,
    policy: DirectoryPolicy,
    observers: &Observers,
    policy_writer: &mut impl DirectoryPolicyWriter,
    errors: &mut Vec<String>,
) {
    if let Err(error) = policy_writer.apply_policy(path, policy, observers) {
        errors.push(format!("{}: {error}", path.display()));
    }
}

trait DirectoryPolicyWriter {
    fn apply_policy(
        &mut self,
        path: &Path,
        policy: DirectoryPolicy,
        observers: &Observers,
    ) -> io::Result<()>;
}

struct FilesystemPolicyWriter;

impl DirectoryPolicyWriter for FilesystemPolicyWriter {
    fn apply_policy(
        &mut self,
        path: &Path,
        policy: DirectoryPolicy,
        observers: &Observers,
    ) -> io::Result<()> {
        set_directory_policy(path, policy, observers)
    }
}

fn observer_permissions(policy: DirectoryPolicy) -> Perm {
    match policy {
        DirectoryPolicy::TraverseOnly => Perm::EXECUTE,
        DirectoryPolicy::EventListener => Perm::WRITE | Perm::EXECUTE,
    }
}

#[cfg(target_os = "linux")]
fn desired_acl(policy: DirectoryPolicy, observers: &Observers) -> Vec<AclEntry> {
    let observer_permissions = observer_permissions(policy);

    let mut entries = vec![
        AclEntry::allow_user("", Perm::READ | Perm::WRITE | Perm::EXECUTE, None),
        AclEntry::allow_group("", Perm::empty(), None),
        AclEntry::allow_other(Perm::empty(), None),
    ];
    if !observers.is_empty() {
        entries.push(AclEntry::allow_mask(observer_permissions, None));
    }
    for principal in observers {
        entries.push(match principal {
            Principal::User(name) => AclEntry::allow_user(name, observer_permissions, None),
            Principal::Group(name) => AclEntry::allow_group(name, observer_permissions, None),
        });
    }
    entries.sort();
    entries
}

#[cfg(target_os = "macos")]
fn desired_acl(policy: DirectoryPolicy, observers: &Observers) -> Vec<AclEntry> {
    // WRITE is ADD_FILE on directories. Do not grant DELETE_CHILD: on macOS
    // that ACE bypasses sticky-directory ownership checks. FIFO removal
    // instead comes from the sticky POSIX other-wx mode, behind the
    // observer-only traversal ACE on the parent service directory.
    let observer_permissions = observer_permissions(policy);
    let mut entries: Vec<_> = observers
        .iter()
        .map(|principal| match principal {
            Principal::User(name) => AclEntry::allow_user(name, observer_permissions, None),
            Principal::Group(name) => AclEntry::allow_group(name, observer_permissions, None),
        })
        .collect();
    entries.sort();
    entries
}

#[cfg(target_os = "linux")]
fn set_directory_policy(
    path: &Path,
    policy: DirectoryPolicy,
    observers: &Observers,
) -> io::Result<()> {
    let desired = desired_acl(policy, observers);
    let mut current = getfacl(path, None)?;
    current.sort();
    if current != desired {
        setfacl(&[path], &desired, None)?;
    }
    Ok(())
}

#[cfg(target_os = "macos")]
fn set_directory_policy(
    path: &Path,
    policy: DirectoryPolicy,
    observers: &Observers,
) -> io::Result<()> {
    let desired_mode = match policy {
        DirectoryPolicy::TraverseOnly => 0o700,
        DirectoryPolicy::EventListener => 0o3703,
    };
    let current_mode = fs::metadata(path)?.permissions().mode() & 0o7777;
    if current_mode != desired_mode {
        fs::set_permissions(path, fs::Permissions::from_mode(desired_mode))?;
    }

    let desired = desired_acl(policy, observers);
    let mut current = getfacl(path, None)?;
    current.sort();
    if current != desired {
        setfacl(&[path], &desired, None)?;
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[derive(Default)]
    struct RecordingPolicyWriter {
        applied: Vec<(PathBuf, DirectoryPolicy, Observers)>,
    }

    impl DirectoryPolicyWriter for RecordingPolicyWriter {
        fn apply_policy(
            &mut self,
            path: &Path,
            policy: DirectoryPolicy,
            observers: &Observers,
        ) -> io::Result<()> {
            self.applied
                .push((path.to_path_buf(), policy, observers.clone()));
            Ok(())
        }
    }

    fn set_mode(path: &Path, mode: u32) {
        fs::set_permissions(path, fs::Permissions::from_mode(mode)).expect("set fixture mode");
    }

    fn reconcile_fixture(control_mode: u32) -> (tempfile::TempDir, PathBuf) {
        let temporary_directory = tempfile::tempdir().expect("create temporary directory");
        let runtime_directory = temporary_directory.path().join("runtime");
        let live_state_directory = runtime_directory.join("live-state");
        let service_directory = live_state_directory.join("servicedirs/user-4-main");
        let supervise_directory = service_directory.join("supervise");

        fs::create_dir_all(&supervise_directory).expect("create supervise fixture");
        fs::write(supervise_directory.join("control"), []).expect("create control fixture");
        fs::write(supervise_directory.join("status"), []).expect("create status fixture");
        set_mode(&supervise_directory.join("control"), control_mode);
        set_mode(&supervise_directory.join("status"), 0o404);
        std::os::unix::fs::symlink(&live_state_directory, runtime_directory.join("live"))
            .expect("create live-state link");

        let runtime_directory =
            fs::canonicalize(runtime_directory).expect("canonicalize runtime fixture");
        (temporary_directory, runtime_directory)
    }

    fn empty_observer_policy() -> ObserversByService {
        BTreeMap::from([("user-4-main".into(), BTreeSet::new())])
    }

    #[test]
    fn service_names_reject_paths() {
        assert!(valid_service_name("user-3-api"));
        assert!(!valid_service_name("../api"));
        assert!(!valid_service_name("api/status"));
    }

    #[test]
    fn account_names_are_restricted() {
        assert!(validate_account_name("user", "alice").is_ok());
        assert!(validate_account_name("user", "_daemon").is_ok());
        assert!(validate_account_name("user", "machine$").is_ok());
        assert!(validate_account_name("user", "mach$ine").is_err());
        assert!(validate_account_name("user", "../root").is_err());
    }

    #[test]
    fn oneshots_are_excluded_from_reconciliation() {
        let manifest: Manifest = serde_json::from_str(
            r#"{
                "schemaVersion": 4,
                "services": {
                    "user-5-setup": {"type": "oneshot"},
                    "user-4-main": {"observableBy": {"users": ["root"]}}
                }
            }"#,
        )
        .expect("parse manifest fixture");
        let observers = validate_manifest(&manifest).expect("validate manifest");
        assert!(!observers.contains_key("user-5-setup"));
        assert!(observers.contains_key("user-4-main"));
    }

    #[test]
    fn oneshot_observers_are_rejected() {
        let manifest: Manifest = serde_json::from_str(
            r#"{
                "schemaVersion": 4,
                "services": {
                    "user-5-setup": {"type": "oneshot", "observableBy": {"users": ["root"]}}
                }
            }"#,
        )
        .expect("parse manifest fixture");
        assert!(matches!(
            validate_manifest(&manifest),
            Err(ReconcileError::Configuration(_))
        ));
    }

    #[test]
    fn invalid_service_leaf_blocks_ancestor_policy_updates() {
        let (_temporary_directory, runtime_directory) = reconcile_fixture(0o644);
        let observer_policy = empty_observer_policy();
        let mut policy_writer = RecordingPolicyWriter::default();

        assert!(matches!(
            reconcile_with_policy_writer(&runtime_directory, &observer_policy, &mut policy_writer),
            Err(ReconcileError::Write(_))
        ));
        assert_eq!(policy_writer.applied.len(), 1);
        assert_eq!(
            policy_writer.applied[0].0,
            runtime_directory.join("live-state/servicedirs/user-4-main")
        );

        set_mode(
            &runtime_directory.join("live-state/servicedirs/user-4-main/supervise/control"),
            0o600,
        );
        policy_writer.applied.clear();
        reconcile_with_policy_writer(&runtime_directory, &observer_policy, &mut policy_writer)
            .expect("retry after repairing service leaf");
        assert_eq!(policy_writer.applied.len(), 5);
    }

    #[test]
    fn service_directories_cannot_escape_live_state() {
        let (temporary_directory, runtime_directory) = reconcile_fixture(0o600);
        let live_service_directories = runtime_directory.join("live-state/servicedirs");
        let escaped_service_directories = temporary_directory.path().join("escaped-servicedirs");
        fs::rename(&live_service_directories, &escaped_service_directories)
            .expect("move service directories outside runtime tree");
        std::os::unix::fs::symlink(&escaped_service_directories, &live_service_directories)
            .expect("create escaping service directory link");

        let mut policy_writer = RecordingPolicyWriter::default();
        assert!(matches!(
            reconcile_with_policy_writer(
                &runtime_directory,
                &empty_observer_policy(),
                &mut policy_writer
            ),
            Err(ReconcileError::Environment(_))
        ));
        assert!(policy_writer.applied.is_empty());
    }

    #[test]
    fn supervisor_files_cannot_be_symbolic_links() {
        let (temporary_directory, runtime_directory) = reconcile_fixture(0o600);
        let control =
            runtime_directory.join("live-state/servicedirs/user-4-main/supervise/control");
        let linked_control = temporary_directory.path().join("linked-control");
        fs::write(&linked_control, []).expect("create linked control fixture");
        set_mode(&linked_control, 0o600);
        fs::remove_file(&control).expect("remove control fixture");
        std::os::unix::fs::symlink(&linked_control, &control)
            .expect("create control symbolic link");

        let mut policy_writer = RecordingPolicyWriter::default();
        assert!(matches!(
            reconcile_with_policy_writer(
                &runtime_directory,
                &empty_observer_policy(),
                &mut policy_writer
            ),
            Err(ReconcileError::Write(_))
        ));
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn linux_private_policy_without_observers_uses_a_base_acl() {
        let acl = desired_acl(DirectoryPolicy::TraverseOnly, &Observers::new());
        let mut expected = vec![
            AclEntry::allow_user("", Perm::READ | Perm::WRITE | Perm::EXECUTE, None),
            AclEntry::allow_group("", Perm::empty(), None),
            AclEntry::allow_other(Perm::empty(), None),
        ];
        expected.sort();
        assert_eq!(acl, expected);
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn linux_event_acl_grants_only_write_and_traverse() {
        let observers = Observers::from([Principal::User("nobody".into())]);
        let acl = desired_acl(DirectoryPolicy::EventListener, &observers);
        let observer_permissions = Perm::WRITE | Perm::EXECUTE;
        let mut expected = vec![
            AclEntry::allow_user("", Perm::READ | Perm::WRITE | Perm::EXECUTE, None),
            AclEntry::allow_group("", Perm::empty(), None),
            AclEntry::allow_other(Perm::empty(), None),
            AclEntry::allow_mask(observer_permissions, None),
            AclEntry::allow_user("nobody", observer_permissions, None),
        ];
        expected.sort();
        assert_eq!(acl, expected);
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn macos_event_acl_grants_only_add_and_traverse() {
        let observers = Observers::from([Principal::User("nobody".into())]);
        let acl = desired_acl(DirectoryPolicy::EventListener, &observers);
        assert_eq!(
            acl,
            vec![AclEntry::allow_user(
                "nobody",
                Perm::WRITE | Perm::EXECUTE,
                None,
            )]
        );
    }
}
