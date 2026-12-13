import Dispatch
extension DispatchSemaphore {
    @discardableResult
    func blockingWait(timeout: DispatchTime) -> DispatchTimeoutResult { wait(timeout: timeout) }
}
