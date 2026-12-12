//! `Terminal::screen_digest` (libghostty-vt `ghostty_terminal_screen_digest`): the policy-free screen digest a
//! mirror compares with its own screen (cmux NEXT T7, digest self-repair).

use ghostty_vt::{Callbacks, Terminal};

#[test]
fn screen_digest_names_the_rows_that_differ_and_ignores_colors() {
    let mut a = Terminal::new(30, 4, 1000, Callbacks::default()).unwrap();
    let mut b = Terminal::new(30, 4, 1000, Callbacks::default()).unwrap();
    a.vt_write(b"\x1b[31mone\x1b[m\r\ntwo\r\nthree");
    // Other colors and styles, same text: the digest is policy-free.
    b.vt_write(b"\x1b[44;1mone\x1b[m\r\ntwo\r\nthree");
    let da = a.screen_digest().expect("digest a");
    let db = b.screen_digest().expect("digest b");
    assert_eq!(da, db);
    assert_eq!(da.version, ghostty_vt::SCREEN_DIGEST_VERSION);
    assert_eq!((da.cols, da.rows), (30, 4));
    assert_eq!((da.cursor_x, da.cursor_y), (5, 2));
    assert!(!da.alternate);
    assert_eq!(da.row_hashes.len(), 4);

    // One changed cell changes exactly that row's hash.
    b.vt_write(b"\x1b[2;1HT\x1b[3;6H");
    let changed = b.screen_digest().expect("digest b changed");
    let differing: Vec<usize> =
        (0..4).filter(|&i| da.row_hashes[i] != changed.row_hashes[i]).collect();
    assert_eq!(differing, vec![1]);

    // The alternate screen is named in the header.
    a.vt_write(b"\x1b[?1049h");
    assert!(a.screen_digest().expect("digest alt").alternate);
}
