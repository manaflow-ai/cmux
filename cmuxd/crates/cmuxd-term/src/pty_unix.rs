#![cfg(unix)]

use crate::pty::{ExitCallback, ForegroundProcessInfo, OutputCallback, PtySession, PtySpawnSpec};
use std::ffi::CString;
use std::io;
use std::os::fd::RawFd;
use std::ptr;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::thread::JoinHandle;

/// Live POSIX PTY handle owning the master fd and child PID (Linux / Debian / macOS).
pub struct UnixPtyProcess {
    master_fd: RawFd,
    child_pid: libc::pid_t,
    reaped: bool,
    exit_code: Option<i32>,
}

impl UnixPtyProcess {
    /// Allocate a PTY pair via `openpty`, fork safely with pre-allocated C strings,
    /// attach the controlling terminal, and exec the target program.
    pub fn spawn(spec: &PtySpawnSpec) -> io::Result<Self> {
        let prog_c = CString::new(spec.program.as_str())
            .map_err(|_| io::Error::new(io::ErrorKind::InvalidInput, "program contains NUL"))?;

        let mut argv_c = Vec::with_capacity(spec.args.len() + 1);
        argv_c.push(prog_c.clone());
        for arg in &spec.args {
            argv_c
                .push(CString::new(arg.as_str()).map_err(|_| {
                    io::Error::new(io::ErrorKind::InvalidInput, "arg contains NUL")
                })?);
        }
        let mut argv_ptrs: Vec<*const libc::c_char> = argv_c.iter().map(|s| s.as_ptr()).collect();
        argv_ptrs.push(ptr::null());

        let cwd_c = match &spec.cwd {
            Some(c) if !c.is_empty() => Some(
                CString::new(c.as_str())
                    .map_err(|_| io::Error::new(io::ErrorKind::InvalidInput, "cwd contains NUL"))?,
            ),
            _ => None,
        };
        let home_fallback_c = std::env::var("HOME")
            .ok()
            .filter(|h| !h.is_empty() && std::path::Path::new(h).is_dir())
            .and_then(|h| CString::new(h).ok());
        let pwd_key_c = CString::new("PWD").ok();

        let mut env_pairs = Vec::with_capacity(spec.env.len());
        for (k, v) in &spec.env {
            let ck = CString::new(k.as_str())
                .map_err(|_| io::Error::new(io::ErrorKind::InvalidInput, "env key contains NUL"))?;
            let cv = CString::new(v.as_str())
                .map_err(|_| io::Error::new(io::ErrorKind::InvalidInput, "env val contains NUL"))?;
            env_pairs.push((ck, cv));
        }

        let mut master: RawFd = -1;
        let mut slave: RawFd = -1;
        let rc = unsafe {
            libc::openpty(
                &mut master,
                &mut slave,
                ptr::null_mut(),
                ptr::null_mut(),
                ptr::null_mut(),
            )
        };
        if rc != 0 {
            return Err(io::Error::last_os_error());
        }

        set_cloexec(master);
        set_winsize(
            master,
            spec.cols.max(1),
            spec.rows.max(1),
            spec.cell_width_px.max(1),
            spec.cell_height_px.max(1),
        )?;

        let pid = unsafe { libc::fork() };
        if pid < 0 {
            let err = io::Error::last_os_error();
            unsafe {
                libc::close(master);
                libc::close(slave);
            }
            return Err(err);
        }

        if pid == 0 {
            unsafe {
                libc::close(master);
                libc::setsid();
                libc::ioctl(slave, libc::TIOCSCTTY as _, 0 as libc::c_int);
                libc::dup2(slave, libc::STDIN_FILENO);
                libc::dup2(slave, libc::STDOUT_FILENO);
                libc::dup2(slave, libc::STDERR_FILENO);
                if slave > 2 {
                    libc::close(slave);
                }
                let mut active_dir: Option<&CString> = None;
                if let Some(dir) = &cwd_c
                    && libc::chdir(dir.as_ptr()) == 0
                {
                    active_dir = Some(dir);
                }
                if active_dir.is_none()
                    && let Some(home) = &home_fallback_c
                    && libc::chdir(home.as_ptr()) == 0
                {
                    active_dir = Some(home);
                }
                for (k, v) in &env_pairs {
                    libc::setenv(k.as_ptr(), v.as_ptr(), 1);
                }
                if let (Some(key), Some(dir)) = (&pwd_key_c, active_dir) {
                    libc::setenv(key.as_ptr(), dir.as_ptr(), 1);
                }
                libc::execvp(prog_c.as_ptr(), argv_ptrs.as_ptr());
                libc::_exit(127);
            }
        }

        unsafe {
            libc::close(slave);
        }
        set_nonblocking(master)?;

        Ok(Self {
            master_fd: master,
            child_pid: pid,
            reaped: false,
            exit_code: None,
        })
    }
}

