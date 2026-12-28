import Foundation

/// A Group by Folder header's title: the folder's last path component.
enum SidebarFolderTitle {
    static func title(_ folder: String) -> String {
        if folder.isEmpty { return Strings.noFolder }
        if folder == "~" || folder == "/" { return folder }
        var copy = folder
        let fast: String? = copy.withUTF8 { buf in
            for b in buf where b >= 0x80 { return nil }
            var end = buf.count
            while end > 0 && buf[end - 1] == 0x2F { end -= 1 }
            if end == 0 { return folder }
            var start = end
            while start > 0 && buf[start - 1] != 0x2F { start -= 1 }
            if start == 0 && end == buf.count { return folder }
            return String(decoding: UnsafeBufferPointer(rebasing: buf[start..<end]), as: UTF8.self)
        }
        return fast ?? folder.split(separator: "/").last.map(String.init) ?? folder
    }
}
