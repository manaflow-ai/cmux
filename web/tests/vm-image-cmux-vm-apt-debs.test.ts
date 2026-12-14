import { describe, expect, test } from "bun:test";
import { compareDebianVersions, newestVersions, parsePackages, repinnedLock, withSnapshot } from "../scripts/cmux-vm-image/apt-debs";

const deb = (name: string, version: string, sha: string) =>
  [`Package: ${name}`, `Version: ${version}`, "Architecture: amd64", `Filename: pool/main/g/gcc-14/${name}_${version}_amd64.deb`, `SHA256: ${sha.repeat(64)}`, "Size: 10"].join("\n");

// One dated snapshot's merged indexes: noble-updates still lists ~24.04.1, noble-security the ~24.04.2 rebuild.
const SNAPSHOT = parsePackages(
  [
    deb("libgfortran5", "14.2.0-4ubuntu2~24.04.1", "a"),
    deb("libgfortran5", "14.2.0-4ubuntu2~24.04.2", "b"),
    deb("libobjc4", "14.2.0-4ubuntu2~24.04.2", "c"),
    deb("git", "1:2.43.0-1ubuntu7.6", "d"),
  ].join("\n\n"),
);

const LOCK = `{
  "base": {
    "basePackages": {
      "git": "1:2.43.0-1ubuntu7.5"
    }
  },
  "apt": {
    "ubuntu": {
      "uri": "https://snapshot.ubuntu.com/ubuntu/20261203T000000Z/",
      "snapshot": "20261203T000000Z",
      "packages": {
        "git": "1:2.43.0-1ubuntu7.5"
      },
      "firstUse": {
        "cua-video": { "libgfortran5": "14.2.0-4ubuntu2~24.04.1" }
      },
      "graduated": {
        "libgfortran5": "14.2.0-4ubuntu2~24.04.1",
        "zip": "3.0-13ubuntu0.3"
      }
    }
  },
  "devTree": {
    "apt": {
      "libobjc4": "14.2.0-4ubuntu2~24.04.1"
    }
  }
}
`;

describe("apt-debs: the lock's pins are one snapshot's state", () => {
  test("dpkg version order", () => {
    expect(compareDebianVersions("14.2.0-4ubuntu2~24.04.2", "14.2.0-4ubuntu2~24.04.1")).toBeGreaterThan(0);
    expect(compareDebianVersions("1.0~rc1-1", "1.0-1")).toBeLessThan(0);
    expect(compareDebianVersions("1:0.1-1", "2.0-1")).toBeGreaterThan(0);
    expect(compareDebianVersions("3.4.1-1ubuntu0.5", "3.4.1-1ubuntu0.4")).toBeGreaterThan(0);
    expect(compareDebianVersions("4.5.1+git230720-4ubuntu2.7", "4.5.1+git230720-4ubuntu2.6")).toBeGreaterThan(0);
    expect(compareDebianVersions("1.2.2-1ubuntu5.24.04.3", "1.2.2-1ubuntu5.24.04.3")).toBe(0);
    expect(compareDebianVersions("1.0a-1", "1.0+-1")).toBeLessThan(0);
  });

  test("the newest version per name across the snapshot's suites", () => {
    const newest = newestVersions(SNAPSHOT);
    expect(newest.get("libgfortran5")).toBe("14.2.0-4ubuntu2~24.04.2");
    expect(newest.get("git")).toBe("1:2.43.0-1ubuntu7.6");
  });

  // Image roll 49058613683: the locked libgfortran5 ~24.04.1 needs gcc-14-base ~24.04.1 exactly, and the base had
  // taken ~24.04.2. A pin that still resolves in an older pocket is not enough: every pin moves to the newest.
  test("repin moves every pin section to the snapshot's newest, and never base.basePackages", () => {
    const { text, moved } = repinnedLock(LOCK, newestVersions(SNAPSHOT));
    const lock = JSON.parse(text);
    expect(lock.apt.ubuntu.graduated.libgfortran5).toBe("14.2.0-4ubuntu2~24.04.2");
    expect(lock.apt.ubuntu.firstUse["cua-video"].libgfortran5).toBe("14.2.0-4ubuntu2~24.04.2");
    expect(lock.devTree.apt.libobjc4).toBe("14.2.0-4ubuntu2~24.04.2");
    expect(lock.apt.ubuntu.packages.git).toBe("1:2.43.0-1ubuntu7.6");
    expect(lock.base.basePackages.git).toBe("1:2.43.0-1ubuntu7.5");
    // A name the snapshot does not carry keeps its pin; --check then names it as missing.
    expect(lock.apt.ubuntu.graduated.zip).toBe("3.0-13ubuntu0.3");
    expect(moved).toContain("libgfortran5 14.2.0-4ubuntu2~24.04.1 -> 14.2.0-4ubuntu2~24.04.2");
    // Repinning the result again changes nothing.
    expect(repinnedLock(text, newestVersions(SNAPSHOT)).text).toBe(text);
  });

  test("--snapshot moves the uri with the date", () => {
    const lock = JSON.parse(withSnapshot(LOCK, "20261212T000000Z"));
    expect(lock.apt.ubuntu.snapshot).toBe("20261212T000000Z");
    expect(lock.apt.ubuntu.uri).toBe("https://snapshot.ubuntu.com/ubuntu/20261212T000000Z/");
    expect(() => withSnapshot(LOCK, "2026-12-12")).toThrow();
  });
});
