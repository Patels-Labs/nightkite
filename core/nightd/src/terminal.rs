// SPDX-License-Identifier: Apache-2.0
//! One terminal: a PTY, its `alacritty_terminal` state, and the clients watching it.
//! The terminal belongs to the daemon, not to a connection: clients attach and detach, the shell keeps running.

use std::collections::{BTreeSet, VecDeque};
use std::fs::File;
use std::io::{self, Read, Write};
use std::os::fd::{AsRawFd, OwnedFd, RawFd};
use std::time::Duration;

use alacritty_terminal::event::{Event, EventListener, OnResize, WindowSize};
use alacritty_terminal::grid::{Dimensions, Scroll};
use alacritty_terminal::index::{Column, Line};
use alacritty_terminal::term::cell::{Cell as TermCell, Flags};
use alacritty_terminal::term::test::TermSize;
use alacritty_terminal::term::{Config, TermMode};
use alacritty_terminal::tty::{self, Options, Pty, Shell};
use alacritty_terminal::vte::ansi::{Color, Processor};
use alacritty_terminal::Term;
use night_proto::{flags, Cell, DaemonMsg, Screen, KIND_SCREEN};
use tokio::io::unix::AsyncFd;
use tokio::sync::{mpsc, oneshot};

/// A connection's outgoing frames. Small and bounded: a slow client gets the latest screen, not a queue.
pub type Out = mpsc::Sender<Vec<u8>>;

pub enum Cmd {
    Input(Vec<u8>),
    Resize(u16, u16),
    /// Move the view through the history (`ClientMsg::Scroll`).
    Scroll(i32),
    Attach(u64, Out),
    Detach(u64),
    /// Send `Peek` to this connection.
    Peek(Out),
    /// Stop reading and hand over: what a new daemon needs goes to the first; the terminal waits on the second and
    /// carries on when it resolves or is dropped (a handover that failed). After a handover the process exits instead.
    Park(oneshot::Sender<Parked>, oneshot::Receiver<()>),
    Close,
}

/// A terminal stopped for a handover.
pub struct Parked {
    /// A copy of the PTY's master.
    pub fd: OwnedFd,
    pub pid: i32,
    /// Escape sequences that put a fresh terminal where this one is: the screen's text, the modes, the cursor.
    pub restore: String,
}

/// The PTY: one this daemon started, or one a daemon before it handed over (its program isn't our child).
enum Tty {
    Own(Pty),
    Adopted { file: File, pid: i32 },
}

impl Tty {
    fn file(&self) -> &File {
        match self {
            Tty::Own(p) => p.file(),
            Tty::Adopted { file, .. } => file,
        }
    }

    fn pid(&self) -> i32 {
        match self {
            Tty::Own(p) => p.child().id() as i32,
            Tty::Adopted { pid, .. } => *pid,
        }
    }

    fn resize(&mut self, w: WindowSize) {
        match self {
            Tty::Own(p) => p.on_resize(w),
            Tty::Adopted { file, .. } => set_size(file.as_raw_fd(), w.num_cols, w.num_lines),
        }
    }
}

fn set_size(fd: RawFd, cols: u16, rows: u16) {
    let ws = libc::winsize { ws_row: rows, ws_col: cols, ws_xpixel: 0, ws_ypixel: 0 };
    unsafe { libc::ioctl(fd, libc::TIOCSWINSZ, &ws) };
}

/// Live grid kept in memory; older rows will spill to disk (architecture §2.1).
const SCROLLBACK: usize = 2_000;
/// Screens go out at most this often, but the first change after a quiet spell goes out at once
/// (typing stays immediate; floods are batched). ponytail: fixed ~120 Hz; follow the client's display cadence later.
const TICK: Duration = Duration::from_millis(8);
/// Bytes parsed per wake before yielding, so one flooding terminal can't starve the rest.
const READ_BUDGET: usize = 1 << 20;

/// Passes on the replies the terminal owes the program (device attributes, cursor position…); bells, titles and the
/// rest aren't used.
struct Listener(mpsc::UnboundedSender<String>);
impl EventListener for Listener {
    fn send_event(&self, event: Event) {
        if let Event::PtyWrite(text) = event {
            let _ = self.0.send(text);
        }
    }
}