impl PtySession for UnixPtyProcess {
    fn child_pid(&self) -> i32 {
        self.child_pid
    }

    fn foreground_process(&self) -> ForegroundProcessInfo {
        let mut pgrp: libc::pid_t = 0;
        let rc = if self.master_fd >= 0 {
            unsafe { libc::ioctl(self.master_fd, libc::TIOCGPGRP as _, &mut pgrp) }
        } else {
            -1
        };
        let fg_pid = if rc == 0 && pgrp > 0 {
            pgrp
        } else {
            self.child_pid
        };
        let foreground_executable =
            process_executable(fg_pid).or_else(|| process_executable(self.child_pid));
        let foreground_cwd = process_cwd(fg_pid).or_else(|| process_cwd(self.child_pid));
        ForegroundProcessInfo {
            pid: self.child_pid,
            foreground_pid: Some(fg_pid),
            foreground_executable,
            foreground_cwd,
        }
    }

    fn write_all(&mut self, mut data: &[u8]) -> io::Result<()> {
        while !data.is_empty() {
            let n = unsafe {
                libc::write(
                    self.master_fd,
                    data.as_ptr() as *const libc::c_void,
                    data.len(),
                )
            };
            if n > 0 {
                data = &data[n as usize..];
            } else if n < 0 {
                let err = io::Error::last_os_error();
                if err.kind() == io::ErrorKind::Interrupted {
                    continue;
                }
                if err.kind() == io::ErrorKind::WouldBlock {
                    let mut pfd = libc::pollfd {
                        fd: self.master_fd,
                        events: libc::POLLOUT,
                        revents: 0,
                    };
                    unsafe {
                        libc::poll(&mut pfd, 1, 50);
                    }
                    continue;
                }
                return Err(err);
            } else {
                return Err(io::Error::new(
                    io::ErrorKind::WriteZero,
                    "PTY write returned 0",
                ));
            }
        }
        Ok(())
    }

    fn resize(
        &mut self,
        cols: u16,
        rows: u16,
        cell_width_px: u16,
        cell_height_px: u16,
    ) -> io::Result<()> {
        // TIOCSWINSZ updates kernel winsize (including pixel dimensions) and automatically
        // delivers SIGWINCH to the tty's actual foreground process group (including subshells
        // and TUIs like vim/claude). Never send a duplicate kill(-child_pid, SIGWINCH).
        set_winsize(
            self.master_fd,
            cols.max(1),
            rows.max(1),
            cell_width_px.max(1),
            cell_height_px.max(1),
        )
    }

    fn try_drain_nonblocking(&mut self, buf: &mut [u8]) -> usize {
        if self.master_fd < 0 || buf.is_empty() {
            return 0;
        }
        let n = unsafe {
            libc::read(
                self.master_fd,
                buf.as_mut_ptr() as *mut libc::c_void,
                buf.len(),
            )
        };
        if n > 0 { n as usize } else { 0 }
    }

    fn try_wait(&mut self) -> Option<i32> {
        if self.reaped {
            return self.exit_code;
        }
        let mut status: libc::c_int = 0;
        let res = unsafe { libc::waitpid(self.child_pid, &mut status, libc::WNOHANG) };
        if res == self.child_pid {
            self.reaped = true;
            self.exit_code = Some(decode_wait_status(status));
            return self.exit_code;
        }
        None
    }

