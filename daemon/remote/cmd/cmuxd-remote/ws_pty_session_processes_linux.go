//go:build linux

package main

import (
	"os"
	"strconv"
	"syscall"
)

// ptySessionMemberPIDs lists the processes whose POSIX session is sessionID.
//
// Linux has no call that lists a session's members, so every pid in /proc is
// checked. The check is one getsid(2) per pid rather than an open, read and
// close of /proc/PID/stat: teardown runs this scan at least twice per session
// (terminatePTYSessionMembers rescans until no new member appears), and on a
// host that shows thousands of other processes the per-file reads made each
// scan cost hundreds of milliseconds, so a PTY session's teardown grew with
// the host's process count instead of with the session's own size.
// The directory is read unsorted (Readdirnames) for the same reason.
func ptySessionMemberPIDs(sessionID int) []int {
	if sessionID <= 0 {
		return nil
	}
	dir, err := os.Open("/proc")
	if err != nil {
		return nil
	}
	names, err := dir.Readdirnames(-1)
	_ = dir.Close()
	if err != nil && len(names) == 0 {
		return nil
	}
	members := make([]int, 0)
	for _, name := range names {
		if name == "" || name[0] < '0' || name[0] > '9' {
			continue
		}
		pid, err := strconv.Atoi(name)
		if err != nil || pid <= 0 {
			continue
		}
		processSessionID, _, errno := syscall.RawSyscall(syscall.SYS_GETSID, uintptr(pid), 0, 0)
		if errno == 0 && int(processSessionID) == sessionID {
			members = append(members, pid)
		}
	}
	return members
}