struct Sub {
    conn: u64,
    out: Out,
    full: bool,
    lines: BTreeSet<u16>,
}

pub struct Terminal {
    id: u32,
    pty: Tty,
    term: Term<Listener>,
    replies: mpsc::UnboundedReceiver<String>,
}

impl Terminal {
    /// Spawns the process now so a bad program or cwd is reported to the client that asked.
    pub fn start(id: u32, program: Option<String>, args: Vec<String>, cwd: Option<String>, cols: u16, rows: u16, env: Vec<(String, String)>) -> io::Result<Self> {
        let (cols, rows) = night_proto::clamp_size(cols, rows);
        let opts = Options {
            shell: program.map(|p| Shell::new(p, args)),
            working_directory: cwd.map(Into::into),
            env: [("TERM", "xterm-256color"), ("COLORTERM", "truecolor"), ("TERM_PROGRAM", "Nightkite")]
                .into_iter()
                .map(|(k, v)| (k.to_string(), v.to_string()))
                .chain(env)
                .collect(),
            ..Default::default()
        };
        let pty = Tty::Own(tty::new(&opts, window(cols, rows), id as u64)?);
        let (tx, replies) = mpsc::unbounded_channel();
        let config = Config { scrolling_history: SCROLLBACK, ..Default::default() };
        let term = Term::new(config, &TermSize::new(cols as usize, rows as usize), Listener(tx));
        Ok(Terminal { id, pty, term, replies })
    }

    /// A terminal a daemon before this one handed over: its master `fd`, its program's `pid`, and `restore` to put
    /// the screen back. Its scrollback stays behind; the program is nudged to redraw (a resize and back).
    pub fn adopt(id: u32, fd: OwnedFd, pid: i32, restore: &str) -> Self {
        let mut ws: libc::winsize = unsafe { std::mem::zeroed() };
        unsafe { libc::ioctl(fd.as_raw_fd(), libc::TIOCGWINSZ, &mut ws) };
        let (cols, rows) = night_proto::clamp_size(ws.ws_col.max(2), ws.ws_row.max(2));
        let (tx, replies) = mpsc::unbounded_channel();
        let config = Config { scrolling_history: SCROLLBACK, ..Default::default() };
        let mut term = Term::new(config, &TermSize::new(cols as usize, rows as usize), Listener(tx));
        let mut parser: Processor = Processor::new();
        parser.advance(&mut term, restore.as_bytes());
        let file = File::from(fd);
        set_size(file.as_raw_fd(), cols, rows - 1);
        set_size(file.as_raw_fd(), cols, rows);
        Terminal { id, pty: Tty::Adopted { file, pid }, term, replies }
    }

