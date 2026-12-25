"""Set distribution modes on the unsigned macOS Release product, before certificate import."""
from pathlib import Path
import stat
import sys

APP = Path("build-universal/Build/Products/Release/cmux.app")


def prepare(path):
    entry = path.lstat()
    if stat.S_ISLNK(entry.st_mode):
        return  # Framework and CLI aliases may point outside the product.
    directory = stat.S_ISDIR(entry.st_mode)
    mode = stat.S_IMODE(entry.st_mode)
    if not directory and not stat.S_ISREG(entry.st_mode):
        raise ValueError(f"unexpected entry {path} ({mode:04o})")
    if mode & 0o7000 or not mode & stat.S_IRUSR or (directory and not mode & stat.S_IXUSR):
        raise ValueError(f"unexpected mode {mode:04o} on {path}")
    # Add read access and preserve executable intent. Never make data executable
    # or grant write access. Do not change another file via a hard link.
    public = (mode & 0o600) | (0o155 if mode & stat.S_IXUSR else 0o044)
    if mode != public:
        if not directory and entry.st_nlink != 1:
            raise ValueError(f"refusing to change hard-linked {path} ({mode:04o})")
        print(f"Release mode {mode:04o} -> {public:04o} {path}")
        path.chmod(public)
        if stat.S_IMODE(path.lstat().st_mode) != public:
            raise ValueError(f"could not set {public:04o} on {path}")
    if directory:
        for child in path.iterdir():
            prepare(child)


def main():
    contents = APP / "Contents"
    if (APP.resolve(strict=True) != APP.absolute() or contents.is_symlink() or not contents.is_dir()
            or (contents / "_CodeSignature").exists()):
        raise ValueError(f"expected an unsigned release app at {APP}")
    prepare(APP)


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError) as error:
        sys.exit(f"::error::Release app permissions: {error}")
