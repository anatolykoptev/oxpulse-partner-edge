//! Relay-only node: the optional extra TURN secret file
//! (`render coturn --extra-secret-file`, `check-node-secret --extra-file`).
//!
//! These go RED when the hook is removed: clap rejects the flag, so every
//! `success()` below fails; and the refusal cases fail when the extra file's
//! validation is dropped.

use assert_cmd::Command;
use predicates::prelude::PredicateBooleanExt;
use std::{
    fs,
    os::unix::fs::PermissionsExt,
    path::{Path, PathBuf},
};

const S1: &str = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA";
const S2: &str = "BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB";
const S3: &str = "CCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCC";
const X1: &str = "XXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXX";
const X2: &str = "YYYYYYYYYYYYYYYYYYYYYYYYYYYYYYYYYYYYYYYYYYY";

fn tpl() -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../../relay/coturn-relay.conf.tpl")
}

fn write_file(dir: &Path, name: &str, content: &str, mode: u32) -> PathBuf {
    let p = dir.join(name);
    let _ = fs::remove_file(&p);
    fs::write(&p, content).unwrap();
    fs::set_permissions(&p, fs::Permissions::from_mode(mode)).unwrap();
    p
}

fn node_secret(dir: &Path, content: &str) -> PathBuf {
    write_file(dir, "node-secret", content, 0o600)
}

fn extra_secret(dir: &Path, content: &str, mode: u32) -> PathBuf {
    write_file(dir, "turn-extra-secrets", content, mode)
}

fn opec_render(secret: &Path, extra: Option<&Path>, out: &Path) -> assert_cmd::assert::Assert {
    let mut cmd = Command::cargo_bin("opec").unwrap();
    cmd.env("RELAY_HOSTNAME", "relay.example.org")
        .env("EXTERNAL_IP", "203.0.113.10")
        .args(["render", "coturn", "--tpl"])
        .arg(tpl())
        .arg("--out")
        .arg(out)
        .arg("--secret-file")
        .arg(secret);
    if let Some(e) = extra {
        cmd.arg("--extra-secret-file").arg(e);
    }
    cmd.assert()
}

fn secret_lines_of(conf: &str) -> Vec<&str> {
    conf.lines()
        .filter(|l| l.starts_with("static-auth-secret="))
        .collect()
}

#[test]
fn fixtures_are_43_chars() {
    assert_eq!([S1, S2, S3, X1, X2].map(str::len), [43, 43, 43, 43, 43]);
}

#[test]
fn extra_secrets_follow_node_secrets_and_leak_nowhere() {
    let d = tempfile::tempdir().unwrap();
    let sec = node_secret(d.path(), &format!("{S1}\n{S2}\n"));
    let ext = extra_secret(d.path(), &format!("{X1}\n{X2}\n"), 0o600);
    let out = d.path().join("coturn.conf");
    let assert = opec_render(&sec, Some(&ext), &out).success();
    let o = assert.get_output();
    let streams = format!(
        "{}{}",
        String::from_utf8_lossy(&o.stdout),
        String::from_utf8_lossy(&o.stderr)
    );
    for s in [S1, S2, X1, X2] {
        assert!(!streams.contains(s), "secret leaked to stdout/stderr");
    }
    let conf = fs::read_to_string(&out).unwrap();
    assert_eq!(
        secret_lines_of(&conf),
        [S1, S2, X1, X2].map(|s| format!("static-auth-secret={s}"))
    );
}

#[test]
fn no_extra_file_renders_byte_identical_to_the_extra_render_minus_its_lines() {
    let d = tempfile::tempdir().unwrap();
    let sec = node_secret(d.path(), &format!("{S1}\n"));
    let plain = d.path().join("plain.conf");
    opec_render(&sec, None, &plain).success();
    let ext = extra_secret(d.path(), &format!("{X1}\n"), 0o600);
    let with = d.path().join("with.conf");
    opec_render(&sec, Some(&ext), &with).success();
    let plain_text = fs::read_to_string(&plain).unwrap();
    let with_text = fs::read_to_string(&with).unwrap();
    assert_eq!(secret_lines_of(&plain_text).len(), 1);
    assert_eq!(secret_lines_of(&with_text).len(), 2);
    let extra_line = format!("static-auth-secret={X1}");
    let stripped: String = with_text
        .lines()
        .filter(|l| *l != extra_line)
        .map(|l| format!("{l}\n"))
        .collect();
    assert_eq!(stripped, plain_text);
}

