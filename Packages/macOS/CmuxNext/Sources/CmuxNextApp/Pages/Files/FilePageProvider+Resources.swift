import CmuxNextPages
import CmuxNextRemoteFetch
import Foundation

/// The markdown page's generated resources: local images of the open file's folder (or workspace
/// roots for absolute/`file://` paths), diagram libraries, and reader-approved remote images.
extension FilePageProvider {
    func resource(for request: PageResourceRequest) async -> PageResource? {
        guard kind == .markdown, !isClosed else { return nil }
        switch request.prefix {
        case MarkdownPageResource.asset:
            guard files.isLocal, let file, request.path.first == assetToken else { return nil }
            return await MarkdownLocalImageLoader.load(request: request, folder: file.deletingLastPathComponent(), roots: host?.roots)
        case MarkdownPageResource.library:
            guard let libraries, request.path.count == 1,
                  let data = await MarkdownPageResource.library(request.path[0], in: libraries) else { return nil }
            return PageResource(data: data, mimeType: "text/javascript; charset=utf-8")
        case MarkdownPageResource.remoteImage:
            guard remoteImagesAllowed, request.path.count == 2, request.path[0] == remoteImageToken,
                  let url = RemoteImagePolicy.decode(request.path[1]),
                  RemoteImagePolicy.allows(url) else { return nil }
            return await images.fetch(url)
        default:
            return nil
        }
    }
}
