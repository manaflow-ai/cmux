import AppKit

extension PageWebView {
    /// Shows `route` because the host asks for it now (a link, a menu, an action): a loaded page goes to it even when
    /// it was the host's last ask, since the page may have moved on by itself (``route`` keeps only the host's ask; a
    /// second `cmux://settings/cloud` showed General, probe gui.pick_environment.no_default_image). A page still
    /// loading `route` keeps loading it.
    public func reopen(route: String) {
        let fragment = route.hasPrefix("#") ? route : "#" + route
        if self.route != fragment || loaded { open(route: fragment) }
    }
}
