// SPDX-License-Identifier: Apache-2.0
//! `nightd --self-test`: pure-logic checks, no sockets or processes. Prints JSON, exits 0 or 1.

use std::collections::BTreeSet;
use std::process::ExitCode;

use alacritty_terminal::event::VoidListener;
use alacritty_terminal::term::test::TermSize;
use alacritty_terminal::term::Config;
use alacritty_terminal::vte::ansi::Processor;
use alacritty_terminal::Term;
use night_proto::{flags, Screen};

use crate::terminal;

pub fn run() -> ExitCode {
    let mut checks: Vec<(&str, bool)> = Vec::new();

    let f = night_proto::encode_frame(night_proto::KIND_INPUT, 3, b"x");
    checks.push(("frameRoundTrip", matches!(night_proto::decode_frame(&f), Ok(Some((ref fr, n))) if fr.channel == 3 && n == f.len())));

    // Feed a terminal real output, pack it the way nightd sends it, and read it back.
    let mut term = Term::new(Config::default(), &TermSize::new(20, 4), VoidListener);
    let mut parser: Processor = Processor::new();
    parser.advance(&mut term, b"nightkite-ok\r\n\x1b[1;31mR\x1b[0m\xe4\xbd\xa0");
    let encoded = terminal::screen(&term, true, &BTreeSet::new()).encode();
    let screen = Screen::decode(&encoded);
    let text = |row: usize| -> String {
        screen.as_ref().map(|s| s.lines[row].1.iter().filter_map(|c| char::from_u32(c.ch)).collect::<String>()).unwrap_or_default()
    };
    checks.push(("screenText", text(0).trim_end() == "nightkite-ok"));
    let red = screen.as_ref().map(|s| s.lines[1].1[0]);
    checks.push(("boldRedIndexed", red.is_some_and(|c| c.flags & flags::BOLD != 0 && c.flags & flags::FG_INDEXED != 0 && c.fg[0] == 1)));
    let wide = screen.as_ref().map(|s| (s.lines[1].1[1], s.lines[1].1[2]));
    checks.push(("wideChar", wide.is_some_and(|(a, b)| a.ch == '你' as u32 && a.flags & flags::WIDE != 0 && b.flags & flags::WIDE_SPACER != 0)));
    checks.push(("cursor", screen.as_ref().is_some_and(|s| s.cursor == (3, 1))));
    checks.push(("maxScreenFits", {
        let (c, r) = night_proto::clamp_size(u16::MAX, u16::MAX);
        night_proto::SCREEN_HEADER + r as usize * (2 + c as usize * night_proto::CELL_BYTES) <= night_proto::MAX_FRAME
    }));

    let ok = checks.iter().all(|(_, pass)| *pass);
    let list: Vec<String> = checks.iter().map(|(name, pass)| format!("\"{name}\":{pass}")).collect();
    // The architecture doc's scrollback budget assumes ~24 bytes per alacritty cell; report the real number.
    let cell = std::mem::size_of::<alacritty_terminal::term::cell::Cell>();
    println!("{{\"ok\":{ok},\"checks\":{{{}}},\"termCellBytes\":{cell}}}", list.join(","));
    if ok { ExitCode::SUCCESS } else { ExitCode::FAILURE }
}
