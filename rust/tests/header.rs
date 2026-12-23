//! The header is committed, so that Xcode and people can read it without running cargo.

#[test]
fn committed_header_is_current() {
    let root = env!("CARGO_MANIFEST_DIR");
    let mut header = Vec::new();
    cbindgen::generate(root).unwrap().write(&mut header);
    let header = String::from_utf8(header).unwrap();
    let path = format!("{root}/include/tern_ssh.h");
    if std::env::var_os("UPDATE_HEADER").is_some() {
        std::fs::write(&path, &header).unwrap();
    }
    assert!(
        std::fs::read_to_string(&path).unwrap_or_default() == header,
        "include/tern_ssh.h is out of date: run UPDATE_HEADER=1 cargo test --test header"
    );
}