    fn terminate_and_reap(&mut self) -> Option<i32> {
        if self.reaped {
            return self.exit_code;
        }
        unsafe {
            libc::kill(-self.child_pid, libc::SIGHUP);
            libc::kill(self.child_pid, libc::SIGTERM);
        }
        for _ in 0..20 {
            if let Some(code) = self.try_wait() {
                return Some(code);
            }
            std::thread::sleep(std::time::Duration::from_millis(10));
        }
        unsafe {
            libc::kill(-self.child_pid, libc::SIGKILL);
            libc::kill(self.child_pid, libc::SIGKILL);
        }
        let mut status: libc::c_int = 0;
        let res = unsafe { libc::waitpid(self.child_pid, &mut status, 0) };
        self.reaped = true;
        if res == self.child_pid {
            self.exit_code = Some(decode_wait_status(status));
        }
        self.exit_code
    }

    fn spawn_reader(
        &mut self,
        name: String,
        shutdown: Arc<AtomicBool>,
        mut on_output: OutputCallback,
        on_exit: ExitCallback,
    ) -> io::Result<JoinHandle<()>> {
        let master_fd = self.master_fd;
        let child_pid = self.child_pid;
        std::thread::Builder::new().name(name).spawn(move || {
            let mut buf = [0u8; 32_768];
            let mut exit_code = None;
            loop {
                if shutdown.load(Ordering::SeqCst) {
                    break;
                }
                let mut pfd = libc::pollfd {
                    fd: master_fd,
                    events: libc::POLLIN,
                    revents: 0,
                };
                let ready = unsafe { libc::poll(&mut pfd, 1, 25) };
                if ready < 0 {
                    if io::Error::last_os_error().kind() == io::ErrorKind::Interrupted {
                        continue;
                    }
                    break;
                }
                if ready == 0 {
                    let mut st: libc::c_int = 0;
                    let w = unsafe { libc::waitpid(child_pid, &mut st, libc::WNOHANG) };
                    if w == child_pid {
                        exit_code = Some(decode_wait_status(st));
                        // Drain any trailing buffered PTY bytes before reporting child exit.
                        loop {
                            let n = unsafe {
                                libc::read(
                                    master_fd,
                                    buf.as_mut_ptr() as *mut libc::c_void,
                                    buf.len(),
                                )
                            };
                            if n > 0 {
                                on_output(&buf[..n as usize]);
                            } else {
                                break;
                            }
                        }
                        break;
                    }
                    continue;
                }
                let n = unsafe {
                    libc::read(master_fd, buf.as_mut_ptr() as *mut libc::c_void, buf.len())
                };
                if n > 0 {
                    on_output(&buf[..n as usize]);
                } else if n == 0 {
                    break;
                } else {
                    let kind = io::Error::last_os_error().kind();
                    if kind == io::ErrorKind::WouldBlock || kind == io::ErrorKind::Interrupted {
                        continue;
                    }
                    break;
                }
            }
            if exit_code.is_none() && !shutdown.load(Ordering::SeqCst) {
                for _ in 0..25 {
                    let mut st: libc::c_int = 0;
                    let w = unsafe { libc::waitpid(child_pid, &mut st, libc::WNOHANG) };
                    if w == child_pid {
                        exit_code = Some(decode_wait_status(st));
                        break;
                    }
                    if w < 0 {
                        break;
                    }
                    std::thread::sleep(std::time::Duration::from_millis(10));
                }
            }
            on_exit(exit_code);
        })
    }
}

impl Drop for UnixPtyProcess {
    fn drop(&mut self) {
        let _ = self.terminate_and_reap();
        if self.master_fd >= 0 {
            unsafe {
                libc::close(self.master_fd);
            }
            self.master_fd = -1;
        }
    }
}

fn decode_wait_status(status: libc::c_int) -> i32 {
    if libc::WIFEXITED(status) {
        libc::WEXITSTATUS(status)
    } else if libc::WIFSIGNALED(status) {
        128 + libc::WTERMSIG(status)
    } else {
        -1
    }
}