#[test]
fn bad_extra_files_are_refused_and_write_nothing() {
    let d = tempfile::tempdir().unwrap();
    let sec = node_secret(d.path(), &format!("{S1}\n"));
    let out = d.path().join("coturn.conf");
    let bad_plus = format!("{}+", &X1[..42]);
    let cases: Vec<(String, u32, &str)> = vec![
        (format!("{X1}\n"), 0o644, "mode"),
        (format!("{X1}\n"), 0o640, "mode"),
        (format!("{S1}\n"), 0o600, "equals a node secret"),
        (
            format!("{X1}\n{S1}\n"),
            0o600,
            "line 2 equals a node secret",
        ),
        (format!("{X1}\n{X1}\n"), 0o600, "duplicates"),
        (format!("{X1}\n{X2}\n{S3}\n"), 0o600, "at most 2"),
        (format!("{bad_plus}\n"), 0o600, "line 1"),
        (String::new(), 0o600, "empty"),
        (format!("{X1}\n\n"), 0o600, "line 2"),
    ];
    for (content, mode, want) in cases {
        let ext = extra_secret(d.path(), &content, mode);
        opec_render(&sec, Some(&ext), &out)
            .failure()
            .stderr(predicates::str::contains(want))
            .stderr(predicates::str::contains(X1).not());
        assert!(!out.exists(), "a refused render left a file ({want})");
    }
}

#[test]
fn extra_symlink_and_missing_file_are_refused() {
    let d = tempfile::tempdir().unwrap();
    let sec = node_secret(d.path(), &format!("{S1}\n"));
    let out = d.path().join("coturn.conf");
    let real = extra_secret(d.path(), &format!("{X1}\n"), 0o600);
    let link = d.path().join("link");
    std::os::unix::fs::symlink(&real, &link).unwrap();
    opec_render(&sec, Some(&link), &out)
        .failure()
        .stderr(predicates::str::contains("symlink"));
    opec_render(&sec, Some(&d.path().join("absent")), &out).failure();
    assert!(!out.exists());
}

#[test]
fn extra_flag_needs_the_secret_file_and_is_coturn_only() {
    let d = tempfile::tempdir().unwrap();
    let ext = extra_secret(d.path(), &format!("{X1}\n"), 0o600);
    Command::cargo_bin("opec")
        .unwrap()
        .args(["render", "coturn", "--tpl"])
        .arg(tpl())
        .arg("--out")
        .arg(d.path().join("x"))
        .arg("--extra-secret-file")
        .arg(&ext)
        .assert()
        .failure();
    let sec = node_secret(d.path(), &format!("{S1}\n"));
    Command::cargo_bin("opec")
        .unwrap()
        .args(["render", "xray", "--tpl"])
        .arg(tpl())
        .arg("--out")
        .arg(d.path().join("x"))
        .arg("--secret-file")
        .arg(&sec)
        .arg("--extra-secret-file")
        .arg(&ext)
        .assert()
        .failure();
}

#[test]
fn check_node_secret_validates_the_extra_file_and_prints_only_counts() {
    let d = tempfile::tempdir().unwrap();
    let sec = node_secret(d.path(), &format!("{S1}\n"));
    let ext = extra_secret(d.path(), &format!("{X1}\n"), 0o600);
    Command::cargo_bin("opec")
        .unwrap()
        .args(["check-node-secret", "--file"])
        .arg(&sec)
        .arg("--extra-file")
        .arg(&ext)
        .assert()
        .success()
        .stdout("node secret ok: 1 line(s)\nextra secret ok: 1 line(s)\n");
    let ext = extra_secret(d.path(), &format!("{S1}\n"), 0o600);
    Command::cargo_bin("opec")
        .unwrap()
        .args(["check-node-secret", "--file"])
        .arg(&sec)
        .arg("--extra-file")
        .arg(&ext)
        .assert()
        .failure()
        .stderr(predicates::str::contains("equals a node secret"));
}
