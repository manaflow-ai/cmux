public import CmuxNextCompat

public typealias DeadlineExceeded = CmuxNextCompat.DeadlineExceeded
public typealias ProcessResult = CmuxNextCompat.ProcessResult
public typealias ProcessRunnerError = CmuxNextCompat.ProcessRunnerError
public typealias ProcessEnvironmentGuard = CmuxNextCompat.ProcessEnvironmentGuard
#if canImport(Darwin)
public typealias PipeOutput = CmuxNextCompat.PipeOutput
public typealias ChildProcessRunner = CmuxNextCompat.ChildProcessRunner
package typealias ChildProcess = CmuxNextCompat.ChildProcess
package typealias ChildProcessError = CmuxNextCompat.ChildProcessError
package typealias LineSplitter = CmuxNextCompat.LineSplitter
package typealias ProcessBox = CmuxNextCompat.ProcessBox
#endif