    /// Runs until the process exits or a client closes it. Returns when the terminal is gone, with its last lines.
    pub async fn run(mut self, mut cmds: mpsc::UnboundedReceiver<Cmd>) -> Vec<String> {
        // SAFETY: the master fd belongs to self.pty, which outlives `fd` (a local, dropped first) and is never replaced.
        let fd = match unsafe { AsyncFd::register(self.pty.file().as_raw_fd()) } {
            Ok(fd) => fd,
            Err(e) => {
                eprintln!("nightd: terminal {}: {e}", self.id);
                return vec![];
            }
        };
        let mut parser: Processor = Processor::new();
        let mut subs: Vec<Sub> = Vec::new();
        let mut buf = vec![0u8; 64 * 1024];
        let mut to_pty: VecDeque<u8> = VecDeque::new();
        let mut dirty = false;
        let mut tick = tokio::time::interval(TICK);
        tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
        let mut last_flush = tokio::time::Instant::now();

        'run: loop {
            tokio::select! {
                ready = fd.readable() => {
                    let Ok(mut guard) = ready else { break 'run };
                    let mut budget = READ_BUDGET;
                    loop {
                        match guard.try_io(|_| self.pty.file().read(&mut buf)) {
                            Ok(Ok(0)) => break 'run,
                            Ok(Ok(n)) => {
                                parser.advance(&mut self.term, &buf[..n]);
                                dirty = true;
                                budget = budget.saturating_sub(n);
                                if budget == 0 { tokio::task::yield_now().await; break; }
                            }
                            Ok(Err(e)) if e.kind() == io::ErrorKind::Interrupted => continue,
                            Ok(Err(_)) => break 'run, // EIO: the child closed its side
                            Err(_would_block) => break,
                        }
                    }
                }
                ready = fd.writable(), if !to_pty.is_empty() => {
                    let Ok(mut guard) = ready else { break 'run };
                    match guard.try_io(|_| self.pty.file().write(to_pty.as_slices().0)) {
                        Ok(Ok(n)) => { to_pty.drain(..n); }
                        Ok(Err(e)) if e.kind() == io::ErrorKind::Interrupted => {}
                        Ok(Err(_)) => break 'run,
                        Err(_would_block) => {}
                    }
                }
                Some(text) = self.replies.recv() => to_pty.extend(text.as_bytes()),
                cmd = cmds.recv() => { match cmd {
                    Some(Cmd::Input(bytes)) => {
                        // Typing returns a scrolled-back view to the bottom, as every terminal does.
                        if self.term.grid().display_offset() != 0 {
                            self.term.scroll_display(Scroll::Bottom);
                            subs.iter_mut().for_each(|s| s.full = true);
                            dirty = true;
                        }
                        to_pty.extend(&bytes)
                    }
                    Some(Cmd::Scroll(lines)) => {
                        self.term.scroll_display(Scroll::Delta(lines));
                        subs.iter_mut().for_each(|s| s.full = true);
                        dirty = true;
                    }
                    Some(Cmd::Resize(cols, rows)) => {
                        let (cols, rows) = night_proto::clamp_size(cols, rows);
                        self.term.resize(TermSize::new(cols as usize, rows as usize));
                        self.pty.resize(window(cols, rows));
                        subs.iter_mut().for_each(|s| s.full = true);
                        dirty = true;
                    }
                    Some(Cmd::Attach(conn, out)) => {
                        subs.retain(|s| s.conn != conn);
                        subs.push(Sub { conn, out, full: true, lines: BTreeSet::new() });
                    }
                    Some(Cmd::Detach(conn)) => subs.retain(|s| s.conn != conn),
                    Some(Cmd::Peek(out)) => {
                        let _ = out.try_send(night_proto::control(&DaemonMsg::Peek { id: self.id, lines: peek(&self.term) }));
                    }
                    Some(Cmd::Park(give, resume)) => {
                        // Keys already typed reach the program before it changes hands (best effort: the fd is
                        // non-blocking, and what doesn't fit now waits here if the handover fails).
                        if let Ok(n) = self.pty.file().write(to_pty.make_contiguous()) { to_pty.drain(..n); }
                        let Ok(fd) = self.pty.file().try_clone().map(OwnedFd::from) else { continue };
                        let _ = give.send(Parked { fd, pid: self.pty.pid(), restore: restore(&self.term) });
                        let _ = resume.await;
                    }
                    Some(Cmd::Close) | None => break 'run,
                } }
                // Only with something to send, or a synchronized update to end: an idle terminal never wakes.
                _ = tick.tick(), if dirty || parser.sync_timeout().sync_timeout().is_some() || subs.iter().any(|s| s.full || !s.lines.is_empty()) => {
                    // A program that died in the middle of one would leave the screen frozen.
                    if parser.sync_timeout().sync_timeout().is_some_and(|t| t <= std::time::Instant::now()) {
                        parser.stop_sync(&mut self.term);
                        dirty = true;
                    }
                    if dirty {
                        self.collect_damage(&mut subs);
                        dirty = false;
                        last_flush = tokio::time::Instant::now();
                    }
                    self.flush(&mut subs, false); // retries subscribers that were full last time
                }
            }
            if dirty && last_flush.elapsed() >= TICK {
                self.collect_damage(&mut subs);
                dirty = false;
                self.flush(&mut subs, false);
                last_flush = tokio::time::Instant::now();
            }
        }

        // What the program printed as it went (an error, a goodbye) still reaches the screen under the ended bar.
        if dirty {
            self.collect_damage(&mut subs);
        }
        self.flush(&mut subs, true);
        let exited = night_proto::control(&DaemonMsg::Exited { id: self.id });
        for s in &subs {
            let _ = tokio::time::timeout(Duration::from_secs(1), s.out.send(exited.clone())).await;
        }
        let last = peek(&self.term);
        // Dropping the Pty hangs up and waits for the child: on a thread of its own, so a child slow to go
        // doesn't stall every other terminal and client.
        drop(fd);  // registered on the pty's fd: deregister before that fd can close
        let pty = self.pty;
        tokio::task::spawn_blocking(move || drop(pty));
        last
    }

    /// Damage is single-reader, so it is copied into every subscriber's pending set, then reset.
    fn collect_damage(&mut self, subs: &mut [Sub]) {
        use alacritty_terminal::term::TermDamage;
        let lines: Option<Vec<u16>> = match self.term.damage() {
            TermDamage::Full => None,
            TermDamage::Partial(it) => Some(it.map(|d| d.line as u16).collect()),
        };
        self.term.reset_damage();
        for s in subs.iter_mut() {
            match &lines {
                None => s.full = true,
                Some(l) => s.lines.extend(l),
            }
        }
    }

    /// Encode only for clients with room; the others keep their pending rows for the next tick.
    /// `last`: the program has ended, so there's no later tick to send its final screen.
    fn flush(&self, subs: &mut Vec<Sub>, last: bool) {
        subs.retain_mut(|s| {
            if !s.full && s.lines.is_empty() {
                return true;
            }
            // Two on their way at most: a slow client skips to the latest screen rather than watch the old ones.
            if !last && s.out.max_capacity() - s.out.capacity() >= 2 {
                return true;
            }
            match s.out.try_reserve() {
                Ok(permit) => {
                    let screen = screen(&self.term, s.full, &s.lines);
                    permit.send(night_proto::encode_frame(KIND_SCREEN, self.id, &screen.encode()));
                    s.full = false;
                    s.lines.clear();
                    true
                }
                Err(mpsc::error::TrySendError::Full(_)) => true,
                Err(mpsc::error::TrySendError::Closed(_)) => false,
            }
        });
    }
}

/// Escape sequences that bring a fresh terminal to where `term` is: the alternate screen if it's on, the visible
/// text (without colours: the program's redraw brings those back), the modes a program sets, and the cursor.
/// Plain escape sequences, so any later daemon can replay them.
pub fn restore<T>(term: &Term<T>) -> String {
    let mode = *term.mode();
    let mut out = String::new();
    if mode.contains(TermMode::ALT_SCREEN) {
        out.push_str("\x1b[?1049h");
    }
    out.push_str("\x1b[H\x1b[2J");
    let grid = term.grid();
    let lines: Vec<String> = (0..grid.screen_lines())
        .map(|l| {
            let row = &grid[Line(l as i32)];
            (0..grid.columns()).map(|c| &row[Column(c)]).filter(|c| !c.flags.contains(Flags::WIDE_CHAR_SPACER)).map(|c| c.c).collect::<String>().trim_end().to_string()
        })
        .collect();
    out.push_str(&lines.join("\r\n"));
    let on = [
        (TermMode::APP_CURSOR, 1),
        (TermMode::MOUSE_REPORT_CLICK, 1000),
        (TermMode::MOUSE_DRAG, 1002),
        (TermMode::MOUSE_MOTION, 1003),
        (TermMode::FOCUS_IN_OUT, 1004),
        (TermMode::UTF8_MOUSE, 1005),
        (TermMode::SGR_MOUSE, 1006),
        (TermMode::BRACKETED_PASTE, 2004),
    ];
    for (flag, n) in on {
        if mode.contains(flag) {
            out.push_str(&format!("\x1b[?{n}h"));
        }
    }
    if !mode.contains(TermMode::SHOW_CURSOR) {
        out.push_str("\x1b[?25l");
    }
    if !mode.contains(TermMode::LINE_WRAP) {
        out.push_str("\x1b[?7l");
    }
    if mode.contains(TermMode::APP_KEYPAD) {
        out.push_str("\x1b=");
    }
    let at = grid.cursor.point;
    out.push_str(&format!("\x1b[{};{}H", at.line.0 + 1, at.column.0 + 1));
    out
}

/// The screen's text, up to its last non-blank line, at most the bottom 24 lines.
pub fn peek<T>(term: &Term<T>) -> Vec<String> {
    let grid = term.grid();
    let mut lines: Vec<String> = (0..grid.screen_lines())
        .map(|l| {
            let row = &grid[Line(l as i32)];
            let s: String = (0..grid.columns()).map(|c| &row[Column(c)]).filter(|c| !c.flags.contains(Flags::WIDE_CHAR_SPACER)).map(|c| c.c).collect();
            s.trim_end().to_string()
        })
        .collect();
    while lines.last().is_some_and(|l| l.is_empty()) {
        lines.pop();
    }
    let start = lines.len().saturating_sub(24);
    lines.split_off(start)
}

fn window(cols: u16, rows: u16) -> WindowSize {
    WindowSize { num_lines: rows, num_cols: cols, cell_width: 1, cell_height: 1 }
}

pub fn screen<T>(term: &Term<T>, full: bool, lines: &BTreeSet<u16>) -> Screen {
    let grid = term.grid();
    let (cols, rows) = (grid.columns(), grid.screen_lines());
    let wanted: Vec<u16> = if full { (0..rows as u16).collect() } else { lines.iter().copied().filter(|&l| (l as usize) < rows).collect() };
    let lines = wanted
        .into_iter()
        .map(|l| {
            // Row `l` of the view: scrolled back `display_offset` lines into the history.
            let row = &grid[Line(l as i32 - grid.display_offset() as i32)];
            (l, (0..cols).map(|c| pack(&row[Column(c)])).collect())
        })
        .collect();
    let cursor = grid.cursor.point;
    let back = grid.display_offset();
    let mode = *term.mode();
    let on = |m: TermMode, bit: u8| if mode.intersects(m) { bit } else { 0 };
    let modes = on(TermMode::APP_CURSOR, night_proto::modes::APP_CURSOR)
        | on(TermMode::BRACKETED_PASTE, night_proto::modes::BRACKETED_PASTE)
        | on(TermMode::MOUSE_MODE, night_proto::modes::MOUSE)
        | on(TermMode::SGR_MOUSE, night_proto::modes::SGR_MOUSE)
        | on(TermMode::ALT_SCREEN, night_proto::modes::ALT_SCREEN)
        | if back > 0 { night_proto::modes::SCROLLED } else { 0 };
    Screen {
        cols: cols as u16,
        rows: rows as u16,
        cursor: (cursor.column.0 as u16, cursor.line.0.max(0) as u16),
        // Scrolled back, the cursor is below the view.
        cursor_visible: back == 0 && mode.contains(TermMode::SHOW_CURSOR),
        full,
        modes,
        lines,
    }
}

/// ponytail: combining marks (cell.extra) are dropped; add a side table when the renderer needs them.
pub fn pack(cell: &TermCell) -> Cell {
    let (fg, fk) = colour(cell.fg, flags::FG_INDEXED, flags::FG_RGB);
    let (bg, bk) = colour(cell.bg, flags::BG_INDEXED, flags::BG_RGB);
    let map = [
        (Flags::BOLD, flags::BOLD),
        (Flags::ITALIC, flags::ITALIC),
        (Flags::UNDERLINE, flags::UNDERLINE),
        (Flags::INVERSE, flags::INVERSE),
        (Flags::DIM, flags::DIM),
        (Flags::STRIKEOUT, flags::STRIKEOUT),
        (Flags::HIDDEN, flags::HIDDEN),
        (Flags::WIDE_CHAR, flags::WIDE),
        (Flags::WIDE_CHAR_SPACER, flags::WIDE_SPACER),
    ];
    let attrs = map.iter().filter(|(f, _)| cell.flags.contains(*f)).fold(0, |a, (_, b)| a | b);
    Cell { ch: cell.c as u32, fg, bg, flags: fk | bk | attrs }
}

/// Default and the 16 ANSI colours stay symbolic so each client applies its own theme.
fn colour(c: Color, indexed: u16, rgb: u16) -> ([u8; 3], u16) {
    match c {
        Color::Spec(c) => ([c.r, c.g, c.b], rgb),
        Color::Indexed(i) => ([i, 0, 0], indexed),
        Color::Named(n) if (n as usize) < 16 => ([n as u8, 0, 0], indexed),
        Color::Named(_) => ([0; 3], 0),
    }
}
