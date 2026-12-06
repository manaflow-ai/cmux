//! The Linux acpmux binary carries a GNU build id note (build.rs), so a
//! profiler can match the running daemon to an unstripped build of its commit.

#![cfg(target_os = "linux")]

const NT_GNU_BUILD_ID: u32 = 3;
const PT_NOTE: u32 = 4;

fn u16_at(b: &[u8], o: usize) -> u16 {
    u16::from_le_bytes(b[o..o + 2].try_into().unwrap())
}
fn u32_at(b: &[u8], o: usize) -> u32 {
    u32::from_le_bytes(b[o..o + 4].try_into().unwrap())
}
fn u64_at(b: &[u8], o: usize) -> u64 {
    u64::from_le_bytes(b[o..o + 8].try_into().unwrap())
}

/// Every GNU build id descriptor in the PT_NOTE segments of a 64-bit
/// little-endian ELF file.
fn gnu_build_ids(elf: &[u8]) -> Vec<Vec<u8>> {
    assert_eq!(&elf[..4], b"\x7fELF", "not an ELF file");
    assert_eq!((elf[4], elf[5]), (2, 1), "not a 64-bit little-endian ELF");
    let (phoff, phentsize, phnum) =
        (u64_at(elf, 0x20) as usize, u16_at(elf, 0x36) as usize, u16_at(elf, 0x38) as usize);
    let mut ids = Vec::new();
    for i in 0..phnum {
        let ph = phoff + i * phentsize;
        if u32_at(elf, ph) != PT_NOTE {
            continue;
        }
        let (off, size) = (u64_at(elf, ph + 8) as usize, u64_at(elf, ph + 32) as usize);
        let mut at = off;
        while at + 12 <= off + size {
            let (namesz, descsz, kind) =
                (u32_at(elf, at) as usize, u32_at(elf, at + 4) as usize, u32_at(elf, at + 8));
            let name = &elf[at + 12..at + 12 + namesz];
            let desc_at = at + 12 + namesz.next_multiple_of(4);
            if kind == NT_GNU_BUILD_ID && name == b"GNU\0" {
                ids.push(elf[desc_at..desc_at + descsz].to_vec());
            }
            at = desc_at + descsz.next_multiple_of(4);
        }
    }
    ids
}

/// One build id, 20 bytes (sha1), not all zero.
#[test]
fn the_binary_carries_one_sha1_build_id() {
    let elf = std::fs::read(env!("CARGO_BIN_EXE_acpmux-standalone")).unwrap();
    let ids = gnu_build_ids(&elf);
    assert_eq!(ids.len(), 1, "build id notes: {ids:?}");
    assert_eq!(ids[0].len(), 20, "build id is not sha1: {:02x?}", ids[0]);
    assert!(ids[0].iter().any(|&b| b != 0), "build id is all zero");
}
