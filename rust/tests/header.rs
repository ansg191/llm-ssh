//! The header is committed, so that Xcode and people can read it without running cargo.

use std::{env, fs};

#[test]
fn committed_header_is_current() {
    let root = env!("CARGO_MANIFEST_DIR");
    let mut header = Vec::new();
    cbindgen::generate(root).unwrap().write(&mut header);
    let header = String::from_utf8(header).unwrap();
    let path = format!("{root}/include/tern_ssh.h");
    if env::var_os("UPDATE_HEADER").is_some() {
        fs::write(&path, &header).unwrap();
    }
    assert!(
        fs::read_to_string(&path).unwrap_or_default() == header,
        "include/tern_ssh.h is out of date: run UPDATE_HEADER=1 cargo test --test header"
    );
}

/// Every function and callback says what each argument is and what comes back.
#[test]
fn every_function_is_documented() {
    let header = include_str!("../include/tern_ssh.h");
    let mut problems = Vec::new();
    let mut functions = 0;
    let (mut docs, mut code) = (String::new(), String::new());
    let lines = header.lines().map(str::trim);
    for line in lines {
        if let Some(doc) = line.strip_prefix("///") {
            docs += doc.trim_start();
            docs.push('\n');
            continue;
        }
        code += line;
        if line.ends_with(';') && code.contains('(') {
            functions += 1;
            if arguments(&code) != documented_arguments(&docs) {
                problems.push(format!("arguments of {code}"));
            }
            if code.trim_start_matches("typedef ").starts_with("void ")
                == docs.contains("# Returns\n")
            {
                problems.push(format!("return value of {code}"));
            }
        }
        if line.is_empty() || line.ends_with([';', '{']) {
            docs.clear();
            code.clear();
        }
    }
    assert!(functions > 0, "this test no longer finds the functions");
    assert!(problems.is_empty(), "{problems:#?}");
}

/// The names in a C declaration's last pair of parentheses.
fn arguments(declaration: &str) -> Vec<&str> {
    let (_, list) = declaration.rsplit_once('(').unwrap();
    list.trim_end_matches([')', ';'])
        .split(',')
        .filter_map(|argument| argument.rsplit([' ', '*']).next())
        // C's way of saying that there are none.
        .filter(|&argument| argument != "void")
        .collect()
}

/// The names in the "Arguments" section.
fn documented_arguments(docs: &str) -> Vec<&str> {
    let section = docs
        .split_once("# Arguments\n")
        .map_or("", |(_, rest)| rest);
    section
        .lines()
        .take_while(|line| !line.starts_with('#'))
        .filter_map(|line| Some(line.strip_prefix("- `")?.split_once("`:")?.0))
        .collect()
}