fn set_winsize(
    fd: RawFd,
    cols: u16,
    rows: u16,
    cell_width_px: u16,
    cell_height_px: u16,
) -> io::Result<()> {
    let ws = libc::winsize {
        ws_row: rows,
        ws_col: cols,
        ws_xpixel: cols.saturating_mul(cell_width_px),
        ws_ypixel: rows.saturating_mul(cell_height_px),
    };
    let rc = unsafe { libc::ioctl(fd, libc::TIOCSWINSZ as _, &ws) };
    if rc != 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(())
}

fn set_nonblocking(fd: RawFd) -> io::Result<()> {
    let flags = unsafe { libc::fcntl(fd, libc::F_GETFL) };
    if flags < 0 {
        return Err(io::Error::last_os_error());
    }
    let rc = unsafe { libc::fcntl(fd, libc::F_SETFL, flags | libc::O_NONBLOCK) };
    if rc < 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(())
}

fn set_cloexec(fd: RawFd) {
    let flags = unsafe { libc::fcntl(fd, libc::F_GETFD) };
    if flags >= 0 {
        unsafe {
            libc::fcntl(fd, libc::F_SETFD, flags | libc::FD_CLOEXEC);
        }
    }
}

fn process_executable(pid: libc::pid_t) -> Option<String> {
    if pid <= 0 {
        return None;
    }
    #[cfg(target_os = "macos")]
    {
        unsafe extern "C" {
            fn proc_pidpath(
                pid: libc::c_int,
                buffer: *mut libc::c_void,
                buffersize: u32,
            ) -> libc::c_int;
        }
        let mut buf = [0u8; 4096];
        let n =
            unsafe { proc_pidpath(pid, buf.as_mut_ptr() as *mut libc::c_void, buf.len() as u32) };
        if n > 0 {
            return String::from_utf8(buf[..n as usize].to_vec()).ok();
        }
        None
    }
    #[cfg(target_os = "linux")]
    {
        if let Ok(path) = std::fs::read_link(format!("/proc/{pid}/exe"))
            && let Some(s) = path.to_str()
            && !s.is_empty()
        {
            return Some(s.to_string());
        }
        std::fs::read_to_string(format!("/proc/{pid}/comm"))
            .ok()
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty())
    }
    #[cfg(not(any(target_os = "macos", target_os = "linux")))]
    {
        let _ = pid;
        None
    }
}

fn process_cwd(pid: libc::pid_t) -> Option<String> {
    if pid <= 0 {
        return None;
    }
    #[cfg(target_os = "macos")]
    {
        let mut info = std::mem::MaybeUninit::<libc::proc_vnodepathinfo>::zeroed();
        let size = libc::c_int::try_from(std::mem::size_of::<libc::proc_vnodepathinfo>()).ok()?;
        let written = unsafe {
            libc::proc_pidinfo(
                pid,
                libc::PROC_PIDVNODEPATHINFO,
                0,
                info.as_mut_ptr().cast(),
                size,
            )
        };
        if written != size {
            return None;
        }
        let info = unsafe { info.assume_init() };
        let path_ptr = std::ptr::from_ref(&info.pvi_cdir.vip_path).cast::<u8>();
        let len = std::mem::size_of_val(&info.pvi_cdir.vip_path);
        let bytes = unsafe { std::slice::from_raw_parts(path_ptr, len) };
        let path = std::ffi::CStr::from_bytes_until_nul(bytes)
            .ok()?
            .to_str()
            .ok()?;
        (!path.is_empty()).then(|| path.to_owned())
    }
    #[cfg(target_os = "linux")]
    {
        std::fs::read_link(format!("/proc/{pid}/cwd"))
            .ok()
            .and_then(|p| p.to_str().map(ToOwned::to_owned))
            .filter(|s| !s.is_empty())
    }
    #[cfg(not(any(target_os = "macos", target_os = "linux")))]
    {
        let _ = pid;
        None
    }
}
