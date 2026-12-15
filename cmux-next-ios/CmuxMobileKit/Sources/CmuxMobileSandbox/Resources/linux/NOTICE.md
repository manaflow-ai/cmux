# On-device Linux guest: what is in this folder

DEV builds only (Debug, Demo): every other build removes this folder before signing (`project.yml`,
"On-device Linux guest"). Behind the developer switch `onboarding.ondeviceLinux`.

| File | What | Source | License |
|---|---|---|---|
| `libv86.js`, `v86.wasm` | v86, an x86 PC emulator in JavaScript and WebAssembly | https://github.com/copy/v86 release `latest`, 2026-11-27 (tree 3d290f2fcdde) | BSD-2-Clause |
| `seabios.bin`, `vgabios.bin` | SeaBIOS and its VGA BIOS, as v86 ships them | https://github.com/copy/v86/tree/master/bios | LGPL-3.0 |
| `linux.bin` | Buildroot 2024.05.2: Linux 6.8.12 (i686) with a busybox initramfs, v86's `buildroot-bzimage68.bin` | https://i.copy.sh/buildroot-bzimage68.bin; config in v86's `tools/`, sources at https://buildroot.org and https://kernel.org | GPL-2.0 (kernel, busybox) |
| `linux-host.js`, `index.html` | cmux: boots the guest and speaks to the app | this repository | cmux's |

SHA-256: libv86.js 512855811e6888bc85dbd3d7a3b0b54f28232d9eb0ec7252bd9f01cc60691d04,
v86.wasm 89743e8a7cceb91f8a702b0bd84b975711e7feacff7803f577cde3cb4087502a,
seabios.bin 73e3f359102e3a9982c35fce98eb7cd08f18303ac7f1ba6ebfbe6cdc1c244d98,
vgabios.bin a4bc0d80cc3ca028c73dafa8fee396b8d054ce87ebd8abfbd31b06b437607880,
linux.bin 507a759c70ab7a490a233be454d0b5b88bc667956a410b531cb4edc091e2eb1c.

Shipping beyond DEV builds needs the GPL source offer for `linux.bin` (or a guest built here from
pinned Buildroot sources) and a download-on-first-use path instead of 12.5 MB in every install.
